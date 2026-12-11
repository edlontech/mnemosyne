defmodule Mnemosyne.Pipeline.RetrievalTest do
  use ExUnit.Case, async: true
  use Mimic

  alias Mnemosyne.Config
  alias Mnemosyne.Embedding
  alias Mnemosyne.Graph
  alias Mnemosyne.Graph.Node, as: NodeProtocol
  alias Mnemosyne.Graph.Node.Episodic
  alias Mnemosyne.Graph.Node.Intent
  alias Mnemosyne.Graph.Node.Procedural
  alias Mnemosyne.Graph.Node.Semantic
  alias Mnemosyne.Graph.Node.Source
  alias Mnemosyne.Graph.Node.Subgoal
  alias Mnemosyne.Graph.Node.Tag
  alias Mnemosyne.Graph.Similarity
  alias Mnemosyne.GraphBackends.InMemory
  alias Mnemosyne.LLM
  alias Mnemosyne.NodeMetadata
  alias Mnemosyne.Pipeline.Retrieval
  alias Mnemosyne.Pipeline.Retrieval.TaggedCandidate

  @default_opts [
    llm: Mnemosyne.MockLLM,
    embedding: Mnemosyne.MockEmbedding
  ]

  @test_vector List.duplicate(0.1, 128)
  @alt_vector List.duplicate(0.2, 128)

  @value_function %{
    module: Mnemosyne.ValueFunction.Default,
    params: %{
      episodic: %{threshold: 0.0, top_k: 30, lambda: 0.01, k: 5, base_floor: 0.3, beta: 1.0},
      semantic: %{threshold: 0.0, top_k: 20, lambda: 0.01, k: 5, base_floor: 0.3, beta: 1.0},
      procedural: %{threshold: 0.0, top_k: 10, lambda: 0.01, k: 5, base_floor: 0.3, beta: 1.0},
      subgoal: %{threshold: 0.0, top_k: 10, lambda: 0.01, k: 5, base_floor: 0.3, beta: 1.0},
      tag: %{threshold: 0.0, top_k: 10, lambda: 0.01, k: 5, base_floor: 0.3, beta: 1.0},
      source: %{threshold: 0.0, top_k: 50, lambda: 0.01, k: 5, base_floor: 0.3, beta: 1.0},
      intent: %{threshold: 0.0, top_k: 10, lambda: 0.01, k: 5, base_floor: 0.3, beta: 1.0}
    }
  }

  setup :set_mimic_from_context

  defp build_test_graph do
    Graph.new()
    |> Graph.put_node(%Semantic{
      id: "sem_1",
      proposition: "Elixir runs on BEAM",
      confidence: 0.95,
      embedding: @test_vector
    })
    |> Graph.put_node(%Semantic{
      id: "sem_2",
      proposition: "OTP provides fault tolerance",
      confidence: 0.88,
      embedding: @alt_vector
    })
    |> Graph.put_node(%Procedural{
      id: "proc_1",
      instruction: "Run migrations first",
      condition: "deploying to prod",
      expected_outcome: "schema updated",
      embedding: @test_vector
    })
    |> Graph.put_node(%Episodic{
      id: "ep_1",
      observation: "Server crashed",
      action: "Restarted service",
      state: "Degraded",
      subgoal: "restore service",
      reward: 0.3,
      trajectory_id: "traj_1",
      embedding: @test_vector
    })
    |> Graph.put_node(%Episodic{
      id: "ep_2",
      observation: "Service recovered",
      action: "Verified health",
      state: "Healthy",
      subgoal: "verify recovery",
      reward: 0.9,
      trajectory_id: "traj_1",
      embedding: @alt_vector
    })
    |> Graph.put_node(%Subgoal{
      id: "sg_1",
      description: "Restore service health",
      parent_goal: "Maintain uptime"
    })
    |> Graph.put_node(%Source{
      id: "src_1",
      episode_id: "episode_001",
      step_index: 0
    })
    |> Graph.put_node(%Tag{
      id: "tag_1",
      label: "deployment",
      embedding: @test_vector
    })
    |> Graph.put_node(%Intent{
      id: "int_1",
      description: "Deploy application safely",
      embedding: @test_vector
    })
    |> Graph.link("tag_1", "sem_1", :membership)
    |> Graph.link("int_1", "proc_1", :hierarchical)
    |> Graph.link("ep_1", "sg_1", :hierarchical)
    |> Graph.link("ep_1", "src_1", :provenance)
    |> Graph.link("ep_2", "sg_1", :hierarchical)
  end

  # Answers the planning call with `mode` and `tags`; every other structured
  # call (hop control, refinement) goes to `other`.
  defp stub_retrieval_llm(mode \\ "semantic", tags \\ "BEAM VM\nfault tolerance", other \\ nil) do
    other =
      other ||
        fn _messages, _schema, _opts ->
          {:ok, %LLM.Response{content: %{}, model: "mock:test", usage: %{}}}
        end

    stub(Mnemosyne.MockLLM, :chat_structured, fn messages, schema, opts ->
      if planning?(messages) do
        plan = %{mode: mode, tags: String.split(tags, "\n")}
        {:ok, %LLM.Response{content: plan, model: "mock:test", usage: %{}}}
      else
        other.(messages, schema, opts)
      end
    end)
  end

  defp planning?(messages) do
    Enum.any?(messages, &(&1.role == :system and &1.content =~ "planning memory retrieval"))
  end

  defp stub_default_embedding do
    Mnemosyne.MockEmbedding
    |> stub(:embed, fn _text, _opts ->
      {:ok, %Embedding.Response{vectors: [@test_vector], model: "mock:embed", usage: %{}}}
    end)
    |> stub(:embed_batch, fn texts, _opts ->
      vectors = Enum.map(texts, fn _ -> @test_vector end)
      {:ok, %Embedding.Response{vectors: vectors, model: "mock:embed", usage: %{}}}
    end)
  end

  defp retrieval_opts(graph, extra \\ []) do
    backend_state = %InMemory{graph: graph}

    @default_opts ++
      [backend: {InMemory, backend_state}, value_function: @value_function] ++ extra
  end

  @far_vector List.duplicate(-0.3, 128)
  defp build_routing_test_graph do
    Graph.new()
    |> Graph.put_node(%Semantic{
      id: "sem_pasta",
      proposition: "Pasta is Italian",
      confidence: 0.9,
      embedding: @test_vector
    })
    |> Graph.put_node(%Semantic{
      id: "sem_risotto",
      proposition: "Risotto is Italian",
      confidence: 0.9,
      embedding: @alt_vector
    })
    |> Graph.put_node(%Semantic{
      id: "sem_sushi",
      proposition: "Sushi is Japanese",
      confidence: 0.9,
      embedding: @far_vector
    })
    |> Graph.put_node(%Tag{
      id: "tag_cooking",
      label: "cooking",
      embedding: @test_vector
    })
    |> Graph.put_node(%Tag{
      id: "tag_italian",
      label: "italian",
      embedding: @alt_vector
    })
    |> Graph.put_node(%Procedural{
      id: "proc_migrate",
      instruction: "Run migrations",
      condition: "deploying",
      expected_outcome: "schema updated",
      embedding: @test_vector
    })
    |> Graph.put_node(%Procedural{
      id: "proc_rollback",
      instruction: "Rollback migrations",
      condition: "deploy failed",
      expected_outcome: "schema reverted",
      embedding: @far_vector
    })
    |> Graph.put_node(%Intent{
      id: "intent_deploy",
      description: "Deploy application",
      embedding: @test_vector
    })
    |> Graph.put_node(%Source{
      id: "src_orphan",
      episode_id: "ep_001",
      step_index: 0
    })
    |> Graph.link("tag_cooking", "sem_pasta", :membership)
    |> Graph.link("tag_cooking", "sem_risotto", :membership)
    |> Graph.link("tag_cooking", "sem_sushi", :membership)
    |> Graph.link("tag_italian", "sem_pasta", :membership)
    |> Graph.link("tag_italian", "sem_risotto", :membership)
    |> Graph.link("intent_deploy", "proc_migrate", :hierarchical)
    |> Graph.link("intent_deploy", "proc_rollback", :hierarchical)
  end

  defp build_provenance_graph do
    Graph.new()
    |> Graph.put_node(%Episodic{
      id: "ep_1",
      observation: "Server crashed under load",
      action: "Added connection pooling",
      state: "Degraded",
      subgoal: "fix stability",
      reward: 0.7,
      trajectory_id: "traj_1",
      embedding: @test_vector
    })
    |> Graph.put_node(%Episodic{
      id: "ep_2",
      observation: "Pool stabilized throughput",
      action: "Verified metrics",
      state: "Healthy",
      subgoal: "verify fix",
      reward: 0.9,
      trajectory_id: "traj_1",
      embedding: @alt_vector
    })
    |> Graph.put_node(%Source{id: "src_1", episode_id: "episode_1", step_index: 0})
    |> Graph.put_node(%Source{id: "src_2", episode_id: "episode_1", step_index: 1})
    |> Graph.put_node(%Subgoal{
      id: "sg_1",
      description: "Fix server stability",
      parent_goal: "Improve uptime"
    })
    |> Graph.put_node(%Semantic{
      id: "sem_pool",
      proposition: "Connection pooling prevents resource exhaustion",
      confidence: 0.95,
      embedding: @test_vector
    })
    |> Graph.put_node(%Semantic{
      id: "sem_throughput",
      proposition: "Pooling improves throughput under high concurrency",
      confidence: 0.9,
      embedding: @alt_vector
    })
    |> Graph.put_node(%Tag{id: "tag_pooling", label: "pooling", embedding: @test_vector})
    |> Graph.put_node(%Tag{id: "tag_perf", label: "performance", embedding: @alt_vector})
    |> Graph.put_node(%Procedural{
      id: "proc_pool",
      instruction: "Configure connection pool size based on load",
      condition: "Database connections exceed threshold",
      expected_outcome: "Stable response times",
      embedding: @test_vector
    })
    |> Graph.put_node(%Intent{
      id: "int_scale",
      description: "Scale database connections",
      embedding: @test_vector
    })
    |> Graph.link("ep_1", "sg_1", :hierarchical)
    |> Graph.link("ep_1", "src_1", :provenance)
    |> Graph.link("ep_2", "sg_1", :hierarchical)
    |> Graph.link("ep_2", "src_2", :provenance)
    |> Graph.link("tag_pooling", "sem_pool", :membership)
    |> Graph.link("tag_pooling", "sem_throughput", :membership)
    |> Graph.link("tag_perf", "sem_throughput", :membership)
    |> Graph.link("sem_pool", "sem_throughput", :sibling)
    |> Graph.link("int_scale", "proc_pool", :hierarchical)
    |> Graph.link("sem_pool", "ep_1", :provenance)
    |> Graph.link("sem_pool", "ep_2", :provenance)
    |> Graph.link("sem_throughput", "ep_1", :provenance)
    |> Graph.link("sem_throughput", "ep_2", :provenance)
    |> Graph.link("proc_pool", "ep_1", :provenance)
    |> Graph.link("proc_pool", "ep_2", :provenance)
  end

  defp candidate_ids(result) do
    result.candidates
    |> Map.values()
    |> List.flatten()
    |> Enum.map(fn %TaggedCandidate{node: node} -> NodeProtocol.id(node) end)
  end

  describe "retrieval with provenance edges" do
    test "semantic search returns semantic nodes from provenance-linked graph" do
      graph = build_provenance_graph()
      stub_retrieval_llm("semantic", "pooling\nperformance")
      stub_default_embedding()

      {:ok, result, _trace} =
        Retrieval.retrieve(
          "How does connection pooling work?",
          retrieval_opts(graph, max_hops: 2)
        )

      assert result.mode == :semantic
      ids = candidate_ids(result)
      assert "sem_pool" in ids
      assert "sem_throughput" in ids
      refute "ep_1" in ids
      refute "ep_2" in ids
    end

    test "procedural search returns procedural nodes from provenance-linked graph" do
      graph = build_provenance_graph()
      stub_retrieval_llm("procedural", "scale database")
      stub_default_embedding()

      {:ok, result, _trace} =
        Retrieval.retrieve("How to scale database?", retrieval_opts(graph, max_hops: 2))

      assert result.mode == :procedural
      ids = candidate_ids(result)
      assert "proc_pool" in ids
      refute "int_scale" in ids
      refute "ep_1" in ids
    end

    test "episodic search retrieves episodic nodes and source provenance" do
      graph = build_provenance_graph()
      stub_retrieval_llm("episodic", "server crash\nstability")
      stub_default_embedding()

      {:ok, result, _trace} =
        Retrieval.retrieve(
          "What happened when server crashed?",
          retrieval_opts(graph, max_hops: 2)
        )

      assert result.mode == :episodic
      ids = candidate_ids(result)
      assert "ep_1" in ids or "ep_2" in ids
      assert "src_1" in ids or "src_2" in ids
    end

    test "semantic candidates carry provenance links to episodic nodes" do
      graph = build_provenance_graph()
      stub_retrieval_llm("semantic", "pooling")
      stub_default_embedding()

      {:ok, result, _trace} =
        Retrieval.retrieve("pooling facts", retrieval_opts(graph, max_hops: 2))

      semantic_nodes =
        result.candidates
        |> Map.get(:semantic, [])
        |> Enum.map(fn %TaggedCandidate{node: node} -> node end)

      assert semantic_nodes != []

      Enum.each(semantic_nodes, fn node ->
        provenance_ids = Map.get(node.links, :provenance, MapSet.new()) |> MapSet.to_list()
        episodic_links = Enum.filter(provenance_ids, &String.starts_with?(&1, "ep_"))

        assert episodic_links != [],
               "semantic node #{node.id} should have provenance links to episodic nodes"
      end)
    end

    test "procedural candidates carry provenance links to episodic nodes" do
      graph = build_provenance_graph()
      stub_retrieval_llm("procedural", "scale database")
      stub_default_embedding()

      {:ok, result, _trace} =
        Retrieval.retrieve("how to scale", retrieval_opts(graph, max_hops: 2))

      procedural_nodes =
        result.candidates
        |> Map.get(:procedural, [])
        |> Enum.map(fn %TaggedCandidate{node: node} -> node end)

      assert procedural_nodes != []

      Enum.each(procedural_nodes, fn node ->
        provenance_ids = Map.get(node.links, :provenance, MapSet.new()) |> MapSet.to_list()
        episodic_links = Enum.filter(provenance_ids, &String.starts_with?(&1, "ep_"))

        assert episodic_links != [],
               "procedural node #{node.id} should have provenance links to episodic nodes"
      end)
    end
  end

  describe "expand_through_routing_nodes/6" do
    @routing_vf %{
      module: Mnemosyne.ValueFunction.Default,
      params: %{tag: %{threshold: 0.0, top_k: 10}, intent: %{threshold: 0.0, top_k: 10}}
    }

    defmodule NearestBackend do
      @moduledoc false
      def get_linked_nodes(ids, type, {pid, state}) do
        {:ok, nodes, _} = InMemory.get_linked_nodes(ids, type, state)
        {:ok, nodes, {pid, state}}
      end

      def get_nearest_nodes(ids, types, vectors, limit, {pid, _state} = bs) do
        send(pid, {:nearest, Enum.sort(ids), types, vectors, limit})
        {:ok, [], bs}
      end
    end

    test "asks a backend with get_nearest_nodes/5 for the nearest siblings only" do
      graph = build_routing_test_graph()
      backend = {NearestBackend, {self(), %InMemory{graph: graph}}}
      candidates = [TaggedCandidate.from_hop_0(Graph.get_node(graph, "sem_pasta"), 0.9)]
      query_vec = List.duplicate(0.1, 128)

      assert [] ==
               Retrieval.expand_through_routing_nodes(
                 candidates,
                 backend,
                 MapSet.new(["sem_pasta"]),
                 [:tag],
                 query_vec,
                 @routing_vf
               )

      assert_received {:nearest, ids, types, [^query_vec], 100}
      assert "sem_risotto" in ids and "sem_sushi" in ids
      refute "sem_pasta" in ids
      refute :tag in types
      assert :semantic in types
    end

    test "discovers sibling semantic nodes through shared tags" do
      graph = build_routing_test_graph()
      backend = {InMemory, %InMemory{graph: graph}}
      candidates = [TaggedCandidate.from_hop_0(Graph.get_node(graph, "sem_pasta"), 0.9)]
      seen = MapSet.new(["sem_pasta"])
      query_vec = List.duplicate(0.1, 128)

      siblings =
        Retrieval.expand_through_routing_nodes(
          candidates,
          backend,
          seen,
          [:tag],
          query_vec,
          @routing_vf
        )

      sibling_ids = Enum.map(siblings, &NodeProtocol.id/1)

      assert "sem_risotto" in sibling_ids
      assert "sem_sushi" in sibling_ids
      refute "sem_pasta" in sibling_ids
    end

    test "discovers sibling procedural nodes through shared intents" do
      graph = build_routing_test_graph()
      backend = {InMemory, %InMemory{graph: graph}}
      candidates = [TaggedCandidate.from_hop_0(Graph.get_node(graph, "proc_migrate"), 0.9)]
      seen = MapSet.new(["proc_migrate"])
      query_vec = List.duplicate(0.1, 128)

      siblings =
        Retrieval.expand_through_routing_nodes(
          candidates,
          backend,
          seen,
          [:intent],
          query_vec,
          @routing_vf
        )

      sibling_ids = Enum.map(siblings, &NodeProtocol.id/1)

      assert "proc_rollback" in sibling_ids
      refute "proc_migrate" in sibling_ids
    end

    test "excludes routing nodes from results" do
      graph = build_routing_test_graph()
      backend = {InMemory, %InMemory{graph: graph}}
      candidates = [TaggedCandidate.from_hop_0(Graph.get_node(graph, "sem_pasta"), 0.9)]
      seen = MapSet.new(["sem_pasta"])
      query_vec = List.duplicate(0.1, 128)

      siblings =
        Retrieval.expand_through_routing_nodes(
          candidates,
          backend,
          seen,
          [:tag],
          query_vec,
          @routing_vf
        )

      sibling_types = Enum.map(siblings, &NodeProtocol.node_type/1)

      refute :tag in sibling_types
    end

    test "returns empty list when no routing neighbors exist" do
      graph = build_routing_test_graph()
      backend = {InMemory, %InMemory{graph: graph}}
      candidates = [TaggedCandidate.from_hop_0(Graph.get_node(graph, "src_orphan"), 0.5)]
      seen = MapSet.new(["src_orphan"])
      query_vec = List.duplicate(0.1, 128)

      assert [] ==
               Retrieval.expand_through_routing_nodes(
                 candidates,
                 backend,
                 seen,
                 [:tag],
                 query_vec,
                 @routing_vf
               )
    end

    test "returns empty list for empty candidates" do
      graph = build_routing_test_graph()
      backend = {InMemory, %InMemory{graph: graph}}
      query_vec = List.duplicate(0.1, 128)

      assert [] ==
               Retrieval.expand_through_routing_nodes(
                 [],
                 backend,
                 MapSet.new(),
                 [:tag],
                 query_vec,
                 @routing_vf
               )
    end
  end

  describe "abstraction-specificity interleaving" do
    test "hop discovers siblings through shared tag that hop 0 missed" do
      query_vec = List.duplicate(0.5, 128)
      close_vec = List.duplicate(0.49, 128)
      far_vec = List.duplicate(-0.3, 128)
      tag_vec = List.duplicate(0.1, 128)

      graph =
        Graph.new()
        |> Graph.put_node(%Semantic{
          id: "sem_close",
          proposition: "Close match",
          confidence: 0.9,
          embedding: close_vec
        })
        |> Graph.put_node(%Semantic{
          id: "sem_far",
          proposition: "Far but related",
          confidence: 0.9,
          embedding: far_vec
        })
        |> Graph.put_node(%Tag{
          id: "tag_shared",
          label: "shared_concept",
          embedding: tag_vec
        })
        |> Graph.link("tag_shared", "sem_close", :membership)
        |> Graph.link("tag_shared", "sem_far", :membership)

      stub_retrieval_llm("semantic", "shared_concept")

      Mnemosyne.MockEmbedding
      |> stub(:embed, fn _text, _opts ->
        {:ok, %Embedding.Response{vectors: [query_vec], model: "mock", usage: %{}}}
      end)
      |> stub(:embed_batch, fn texts, _opts ->
        vectors = Enum.map(texts, fn _ -> query_vec end)
        {:ok, %Embedding.Response{vectors: vectors, model: "mock", usage: %{}}}
      end)

      {:ok, result, _trace} =
        Retrieval.retrieve("Find related facts", retrieval_opts(graph, max_hops: 2))

      all_ids =
        result.candidates
        |> Map.values()
        |> List.flatten()
        |> Enum.map(fn %TaggedCandidate{node: node} -> node.id end)

      assert "sem_close" in all_ids
      assert "sem_far" in all_ids
    end

    test "mixed mode routes through both tags and intents" do
      query_vec = List.duplicate(0.5, 128)
      close_vec = List.duplicate(0.49, 128)
      far_vec = List.duplicate(-0.3, 128)
      tag_vec = List.duplicate(0.1, 128)

      graph =
        Graph.new()
        |> Graph.put_node(%Semantic{
          id: "sem_a",
          proposition: "A fact",
          confidence: 0.9,
          embedding: close_vec
        })
        |> Graph.put_node(%Semantic{
          id: "sem_b",
          proposition: "Related fact",
          confidence: 0.9,
          embedding: far_vec
        })
        |> Graph.put_node(%Tag{id: "tag_x", label: "concept", embedding: tag_vec})
        |> Graph.put_node(%Procedural{
          id: "proc_a",
          instruction: "Do X",
          condition: "when Y",
          expected_outcome: "Z",
          embedding: close_vec
        })
        |> Graph.put_node(%Procedural{
          id: "proc_b",
          instruction: "Do A",
          condition: "when B",
          expected_outcome: "C",
          embedding: far_vec
        })
        |> Graph.put_node(%Intent{
          id: "int_x",
          description: "Goal",
          embedding: tag_vec
        })
        |> Graph.link("tag_x", "sem_a", :membership)
        |> Graph.link("tag_x", "sem_b", :membership)
        |> Graph.link("int_x", "proc_a", :hierarchical)
        |> Graph.link("int_x", "proc_b", :hierarchical)

      stub_retrieval_llm("mixed", "concept\ngoal")

      Mnemosyne.MockEmbedding
      |> stub(:embed, fn _t, _o ->
        {:ok, %Embedding.Response{vectors: [query_vec], model: "m", usage: %{}}}
      end)
      |> stub(:embed_batch, fn ts, _o ->
        {:ok,
         %Embedding.Response{vectors: Enum.map(ts, fn _ -> query_vec end), model: "m", usage: %{}}}
      end)

      {:ok, result, _trace} =
        Retrieval.retrieve("Everything", retrieval_opts(graph, max_hops: 2))

      all_ids =
        result.candidates
        |> Map.values()
        |> List.flatten()
        |> Enum.map(fn %TaggedCandidate{node: n} -> n.id end)

      assert "sem_b" in all_ids
      assert "proc_b" in all_ids
    end

    test "routing nodes never appear in final candidates" do
      graph = build_test_graph()
      stub_retrieval_llm("semantic", "deployment")
      stub_default_embedding()

      {:ok, result, _trace} =
        Retrieval.retrieve("deployment", retrieval_opts(graph, max_hops: 2))

      all_types =
        result.candidates
        |> Map.values()
        |> List.flatten()
        |> Enum.map(fn %TaggedCandidate{node: node} -> NodeProtocol.node_type(node) end)

      refute :tag in all_types
      refute :intent in all_types
    end
  end

  describe "abstract-node routing" do
    # Semantic top_k is 1, so the dense channel is saturated by sem_seed and
    # the bridge fact can only arrive through its tag node. The tag threshold
    # keeps tag_bridge from routing on query similarity alone.
    @routing_query_vec List.duplicate(0.5, 128)
    @routing_bridge_vec List.duplicate(1.0, 64) ++ List.duplicate(-0.9, 64)
    @routing_bridge_fact_vec List.duplicate(1.0, 64) ++ List.duplicate(0.0, 64)

    defp build_bridge_graph do
      Graph.new()
      |> Graph.put_node(%Semantic{
        id: "sem_seed",
        proposition: "Seed fact",
        confidence: 0.9,
        embedding: List.duplicate(0.49, 128)
      })
      |> Graph.put_node(%Semantic{
        id: "sem_bridge",
        proposition: "Bridge fact",
        confidence: 0.9,
        embedding: @routing_bridge_fact_vec
      })
      |> Graph.put_node(%Tag{id: "tag_seed", label: "seed", embedding: @routing_query_vec})
      |> Graph.put_node(%Tag{id: "tag_bridge", label: "bridge", embedding: @routing_bridge_vec})
      |> Graph.link("tag_seed", "sem_seed", :membership)
      |> Graph.link("tag_bridge", "sem_bridge", :membership)
    end

    defp narrow_value_function do
      @value_function
      |> put_in([:params, :semantic, :top_k], 1)
      |> put_in([:params, :tag, :threshold], 0.3)
    end

    defp bridge_retrieval_opts(graph, extra) do
      backend_state = %InMemory{graph: graph}

      @default_opts ++
        [backend: {InMemory, backend_state}, value_function: narrow_value_function()] ++ extra
    end

    defp stub_bridge_embedding do
      to_vec = fn text ->
        if text =~ "bridge", do: @routing_bridge_vec, else: @routing_query_vec
      end

      Mnemosyne.MockEmbedding
      |> stub(:embed, fn text, _opts ->
        {:ok, %Embedding.Response{vectors: [to_vec.(text)], model: "m", usage: %{}}}
      end)
      |> stub(:embed_batch, fn texts, _opts ->
        {:ok, %Embedding.Response{vectors: Enum.map(texts, to_vec), model: "m", usage: %{}}}
      end)
    end

    test "hop 0 plan tags activate propositions through unrelated tag nodes" do
      graph = build_bridge_graph()
      stub_retrieval_llm("semantic", "bridge")
      stub_bridge_embedding()

      {:ok, result, _trace} =
        Retrieval.retrieve("Seed question", bridge_retrieval_opts(graph, max_hops: 0))

      ids = candidate_ids(result)
      assert "sem_seed" in ids
      assert "sem_bridge" in ids

      assert %TaggedCandidate{phase: :routing, hop: 0} =
               Enum.find(result.candidates.semantic, &(&1.node.id == "sem_bridge"))
    end

    test "refined tags at hop 1 route through tag nodes beyond the seed neighborhood" do
      graph = build_bridge_graph()
      stub_bridge_embedding()

      stub_retrieval_llm("semantic", "seed", fn _messages, _schema, _opts ->
        {:ok, %LLM.Response{content: %{tags: ["bridge"]}, model: "m", usage: %{}}}
      end)

      config = %Config{
        llm: %{model: "test:model", opts: %{}},
        embedding: %{model: "test:embed", opts: %{}},
        value_function: narrow_value_function(),
        refinement_budget: 1
      }

      {:ok, result, _trace} =
        Retrieval.retrieve(
          "Seed question",
          bridge_retrieval_opts(graph, config: config, max_hops: 1)
        )

      ids = candidate_ids(result)
      assert "sem_seed" in ids
      assert "sem_bridge" in ids

      assert %TaggedCandidate{phase: :routing, hop: 1} =
               Enum.find(result.candidates.semantic, &(&1.node.id == "sem_bridge"))
    end

    test "stale, never-accessed tags still route on raw cosine" do
      stale = DateTime.add(DateTime.utc_now(), -200 * 24 * 3600, :second)

      metadata = %{
        "tag_bridge" =>
          NodeMetadata.new(created_at: stale, cumulative_reward: 0.8, reward_count: 1)
      }

      backend = {InMemory, %InMemory{graph: build_bridge_graph(), metadata: metadata}}
      stub_retrieval_llm("semantic", "bridge")
      stub_bridge_embedding()

      {:ok, result, _trace} =
        Retrieval.retrieve(
          "Seed question",
          @default_opts ++
            [backend: backend, value_function: narrow_value_function(), max_hops: 0]
        )

      assert "sem_bridge" in candidate_ids(result)
    end

    test "routed candidates are ranked by the value function with their metadata" do
      metadata = %{"sem_bridge" => NodeMetadata.new()}
      backend = {InMemory, %InMemory{graph: build_bridge_graph(), metadata: metadata}}
      stub_retrieval_llm("semantic", "bridge")
      stub_bridge_embedding()

      {:ok, result, _trace} =
        Retrieval.retrieve(
          "Seed question",
          @default_opts ++
            [backend: backend, value_function: narrow_value_function(), max_hops: 0]
        )

      bridge = Enum.find(result.candidates.semantic, &(&1.node.id == "sem_bridge"))

      relevance =
        Similarity.cosine_similarity(@routing_bridge_vec, @routing_bridge_fact_vec)

      # Fresh, never-accessed metadata applies the 0.3 frequency floor.
      assert_in_delta bridge.score, relevance * 0.3, 0.01
    end
  end

  describe "retrieve/2" do
    test "returns retrieval result with mode, tags, and candidates" do
      graph = build_test_graph()
      stub_retrieval_llm()
      stub_default_embedding()

      assert {:ok, %Retrieval.Result{} = result, %Mnemosyne.Notifier.Trace.Recall{}} =
               Retrieval.retrieve("Tell me about Elixir", retrieval_opts(graph))

      assert result.mode == :semantic
      assert ["BEAM VM", "fault tolerance"] = result.tags
      assert is_map(result.candidates)
    end

    test "semantic mode retrieves semantic nodes" do
      graph = build_test_graph()
      stub_retrieval_llm("semantic")
      stub_default_embedding()

      {:ok, result, _trace} = Retrieval.retrieve("What is BEAM?", retrieval_opts(graph))

      assert result.mode == :semantic
      candidate_types = Map.keys(result.candidates)
      assert :semantic in candidate_types
      refute :tag in candidate_types
    end

    test "episodic mode retrieves episodic nodes and expands provenance" do
      graph = build_test_graph()
      stub_retrieval_llm("episodic", "server crash\nservice recovery")
      stub_default_embedding()

      {:ok, result, _trace} =
        Retrieval.retrieve("What happened during the outage?", retrieval_opts(graph))

      assert result.mode == :episodic
      candidate_types = Map.keys(result.candidates)
      assert :episodic in candidate_types
    end

    test "procedural mode retrieves procedural nodes" do
      graph = build_test_graph()
      stub_retrieval_llm("procedural", "deployment\nmigrations")
      stub_default_embedding()

      {:ok, result, _trace} = Retrieval.retrieve("How do I deploy?", retrieval_opts(graph))

      assert result.mode == :procedural
      candidate_types = Map.keys(result.candidates)
      assert :procedural in candidate_types
    end

    test "mixed mode retrieves all node types" do
      graph = build_test_graph()
      stub_retrieval_llm("mixed", "Elixir\ndeployment")
      stub_default_embedding()

      {:ok, result, _trace} = Retrieval.retrieve("Tell me everything", retrieval_opts(graph))

      assert result.mode == :mixed
    end

    test "max_hops 0 returns only hop-0 results without traversal" do
      graph = build_test_graph()
      stub_retrieval_llm("semantic")
      stub_default_embedding()

      {:ok, result, _trace} =
        Retrieval.retrieve("Elixir facts", retrieval_opts(graph, max_hops: 0))

      all_ids =
        result.candidates
        |> Map.values()
        |> List.flatten()
        |> Enum.map(fn %TaggedCandidate{node: node} -> node.id end)

      refute "ep_1" in all_ids
      refute "ep_2" in all_ids
      refute "proc_1" in all_ids
    end

    test "multi-hop traversal discovers linked nodes" do
      graph = build_test_graph()
      stub_retrieval_llm("episodic", "server crash")
      stub_default_embedding()

      {:ok, result, _trace} =
        Retrieval.retrieve("What happened?", retrieval_opts(graph, max_hops: 2))

      all_candidates =
        result.candidates
        |> Map.values()
        |> List.flatten()
        |> Enum.map(fn %TaggedCandidate{node: node} -> node.id end)

      assert "ep_1" in all_candidates or "ep_2" in all_candidates
    end

    test "handles empty graph gracefully" do
      graph = Graph.new()
      stub_retrieval_llm()
      stub_default_embedding()

      {:ok, result, _trace} = Retrieval.retrieve("anything", retrieval_opts(graph))

      total_candidates =
        result.candidates
        |> Map.values()
        |> List.flatten()
        |> length()

      assert total_candidates == 0
    end

    test "propagates LLM errors" do
      graph = build_test_graph()
      stub_default_embedding()

      Mnemosyne.MockLLM
      |> stub(:chat_structured, fn _messages, _schema, _opts -> {:error, :llm_unavailable} end)

      assert {:error, :llm_unavailable} =
               Retrieval.retrieve("test", retrieval_opts(graph))
    end

    test "propagates embedding errors" do
      graph = build_test_graph()
      stub_retrieval_llm()

      Mnemosyne.MockEmbedding
      |> stub(:embed, fn _text, _opts -> {:error, :embed_failed} end)
      |> stub(:embed_batch, fn _texts, _opts -> {:error, :embed_failed} end)

      assert {:error, :embed_failed} =
               Retrieval.retrieve("test", retrieval_opts(graph))
    end

    test "accepts config option for per-step model resolution" do
      graph = build_test_graph()
      stub_default_embedding()

      config = %Config{
        llm: %{model: "test:model", opts: %{}},
        embedding: %{model: "test:embed", opts: %{}},
        value_function: %{module: Mnemosyne.ValueFunction.Default, params: %{}},
        overrides: %{get_plan: %{model: "test:fast", opts: %{}}}
      }

      test_pid = self()

      stub(Mnemosyne.MockLLM, :chat_structured, fn messages, _schema, opts ->
        if planning?(messages), do: send(test_pid, {:plan_model, Keyword.get(opts, :model)})

        {:ok,
         %LLM.Response{
           content: %{mode: "semantic", tags: ["BEAM VM"]},
           model: "mock:test",
           usage: %{}
         }}
      end)

      opts = retrieval_opts(graph, config: config)

      assert {:ok, %Retrieval.Result{}, %Mnemosyne.Notifier.Trace.Recall{}} =
               Retrieval.retrieve("test", opts)

      assert_received {:plan_model, "test:fast"}
    end

    test "procedural mode discovers prescriptions through intent nodes" do
      graph = build_test_graph()
      stub_retrieval_llm("procedural", "deploy safely")
      stub_default_embedding()

      {:ok, result, _trace} =
        Retrieval.retrieve("How do I deploy safely?", retrieval_opts(graph, max_hops: 2))

      all_ids =
        result.candidates
        |> Map.values()
        |> List.flatten()
        |> Enum.map(fn %TaggedCandidate{node: node} -> node.id end)

      assert "proc_1" in all_ids
      refute "int_1" in all_ids
    end

    test "semantic mode discovers propositions through concept tags" do
      graph = build_test_graph()
      stub_retrieval_llm("semantic", "deployment")
      stub_default_embedding()

      {:ok, result, _trace} =
        Retrieval.retrieve("What about deployment?", retrieval_opts(graph, max_hops: 2))

      all_ids =
        result.candidates
        |> Map.values()
        |> List.flatten()
        |> Enum.map(fn %TaggedCandidate{node: node} -> node.id end)

      assert "sem_1" in all_ids
      refute "tag_1" in all_ids
    end

    test "candidates include scores as floats" do
      graph = build_test_graph()
      stub_retrieval_llm()
      stub_default_embedding()

      {:ok, result, _trace} = Retrieval.retrieve("Elixir BEAM", retrieval_opts(graph))

      result.candidates
      |> Map.values()
      |> List.flatten()
      |> Enum.each(fn %TaggedCandidate{score: score} ->
        assert is_float(score)
      end)
    end
  end

  describe "query refinement" do
    @orthogonal_vector List.duplicate(-0.1, 128)

    defp build_low_similarity_graph do
      Graph.new()
      |> Graph.put_node(%Semantic{
        id: "sem_weak",
        proposition: "Barely related fact",
        confidence: 0.5,
        embedding: @orthogonal_vector
      })
      |> Graph.put_node(%Semantic{
        id: "sem_refined",
        proposition: "Actually relevant fact",
        confidence: 0.9,
        embedding: @alt_vector
      })
      |> Graph.put_node(%Tag{
        id: "tag_weak",
        label: "weak concept",
        embedding: @orthogonal_vector
      })
      |> Graph.link("tag_weak", "sem_weak", :membership)
    end

    defp refinement_config(opts) do
      %Config{
        llm: %{model: "test:model", opts: %{}},
        embedding: %{model: "test:embed", opts: %{}},
        value_function: %{module: Mnemosyne.ValueFunction.Default, params: %{}},
        refinement_budget: Keyword.get(opts, :budget, 1)
      }
    end

    test "regenerates tags during multi-hop when budget allows" do
      graph = build_low_similarity_graph()
      config = refinement_config(budget: 1)

      Mnemosyne.MockEmbedding
      |> stub(:embed, fn _text, _opts ->
        {:ok, %Embedding.Response{vectors: [@test_vector], model: "mock:embed", usage: %{}}}
      end)
      |> stub(:embed_batch, fn _texts, _opts ->
        {:ok, %Embedding.Response{vectors: [@test_vector], model: "mock:embed", usage: %{}}}
      end)

      stub_retrieval_llm("semantic", "weak concept", fn _messages, _schema, _opts ->
        {:ok, %LLM.Response{content: %{tags: ["refined tag"]}, model: "mock:test", usage: %{}}}
      end)

      {:ok, result, trace} =
        Retrieval.retrieve(
          "Find something specific",
          retrieval_opts(graph, config: config, max_hops: 1)
        )

      assert result.mode == :semantic
      assert is_list(trace.refinements)
    end

    test "skips refinement when budget is zero" do
      graph = build_test_graph()
      config = refinement_config(budget: 0)

      Mnemosyne.MockEmbedding
      |> stub(:embed, fn _text, _opts ->
        {:ok, %Embedding.Response{vectors: [@test_vector], model: "mock:embed", usage: %{}}}
      end)
      |> stub(:embed_batch, fn _texts, _opts ->
        {:ok, %Embedding.Response{vectors: [@test_vector], model: "mock:embed", usage: %{}}}
      end)

      stub_retrieval_llm("semantic", "BEAM VM", fn _messages, _schema, _opts ->
        {:ok,
         %LLM.Response{
           content: %{enough: false, top_indices: []},
           model: "mock:test",
           usage: %{}
         }}
      end)

      {:ok, result, trace} =
        Retrieval.retrieve(
          "Tell me about Elixir",
          retrieval_opts(graph, config: config, max_hops: 1)
        )

      assert result.mode == :semantic
      assert trace.refinements == []
    end

    test "handles empty refined tags gracefully" do
      graph = build_low_similarity_graph()
      config = refinement_config(budget: 1)

      Mnemosyne.MockEmbedding
      |> stub(:embed, fn _text, _opts ->
        {:ok, %Embedding.Response{vectors: [@test_vector], model: "mock:embed", usage: %{}}}
      end)
      |> stub(:embed_batch, fn _texts, _opts ->
        {:ok, %Embedding.Response{vectors: [@test_vector], model: "mock:embed", usage: %{}}}
      end)

      stub_retrieval_llm("semantic", "weak concept", fn _messages, _schema, _opts ->
        {:ok, %LLM.Response{content: %{tags: []}, model: "mock:test", usage: %{}}}
      end)

      {:ok, result, _trace} =
        Retrieval.retrieve(
          "Find something",
          retrieval_opts(graph, config: config, max_hops: 1)
        )

      assert result.mode == :semantic
      assert is_map(result.candidates)
    end

    test "handles refinement LLM error gracefully" do
      graph = build_low_similarity_graph()
      config = refinement_config(budget: 1)

      Mnemosyne.MockEmbedding
      |> stub(:embed, fn _text, _opts ->
        {:ok, %Embedding.Response{vectors: [@test_vector], model: "mock:embed", usage: %{}}}
      end)
      |> stub(:embed_batch, fn _texts, _opts ->
        {:ok, %Embedding.Response{vectors: [@test_vector], model: "mock:embed", usage: %{}}}
      end)

      stub_retrieval_llm("semantic", "weak concept", fn _messages, _schema, _opts ->
        {:error, :llm_unavailable}
      end)

      {:ok, result, _trace} =
        Retrieval.retrieve(
          "Find something",
          retrieval_opts(graph, config: config, max_hops: 1)
        )

      assert result.mode == :semantic
    end
  end

  describe "multi-hop control" do
    test "a decision model judges the final pool even without hops" do
      graph = build_test_graph()
      stub_retrieval_llm("semantic", "deployment")
      stub_default_embedding()

      config = %Config{
        llm: %{model: "test:model", opts: %{}},
        embedding: %{model: "test:embed", opts: %{}},
        value_function: put_in(@value_function, [:params, :semantic, :threshold], 0.3),
        decision: %{model: "test:decision", opts: %{}}
      }

      expect(Mnemosyne.MockLLM, :evaluate, fn state, _questions, _opts ->
        probabilities =
          Map.new(state.candidates, fn %{id: id, content: content} ->
            {id, if(content =~ "BEAM", do: 0.9, else: 0.05)}
          end)

        {:ok, %LLM.Response{content: probabilities, model: "mock:test", usage: %{}}}
      end)

      {:ok, result, _trace} =
        Retrieval.retrieve(
          "What runs Elixir?",
          retrieval_opts(graph, config: config, max_hops: 0)
        )

      assert [%TaggedCandidate{node: %{id: "sem_1"}, score: score}] = result.candidates.semantic
      assert score > 0.0
    end

    test "stops early when the controller reports sufficiency" do
      graph = build_test_graph()
      stub_default_embedding()

      stub_retrieval_llm("semantic", "deployment", fn _messages, _schema, _opts ->
        {:ok,
         %LLM.Response{
           content: %{enough: true, top_indices: []},
           model: "mock:test",
           usage: %{}
         }}
      end)

      {:ok, result, trace} =
        Retrieval.retrieve("What about deployment?", retrieval_opts(graph, max_hops: 2))

      assert trace.stopped_early_at == 1
      assert is_map(result.candidates)
    end

    test "controller focus candidates drive the next-hop query embedding" do
      graph = build_test_graph()
      test_pid = self()

      Mnemosyne.MockEmbedding
      |> stub(:embed, fn text, _opts ->
        send(test_pid, {:embed, text})
        {:ok, %Embedding.Response{vectors: [@test_vector], model: "mock:embed", usage: %{}}}
      end)
      |> stub(:embed_batch, fn texts, _opts ->
        vectors = Enum.map(texts, fn _ -> @test_vector end)
        {:ok, %Embedding.Response{vectors: vectors, model: "mock:embed", usage: %{}}}
      end)

      stub_retrieval_llm("semantic", "deployment", fn _messages, _schema, _opts ->
        {:ok,
         %LLM.Response{
           content: %{enough: false, top_indices: [0]},
           model: "mock:test",
           usage: %{}
         }}
      end)

      {:ok, _result, trace} =
        Retrieval.retrieve("deployment query", retrieval_opts(graph, max_hops: 1))

      assert trace.stopped_early_at == nil

      embeds = collect_embeds([])
      assert Enum.any?(embeds, &(&1 =~ "deployment query\n"))
    end

    test "episodic mode maps semantic candidates to provenance-linked episodes" do
      graph = build_provenance_graph()
      stub_retrieval_llm("episodic", "pooling")
      stub_default_embedding()

      {:ok, result, _trace} =
        Retrieval.retrieve("What happened with pooling?", retrieval_opts(graph, max_hops: 2))

      assert result.mode == :episodic
      ids = candidate_ids(result)

      assert "ep_1" in ids
      assert "ep_2" in ids
      refute "sem_pool" in ids
      refute "sem_throughput" in ids
    end

    test "episodic mode records which semantic candidates support each episode" do
      graph = build_provenance_graph()
      stub_retrieval_llm("episodic", "pooling")
      stub_default_embedding()

      {:ok, result, _trace} =
        Retrieval.retrieve("What happened with pooling?", retrieval_opts(graph, max_hops: 0))

      for %TaggedCandidate{node: episode} <- result.candidates.episodic do
        supporting = Map.fetch!(result.support, episode.id)
        assert supporting != []
        assert Enum.all?(supporting, &(&1 in NodeProtocol.links(episode, :provenance)))
      end
    end

    test "episodic mode falls back to direct search without semantic provenance" do
      graph = build_test_graph()
      stub_retrieval_llm("episodic", "server crash")
      stub_default_embedding()

      {:ok, result, _trace} =
        Retrieval.retrieve("What happened during the crash?", retrieval_opts(graph, max_hops: 2))

      ids = candidate_ids(result)
      assert "ep_1" in ids or "ep_2" in ids
    end

    test "a decision model judges the episodic fallback" do
      graph = build_test_graph()
      stub_retrieval_llm("episodic", "server crash")
      stub_default_embedding()

      config = %Config{
        llm: %{model: "test:model", opts: %{}},
        embedding: %{model: "test:embed", opts: %{}},
        value_function: @value_function,
        decision: %{model: "test:decision", opts: %{}},
        rerank_threshold: 0.5
      }

      # The kept fact has no provenance, so no episode maps from it.
      stub(Mnemosyne.MockLLM, :evaluate, fn state, _questions, _opts ->
        probabilities =
          Map.new(state.candidates, fn %{id: id, content: content} ->
            {id, if(content =~ ~r/Server crashed|BEAM/, do: 0.9, else: 0.05)}
          end)

        {:ok, %LLM.Response{content: probabilities, model: "mock:test", usage: %{}}}
      end)

      {:ok, result, _trace} =
        Retrieval.retrieve(
          "What happened during the crash?",
          retrieval_opts(graph, config: config, max_hops: 0)
        )

      ids = candidate_ids(result)
      assert "ep_1" in ids
      refute "ep_2" in ids
      refute "sg_1" in ids
    end

    test "episodic mode returns nothing when a decision model rejects every fact" do
      graph = build_provenance_graph()
      stub_retrieval_llm("episodic", "pooling")
      stub_default_embedding()

      config = %Config{
        llm: %{model: "test:model", opts: %{}},
        embedding: %{model: "test:embed", opts: %{}},
        value_function: @value_function,
        decision: %{model: "test:decision", opts: %{}},
        rerank_threshold: 0.5
      }

      expect(Mnemosyne.MockLLM, :evaluate, 1, fn state, _questions, _opts ->
        {:ok,
         %LLM.Response{
           content: Map.new(state.candidates, &{&1.id, 0.05}),
           model: "mock:test",
           usage: %{}
         }}
      end)

      {:ok, result, _trace} =
        Retrieval.retrieve(
          "What did we agree with Salesforce?",
          retrieval_opts(graph, config: config, max_hops: 0)
        )

      assert candidate_ids(result) == []
    end
  end

  defp collect_embeds(acc) do
    receive do
      {:embed, text} -> collect_embeds([text | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
