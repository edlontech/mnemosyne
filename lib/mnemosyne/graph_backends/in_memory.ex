defmodule Mnemosyne.GraphBackends.InMemory do
  @moduledoc """
  In-memory graph backend wrapping `Mnemosyne.Graph`.

  Stores all nodes in a plain `Graph` struct and scores candidates
  using cosine similarity and value functions. With persistence, each write
  is saved before it reaches the in-memory graph. DETS writes are not
  crash-atomic.

  Ingestion is atomic: `apply_changeset/2` and `commit_ingestion/3` rewrite
  each new tag to the stored tag owning its normalized label or alias in the
  same audience, and save the changeset metadata themselves.

  `decay_batch/2` reads a per-type deadline index that is built in memory on
  first use for each policy, kept current by every write, and never persisted.
  """

  @behaviour Mnemosyne.GraphBackend

  alias Mnemosyne.DecayPolicy
  alias Mnemosyne.Errors.Framework.StorageError
  alias Mnemosyne.Errors.Invalid.AccessError
  alias Mnemosyne.Errors.Invalid.IngestionError
  alias Mnemosyne.Graph
  alias Mnemosyne.Graph.Node, as: NodeProtocol
  alias Mnemosyne.Graph.Node.Helpers, as: NodeHelpers
  alias Mnemosyne.Graph.Node.Tag
  alias Mnemosyne.Graph.Similarity
  alias Mnemosyne.GraphBackends.InMemory.DecayIndex
  alias Mnemosyne.NodeMetadata
  alias Mnemosyne.Pipeline.Decay
  alias Mnemosyne.Pipeline.TagDeduplicator
  alias Mnemosyne.Pipeline.TagKeys

  defstruct graph: Graph.new(), persistence: nil, metadata: %{}, ingestions: %{}, decay_index: %{}

  @type t :: %__MODULE__{
          graph: Graph.t(),
          persistence: {module(), term()} | nil,
          metadata: %{String.t() => Mnemosyne.NodeMetadata.t()},
          ingestions: %{String.t() => Mnemosyne.GraphBackend.ingestion_record()},
          decay_index: DecayIndex.t()
        }

  @impl true
  def init(opts) do
    case Keyword.get(opts, :persistence) do
      nil ->
        {:ok, %__MODULE__{}}

      {mod, persistence_opts} ->
        with {:ok, ps} <- mod.init(persistence_opts),
             {:ok, graph, metadata, ingestions} <- mod.load(ps) do
          {:ok,
           %__MODULE__{
             graph: graph,
             persistence: {mod, ps},
             metadata: metadata,
             ingestions: ingestions
           }}
        end
    end
  end

  @impl true
  def atomic_ingestion?, do: true

  @impl true
  def apply_changeset(changeset, state) do
    with :ok <- preserve_audiences(changeset.metadata, state.metadata),
         changeset = prepare_changeset(changeset, state),
         :ok <- maybe_persist(changeset, state.persistence),
         :ok <- maybe_persist_metadata(changeset.metadata, state.persistence) do
      {:ok, apply_graph(changeset, state)}
    end
  end

  # Graph and persistence must observe the same creation time, including on raw upserts.
  defp prepare_changeset(cs, state) do
    cs = resolve_tags(cs, state)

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

  # In-place tag updates keep their IDs even if the graph holds duplicate owners.
  # A label owner beats an alias owner, then `TagKeys.owner_rank/3` breaks ties.
  defp resolve_tags(cs, state) do
    incoming =
      for %Tag{} = tag <- cs.additions, not Map.has_key?(state.graph.nodes, tag.id), do: tag

    if incoming == [] do
      cs
    else
      scoped_key = fn tag ->
        {NodeMetadata.audience(cs.metadata, tag.id), TagKeys.normalize(tag.label)}
      end

      keys = MapSet.new(incoming, scoped_key)

      owners =
        for tag <- Graph.nodes_by_type(state.graph, :tag),
            {kind, key} <- TagKeys.entries(tag.label, Map.get(tag, :aliases)),
            key = {audience(state, tag.id), key},
            key in keys,
            do: {key, {kind != :label, owner_rank(state, tag)}, tag.id}

      lookup = owners |> Enum.sort(:desc) |> Map.new(fn {key, _rank, id} -> {key, id} end)

      rewrites =
        for tag <- incoming, owner = lookup[scoped_key.(tag)], into: %{}, do: {tag.id, owner}

      TagDeduplicator.rewrite(cs, rewrites, state.metadata)
    end
  end

  defp owner_rank(state, tag) do
    members =
      tag
      |> NodeProtocol.links(:membership)
      |> Enum.count(
        &(Map.has_key?(state.graph.nodes, &1) and audience(state, &1) == audience(state, tag.id))
      )

    TagKeys.owner_rank(members, tag.created_at, tag.id)
  end

  defp audience(state, id), do: NodeMetadata.audience(state.metadata, id)

  defp apply_graph(cs, state) do
    graph = Graph.apply_changeset(state.graph, cs)
    ids = Enum.map(cs.additions, &NodeProtocol.id/1) ++ Map.keys(cs.metadata)
    reindex(%{state | graph: graph, metadata: Map.merge(state.metadata, cs.metadata)}, ids)
  end

  defp reindex(state, ids) do
    %{
      state
      | decay_index: DecayIndex.refresh(state.decay_index, ids, state.graph, state.metadata)
    }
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
      changeset = prepare_changeset(changeset, state)
      removed = provisional -- Enum.map(changeset.additions, & &1.id)
      receipt = %{record.receipt | node_ids: record.receipt.node_ids -- removed}
      record = %{record | receipt: receipt}

      case maybe_persist_ingestion(record, changeset, state.persistence) do
        :ok ->
          state = apply_graph(changeset, state)

          {:ok, :inserted, receipt,
           %{state | ingestions: Map.put(state.ingestions, record.source_id, record)}}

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
    with :ok <- maybe_delete(node_ids, state.persistence) do
      graph = Graph.delete_nodes(state.graph, node_ids)
      {:ok, reindex(%{state | graph: graph}, node_ids)}
    end
  end

  @impl true
  def decay_batch(%{policies: policies, now: now, batch_size: limit} = request, state)
      when is_integer(limit) and limit > 0 do
    state = %{
      state
      | decay_index: DecayIndex.ensure(state.decay_index, policies, state.graph, state.metadata)
    }

    types = policies |> Map.keys() |> Enum.sort()
    now_us = DateTime.to_unix(now, :microsecond)
    checked = Enum.sum_by(types, &MapSet.size(Map.get(state.graph.by_type, &1, MapSet.new())))

    # The index only nominates candidates; current metadata decides.
    {start_type, _, deadline, last_id} = Map.get(request, :position) || {"", "", 0, ""}

    {page, rest} =
      types
      |> Stream.drop_while(&(Atom.to_string(&1) < start_type))
      |> Stream.flat_map(fn type ->
        name = Atom.to_string(type)
        position = if name == start_type, do: {deadline, last_id}

        state.decay_index
        |> DecayIndex.due(type, now_us, position)
        |> Stream.filter(fn {_, id} ->
          DecayPolicy.expired?(state.metadata[id], policies[type], now)
        end)
        |> Stream.map(fn {at, id} -> {name, "", at, id} end)
      end)
      |> Enum.take(limit + 1)
      |> Enum.split(limit)

    expired = Enum.map(page, &elem(&1, 3))

    with {:ok, deleted_ids, state} <- delete_expired(expired, state) do
      stats = %{
        checked: checked,
        deleted: length(deleted_ids),
        deleted_ids: deleted_ids,
        more?: rest != [],
        next_key: if(rest != [], do: List.last(page))
      }

      {:ok, stats, state}
    end
  end

  defp delete_expired([], state), do: {:ok, [], state}

  defp delete_expired(ids, state) do
    neighbors =
      ids
      |> Enum.map(&NodeHelpers.all_linked_ids(Graph.get_node(state.graph, &1)))
      |> Enum.reduce(MapSet.new(), &MapSet.union/2)
      |> MapSet.difference(MapSet.new(ids))
      |> MapSet.to_list()

    with {:ok, state} <- delete_nodes(ids, state),
         {:ok, state} <- delete_metadata(ids, state),
         {:ok, orphans, state} <- Decay.prune_orphaned_routing_nodes(__MODULE__, state, neighbors) do
      {:ok, ids ++ orphans, state}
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
      {:ok, reindex(%{state | metadata: Map.merge(state.metadata, entries)}, Map.keys(entries))}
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
    with :ok <- maybe_delete_metadata(node_ids, state.persistence) do
      {:ok, reindex(%{state | metadata: Map.drop(state.metadata, node_ids)}, node_ids)}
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
