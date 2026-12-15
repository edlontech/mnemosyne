defmodule Mnemosyne.GraphBackends.InMemory.Maintenance do
  @moduledoc false

  alias Mnemosyne.Graph
  alias Mnemosyne.Graph.Changeset
  alias Mnemosyne.Graph.Node, as: NodeProtocol
  alias Mnemosyne.Graph.Node.Intent
  alias Mnemosyne.Graph.Node.Semantic
  alias Mnemosyne.Graph.Node.Tag
  alias Mnemosyne.Graph.Similarity
  alias Mnemosyne.GraphBackends.InMemory
  alias Mnemosyne.GraphBackends.InMemory.Work
  alias Mnemosyne.MaintenanceBackend
  alias Mnemosyne.NodeMetadata
  alias Mnemosyne.Pipeline.SemanticConsolidator
  alias Mnemosyne.Pipeline.TagConsolidator
  alias Mnemosyne.Pipeline.TagDeduplicator
  alias Mnemosyne.Pipeline.TagKeys

  @lease_ms :timer.minutes(5)
  @retry_ms :timer.seconds(1)

  @doc """
  Rewrites new tags to reuse same-audience owners with an exact label or alias match.
  In-place tag updates retain their IDs even if the graph has duplicate owners.
  """
  @spec resolve(Changeset.t(), InMemory.t()) :: Changeset.t()
  def resolve(cs, state) do
    incoming =
      for %Tag{} = tag <- cs.additions, not Map.has_key?(state.graph.nodes, tag.id), do: tag

    if incoming == [] do
      cs
    else
      scoped_key = fn tag -> {audience(cs, tag.id), TagKeys.normalize(tag.label)} end
      keys = MapSet.new(incoming, scoped_key)

      owners =
        for tag <- Graph.nodes_by_type(state.graph, :tag),
            {kind, key} <- TagKeys.entries(tag.label, Map.get(tag, :aliases)),
            kind in [:label, :alias],
            key = {audience(state, tag.id), key},
            key in keys,
            do: {key, {kind != :label, tag_rank(state, tag)}, tag.id}

      lookup = owners |> Enum.sort(:desc) |> Map.new(fn {key, _rank, id} -> {key, id} end)

      rewrites =
        for tag <- incoming, owner = lookup[scoped_key.(tag)], into: %{}, do: {tag.id, owner}

      TagDeduplicator.rewrite(cs, rewrites, state.metadata)
    end
  end

  defp tag_rank(state, tag),
    do: TagConsolidator.survivor_rank(length(members(state, tag)), tag.created_at, tag.id)

  @doc "Returns the subject and ranked candidates with their dependency revisions, or `{:error, :stale}`."
  @spec candidates(MaintenanceBackend.item(), keyword(), InMemory.t()) ::
          {:ok, MaintenanceBackend.evidence(), InMemory.t()} | {:error, :stale}
  def candidates(item, opts, state) do
    with :ok <- validate(item, state) do
      subject = Map.fetch!(state.graph.nodes, item.id)
      ranked = ranked(subject, opts, state)

      {projections, revisions} =
        Enum.map_reduce([{subject, nil} | ranked], %{}, &project(&1, &2, state))

      [subject | candidates] = projections

      {:ok, %{item: %{item | dependencies: revisions}, subject: subject, candidates: candidates},
       state}
    end
  end

  defp project({node, score}, revisions, state) do
    {fields, facts} = fields(node, state)
    dependencies = Map.take(state.work.revisions, [node.id | Enum.map(facts, & &1.id)])

    projection =
      Map.merge(fields, %{
        id: node.id,
        revision: Map.fetch!(dependencies, node.id),
        created_at: node.created_at,
        audience: audience(state, node.id),
        negative_digest: state.work.negatives[node.id]
      })

    projection = if is_nil(score), do: projection, else: Map.put(projection, :score, score)
    {projection, Map.merge(revisions, dependencies)}
  end

  defp ranked(%Tag{} = tag, _opts, state) do
    key = TagKeys.singular(tag.label)

    lexical_neighbors(state, tag)
    |> Enum.sort_by(fn other ->
      if TagKeys.singular(other.label) == key,
        do: {0, tag_rank(state, other)},
        else: {1, {-length(members(state, other)), other.id}}
    end)
    |> Enum.take(5)
    |> Enum.map(&{&1, nil})
  end

  defp ranked(%{embedding: nil}, _opts, _state), do: []

  defp ranked(%Intent{} = intent, _opts, state),
    do: nearest(intent, scoped(state, :intent, intent))

  defp ranked(%Semantic{} = fact, opts, state) do
    peers =
      for %Tag{} = tag <- members(state, fact),
          %Semantic{} = peer <- members(state, tag),
          peer.id != fact.id,
          uniq: true,
          do: peer

    threshold = Keyword.get(opts, :threshold, SemanticConsolidator.default_threshold())
    Enum.filter(nearest(fact, peers), fn {_node, score} -> score > threshold end)
  end

  defp nearest(subject, peers) do
    for(
      node <- peers,
      not is_nil(node.embedding),
      do: {node, Similarity.cosine_similarity(subject.embedding, node.embedding)}
    )
    |> Enum.min_by(fn {node, score} -> {-score, node.id} end, fn -> nil end)
    |> List.wrap()
  end

  defp fields(%Tag{} = tag, state) do
    members = members(state, tag)

    facts =
      members |> Enum.filter(&is_struct(&1, Semantic)) |> Enum.sort_by(& &1.id) |> Enum.take(3)

    {%{
       label: tag.label,
       aliases: Map.get(tag, :aliases, []),
       membership_count: length(members),
       facts: Enum.map(facts, & &1.proposition)
     }, facts}
  end

  defp fields(%Intent{} = intent, _state), do: {%{description: intent.description}, []}

  defp fields(%Semantic{} = fact, state) do
    meta = state.metadata[fact.id]
    {%{proposition: fact.proposition, metadata: if(meta, do: %{meta | custom: %{}})}, []}
  end

  @doc """
  Builds the survivor update from approved fields and live links and metadata.
  Returns `{:error, :stale}` if the pair no longer qualifies. The caller removes the loser.
  """
  @spec merge_changeset(MaintenanceBackend.item(), MaintenanceBackend.decision(), InMemory.t()) ::
          {:ok, Changeset.t()} | {:error, :stale}
  def merge_changeset(item, %{survivor: keep, loser: drop} = decision, state) do
    survivor = state.graph.nodes[keep]
    loser = state.graph.nodes[drop]

    if mergeable?(item, survivor, loser, state) do
      survivor = Map.merge(survivor, Map.take(decision, patch_fields(survivor)))
      links = transfer_links(state, keep, loser)

      meta =
        case {state.metadata[keep], state.metadata[drop]} do
          {nil, nil} -> %{}
          {nil, removed} -> %{keep => removed}
          {current, removed} -> %{keep => NodeMetadata.merge(current, removed)}
        end

      {:ok, %Changeset{additions: [survivor], links: links, metadata: meta}}
    else
      {:error, :stale}
    end
  end

  defp mergeable?(item, %{id: keep} = survivor, %{id: drop} = loser, state) do
    keep != drop and
      is_map_key(item.dependencies, keep) and is_map_key(item.dependencies, drop) and
      operation(survivor) == item.operation and operation(loser) == item.operation and
      audience(state, keep) == audience(state, drop) and
      audience(state, keep) == audience(state, item.id)
  end

  defp mergeable?(_item, _survivor, _loser, _state), do: false

  defp operation(%Tag{}), do: :tags
  defp operation(%Intent{}), do: :intents
  defp operation(%Semantic{}), do: :semantics
  defp operation(_node), do: nil

  # Raw node replacements can carry a link on just one endpoint.
  defp transfer_links(state, keep, loser) do
    incoming =
      for {id, node} <- state.graph.nodes,
          {type, ids} <- node.links,
          loser.id in ids,
          do: {type, id}

    outgoing = for {type, ids} <- loser.links, id <- ids, do: {type, id}

    for {type, id} <- incoming ++ outgoing,
        id not in [keep, loser.id],
        Map.has_key?(state.graph.nodes, id),
        audience(state, id) == audience(state, keep),
        uniq: true,
        do: {keep, id, type}
  end

  defp patch_fields(%Tag{}), do: [:label, :aliases, :embedding]
  defp patch_fields(%Intent{}), do: [:description, :embedding]
  defp patch_fields(%Semantic{}), do: [:proposition, :embedding]

  @doc "Leases up to `limit` ready items for the operation; returns an empty list if none are ready."
  @spec claim_work(MaintenanceBackend.op(), pos_integer(), InMemory.t()) ::
          {:ok, [MaintenanceBackend.item()], InMemory.t()}
  def claim_work(op, limit, state) when is_integer(limit) and limit > 0 do
    now = now()

    items =
      state.work.pending[op]
      |> Enum.filter(fn {id, _rev} -> ready?(state, id, now) end)
      |> Enum.sort()
      |> Enum.take(limit)
      |> Enum.map(fn {id, revision} ->
        %{
          id: id,
          operation: op,
          revision: revision,
          lease_token: :crypto.strong_rand_bytes(16),
          leased_until: now + @lease_ms,
          dependencies: %{},
          negative_digest: nil
        }
      end)

    leases =
      Enum.reduce(items, state.leases, &Map.put(&2, &1.id, {&1.lease_token, &1.leased_until}))

    {:ok, items, %{state | leases: leases}}
  end

  @doc "Checks whether the operation has any work ready to claim, without changing state."
  @spec work_available?(MaintenanceBackend.op(), InMemory.t()) :: {:ok, boolean(), InMemory.t()}
  def work_available?(op, state) do
    now = now()
    {:ok, Enum.any?(state.work.pending[op], fn {id, _rev} -> ready?(state, id, now) end), state}
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp ready?(state, id, now) do
    case state.leases[id] do
      nil -> true
      {_token, until} -> until <= now
    end
  end

  defp validate(item, state) do
    with {token, until} when is_binary(token) and token == item.lease_token <-
           state.leases[item.id],
         true <- until > now() and state.work.pending[item.operation][item.id] == item.revision do
      :ok
    else
      _ -> {:error, :stale}
    end
  end

  @doc "Releases the current claim and delays retry; a stale claim leaves state unchanged."
  @spec release_work(MaintenanceBackend.item(), InMemory.t()) ::
          {:ok, InMemory.t()} | {:error, :stale}
  def release_work(item, state) do
    with :ok <- validate(item, state) do
      {:ok, %{state | leases: Map.put(state.leases, item.id, {nil, now() + @retry_ms})}}
    end
  end

  @doc "Completes the work and clears its lease only if the claim and observed revisions are current."
  @spec ack(MaintenanceBackend.item(), InMemory.t()) :: {:ok, InMemory.t()} | {:error, :stale}
  def ack(item, state) do
    with :ok <- validate(item, state), {:ok, work} <- Work.complete(state.work, item) do
      {:ok, %{state | leases: Map.delete(state.leases, item.id), work: work}}
    end
  end

  @doc """
  Refreshes pending work and drops leases for subjects affected by graph changes.
  Checks both the old and new neighborhoods because removing evidence can change a decision.
  """
  @spec invalidate(InMemory.t(), InMemory.t(), [MaintenanceBackend.id()]) :: InMemory.t()
  def invalidate(after_state, before, ids) do
    affected =
      for id <- Enum.uniq(ids),
          material(before, id) != material(after_state, id),
          state <- [before, after_state],
          affected <- affected(state, state.graph.nodes[id]),
          into: MapSet.new(),
          do: affected

    work =
      Enum.reduce(affected, after_state.work, fn id, work ->
        case operation(after_state.graph.nodes[id]) do
          nil -> Work.remove(work, id)
          op -> Work.touch(work, op, id)
        end
      end)

    %{after_state | work: work, leases: Map.drop(after_state.leases, MapSet.to_list(affected))}
  end

  defp material(state, id) do
    case state.graph.nodes[id] do
      nil ->
        nil

      node ->
        {Map.take(node, [
           :__struct__,
           :created_at,
           :description,
           :proposition,
           :embedding,
           :label,
           :aliases
         ]), NodeProtocol.links(node, :membership), audience(state, id),
         scoring_metadata(node, state.metadata[id])}
    end
  end

  defp scoring_metadata(%Semantic{}, %{} = meta),
    do: Map.take(meta, [:created_at, :cumulative_reward, :reward_count])

  defp scoring_metadata(_node, _meta), do: nil

  defp affected(_state, nil), do: []

  defp affected(state, %Tag{} = tag),
    do: [tag.id | Enum.map(lexical_neighbors(state, tag) ++ members(state, tag), & &1.id)]

  defp affected(state, %Intent{} = intent),
    do: [intent.id | Enum.map(scoped(state, :intent, intent), & &1.id)]

  defp affected(state, %Semantic{} = fact), do: [fact.id | tag_neighborhoods(state, fact)]
  defp affected(state, node), do: tag_neighborhoods(state, node)

  defp tag_neighborhoods(state, node) do
    for %Tag{} = tag <- members(state, node), id <- affected(state, tag), do: id
  end

  defp members(state, node) do
    for id <- NodeProtocol.links(node, :membership),
        member = state.graph.nodes[id],
        audience(state, id) == audience(state, node.id),
        do: member
  end

  defp scoped(state, type, subject) do
    Enum.filter(
      Graph.nodes_by_type(state.graph, type),
      &(&1.id != subject.id and audience(state, &1.id) == audience(state, subject.id))
    )
  end

  defp lexical_neighbors(state, tag) do
    tokens = tag.label |> TagKeys.singular() |> String.split()

    Enum.filter(scoped(state, :tag, tag), fn other ->
      other = other.label |> TagKeys.singular() |> String.split()

      tokens != [] and
        (tokens == other or TagKeys.candidate?(tokens, other) or TagKeys.candidate?(other, tokens))
    end)
  end

  defp audience(state, id), do: NodeMetadata.audience(state.metadata, id)
end
