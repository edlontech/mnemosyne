Mimic.copy(Mnemosyne.Pipeline.Retrieval)

defmodule Mnemosyne.DeferredIngestionTest do
  use ExUnit.Case, async: false
  use AssertEventually, timeout: 1_000, interval: 10
  use Mimic

  alias Mnemosyne.Config
  alias Mnemosyne.Embedding
  alias Mnemosyne.Graph.Changeset
  alias Mnemosyne.Graph.Node.Intent
  alias Mnemosyne.Graph.Node.Semantic
  alias Mnemosyne.Graph.Node.Tag
  alias Mnemosyne.GraphBackends.InMemory
  alias Mnemosyne.LLM
  alias Mnemosyne.Maintenance
  alias Mnemosyne.MockEmbedding
  alias Mnemosyne.MockLLM
  alias Mnemosyne.NodeMetadata
  alias Mnemosyne.Pipeline.Ingestion
  alias Mnemosyne.Pipeline.Retrieval
  alias Mnemosyne.TestLegacyBackend
  alias Mnemosyne.Trajectory

  defmodule Atomic do
    @moduledoc false
    def init(_opts), do: {:ok, %{}}

    def record_access(ids, at, state) do
      send(Mnemosyne.DeferredIngestionTest, {:record_access, ids, at})
      {:ok, state}
    end
  end

  @sup __MODULE__.Supervisor
  @opts [supervisor: @sup]
  @security [{"org", "security"}]

  setup :set_mimic_global

  setup do
    Process.register(self(), __MODULE__)

    config =
      Zoi.parse!(Config.t(), %{llm: %{model: "test:llm"}, embedding: %{model: "test:embed"}})

    start_supervised!(
      {Mnemosyne.Supervisor, name: @sup, config: config, llm: MockLLM, embedding: MockEmbedding}
    )

    handler = {__MODULE__, make_ref()}
    test_pid = self()

    :telemetry.attach(
      handler,
      [:mnemosyne, :model, :call, :stop],
      fn _event, _measurements, metadata, _ -> send(test_pid, {:model_call, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    stub(InMemory, :get_nodes_by_type, fn types, state ->
      send(test_pid, {:scan, types})
      Mimic.call_original(InMemory, :get_nodes_by_type, [types, state])
    end)

    stub(InMemory, :update_metadata, fn entries, state ->
      send(test_pid, {:metadata_write, Map.keys(entries)})
      Mimic.call_original(InMemory, :update_metadata, [entries, state])
    end)

    :ok
  end

  test "no_inline_intent_model_or_scan for ingestion, batch duplicates and direct changesets" do
    stub_intent_merge()
    {:ok, _} = Mnemosyne.open_repo("repo", @opts ++ [backend: {InMemory, []}])

    :ok = Mnemosyne.apply_changeset("repo", intents([{"existing", [1.0, 0.0]}]), @opts)
    :ok = Mnemosyne.apply_changeset("repo", intents([{"direct", merge_vector()}]), @opts)

    stub(Ingestion, :run, fn _trajectory, _opts ->
      {:ok, intents([{"ingested", [1.0, 0.0]}, {"batch-duplicate", [1.0, 0.0]}])}
    end)

    assert {:ok, receipt} = Mnemosyne.ingest("repo", trajectory("source", nil), @opts)
    assert Enum.sort(receipt.node_ids) == ["batch-duplicate", "ingested"]

    ids = ["existing", "direct", "ingested", "batch-duplicate"]
    assert_eventually(match?({:ok, [_, _, _, _]}, Mnemosyne.get_nodes("repo", ids, @opts)))
    refute_received {:scan, _}
    refute_received {:model_call, _}
    refute_received {:metadata_write, _}

    assert {:ok, %{intents: 4}} = Maintenance.pending("repo", @opts)
    assert {:ok, %{merged: merged}} = Maintenance.consolidate_intents("repo", @opts)
    assert merged > 0

    calls = model_calls()
    assert Enum.any?(calls, &(&1.step == :merge_intent))
    assert Enum.all?(calls, &(&1.operation == :consolidate_intents and &1.source_id == nil))
  end

  test "protected_commit_does_not_build_view and resolves exact owners inside the backend" do
    {:ok, _} =
      Mnemosyne.open_repo(
        "repo",
        @opts ++ [backend: {InMemory, []}, access_control: [policy: :membership_and_audience]]
      )

    test_pid = self()
    handler = {__MODULE__, :dedup}

    :telemetry.attach(
      handler,
      [:mnemosyne, :tag_deduplicator, :deduplicate, :stop],
      fn _event, measurements, _metadata, _ ->
        send(test_pid, {:deduped, measurements.deduped})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    stub(InMemory, :commit_ingestion, fn record, changeset, state ->
      send(test_pid, {:commit, record.source_id, Enum.map(changeset.additions, & &1.id)})
      Mimic.call_original(InMemory, :commit_ingestion, [record, changeset, state])
    end)

    stub(Ingestion, :run, fn %{source_id: source}, _opts ->
      {:ok,
       Changeset.new()
       |> Changeset.add_node(%Tag{id: source <> "-dup", label: "same-label"})
       |> Changeset.add_node(%Tag{id: source <> "-tag", label: "Same Label"})
       |> Changeset.add_node(%Semantic{
         id: source <> "-fact",
         proposition: source,
         confidence: 1.0
       })
       |> Changeset.add_link(source <> "-dup", source <> "-fact", :membership)}
    end)

    writer = [authorization: auth(@security)] ++ @opts
    reader = [authorization: auth()] ++ @opts

    assert {:ok, first} = Mnemosyne.ingest("repo", trajectory("public-1", :repo), writer)
    assert {:ok, private} = Mnemosyne.ingest("repo", trajectory("private", @security), writer)
    assert {:ok, second} = Mnemosyne.ingest("repo", trajectory("public-2", :repo), writer)

    assert Enum.sort(first.node_ids) == ["public-1-fact", "public-1-tag"]
    assert Enum.sort(private.node_ids) == ["private-fact", "private-tag"]
    assert second.node_ids == ["public-2-fact"]

    assert_received {:deduped, 1}
    assert_received {:commit, "public-2", provisional}
    assert Enum.sort(provisional) == ["public-2-fact", "public-2-tag"]
    assert {:ok, ^second} = Mnemosyne.ingest("repo", trajectory("public-2", :repo), writer)
    refute_received {:commit, "public-2", _}
    refute_received {:scan, _}
    refute_received {:metadata_write, _}

    for receipt <- [first, second] do
      assert {:ok, nodes} = Mnemosyne.get_nodes("repo", receipt.node_ids, reader)
      assert Enum.sort(Enum.map(nodes, & &1.id)) == Enum.sort(receipt.node_ids)
    end

    assert {:ok, [_, _]} = Mnemosyne.get_nodes("repo", private.node_ids, writer)
    assert {:ok, []} = Mnemosyne.get_nodes("repo", private.node_ids, reader)

    assert {:ok, %Tag{links: %{membership: members}}} =
             Mnemosyne.get_node("repo", "public-1-tag", reader)

    assert MapSet.equal?(members, MapSet.new(["public-1-fact", "public-2-fact"]))

    {:ok, _} = Mnemosyne.open_repo("open", @opts ++ [backend: {InMemory, []}])
    fact = %Semantic{id: "raw", proposition: "raw", confidence: 1.0}
    meta = NodeMetadata.new(cumulative_reward: 1.0, reward_count: 1)

    :ok =
      Mnemosyne.apply_changeset(
        "open",
        %Changeset{additions: [fact], metadata: %{"raw" => meta}},
        @opts
      )

    assert_eventually(
      match?(
        {:ok, %{"raw" => %{reward_count: 1}}},
        Mnemosyne.get_metadata("open", ["raw"], @opts)
      )
    )

    refute_received {:metadata_write, _}
  end

  test "legacy backends keep exact tag reuse in the store and replay receipts" do
    {:ok, _} = Mnemosyne.open_repo("legacy", @opts ++ [backend: {TestLegacyBackend, []}])
    test_pid = self()

    stub(InMemory, :commit_ingestion, fn record, changeset, state ->
      send(test_pid, {:legacy_commit, changeset})
      Mimic.call_original(InMemory, :commit_ingestion, [record, changeset, state])
    end)

    stub(Ingestion, :run, fn %{source_id: source}, _opts ->
      {:ok,
       Changeset.new()
       |> Changeset.add_node(%Tag{id: source <> "-tag", label: "Database"})
       |> Changeset.add_node(%Semantic{
         id: source <> "-fact",
         proposition: source,
         confidence: 1.0
       })
       |> Changeset.add_link(source <> "-tag", source <> "-fact", :membership)}
    end)

    assert {:ok, _} = Mnemosyne.ingest("legacy", trajectory("first", nil), @opts)
    assert {:ok, second} = Mnemosyne.ingest("legacy", trajectory("second", nil), @opts)
    assert second.node_ids == ["second-fact"]

    assert_received {:legacy_commit, %Changeset{}}
    assert_received {:legacy_commit, %Changeset{additions: [%Semantic{id: "second-fact"}]}}

    assert {:ok, ^second} = Mnemosyne.ingest("legacy", trajectory("second", nil), @opts)
    refute_received {:legacy_commit, _}
  end

  test "recall dispatches atomic access increments when the backend supports them" do
    {:ok, _} = Mnemosyne.open_repo("atomic", @opts ++ [backend: {Atomic, []}])
    fact = %Semantic{id: "fact", proposition: "visible", confidence: 1.0}

    stub(Retrieval, :retrieve, fn _, _ ->
      candidate = Retrieval.TaggedCandidate.from_hop_0(fact, 1.0)

      {:ok, %Retrieval.Result{candidates: %{semantic: [candidate]}},
       %Mnemosyne.Notifier.Trace.Recall{}}
    end)

    assert {:ok, _} = Mnemosyne.recall("atomic", "visible?", @opts ++ [reasoning: false])
    assert_receive {:record_access, ["fact"], %DateTime{}}
  end

  defp model_calls do
    receive do
      {:model_call, metadata} -> [metadata | model_calls()]
    after
      0 -> []
    end
  end

  defp intents(entries) do
    Enum.reduce(entries, Changeset.new(), fn {id, embedding}, cs ->
      cs
      |> Changeset.add_node(%Intent{id: id, description: "Handle #{id}", embedding: embedding})
      |> Changeset.put_metadata(id, NodeMetadata.new())
    end)
  end

  defp trajectory(source_id, audience) do
    %Trajectory{
      source_id: source_id,
      goal: "Investigate",
      audience: audience,
      steps: [%{observation: "Issue", action: "Inspect"}]
    }
  end

  defp auth(groups \\ []), do: %{principal: "alice", repos: ["repo"], groups: groups}

  defp merge_vector, do: [0.88, :math.sqrt(1.0 - 0.88 * 0.88)]

  defp stub_intent_merge do
    stub(MockLLM, :chat_structured, fn _messages, _schema, _opts ->
      {:ok, %LLM.Response{content: %{merged_intent: "Handle errors"}, model: "m", usage: %{}}}
    end)

    stub(MockEmbedding, :embed_batch, fn ["Handle errors"], _opts ->
      {:ok, %Embedding.Response{vectors: [[1.0, 0.0]], model: "e", usage: %{}}}
    end)
  end
end
