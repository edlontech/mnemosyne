Mimic.copy(Mnemosyne.Pipeline.Retrieval)

defmodule Mnemosyne.MaintenanceApiTest do
  use ExUnit.Case, async: false
  use Mimic

  alias Mnemosyne.Config
  alias Mnemosyne.Errors.Framework.NotFoundError
  alias Mnemosyne.Errors.Invalid.AccessError
  alias Mnemosyne.Graph.Changeset
  alias Mnemosyne.Graph.Node.Semantic
  alias Mnemosyne.Graph.Node.Tag
  alias Mnemosyne.GraphBackends.InMemory
  alias Mnemosyne.LLM
  alias Mnemosyne.Maintenance
  alias Mnemosyne.MockEmbedding
  alias Mnemosyne.MockLLM
  alias Mnemosyne.NodeMetadata
  alias Mnemosyne.Pipeline.Retrieval

  defmodule CallerBackend do
    @behaviour Mnemosyne.MaintenanceBackend
    def init(opts), do: {:ok, Keyword.fetch!(opts, :owner)}

    @impl true
    def maintenance_execution do
      send(__MODULE__, :execution)
      :caller
    end

    @impl true
    def pending(owner) do
      send(owner, {:pending, self()})
      {:ok, %{tags: 8, intents: 0, semantics: 0}, owner}
    end

    @impl true
    def claim_work(op, 1, owner), do: {:ok, [%{operation: op}], owner}
    @impl true
    def candidates(_item, opts, owner) do
      send(owner, {:candidates, self(), opts})
      {:error, :stale}
    end

    @impl true
    def work_available?(_op, owner), do: {:ok, true, owner}
    @impl true
    def commit_merge(_, _, _), do: raise("unexpected merge")
    @impl true
    def complete_work(_, _), do: raise("unexpected complete")
    @impl true
    def release_work(_, _), do: raise("unexpected release")
  end

  defmodule LegacyBackend do
    def init(_opts), do: {:ok, %{}}
  end

  @sup __MODULE__.Supervisor
  @opts [supervisor: @sup]
  @member %{principal: "worker", repos: ["repo"], groups: []}

  setup :set_mimic_global

  setup do
    Process.register(self(), CallerBackend)

    config =
      Zoi.parse!(Config.t(), %{llm: %{model: "test:llm"}, embedding: %{model: "test:embed"}})

    start_supervised!(
      {Mnemosyne.Supervisor, name: @sup, config: config, llm: MockLLM, embedding: MockEmbedding}
    )

    :ok
  end

  test "invalid options never reach the backend; trusted options and per-operation limits run in the caller" do
    {:ok, _} = Mnemosyne.open_repo("repo", @opts ++ [backend: {CallerBackend, owner: self()}])

    for {op, invalid} <- [
          {:pending, [batch_size: 1]},
          {:consolidate_tags, [batch_size: 0]},
          {:consolidate_tags, [batch_size: 1_001]},
          {:consolidate_tags, [batch_size: 1, batch_size: 2]},
          {:consolidate_intents, [batch_size: 1.5]},
          {:consolidate_tags, [threshold: 0.8]},
          {:consolidate_semantics, [threshold: 1.1]},
          {:consolidate_semantics, [threshold: "high"]},
          {:consolidate_tags, [llm: __MODULE__]},
          {:consolidate_tags, [model_context: %{}]},
          {:consolidate_tags, [dispatch: fn _, _ -> :ok end]}
        ] do
      assert {:error, :invalid_options} = apply(Maintenance, op, ["repo", @opts ++ invalid])
    end

    assert {:error, :invalid_options} = Maintenance.pending("repo", :invalid)
    assert {:error, :invalid_options} = Maintenance.pending("repo", supervisor: nil)
    assert {:error, %NotFoundError{}} = Maintenance.pending("repo", supervisor: __MODULE__.Absent)
    refute_received :execution

    for {api, n} <- [consolidate_tags: 50, consolidate_intents: 50, consolidate_semantics: 25] do
      assert {:ok, %{checked: ^n, remaining?: true}} = apply(Maintenance, api, ["repo", @opts])

      for _ <- 1..n do
        assert_received {:candidates, pid, opts}
        assert pid == self()
        assert opts[:model_context].repo_id == "repo"
        assert opts[:model_context].operation == api
        assert opts[:llm] == MockLLM
        refute Keyword.has_key?(opts, :supervisor)
        if api == :consolidate_semantics, do: assert(opts[:threshold] == 0.7)
      end
    end
  end

  test "blocked_model_does_not_block_store or resurrect a deleted participant" do
    {:ok, store} = Mnemosyne.open_repo("repo", @opts ++ [backend: {InMemory, []}])
    owner = self()
    fact = %Semantic{id: "fact", proposition: "visible", confidence: 1.0}
    tags = [%Tag{id: "short", label: "MCP"}, %Tag{id: "long", label: "Model Context Protocol"}]
    cs = %Changeset{additions: [fact | tags], metadata: %{"fact" => NodeMetadata.new()}}
    assert :ok = Mnemosyne.apply_changeset("repo", cs, @opts)
    assert {:ok, %{tags: 2}} = Maintenance.pending("repo", @opts)

    stub(MockLLM, :chat_structured, fn _, _, _ ->
      send(owner, {:judging, self()})

      receive do
        :resume -> {:ok, %LLM.Response{content: %{match: 1}, model: "test:llm", usage: %{}}}
      end
    end)

    stub_recall(fact)

    worker = Task.async(fn -> Maintenance.consolidate_tags("repo", @opts ++ [batch_size: 1]) end)
    assert_receive {:judging, model}, 1000
    refute model == store

    assert {:ok, %{reasoned_ids: %{semantic: ["fact"]}}} =
             Mnemosyne.recall("repo", "visible?", @opts ++ [reasoning: false])

    assert :ok =
             Mnemosyne.apply_changeset(
               "repo",
               %Changeset{additions: [%Tag{id: "new", label: "unrelated"}]},
               @opts
             )

    assert :ok = Mnemosyne.delete_nodes("repo", ["long"], @opts)
    assert {:ok, %{tags: 2}} = Maintenance.pending("repo", @opts)
    assert {:ok, nil} = Mnemosyne.get_node("repo", "long", @opts)
    send(model, :resume)
    assert {:ok, %{checked: 1, skipped: 1, merged: 0, remaining?: true}} = Task.await(worker)
    assert {:ok, %Tag{}} = Mnemosyne.get_node("repo", "new", @opts)
    assert {:ok, %Tag{aliases: []}} = Mnemosyne.get_node("repo", "short", @opts)
    assert {:ok, nil} = Mnemosyne.get_node("repo", "long", @opts)

    assert {:ok, %{"fact" => %{access_count: 1}}} =
             Mnemosyne.get_metadata("repo", ["fact"], @opts)
  end

  test "only the trusted runner can apply a decision to the live graph" do
    {:ok, store} = Mnemosyne.open_repo("repo", @opts ++ [backend: {InMemory, []}])
    cs = %Changeset{additions: [%Tag{id: "cat", label: "cats"}, %Tag{id: "cats", label: "cat"}]}
    :ok = Mnemosyne.apply_changeset("repo", cs, @opts)
    assert {:ok, %{tags: 2}} = Maintenance.pending("repo", @opts)

    assert {:error, :unauthorized_callback} =
             GenServer.call(store, {:batch_callback, make_ref(), :delete_nodes, [["cat"]]})

    assert {:error, :unauthorized_callback} =
             GenServer.call(store, {:batch_callback, nil, :claim_work, [:tags, 1]})

    assert {:ok, %{merged: 1, checked: 1}} =
             Maintenance.consolidate_tags("repo", @opts ++ [batch_size: 1])

    assert {:ok, [%Tag{aliases: [_]}]} = Mnemosyne.get_nodes_by_type("repo", [:tag], @opts)
  end

  test "an in-flight ingestion snapshot cannot erase recall access or omit committed backlog" do
    {:ok, store} = Mnemosyne.open_repo("repo", @opts ++ [backend: {InMemory, []}])
    owner = self()
    fact = %Semantic{id: "fact", proposition: "visible", confidence: 1.0}

    :ok =
      Mnemosyne.apply_changeset(
        "repo",
        %Changeset{additions: [fact], metadata: %{"fact" => NodeMetadata.new()}},
        @opts
      )

    assert {:ok, %{semantics: 1}} = Maintenance.pending("repo", @opts)
    stub_recall(fact)

    stub(Mnemosyne.Pipeline.Ingestion, :run, fn _, _ ->
      {:ok, %Changeset{additions: [%Tag{id: "new", label: "new"}]}}
    end)

    expect(InMemory, :commit_ingestion, fn record, cs, state ->
      send(owner, {:committing, self()})

      receive do
        :resume -> Mimic.call_original(InMemory, :commit_ingestion, [record, cs, state])
      end
    end)

    trajectory = %Mnemosyne.Trajectory{
      source_id: "source",
      goal: "write",
      steps: [%{observation: "fact", action: "save"}]
    }

    commit = Task.async(fn -> Mnemosyne.ingest("repo", trajectory, @opts) end)
    assert_receive {:committing, writer}, 1000

    assert {:ok, %{reasoned_ids: %{semantic: ["fact"]}}} =
             Mnemosyne.recall("repo", "visible?", @opts ++ [reasoning: false])

    counts = :gen_server.send_request(store, {:maintenance_batch, :pending, []})
    assert {:ok, nil} = Mnemosyne.get_node("repo", "new", @opts)
    send(writer, :resume)
    assert {:ok, _receipt} = Task.await(commit)
    assert {:reply, {:ok, %{tags: 1}}} = :gen_server.receive_response(counts, 1000)

    assert {:ok, %{"fact" => %{access_count: 1}}} =
             Mnemosyne.get_metadata("repo", ["fact"], @opts)
  end

  defp stub_recall(fact) do
    stub(Retrieval, :retrieve, fn _, _ ->
      candidate = Retrieval.TaggedCandidate.from_hop_0(fact, 1.0)

      {:ok, %Retrieval.Result{candidates: %{semantic: [candidate]}},
       %Mnemosyne.Notifier.Trace.Recall{}}
    end)
  end

  test "authorize_before_any_backend_call applies to counts and all work in the resolved supervisor" do
    {:ok, _} =
      Mnemosyne.open_repo(
        "repo",
        @opts ++ [backend: {CallerBackend, owner: self()}, access_control: []]
      )

    opts = @opts ++ [authorization: %{@member | repos: ["other"]}]

    for api <- [:pending, :consolidate_tags, :consolidate_intents, :consolidate_semantics] do
      assert {:error, %AccessError{reason: :not_repo_member}} =
               apply(Maintenance, api, ["repo", opts])
    end

    assert {:error, %NotFoundError{resource: :repo}} = Maintenance.pending("closed", @opts)
    refute_received :execution
    assert {:ok, %{tags: 8}} = Maintenance.pending("repo", @opts ++ [authorization: @member])
    assert_received {:pending, pid}
    assert pid == self()
    {:ok, _} = Mnemosyne.open_repo("legacy", @opts ++ [backend: {LegacyBackend, []}])
    assert {:error, :unsupported_backend} = Maintenance.consolidate_tags("legacy", @opts)
    assert {:error, :unsupported_backend} = Maintenance.pending("legacy", @opts)
  end
end
