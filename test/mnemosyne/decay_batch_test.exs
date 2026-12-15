defmodule Mnemosyne.DecayBatchTest do
  use ExUnit.Case, async: true

  use AssertEventually, timeout: 1_000, interval: 10

  alias Mnemosyne.Graph
  alias Mnemosyne.Graph.Changeset
  alias Mnemosyne.Graph.Node.Semantic
  alias Mnemosyne.Graph.Node.Tag
  alias Mnemosyne.GraphBackends.InMemory
  alias Mnemosyne.MemoryStore
  alias Mnemosyne.TestNotifier

  test "batch removal clears incoming links and leaves unrelated nodes indexed" do
    kept = %Tag{id: "keep", label: "keep"}
    graph = Graph.new() |> Graph.put_node(kept) |> Graph.put_node(%Tag{id: "drop", label: "drop"})
    graph = Graph.put_node(graph, %Semantic{id: "fact", proposition: "fact", confidence: 1.0})
    graph = Graph.link(graph, "keep", "fact", :membership)
    expected = graph |> Graph.delete_node("fact") |> Graph.delete_node("drop")
    assert Graph.delete_nodes(graph, ["fact", "drop", "absent"]) == expected
  end

  test "the completed batch returns a scoped cursor that resumes after the last key" do
    TestNotifier.setup()
    repo = "batch-#{System.unique_integer([:positive])}"
    tasks = start_supervised!(Task.Supervisor)

    config =
      Zoi.parse!(Mnemosyne.Config.t(), %{llm: %{model: "test"}, embedding: %{model: "test"}})

    store =
      start_supervised!(
        {MemoryStore,
         name: __MODULE__,
         repo_id: repo,
         backend: {InMemory, []},
         config: config,
         task_supervisor: tasks,
         notifier: TestNotifier,
         llm: nil,
         embedding: nil}
      )

    cs =
      Enum.reduce(["a", "b"], Changeset.new(), fn id, cs ->
        Changeset.add_node(cs, %Semantic{id: id, proposition: id, confidence: 1.0})
      end)

    :ok = MemoryStore.apply_changeset(store, cs)

    assert {:ok, %{cursor: token, deleted_ids: ["a"], more?: true}} =
             MemoryStore.decay_nodes(store, batch_size: 1)

    assert is_binary(token)
    assert {:error, :invalid_cursor} = MemoryStore.decay_nodes(store, cursor: "bad")

    assert {:error, :invalid_cursor} =
             MemoryStore.decay_nodes(store, cursor: token, threshold: 0.2)

    earlier = %Semantic{id: "0", proposition: "Inserted behind the cursor", confidence: 1.0}
    :ok = MemoryStore.apply_changeset(store, Changeset.add_node(Changeset.new(), earlier))

    assert {:ok, %{cursor: nil, deleted_ids: ["b"], more?: false}} =
             MemoryStore.decay_nodes(store, cursor: token)

    assert {:ok, %{cursor: nil, deleted_ids: ["0"]}} = MemoryStore.decay_nodes(store)

    assert_eventually(
      Enum.any?(
        TestNotifier.events(repo),
        &match?({:decay_completed, %{deleted: 1, more?: true}, _}, &1)
      )
    )
  end
end
