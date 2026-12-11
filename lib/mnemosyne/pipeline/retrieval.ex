defmodule Mnemosyne.Pipeline.Retrieval do
  @moduledoc """
  Multi-hop graph retrieval pipeline.

  Plans a query in one LLM call (memory mode plus retrieval tags),
  embeds the query and tags, scores candidate nodes via value functions,
  and performs LLM-controlled multi-hop traversal to expand and
  re-rank results. Every hop runs two channels: dense similarity
  against low-level nodes, and routing through Tag/Intent nodes that
  match the query or its tags, whose linked propositions and
  prescriptions are activated regardless of their own similarity.
  At each hop a controller decides whether the accumulated candidates
  are sufficient to stop early, and selects focus candidates that
  drive the next-hop query. Episodic queries retrieve over the
  semantic graph and map results back to their provenance-linked
  episodic nodes.

  Candidates are gathered and thresholded on raw cosine relevance in every
  channel, so per-type thresholds mean the same thing everywhere. The
  configured value function ranks the final pool once, with node metadata.

  With `Config.decision` set, a decision model takes over hop control and
  judges the final pool once more: judged candidates take their relevance
  probability as raw score and those below their type threshold are dropped
  (see `Mnemosyne.Pipeline.HopControl.rerank/3`).
  """

  require Logger

  alias Mnemosyne.Config
  alias Mnemosyne.Embedding
  alias Mnemosyne.Graph.Node, as: NodeProtocol
  alias Mnemosyne.Graph.Node.Helpers, as: NodeHelpers
  alias Mnemosyne.Graph.Similarity
  alias Mnemosyne.ModelCall
  alias Mnemosyne.Notifier.Trace.Recall, as: RecallTrace
  alias Mnemosyne.Pipeline.HopControl
  alias Mnemosyne.Pipeline.Prompts.GetPlan
  alias Mnemosyne.Pipeline.Retrieval.TaggedCandidate
  alias Mnemosyne.ValueFunction

  defmodule Result do
    @moduledoc """
    Result of a retrieval operation containing the classified mode,
    generated tags, and scored candidate nodes partitioned by type.

    `support` maps each episodic candidate ID to the semantic candidate IDs
    that produced it in episodic mode, and is empty otherwise.
    """

    alias Mnemosyne.Pipeline.Retrieval.TaggedCandidate

    defstruct [:mode, :tags, candidates: %{}, phases: %{}, support: %{}]

    @type t :: %__MODULE__{
            mode: atom(),
            tags: [String.t()],
            candidates: %{atom() => [TaggedCandidate.t()]},
            phases: map(),
            support: %{String.t() => [String.t()]}
          }
  end

  @default_max_hops 1
  @max_candidates_per_hop 100
  @node_types [:episodic, :semantic, :procedural, :subgoal, :source, :tag, :intent]
  @provenance_decay 0.5

  @doc """
  Retrieves relevant memory nodes from the graph for the given query.

  Options:
    - `:llm` (required) - LLM module implementing the LLM behaviour
    - `:embedding` (required) - Embedding module implementing the Embedding behaviour
    - `:backend` (required) - Tuple of `{module, state}` implementing GraphBackend
    - `:value_function` (required) - Map with `:module` (ValueFunction impl) and `:params` (per-type params)
    - `:llm_opts` - Additional LLM options (default: [])
    - `:config` - Config struct for per-step model overrides
    - `:max_hops` - Maximum traversal hops (default: 1)
    - `:source_id` - Optional correlation identifier for telemetry and the recall trace
  """
  @spec retrieve(String.t(), keyword()) ::
          {:ok, Result.t(), RecallTrace.t()} | {:error, Mnemosyne.Errors.error()}
  def retrieve(query, opts) do
    Mnemosyne.Telemetry.span(
      [:retrieval, :retrieve],
      %{repo_id: Keyword.get(opts, :repo_id), source_id: Keyword.get(opts, :source_id)},
      fn ->
        llm = Keyword.fetch!(opts, :llm)
        embedding = Keyword.fetch!(opts, :embedding)
        backend = Keyword.fetch!(opts, :backend)
        value_fns = Keyword.fetch!(opts, :value_function)
        llm_opts = Keyword.get(opts, :llm_opts, [])
        config = Keyword.get(opts, :config)
        model_context = Keyword.get(opts, :model_context)
        max_hops = Keyword.get(opts, :max_hops, @default_max_hops)
        verbosity = if config, do: config.trace_verbosity, else: :summary
        start_time = System.monotonic_time(:microsecond)

        with {:ok, %{mode: mode, tags: tags}} <-
               plan(query, model_context, llm, llm_opts, config),
             {:ok, %Embedding.Response{vectors: [query_vector | tag_vectors]}} <-
               ModelCall.embed_batch(
                 model_context,
                 embedding,
                 :retrieval,
                 [query | tags],
                 Config.embedding_opts(config)
               ) do
          execute_pipeline(%{
            query: query,
            source_id: Keyword.get(opts, :source_id),
            mode: mode,
            tags: tags,
            query_vector: query_vector,
            tag_vectors: tag_vectors,
            backend: backend,
            value_fns: Map.put(value_fns, :module, ValueFunction.Relevance),
            ranking_fns: value_fns,
            llm: llm,
            embedding: embedding,
            llm_opts: llm_opts,
            config: config,
            model_context: model_context,
            max_hops: max_hops,
            verbosity: verbosity,
            start_time: start_time
          })
        else
          error -> {error, %{}}
        end
      end
    )
  end

  defp execute_pipeline(ctx) do
    Logger.debug("retrieval mode classified as #{ctx.mode}")

    {hop0_us, candidates} =
      :timer.tc(fn ->
        hop_0(ctx.backend, ctx.query_vector, ctx.tag_vectors, ctx.mode, ctx.value_fns)
      end)

    hop0_count = length(candidates)

    control_state = HopControl.init(ctx.config, ctx.max_hops)

    refine_ctx = %{
      llm: ctx.llm,
      embedding: ctx.embedding,
      config: ctx.config,
      llm_opts: ctx.llm_opts,
      model_context: ctx.model_context,
      query: ctx.query
    }

    hop_ctx = %{
      backend: ctx.backend,
      query_vector: ctx.query_vector,
      value_fns: ctx.value_fns,
      mode: ctx.mode,
      refine_ctx: refine_ctx
    }

    {multihop_us, {candidates, control_state}} =
      :timer.tc(fn ->
        multi_hop(candidates, hop_ctx, ctx.max_hops, control_state, 1)
      end)

    post_multihop_count = length(candidates)
    multihop_rejected = hop0_count - min(hop0_count, post_multihop_count)
    all_rejected? = hop0_count > 0 and post_multihop_count == 0

    {prov_us, {candidates, support}} =
      :timer.tc(fn ->
        {candidates, support} =
          candidates
          |> apply_value_function(ctx)
          |> finalize_for_mode(ctx, all_rejected?)

        {maybe_expand_provenance(candidates, ctx.backend, ctx.mode), support}
      end)

    candidates = partition_by_type(candidates)
    total_candidates = candidates |> Map.values() |> List.flatten() |> length()
    duration_us = System.monotonic_time(:microsecond) - ctx.start_time
    scores = build_scores_map(candidates)

    rejected =
      if multihop_rejected > 0,
        do: %{multi_hop: multihop_rejected},
        else: %{}

    refinement_us =
      control_state.refinements
      |> Enum.map(& &1.duration_us)
      |> Enum.sum()

    phases = %{
      timings: %{
        hop_0: hop0_us,
        refinement: refinement_us,
        multi_hop: max(0, multihop_us - refinement_us),
        provenance: prov_us
      },
      candidates_per_hop: %{0 => hop0_count, 1 => post_multihop_count},
      rejected: rejected,
      scores: scores
    }

    trace = %RecallTrace{
      source_id: ctx.source_id,
      verbosity: ctx.verbosity,
      mode: ctx.mode,
      tags: ctx.tags,
      candidate_count: total_candidates,
      hops: ctx.max_hops,
      result_count: total_candidates,
      duration_us: duration_us,
      candidates_per_hop: phases.candidates_per_hop,
      scores: phases.scores,
      rejected: phases.rejected,
      phase_timings: phases.timings,
      refinements: control_state.refinements,
      stopped_early_at: control_state.stopped_early_at
    }

    result = %Result{
      mode: ctx.mode,
      tags: ctx.tags,
      candidates: candidates,
      phases: phases,
      support: support
    }

    {{:ok, result, trace}, %{candidates_found: total_candidates}}
  end

  defp plan(query, model_context, llm, llm_opts, config) do
    messages =
      GetPlan.build_messages(%{query: query, overlay: Config.resolve_overlay(config, :get_plan)})

    with {:ok, %{content: content}} <-
           ModelCall.chat_structured(
             model_context,
             llm,
             :get_plan,
             messages,
             GetPlan.schema(),
             Config.llm_opts(config, :get_plan, llm_opts)
           ) do
      GetPlan.parse_response(content)
    end
  end

  defp types_for_mode(:episodic), do: [:semantic]
  defp types_for_mode(:semantic), do: [:semantic]
  defp types_for_mode(:procedural), do: [:procedural]
  defp types_for_mode(:mixed), do: [:episodic, :semantic, :procedural, :subgoal]

  defp routing_types_for_mode(:semantic), do: [:tag]
  defp routing_types_for_mode(:procedural), do: [:intent]
  defp routing_types_for_mode(:mixed), do: [:tag, :intent]
  defp routing_types_for_mode(:episodic), do: [:tag]

  defp hop_0(backend, query_vector, tag_vectors, mode, value_fns) do
    {mod, bs} = backend

    {:ok, found, _bs} =
      mod.find_candidates(types_for_mode(mode), query_vector, tag_vectors, value_fns, [], bs)

    dense = Enum.map(found, fn {node, score} -> TaggedCandidate.from_hop_0(node, score) end)

    routed =
      backend
      |> route_through_abstract_nodes(mode, query_vector, tag_vectors, value_fns, ids_of(dense))
      |> Enum.map(fn {node, score} -> TaggedCandidate.from_routing(node, score, 0) end)

    merge_pool(dense ++ routed)
  end

  defp inject_refined_candidates(_backend, _qv, _vf, _mode, _seen, [], _hop), do: []

  defp inject_refined_candidates(
         backend,
         query_vector,
         value_fns,
         mode,
         seen_ids,
         refined_vectors,
         hop
       ) do
    {mod, bs} = backend
    target_types = types_for_mode(mode)

    case mod.find_candidates(target_types, query_vector, refined_vectors, value_fns, [], bs) do
      {:ok, refined_candidates, _bs} ->
        refined_candidates
        |> Enum.reject(fn {node, _} -> MapSet.member?(seen_ids, NodeProtocol.id(node)) end)
        |> Enum.map(fn {node, score} -> TaggedCandidate.from_refinement(node, score, hop) end)

      _ ->
        []
    end
  end

  defp multi_hop(candidates, %{refine_ctx: refine_ctx}, 0, control_state, _current_hop) do
    {HopControl.rerank(refine_ctx.query, candidates, refine_ctx), control_state}
  end

  defp multi_hop(candidates, hop_ctx, hops_remaining, control_state, current_hop) do
    %{refine_ctx: refine_ctx} = hop_ctx

    case HopControl.assess(control_state, refine_ctx.query, candidates, current_hop, refine_ctx) do
      {:stop, candidates, control_state} ->
        {candidates, control_state}

      {:continue, focus, candidates, control_state} ->
        {merged, control_state} =
          run_hop(candidates, focus, hop_ctx, control_state, current_hop)

        multi_hop(merged, hop_ctx, hops_remaining - 1, control_state, current_hop + 1)
    end
  end

  defp run_hop(candidates, focus, hop_ctx, control_state, current_hop) do
    %{
      backend: backend,
      query_vector: query_vector,
      value_fns: value_fns,
      mode: mode,
      refine_ctx: refine_ctx
    } = hop_ctx

    seen_ids = ids_of(candidates)
    hop_vector = focus_query_vector(refine_ctx, focus) || query_vector

    expansion =
      candidates
      |> expand_through_routing_nodes(
        backend,
        seen_ids,
        routing_types_for_mode(mode),
        hop_vector,
        value_fns
      )
      |> score_nodes([hop_vector], value_fns)
      |> Enum.map(fn {node, score} ->
        TaggedCandidate.from_multi_hop(node, score, current_hop)
      end)

    pool = merge_pool(candidates ++ expansion)

    {refined_vectors, control_state} =
      case HopControl.refine(control_state, refine_ctx.query, pool, current_hop, refine_ctx) do
        {:refined, _tags, vectors, new_state} -> {vectors, new_state}
        {:skip, new_state} -> {[], new_state}
      end

    routed =
      backend
      |> route_through_abstract_nodes(mode, hop_vector, refined_vectors, value_fns, seen_ids)
      |> Enum.map(fn {node, score} -> TaggedCandidate.from_routing(node, score, current_hop) end)

    refined_tagged =
      inject_refined_candidates(
        backend,
        hop_vector,
        value_fns,
        mode,
        seen_ids,
        refined_vectors,
        current_hop
      )

    {merge_pool(pool ++ routed ++ refined_tagged), control_state}
  end

  # Linking channel: Tag/Intent nodes matching the query or its tags act as
  # routing signals whose linked low-level nodes join the pool, even when
  # those nodes are not themselves similar enough to surface via the dense
  # channel. Routing nodes are never returned as candidates.
  defp route_through_abstract_nodes(backend, mode, query_vector, tag_vectors, value_fns, seen) do
    {mod, bs} = backend
    routing_types = routing_types_for_mode(mode)
    target_types = types_for_mode(mode)

    {:ok, routing_nodes, _bs} =
      mod.find_candidates(routing_types, query_vector, tag_vectors, value_fns, [], bs)

    child_ids =
      routing_nodes
      |> Enum.flat_map(fn {node, _} ->
        node |> NodeHelpers.all_linked_ids() |> MapSet.to_list()
      end)
      |> Enum.reject(&MapSet.member?(seen, &1))
      |> Enum.uniq()

    vectors = [query_vector | tag_vectors]

    backend
    |> nearest_linked_nodes(child_ids, target_types, vectors)
    |> score_nodes(vectors, value_fns)
  end

  # A hop's pool keeps the `@max_candidates_per_hop` nodes with the best
  # similarity to any vector, so linked nodes outside the nearest that many to
  # every vector can never reach it. Backends without `get_nearest_nodes/5`
  # load every linked node instead.
  defp nearest_linked_nodes({mod, bs}, ids, types, vectors) do
    if function_exported?(mod, :get_nearest_nodes, 5) do
      {:ok, nodes, _bs} = mod.get_nearest_nodes(ids, types, vectors, @max_candidates_per_hop, bs)
      nodes
    else
      {:ok, nodes, _bs} = mod.get_linked_nodes(ids, nil, bs)
      Enum.filter(nodes, &(NodeProtocol.node_type(&1) in types))
    end
  end

  # Scores nodes by their best similarity to any of the given vectors and
  # drops those below the per-type threshold.
  defp score_nodes(nodes, vectors, value_fns) do
    nodes
    |> Enum.map(fn node -> {node, relevance(node, vectors)} end)
    |> Enum.filter(fn {node, score} -> score >= threshold(value_fns, node) end)
  end

  defp threshold(value_fns, node) do
    get_in(value_fns, [:params, NodeProtocol.node_type(node), :threshold]) || 0.0
  end

  # Ranks the pool once with the configured value function and node metadata.
  # Candidate scores are raw relevance up to this point.
  defp apply_value_function(candidates, %{backend: {mod, bs}, ranking_fns: value_fns}) do
    vf_module = Map.get(value_fns, :module, ValueFunction.Default)
    ids = Enum.map(candidates, fn %TaggedCandidate{node: node} -> NodeProtocol.id(node) end)
    {:ok, metadata, _bs} = mod.get_metadata(ids, bs)

    Enum.map(candidates, fn %TaggedCandidate{node: node, score: relevance} = candidate ->
      params = get_in(value_fns, [:params, NodeProtocol.node_type(node)]) || %{}
      meta = Map.get(metadata, NodeProtocol.id(node))
      %{candidate | score: vf_module.score(relevance, node, meta, params)}
    end)
  end

  defp relevance(node, vectors) do
    case NodeProtocol.embedding(node) do
      nil ->
        0.0

      emb ->
        vectors |> Enum.map(&Similarity.cosine_similarity(&1, emb)) |> Enum.max(fn -> 0.0 end)
    end
  end

  defp merge_pool(candidates) do
    candidates
    |> Enum.uniq_by(fn %TaggedCandidate{node: node} -> NodeProtocol.id(node) end)
    |> Enum.sort_by(& &1.score, :desc)
    |> Enum.take(@max_candidates_per_hop)
  end

  defp ids_of(candidates) do
    MapSet.new(candidates, fn %TaggedCandidate{node: node} -> NodeProtocol.id(node) end)
  end

  defp focus_query_vector(_refine_ctx, []), do: nil

  defp focus_query_vector(refine_ctx, focus) do
    focus_text =
      Enum.map_join(focus, "\n", fn %TaggedCandidate{node: node} ->
        HopControl.node_content(node)
      end)

    next_query = "#{refine_ctx.query}\n#{focus_text}"

    case ModelCall.embed(
           refine_ctx.model_context,
           refine_ctx.embedding,
           :retrieval_focus,
           next_query,
           Config.embedding_opts(refine_ctx.config)
         ) do
      {:ok, %Embedding.Response{vectors: [vector | _]}} -> vector
      _ -> nil
    end
  end

  @doc false
  def expand_through_routing_nodes(
        candidates,
        backend,
        seen_ids,
        routing_types,
        query_vector,
        value_fns
      ) do
    {mod, bs} = backend

    candidate_link_ids =
      candidates
      |> Enum.flat_map(fn %TaggedCandidate{node: node} ->
        node |> NodeHelpers.all_linked_ids() |> MapSet.to_list()
      end)
      |> Enum.uniq()

    {:ok, linked_nodes, _bs} = mod.get_linked_nodes(candidate_link_ids, nil, bs)

    routing_nodes =
      Enum.filter(linked_nodes, fn node ->
        NodeProtocol.node_type(node) in routing_types and
          relevance(node, [query_vector]) >= threshold(value_fns, node)
      end)

    sibling_ids =
      routing_nodes
      |> Enum.flat_map(fn node -> node |> NodeHelpers.all_linked_ids() |> MapSet.to_list() end)
      |> Enum.reject(&MapSet.member?(seen_ids, &1))
      |> Enum.uniq()

    nearest_linked_nodes(backend, sibling_ids, @node_types -- routing_types, [query_vector])
  end

  # In episodic mode, retrieval operates over the semantic graph and the
  # final result maps back to provenance-linked episodic nodes. An episodic
  # node's score aggregates the scores of all retrieved semantic nodes that
  # trace back to it, so episodes grounding many retrieved facts rank higher.
  # When a decision model rejected every retrieved fact, the episodes behind
  # them are no better, so the direct search fallback is skipped.
  defp finalize_for_mode(candidates, %{mode: :episodic} = ctx, all_rejected?) do
    {mod, bs} = ctx.backend

    # episodic id => {summed score, contributing semantic ids}
    episodic_scores =
      candidates
      |> Enum.filter(fn %TaggedCandidate{node: node} ->
        NodeProtocol.node_type(node) == :semantic
      end)
      |> Enum.reduce(%{}, fn %TaggedCandidate{node: node, score: score}, acc ->
        id = NodeProtocol.id(node)

        node
        |> NodeProtocol.links(:provenance)
        |> Enum.reduce(acc, &add_support(&2, &1, id, score))
      end)

    {:ok, linked_nodes, _bs} = mod.get_linked_nodes(Map.keys(episodic_scores), nil, bs)

    episodic =
      linked_nodes
      |> Enum.filter(&(NodeProtocol.node_type(&1) == :episodic))
      |> Enum.map(fn node ->
        {score, _ids} = Map.fetch!(episodic_scores, NodeProtocol.id(node))
        TaggedCandidate.from_provenance(node, score)
      end)
      |> Enum.sort_by(& &1.score, :desc)

    case episodic do
      [] when all_rejected? ->
        {[], %{}}

      [] ->
        {direct_episodic_fallback(ctx), %{}}

      eps ->
        support =
          Map.new(eps, fn %TaggedCandidate{node: node} ->
            id = NodeProtocol.id(node)
            {id, episodic_scores |> Map.fetch!(id) |> elem(1)}
          end)

        {eps, support}
    end
  end

  defp finalize_for_mode(candidates, _ctx, _all_rejected?), do: {candidates, %{}}

  defp add_support(acc, episode_id, semantic_id, score) do
    Map.update(acc, episode_id, {score, [semantic_id]}, fn {sum, ids} ->
      {sum + score, [semantic_id | ids]}
    end)
  end

  # Fallback for graphs with no semantic layer (or no provenance links):
  # search episodic and subgoal nodes directly by embedding, judged like any
  # other pool.
  defp direct_episodic_fallback(ctx) do
    {mod, bs} = ctx.backend

    {:ok, found, _bs} =
      mod.find_candidates(
        [:episodic, :subgoal],
        ctx.query_vector,
        ctx.tag_vectors,
        ctx.value_fns,
        [],
        bs
      )

    found
    |> Enum.map(fn {node, score} -> TaggedCandidate.from_hop_0(node, score) end)
    |> then(&HopControl.rerank(ctx.query, &1, ctx))
    |> apply_value_function(ctx)
  end

  defp maybe_expand_provenance(candidates, backend, :episodic) do
    {mod, bs} = backend

    candidate_ids =
      MapSet.new(candidates, fn %TaggedCandidate{node: node} -> NodeProtocol.id(node) end)

    episodic_link_ids =
      candidates
      |> Enum.filter(fn %TaggedCandidate{node: node} ->
        NodeProtocol.node_type(node) == :episodic
      end)
      |> Enum.flat_map(fn %TaggedCandidate{node: node} ->
        NodeProtocol.links(node, :provenance) |> MapSet.to_list()
      end)
      |> Enum.reject(&MapSet.member?(candidate_ids, &1))
      |> Enum.uniq()

    {:ok, linked_nodes, _bs} = mod.get_linked_nodes(episodic_link_ids, nil, bs)

    source_nodes =
      linked_nodes
      |> Enum.filter(&(NodeProtocol.node_type(&1) == :source))
      |> Enum.map(fn source ->
        parent_score =
          candidates
          |> Enum.filter(fn %TaggedCandidate{node: node} ->
            NodeProtocol.node_type(node) == :episodic and
              MapSet.member?(NodeProtocol.links(node, :provenance), NodeProtocol.id(source))
          end)
          |> Enum.map(fn %TaggedCandidate{score: score} -> score end)
          |> Enum.max(fn -> 0.0 end)

        TaggedCandidate.from_provenance(source, parent_score * @provenance_decay)
      end)

    candidates ++ source_nodes
  end

  defp maybe_expand_provenance(candidates, _backend, _mode), do: candidates

  defp partition_by_type(candidates) do
    Enum.group_by(
      candidates,
      fn %TaggedCandidate{node: node} -> NodeProtocol.node_type(node) end
    )
  end

  defp build_scores_map(candidates) do
    candidates
    |> Map.values()
    |> List.flatten()
    |> Map.new(fn %TaggedCandidate{node: node, score: score} ->
      {NodeProtocol.id(node), score}
    end)
  end
end
