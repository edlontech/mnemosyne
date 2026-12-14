defmodule Mnemosyne.Pipeline.TagDeduplicator do
  @moduledoc """
  Deduplicates Tag nodes in a changeset against both the existing
  graph and other tags within the same batch.

  New tag labels are normalized with `Mnemosyne.Pipeline.TagKeys.normalize/1`
  before saving, so tags match by exact label. When a duplicate is found, the
  new tag is removed, all links referencing it are rewritten to point to the
  surviving tag, and its metadata is folded into the survivor's with
  `Mnemosyne.NodeMetadata.merge/2`.

  The work runs in two steps: `batch/1` collapses tags within the changeset
  without storage, and `resolve/3` rewrites the remaining tags to their
  stored owners. `deduplicate/2` runs both against a backend, or only
  `batch/1` when given `backend: nil` because the backend resolves stored
  owners in its own commit.

  A stored tag also matches through its `aliases`, the labels of tags
  that `Mnemosyne.Pipeline.TagConsolidator` merged into it. Tags stored
  before normalization only match once the consolidator rewrites them.
  """

  alias Mnemosyne.Graph.Changeset
  alias Mnemosyne.Graph.Node.Tag
  alias Mnemosyne.NodeMetadata
  alias Mnemosyne.Pipeline.TagKeys

  @doc "Deduplicates Tag nodes in the changeset against both the batch and the existing graph."
  @spec deduplicate(Changeset.t(), keyword()) :: {:ok, Changeset.t()} | {:error, term()}
  def deduplicate(%Changeset{} = changeset, opts) do
    tag_count = count_tags(changeset)

    if tag_count == 0 do
      {:ok, changeset}
    else
      Mnemosyne.Telemetry.span(
        [:tag_deduplicator, :deduplicate],
        %{repo_id: Keyword.get(opts, :repo_id), tag_count: tag_count},
        fn ->
          result = do_deduplicate(changeset, opts)
          {result, %{deduped: deduped_count(result, tag_count)}}
        end
      )
    end
  end

  defp count_tags(changeset), do: Enum.count(changeset.additions, &match?(%Tag{}, &1))

  defp deduped_count({:ok, changeset}, tag_count), do: tag_count - count_tags(changeset)
  defp deduped_count({:error, _reason}, _tag_count), do: 0

  defp do_deduplicate(changeset, opts) do
    changeset = batch(changeset)

    if Keyword.fetch!(opts, :backend), do: resolve_stored(changeset, opts), else: {:ok, changeset}
  end

  defp resolve_stored(changeset, opts) do
    labels = for %Tag{label: label} <- changeset.additions, do: label

    with {:ok, graph_tags} <- fetch_graph_tags(labels, opts),
         owners = build_graph_lookup(graph_tags),
         owner_ids = owner_ids(labels, owners, changeset.metadata),
         {:ok, current_metadata} <- fetch_metadata(owner_ids, opts) do
      {:ok, resolve(changeset, owners, current_metadata)}
    end
  end

  @doc "Returns the stored form of a tag label. See `Mnemosyne.Pipeline.TagKeys.normalize/1`."
  @spec normalize_label(String.t()) :: String.t()
  defdelegate normalize_label(label), to: TagKeys, as: :normalize

  @doc """
  Normalizes tag labels and collapses tags with equal labels and audiences
  within the changeset, without reading storage.

  A tag's audience comes from its changeset metadata; a missing entry or a
  `nil` audience counts as `:repo`. The first tag with a label and audience
  survives. Later ones are removed as described in `resolve/3`.
  """
  @spec batch(Changeset.t()) :: Changeset.t()
  def batch(%Changeset{} = changeset) do
    additions =
      Enum.map(changeset.additions, fn
        %Tag{} = tag -> %{tag | label: TagKeys.normalize(tag.label)}
        node -> node
      end)

    {rewrites, _first_ids} =
      Enum.reduce(additions, {%{}, %{}}, fn
        %Tag{id: id, label: label}, {rewrites, first_ids} ->
          key = {audience(changeset.metadata, id), label}

          case Map.fetch(first_ids, key) do
            {:ok, first_id} -> {Map.put(rewrites, id, first_id), first_ids}
            :error -> {rewrites, Map.put(first_ids, key, id)}
          end

        _node, acc ->
          acc
      end)

    rewrite(%{changeset | additions: additions}, rewrites, %{})
  end

  @doc """
  Rewrites tags in the changeset to the tags that own their labels.

  `owners` maps a normalized label to the ID of the tag owning it.
  `current_metadata` holds the stored metadata of those owners by ID. A tag
  is only rewritten to an owner of the same audience, read from the
  changeset's metadata and then `current_metadata`, so calling this once per
  audience with that audience's owners keeps audiences apart. Rewrites follow
  chains, so a tag owned by another replaced tag moves to the final owner.

  A replaced tag is removed. Changeset links and the links carried on the
  remaining additions move to the owner without creating self links. Links
  carried only on the removed tag are kept as changeset links from the owner.
  Its metadata is merged into the owner's, starting from the changeset's
  entry for the owner, then `current_metadata`, then fresh metadata.
  """
  @spec resolve(Changeset.t(), %{String.t() => String.t()}, %{
          String.t() => NodeMetadata.t()
        }) :: Changeset.t()
  def resolve(%Changeset{} = changeset, owners, current_metadata) do
    owner_metadata = Map.merge(current_metadata, changeset.metadata)

    rewrites =
      for %Tag{id: id, label: label} <- changeset.additions,
          owner_id = Map.get(owners, TagKeys.normalize(label)),
          owner_id != nil,
          audience(changeset.metadata, id) == audience(owner_metadata, owner_id),
          into: %{},
          do: {id, owner_id}

    rewrite(changeset, rewrites, current_metadata)
  end

  defp audience(metadata, id), do: metadata |> Map.get(id, %{}) |> Map.get(:audience) || :repo

  @doc false
  @spec rewrite(Changeset.t(), %{String.t() => String.t()}, %{String.t() => NodeMetadata.t()}) ::
          Changeset.t()
  def rewrite(%Changeset{} = changeset, rewrites, current_metadata) do
    rewrites = follow_chains(rewrites)

    {removed, kept} =
      Enum.split_with(
        changeset.additions,
        &(match?(%Tag{}, &1) and Map.has_key?(rewrites, &1.id))
      )

    carried =
      for %Tag{id: id, links: links} <- removed,
          {type, linked_ids} <- links,
          linked_id <- linked_ids,
          do: {id, linked_id, type}

    %Changeset{
      changeset
      | additions: Enum.map(kept, &rewrite_node_links(&1, rewrites)),
        links: rewrite_links(changeset.links ++ carried, rewrites),
        metadata:
          Enum.reduce(rewrites, changeset.metadata, &transfer_metadata(&2, &1, current_metadata))
    }
  end

  # A tag owned by itself stays, and so does one whose chain loops back.
  defp follow_chains(rewrites) do
    rewrites = Map.reject(rewrites, fn {id, target_id} -> id == target_id end)

    for {id, _target_id} <- rewrites,
        target_id = final_target(rewrites, id, [id]),
        target_id != nil,
        into: %{},
        do: {id, target_id}
  end

  defp final_target(rewrites, id, seen) do
    case Map.fetch(rewrites, id) do
      :error ->
        id

      {:ok, next_id} ->
        if next_id in seen, do: nil, else: final_target(rewrites, next_id, [next_id | seen])
    end
  end

  # Self links given by the caller are kept; only rewritten ones are dropped.
  defp rewrite_links(links, rewrites) do
    for {from, to, type} <- links,
        new_from = Map.get(rewrites, from, from),
        new_to = Map.get(rewrites, to, to),
        new_from != new_to or from == to,
        uniq: true,
        do: {new_from, new_to, type}
  end

  defp rewrite_node_links(%{id: id, links: links} = node, rewrites) do
    links =
      Map.new(links, fn {type, linked_ids} -> {type, rewrite_ids(linked_ids, id, rewrites)} end)

    %{node | links: links}
  end

  defp rewrite_ids(linked_ids, node_id, rewrites) do
    for linked_id <- linked_ids,
        target_id = Map.get(rewrites, linked_id, linked_id),
        target_id != node_id or linked_id == node_id,
        into: MapSet.new(),
        do: target_id
  end

  defp transfer_metadata(metadata, {source_id, target_id}, current_metadata) do
    case Map.pop(metadata, source_id) do
      {nil, metadata} ->
        metadata

      {source, metadata} ->
        target =
          Map.get(metadata, target_id) || Map.get(current_metadata, target_id) ||
            NodeMetadata.new()

        Map.put(metadata, target_id, NodeMetadata.merge(target, source))
    end
  end

  # Backends without `get_tags_by_labels/2` return every stored tag;
  # `build_graph_lookup/1` ignores the ones that do not match.
  defp fetch_graph_tags(labels, opts) do
    {backend_mod, backend_state} = Keyword.fetch!(opts, :backend)

    result =
      if function_exported?(backend_mod, :get_tags_by_labels, 2) do
        backend_mod.get_tags_by_labels(labels, backend_state)
      else
        backend_mod.get_nodes_by_type([:tag], backend_state)
      end

    case result do
      {:ok, tags, _state} -> {:ok, tags}
      {:error, _reason} = error -> error
    end
  end

  # Labels are put last so a stored label always wins over another tag's alias.
  # Tags stored before `aliases` existed may lack the key.
  defp build_graph_lookup(graph_tags) do
    aliases =
      for tag <- graph_tags, label <- Map.get(tag, :aliases, []), do: {label, tag.id}

    labels = Enum.map(graph_tags, &{&1.label, &1.id})
    Map.new(aliases ++ labels)
  end

  defp owner_ids(labels, owners, metadata) do
    labels
    |> Enum.flat_map(&List.wrap(Map.get(owners, &1)))
    |> Enum.uniq()
    |> Enum.reject(&Map.has_key?(metadata, &1))
  end

  defp fetch_metadata([], _opts), do: {:ok, %{}}

  defp fetch_metadata(ids, opts) do
    {backend_mod, backend_state} = Keyword.fetch!(opts, :backend)

    case backend_mod.get_metadata(ids, backend_state) do
      {:ok, metadata, _state} -> {:ok, metadata}
      {:error, _reason} = error -> error
    end
  end
end
