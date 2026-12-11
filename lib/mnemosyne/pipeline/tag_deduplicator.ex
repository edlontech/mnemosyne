defmodule Mnemosyne.Pipeline.TagDeduplicator do
  @moduledoc """
  Deduplicates Tag nodes in a changeset against both the existing
  graph and other tags within the same batch.

  New tag labels are normalized with `normalize_label/1` before saving, so
  tags match by exact label. When a duplicate is found, the new tag is
  removed and all links referencing it are rewritten to point to the
  existing tag.

  A stored tag also matches through its `aliases`, the labels of tags
  that `Mnemosyne.Pipeline.TagConsolidator` merged into it. Tags stored
  before normalization only match once the consolidator rewrites them.
  """

  alias Mnemosyne.Graph.Changeset
  alias Mnemosyne.Graph.Node.Tag
  alias Mnemosyne.NodeMetadata

  @doc "Deduplicates Tag nodes in the changeset against both the batch and the existing graph."
  @spec deduplicate(Changeset.t(), keyword()) :: {:ok, Changeset.t()} | {:error, term()}
  def deduplicate(%Changeset{} = changeset, opts) do
    {tags, other_nodes} = Enum.split_with(changeset.additions, &match?(%Tag{}, &1))
    tags = Enum.map(tags, &%{&1 | label: normalize_label(&1.label)})

    if tags == [] do
      {:ok, changeset}
    else
      repo_id = Keyword.get(opts, :repo_id)

      Mnemosyne.Telemetry.span(
        [:tag_deduplicator, :deduplicate],
        %{repo_id: repo_id, tag_count: length(tags)},
        fn ->
          {result, deduped_count} = do_deduplicate(tags, other_nodes, changeset, opts)
          {result, %{deduped: deduped_count}}
        end
      )
    end
  end

  defp do_deduplicate(tags, other_nodes, %Changeset{} = changeset, opts) do
    {kept_tags, rewrites} = deduplicate_batch(tags)

    with {:ok, rewrites} <- maybe_deduplicate_against_graph(kept_tags, rewrites, opts),
         rewrites =
           Map.new(rewrites, fn {source_id, target_id} ->
             {source_id, Map.get(rewrites, target_id, target_id)}
           end),
         {:ok, cleaned_metadata} <- clean_metadata(changeset.metadata, rewrites, opts) do
      {surviving_tags, rewrites} = remove_replaced_tags(kept_tags, rewrites)
      rewritten_links = rewrite_links(changeset.links, rewrites)
      deduped_links = Enum.uniq(rewritten_links)

      result =
        {:ok,
         %Changeset{
           changeset
           | additions: other_nodes ++ surviving_tags,
             links: deduped_links,
             metadata: cleaned_metadata
         }}

      {result, map_size(rewrites)}
    else
      {:error, _reason} = error -> {error, 0}
    end
  end

  defp maybe_deduplicate_against_graph(kept_tags, rewrites, opts) do
    labels = Enum.map(kept_tags, & &1.label)

    with {:ok, graph_tags} <- fetch_graph_tags(labels, opts) do
      graph_lookup = build_graph_lookup(graph_tags)
      {:ok, deduplicate_against_graph(kept_tags, graph_lookup, rewrites)}
    end
  end

  @doc """
  Returns the stored form of a tag label.

  Lowercases the label and treats whitespace, hyphens and underscores as one
  separator.
  """
  @spec normalize_label(String.t()) :: String.t()
  def normalize_label(label) do
    label
    |> String.downcase()
    |> String.split(~r/[\s_-]+/u, trim: true)
    |> Enum.join(" ")
  end

  defp deduplicate_batch(tags) do
    {kept, rewrites, _seen} =
      Enum.reduce(tags, {[], %{}, %{}}, fn tag, {acc, rw, seen} ->
        case Map.get(seen, tag.label) do
          nil ->
            {[tag | acc], rw, Map.put(seen, tag.label, tag.id)}

          existing_id ->
            {acc, Map.put(rw, tag.id, existing_id), seen}
        end
      end)

    {Enum.reverse(kept), rewrites}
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

  defp deduplicate_against_graph(kept_tags, graph_lookup, rewrites) do
    Enum.reduce(kept_tags, rewrites, fn tag, acc ->
      case Map.get(graph_lookup, tag.label) do
        nil -> acc
        existing_id -> Map.put(acc, tag.id, existing_id)
      end
    end)
  end

  defp remove_replaced_tags(tags, rewrites) do
    surviving = Enum.reject(tags, &Map.has_key?(rewrites, &1.id))
    {surviving, rewrites}
  end

  defp rewrite_links(links, rewrites) do
    Enum.map(links, fn {from, to, type} ->
      {Map.get(rewrites, from, from), Map.get(rewrites, to, to), type}
    end)
  end

  defp clean_metadata(metadata, rewrites, _opts) when map_size(rewrites) == 0,
    do: {:ok, metadata}

  defp clean_metadata(metadata, rewrites, opts) do
    {backend_mod, backend_state} = Keyword.fetch!(opts, :backend)

    target_ids =
      rewrites |> Map.values() |> Enum.uniq() |> Enum.reject(&Map.has_key?(metadata, &1))

    with {:ok, stored_metadata, _state} <- backend_mod.get_metadata(target_ids, backend_state) do
      metadata = Map.merge(stored_metadata, metadata)

      {:ok,
       Enum.reduce(rewrites, metadata, fn {source_id, target_id}, acc ->
         propagate_reward(acc, source_id, target_id)
       end)}
    end
  end

  defp propagate_reward(metadata, source_id, target_id) do
    case Map.get(metadata, source_id) do
      %NodeMetadata{cumulative_reward: reward} = source_meta ->
        target_meta = Map.get(metadata, target_id, NodeMetadata.new())

        updated_target =
          target_meta
          |> NodeMetadata.update_reward(reward)
          |> NodeMetadata.merge_custom(source_meta)

        metadata
        |> Map.delete(source_id)
        |> Map.put(target_id, updated_target)

      nil ->
        Map.delete(metadata, source_id)
    end
  end
end
