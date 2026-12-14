defmodule Mnemosyne.GraphBackends.InMemory do
  @moduledoc """
  In-memory graph backend wrapping `Mnemosyne.Graph`.

  Stores all nodes in a plain `Graph` struct and scores candidates
  using cosine similarity and value functions. Maintenance claims live in the
  backend state; only work generations and digests are saved in DETS. DETS
  graph and work writes are not crash-atomic.
  """

  @behaviour Mnemosyne.GraphBackend
  @behaviour Mnemosyne.MaintenanceBackend

  alias Mnemosyne.Errors.Framework.StorageError
  alias Mnemosyne.Errors.Invalid.AccessError
  alias Mnemosyne.Errors.Invalid.IngestionError
  alias Mnemosyne.Graph
  alias Mnemosyne.Graph.Node, as: NodeProtocol
  alias Mnemosyne.Graph.Similarity
  alias Mnemosyne.GraphBackends.InMemory.Maintenance
  alias Mnemosyne.GraphBackends.InMemory.Work
  alias Mnemosyne.GraphBackends.Persistence.DETS
  alias Mnemosyne.Pipeline.TagDeduplicator

  defstruct work: %Work{},
            leases: %{},
            graph: Graph.new(),
            persistence: nil,
            metadata: %{},
            ingestions: %{}

  @type t :: %__MODULE__{
          graph: Graph.t(),
          work: Work.t(),
          leases: map(),
          persistence: {module(), term()} | nil,
          metadata: %{String.t() => Mnemosyne.NodeMetadata.t()},
          ingestions: %{String.t() => Mnemosyne.GraphBackend.ingestion_record()}
        }

  @impl true
  def init(opts) do
    case Keyword.get(opts, :persistence) do
      nil ->
        {:ok, %__MODULE__{}}

      {mod, persistence_opts} ->
        with {:ok, ps} <- mod.init(persistence_opts),
             {:ok, graph, metadata, ingestions} <- mod.load(ps),
             {:ok, work} <- Work.load(work_handle({mod, ps}), graph) do
          {:ok,
           %__MODULE__{
             graph: graph,
             work: work,
             persistence: {mod, ps},
             metadata: metadata,
             ingestions: ingestions
           }}
        end
    end
  end

  @impl true
  def apply_changeset(changeset, state) do
    with :ok <- preserve_audiences(changeset.metadata, state.metadata),
         changeset = prepare_changeset(changeset, state),
         :ok <- maybe_persist(changeset, state.persistence),
         :ok <- maybe_persist_metadata(changeset.metadata, state.persistence) do
      apply_graph(changeset, state)
    end
  end

  # Graph and persistence must observe the same creation time, including on raw upserts.
  defp prepare_changeset(cs, state) do
    cs = Maintenance.resolve(cs, state)

    additions =
      Enum.map(cs.additions, fn
        %{created_at: nil} = node ->
          existing = state.graph.nodes[node.id]
          %{node | created_at: (existing && existing.created_at) || DateTime.utc_now()}

        node ->
          node
      end)

    %{cs | additions: additions}
  end

  defp apply_graph(cs, state) do
    graph = Graph.apply_changeset(state.graph, cs)
    updated = %{state | graph: graph, metadata: Map.merge(state.metadata, cs.metadata)}
    endpoints = Enum.flat_map(cs.links, fn {a, b, _type} -> [a, b] end)
    changed = Enum.map(cs.additions, & &1.id) ++ endpoints ++ Map.keys(cs.metadata)
    refresh(state, updated, changed)
  end

  defp refresh(before, after_state, ids) do
    after_state |> Maintenance.invalidate(before, ids) |> save_work()
  end

  defp work_handle({DETS, handle}), do: handle
  defp work_handle(_persistence), do: nil

  defp save_work(state) do
    with :ok <- Work.save(state.work, work_handle(state.persistence)) do
      {:ok, %{state | work: Work.saved(state.work)}}
    end
  end

  @impl true
  def maintenance_execution, do: :store

  @impl true
  def commit_merge(item, decision, state) do
    with {:ok, acked} <- Maintenance.ack(item, state),
         {:ok, cs} <- Maintenance.merge_changeset(item, decision, state),
         :ok <- maybe_persist(cs, state.persistence),
         :ok <- maybe_persist_metadata(cs.metadata, state.persistence),
         :ok <- maybe_delete([decision.loser], state.persistence),
         :ok <- maybe_delete_metadata([decision.loser], state.persistence) do
      graph = state.graph |> Graph.apply_changeset(cs) |> Graph.delete_node(decision.loser)
      metadata = state.metadata |> Map.merge(cs.metadata) |> Map.delete(decision.loser)
      ids = [decision.survivor, decision.loser | Enum.map(cs.links, &elem(&1, 1))]
      refresh(state, %{acked | graph: graph, metadata: metadata}, ids)
    end
  end

  @impl true
  defdelegate candidates(item, opts, state), to: Maintenance

  @impl true
  defdelegate claim_work(op, limit, state), to: Maintenance

  @impl true
  defdelegate release_work(item, state), to: Maintenance

  @impl true
  defdelegate work_available?(op, state), to: Maintenance

  @impl true
  def pending(state), do: {:ok, Work.counts(state.work), state}

  @impl true
  def complete_work(item, state) do
    with {:ok, state} <- Maintenance.ack(item, state), do: save_work(state)
  end

  @impl true
  def get_ingestion(source_id, state) do
    {:ok, Map.get(state.ingestions, source_id), state}
  end

  @impl true
  def commit_ingestion(record, changeset, state) do
    case Map.get(state.ingestions, record.source_id) do
      nil ->
        insert_ingestion(record, changeset, state)

      %{fingerprint_version: version, payload_digest: digest, receipt: receipt}
      when version == record.fingerprint_version and digest == record.payload_digest ->
        {:ok, :existing, receipt, state}

      _different ->
        {:error, IngestionError.exception(source_id: record.source_id, reason: :source_conflict)}
    end
  end

  defp insert_ingestion(record, changeset, state) do
    with :ok <- preserve_audiences(changeset.metadata, state.metadata) do
      provisional = Enum.map(changeset.additions, & &1.id)
      changeset = changeset |> TagDeduplicator.batch() |> prepare_changeset(state)
      removed = provisional -- Enum.map(changeset.additions, & &1.id)
      receipt = %{record.receipt | node_ids: record.receipt.node_ids -- removed}
      record = %{record | receipt: receipt}

      with :ok <- maybe_persist_ingestion(record, changeset, state.persistence),
           {:ok, state} <- apply_graph(changeset, state) do
        {:ok, :inserted, receipt,
         %{state | ingestions: Map.put(state.ingestions, record.source_id, record)}}
      else
        {:error, reason} ->
          {:error, StorageError.exception(operation: :commit_ingestion, reason: reason)}
      end
    end
  end

  @impl true
  def delete_ingestion(source_id, state) do
    case maybe_delete_ingestion(source_id, state.persistence) do
      :ok ->
        {:ok, %{state | ingestions: Map.delete(state.ingestions, source_id)}}

      {:error, reason} ->
        {:error, StorageError.exception(operation: :delete_ingestion, reason: reason)}
    end
  end

  @impl true
  def delete_nodes(node_ids, state) do
    updated_graph = Enum.reduce(node_ids, state.graph, &Graph.delete_node(&2, &1))

    neighbors =
      for id <- node_ids,
          node = state.graph.nodes[id],
          {_type, ids} <- node.links,
          neighbor <- ids,
          do: neighbor

    with :ok <- maybe_delete(node_ids, state.persistence) do
      refresh(state, %{state | graph: updated_graph}, node_ids ++ neighbors)
    end
  end

  @impl true
  def find_candidates(node_types, query_vector, tag_vectors, vf_config, _opts, state) do
    candidates =
      node_types
      |> Enum.flat_map(
        &score_type(state.graph, &1, query_vector, tag_vectors, vf_config, state.metadata)
      )
      |> Enum.uniq_by(fn {node, _score} -> NodeProtocol.id(node) end)

    {:ok, candidates, state}
  end

  @impl true
  def get_node(id, state) do
    {:ok, Graph.get_node(state.graph, id), state}
  end

  @impl true
  def get_linked_nodes(node_ids, _edge_type, %__MODULE__{graph: graph} = state) do
    nodes =
      node_ids
      |> Enum.map(&Graph.get_node(graph, &1))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq_by(&NodeProtocol.id/1)

    {:ok, nodes, state}
  end

  defp score_type(graph, type, query_vector, tag_vectors, vf_config, metadata) do
    vf_module = Map.get(vf_config, :module, Mnemosyne.ValueFunction.Default)
    nodes = Graph.nodes_by_type(graph, type)
    params = get_in(vf_config, [:params, type]) || %{}
    threshold = Map.get(params, :threshold, 0.0)
    k = Map.get(params, :top_k, 20)

    candidates =
      Enum.map(nodes, fn node ->
        emb = NodeProtocol.embedding(node)
        relevance = compute_relevance(emb, query_vector, tag_vectors)
        node_meta = Map.get(metadata, NodeProtocol.id(node))
        score = vf_module.score(relevance, node, node_meta, params)
        {node, score}
      end)

    candidates
    |> Enum.filter(fn {_node, score} -> score >= threshold end)
    |> Enum.sort_by(&elem(&1, 1), :desc)
    |> Enum.take(k)
  end

  defp compute_relevance(nil, _query_vector, _tag_vectors), do: 0.0

  defp compute_relevance(emb, query_vector, tag_vectors) do
    query_sim = Similarity.cosine_similarity(query_vector, emb)

    tag_sim =
      tag_vectors
      |> Enum.map(&Similarity.cosine_similarity(&1, emb))
      |> Enum.max(fn -> 0.0 end)

    max(query_sim, tag_sim) |> max(0.0)
  end

  @impl true
  def get_metadata(node_ids, state) do
    result = Map.take(state.metadata, node_ids)
    {:ok, result, state}
  end

  @impl true
  def update_metadata(entries, state) do
    with :ok <- preserve_audiences(entries, state.metadata),
         :ok <- maybe_persist_metadata(entries, state.persistence) do
      refresh(state, %{state | metadata: Map.merge(state.metadata, entries)}, Map.keys(entries))
    end
  end

  defp preserve_audiences(entries, current) do
    unchanged? =
      Enum.all?(entries, fn {id, metadata} ->
        existing = current |> Map.get(id, %{}) |> Map.get(:audience)
        is_nil(existing) or existing == Map.get(metadata, :audience)
      end)

    if unchanged? do
      :ok
    else
      {:error, AccessError.exception(reason: :immutable_audience)}
    end
  end

  @impl true
  def get_nodes_by_type(node_types, state) do
    nodes = Enum.flat_map(node_types, &Graph.nodes_by_type(state.graph, &1))
    {:ok, nodes, state}
  end

  @impl true
  def delete_metadata(node_ids, state) do
    updated = Map.drop(state.metadata, node_ids)

    with :ok <- maybe_delete_metadata(node_ids, state.persistence) do
      refresh(state, %{state | metadata: updated}, node_ids)
    end
  end

  defp maybe_persist(_changeset, nil), do: :ok
  defp maybe_persist(changeset, {mod, ps}), do: mod.save(changeset, ps)

  defp maybe_delete(_ids, nil), do: :ok
  defp maybe_delete(ids, {mod, ps}), do: mod.delete(ids, ps)

  defp maybe_persist_metadata(entries, _persistence) when map_size(entries) == 0, do: :ok
  defp maybe_persist_metadata(_entries, nil), do: :ok
  defp maybe_persist_metadata(entries, {mod, ps}), do: mod.save_metadata(entries, ps)

  defp maybe_delete_metadata(_ids, nil), do: :ok
  defp maybe_delete_metadata(ids, {mod, ps}), do: mod.delete_metadata(ids, ps)

  defp maybe_persist_ingestion(_record, _changeset, nil), do: :ok

  defp maybe_persist_ingestion(record, changeset, {mod, ps}) do
    mod.commit_ingestion(record, changeset, ps)
  end

  defp maybe_delete_ingestion(_source_id, nil), do: :ok
  defp maybe_delete_ingestion(source_id, {mod, ps}), do: mod.delete_ingestion(source_id, ps)
end
