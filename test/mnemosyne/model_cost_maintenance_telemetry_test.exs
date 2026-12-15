defmodule Mnemosyne.ModelCostMaintenanceTelemetryTest do
  use ExUnit.Case, async: false
  use AssertEventually, timeout: 500, interval: 10
  use Mimic

  alias Mnemosyne.Config
  alias Mnemosyne.Graph.Changeset
  alias Mnemosyne.Graph.Node.Semantic
  alias Mnemosyne.Graph.Node.Tag
  alias Mnemosyne.GraphBackends.InMemory
  alias Mnemosyne.NodeMetadata

  setup :set_mimic_global

  setup do
    test_pid = self()
    model_handler_id = "maintenance-model-cost-#{System.unique_integer([:positive])}"
    maintenance_handler_id = "maintenance-complete-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      model_handler_id,
      [:mnemosyne, :model, :call, :stop],
      fn event, measurements, metadata, _ ->
        send(test_pid, {:model_call, event, measurements, metadata})
      end,
      nil
    )

    :telemetry.attach_many(
      maintenance_handler_id,
      [
        [:mnemosyne, :decay, :prune, :stop],
        [:mnemosyne, :episodic_validation, :validate, :stop],
        [:mnemosyne, :graph_repair, :repair, :stop]
      ],
      fn event, measurements, metadata, _ ->
        send(test_pid, {:maintenance, event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn ->
      :telemetry.detach(model_handler_id)
      :telemetry.detach(maintenance_handler_id)
    end)

    :ok
  end

  test "model-free maintenance and deletion emit no model-call records" do
    {supervisor, repo_id, _labels} = start_repo()
    seed_semantic_pair(supervisor, repo_id)

    assert {:ok, %{deleted: 0}} =
             Mnemosyne.decay_nodes(repo_id, supervisor: supervisor, threshold: 0.0)

    assert_receive {:maintenance, [:mnemosyne, :decay, :prune, :stop], _, _}, 1_000

    assert :ok = Mnemosyne.validate_episodic(repo_id, supervisor: supervisor)

    assert_receive {:maintenance, [:mnemosyne, :episodic_validation, :validate, :stop], _, _},
                   1_000

    assert :ok = Mnemosyne.repair_graph(repo_id, supervisor: supervisor)
    assert_receive {:maintenance, [:mnemosyne, :graph_repair, :repair, :stop], _, _}, 1_000

    assert :ok = Mnemosyne.delete_nodes(repo_id, ["semantic-a"], supervisor: supervisor)

    assert_eventually(
      match?(
        {:ok, nil},
        Mnemosyne.get_node(repo_id, "semantic-a", supervisor: supervisor)
      )
    )

    refute_receive {:model_call, [:mnemosyne, :model, :call, :stop], _, _}, 100
  end

  defp start_repo do
    supervisor = :"model_cost_maintenance_#{System.unique_integer([:positive])}"
    repo_id = "maintenance-cost-repo-#{System.unique_integer([:positive])}"
    labels = %{environment: :test, team: "memory"}

    start_supervised!(
      {Mnemosyne.Supervisor,
       name: supervisor,
       config: config(),
       llm: Mnemosyne.MockLLM,
       embedding: Mnemosyne.MockEmbedding}
    )

    assert {:ok, _pid} =
             Mnemosyne.open_repo(repo_id,
               supervisor: supervisor,
               backend: {InMemory, []},
               telemetry_labels: labels
             )

    {supervisor, repo_id, labels}
  end

  defp config do
    {:ok, config} =
      Zoi.parse(Config.t(), %{
        llm: %{model: "test-model", opts: %{}},
        embedding: %{model: "test-embed", opts: %{}}
      })

    config
  end

  defp seed_semantic_pair(supervisor, repo_id) do
    changeset =
      Changeset.new()
      |> Changeset.add_node(%Semantic{
        id: "semantic-a",
        proposition: "Elixir is functional",
        confidence: 1.0,
        embedding: [1.0, 0.0]
      })
      |> Changeset.add_node(%Semantic{
        id: "semantic-b",
        proposition: "Elixir is a functional language",
        confidence: 1.0,
        embedding: [0.0, 1.0]
      })
      |> Changeset.add_node(%Tag{id: "tag-elixir", label: "elixir", embedding: [1.0, 0.0]})
      |> Changeset.add_link("semantic-a", "tag-elixir", :membership)
      |> Changeset.add_link("semantic-b", "tag-elixir", :membership)
      |> Changeset.put_metadata("semantic-a", NodeMetadata.new())
      |> Changeset.put_metadata("semantic-b", NodeMetadata.new())
      |> Changeset.put_metadata("tag-elixir", NodeMetadata.new())

    assert :ok = Mnemosyne.apply_changeset(repo_id, changeset, supervisor: supervisor)

    assert_eventually(
      match?(
        {:ok, [_, _]},
        Mnemosyne.get_nodes_by_type(repo_id, [:semantic], supervisor: supervisor)
      )
    )
  end
end
