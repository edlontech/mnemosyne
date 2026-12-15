defmodule Mnemosyne.MaintenanceTriggerTest do
  use ExUnit.Case, async: false
  use Mimic
  use AssertEventually, timeout: 1_000, interval: 10

  alias Mnemosyne.Config
  alias Mnemosyne.Errors.Invalid.AccessError
  alias Mnemosyne.Graph.Changeset
  alias Mnemosyne.Graph.Node.Semantic
  alias Mnemosyne.Graph.Node.Tag
  alias Mnemosyne.GraphBackends.InMemory
  alias Mnemosyne.LLM
  alias Mnemosyne.Maintenance
  alias Mnemosyne.MockEmbedding
  alias Mnemosyne.MockLLM
  alias Mnemosyne.Pipeline.TagConsolidator
  alias Mnemosyne.TestLegacyBackend

  defmodule Notifier do
    @behaviour Mnemosyne.Notifier

    @impl true
    def notify(repo_id, event) do
      send(Mnemosyne.MaintenanceTriggerTest, {:notified, repo_id, event})
      :ok
    end
  end

  defmodule CallerBackend do
    @behaviour Mnemosyne.MaintenanceBackend
    def init(_opts), do: {:ok, %{}}

    @impl true
    def maintenance_execution, do: :caller

    @impl true
    def claim_work(_op, 1, state) do
      send(Mnemosyne.MaintenanceTriggerTest, {:claiming, self()})

      receive do
        :crash -> raise "claim failed"
        :empty -> {:ok, [], state}
      end
    end

    @impl true
    def work_available?(_op, state), do: {:ok, false, state}
    @impl true
    def pending(_), do: raise("unexpected pending")
    @impl true
    def candidates(_, _, _), do: raise("unexpected candidates")
    @impl true
    def commit_merge(_, _, _), do: raise("unexpected merge")
    @impl true
    def complete_work(_, _), do: raise("unexpected complete")
    @impl true
    def release_work(_, _), do: raise("unexpected release")
  end

  @sup __MODULE__.Supervisor
  @opts [supervisor: @sup]

  setup :set_mimic_global

  setup do
    Process.register(self(), __MODULE__)

    config =
      Zoi.parse!(Config.t(), %{llm: %{model: "test:llm"}, embedding: %{model: "test:embed"}})

    start_supervised!(
      {Mnemosyne.Supervisor, name: @sup, config: config, llm: MockLLM, embedding: MockEmbedding}
    )

    :ok
  end

  test "busy_is_not_acknowledged" do
    {:ok, store} = open(InMemory)
    tags = [%Tag{id: "short", label: "MCP"}, %Tag{id: "long", label: "Model Context Protocol"}]
    :ok = Mnemosyne.apply_changeset("repo", %Changeset{additions: tags}, @opts)
    assert {:ok, %{tags: 2}} = Maintenance.pending("repo", @opts)
    block_model(%{match: 1})

    untrusted = [llm: __MODULE__, model_context: :caller_supplied]
    assert :ok = Mnemosyne.consolidate_tags("repo", @opts ++ untrusted)
    assert_receive {:judging, model}, 1_000
    refute model == store

    for trigger <- [:consolidate_tags, :consolidate_semantics, :decay_nodes, :repair_graph] do
      assert {:error, %AccessError{reason: :maintenance_busy}} =
               apply(Mnemosyne, trigger, ["repo", @opts])
    end

    fact = %Semantic{id: "fact", proposition: "written during maintenance", confidence: 1.0}
    :ok = Mnemosyne.apply_changeset("repo", %Changeset{additions: [fact]}, @opts)
    assert_eventually(match?({:ok, %Semantic{}}, Mnemosyne.get_node("repo", "fact", @opts)))
    refute_received {:notified, _, {:tag_consolidation_completed, _, _}}

    send(model, :resume)

    assert_receive {:notified, "repo",
                    {:tag_consolidation_completed,
                     %{checked: 2, merged: 1, deleted: 1, deleted_ids: ["short"]},
                     %{remaining?: false}}},
                   1_000

    refute_received {:judging, _}
    assert {:ok, %Tag{aliases: ["mcp"]}} = Mnemosyne.get_node("repo", "long", @opts)
    assert :ok = Mnemosyne.consolidate_tags("repo", @opts)

    assert_receive {:notified, "repo",
                    {:tag_consolidation_completed, %{checked: 0}, %{remaining?: false}}},
                   1_000
  end

  test "legacy backends keep full consolidation and report busy instead of dropping" do
    {:ok, store} = open(TestLegacyBackend)
    owner = self()

    stub(TagConsolidator, :consolidate, fn opts ->
      send(owner, {:legacy, self()})

      receive do
        :resume -> {:ok, %{checked: 3, deleted: 0, merged: 0, deleted_ids: []}, opts[:backend]}
      end
    end)

    assert :ok = Mnemosyne.consolidate_tags("repo", @opts)
    assert_receive {:legacy, worker}, 1_000
    refute worker == store

    assert {:error, %AccessError{reason: :maintenance_busy}} =
             Mnemosyne.consolidate_tags("repo", @opts)

    send(worker, :resume)

    assert_receive {:notified, "repo",
                    {:tag_consolidation_completed, %{checked: 3, deleted_ids: []}, metadata}},
                   1_000

    assert metadata == %{}
    assert :ok = Mnemosyne.consolidate_tags("repo", @opts)
    assert_receive {:legacy, _}, 1_000
  end

  test "a legacy pass waiting behind a write occupies the slot" do
    {:ok, _store} = open(TestLegacyBackend)
    owner = self()

    stub(InMemory, :get_nodes_by_type, fn types, state ->
      send(owner, {:writing, self()})

      receive do
        :resume -> Mimic.call_original(InMemory, :get_nodes_by_type, [types, state])
      end
    end)

    stub(TagConsolidator, :consolidate, fn opts ->
      send(owner, :legacy)
      {:ok, %{checked: 0, deleted: 0, merged: 0, deleted_ids: []}, opts[:backend]}
    end)

    tag = %Tag{id: "tag", label: "MCP"}
    :ok = Mnemosyne.apply_changeset("repo", %Changeset{additions: [tag]}, @opts)
    assert_receive {:writing, writer}, 1_000

    assert :ok = Mnemosyne.consolidate_tags("repo", @opts)

    assert {:error, %AccessError{reason: :maintenance_busy}} =
             Mnemosyne.consolidate_tags("repo", @opts)

    send(writer, :resume)
    assert_receive {:notified, "repo", {:tag_consolidation_completed, _, _}}, 1_000
    assert_received :legacy
    refute_received :legacy
  end

  test "caller-owned backends run the trigger outside the store and a crash frees the slot" do
    {:ok, store} = open(CallerBackend)

    assert :ok = Mnemosyne.consolidate_semantics("repo", @opts)
    assert_receive {:claiming, worker}, 1_000
    refute worker == store
    send(worker, :crash)

    assert_eventually(Mnemosyne.consolidate_semantics("repo", @opts) == :ok)
    assert_receive {:claiming, worker}, 1_000
    send(worker, :empty)

    assert_receive {:notified, "repo",
                    {:consolidation_completed, %{checked: 0, deleted_ids: []},
                     %{remaining?: false}}},
                   1_000
  end

  defp open(backend) do
    Mnemosyne.open_repo("repo", @opts ++ [backend: {backend, []}, notifier: Notifier])
  end

  defp block_model(content) do
    owner = self()

    stub(MockLLM, :chat_structured, fn _, _, _ ->
      send(owner, {:judging, self()})

      receive do
        :resume -> {:ok, %LLM.Response{content: content, model: "test:llm", usage: %{}}}
      end
    end)
  end
end
