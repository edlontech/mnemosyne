defmodule Mnemosyne.Pipeline.TagConsolidator do
  @moduledoc """
  Merges Tag nodes that name the same entity and remembers the merged
  labels as aliases.

  Tags are compared inside one audience, in two phases:

    * Tags whose labels differ only by case, separators or plural form are
      the same tag by definition and are merged without a model call.
      Words longer than three characters are singularized with `Inflex`.
    * A tag whose words are a strict subset of a longer tag's words
      ("John" and "John Doe"), or that spells the initials of a longer tag
      ("MCP" and "Model Context Protocol"), is submitted to the LLM with
      all its candidates and a few facts linked to each label. The longer
      label survives when the LLM picks it.

  The losing tag's links and metadata move to the survivor, its label is
  stored in the survivor's `aliases`, and the survivor is re-embedded
  from its label and aliases. `TagDeduplicator` resolves later tags
  against those aliases at write time.

  Labels and aliases stored before `TagDeduplicator` normalized them are
  rewritten to their normalized form, keeping their embedding.
  """

  require Logger

  alias Mnemosyne.Config
  alias Mnemosyne.Embedding
  alias Mnemosyne.Graph.Changeset
  alias Mnemosyne.Graph.Node, as: NodeProtocol
  alias Mnemosyne.LLM
  alias Mnemosyne.ModelCall
  alias Mnemosyne.NodeMetadata
  alias Mnemosyne.Pipeline.Prompts.MergeTag
  alias Mnemosyne.Pipeline.TagDeduplicator

  @max_candidates 5
  @facts_per_label 3

  @typedoc "Outcome counts of a consolidation run."
  @type result :: %{
          checked: non_neg_integer(),
          merged: non_neg_integer(),
          deleted: non_neg_integer(),
          deleted_ids: [String.t()]
        }

  @doc """
  Merges tags that name the same entity.

  ## Options

    * `:backend` - `{module, state}` tuple (required)
    * `:config` - `%Mnemosyne.Config{}` (required)
    * `:llm` - LLM adapter module (required)
    * `:embedding` - embedding adapter module (required)
    * `:model_context` - `%Mnemosyne.ModelCall.Context{}` for model telemetry

  Returns `{:ok, %{checked: n, merged: n, deleted: n, deleted_ids: [id]}, {backend_mod, new_state}}`.
  Nothing is written when the embedding call fails.
  """
  @spec consolidate(keyword()) :: {:ok, result(), {module(), term()}} | {:error, term()}
  def consolidate(opts) do
    {backend_mod, backend_state} = Keyword.fetch!(opts, :backend)

    with {:ok, tags, bs} <- backend_mod.get_nodes_by_type([:tag], backend_state),
         {:ok, facts, bs} <- backend_mod.get_nodes_by_type([:semantic], bs),
         {:ok, all_meta, bs} <- backend_mod.get_metadata(Enum.map(tags, & &1.id), bs) do
      # Tags stored before `aliases` existed may lack the key.
      tags = Enum.map(tags, &Map.put_new(&1, :aliases, []))
      originals = Map.new(tags, &{&1.id, &1})
      tags = Enum.map(tags, &normalize_tag/1)
      propositions = Map.new(facts, &{&1.id, &1.proposition})

      rewrites =
        tags
        |> Enum.sort_by(& &1.id)
        |> Enum.group_by(&audience(all_meta, &1.id))
        |> Enum.reduce(%{}, fn {_audience, group}, acc ->
          Map.merge(acc, find_merges(group, propositions, opts))
        end)

      loser_ids = rewrites |> Map.keys() |> Enum.sort()
      tags_by_id = Map.new(tags, &{&1.id, &1})

      with {:ok, changed_survivors} <- rebuild_survivors(rewrites, tags_by_id, opts),
           changed = changed_survivors ++ renamed(tags, originals, rewrites, changed_survivors),
           changeset = build_changeset(changed, rewrites, tags_by_id),
           {:ok, bs} <- apply_if_nonempty(changeset, backend_mod, bs),
           {:ok, bs} <- update_if_nonempty(merge_metadata(rewrites, all_meta), backend_mod, bs),
           {:ok, bs} <- backend_mod.delete_nodes(loser_ids, bs),
           {:ok, bs} <- backend_mod.delete_metadata(loser_ids, bs) do
        {:ok,
         %{
           checked: length(tags),
           merged: length(loser_ids),
           deleted: length(loser_ids),
           deleted_ids: loser_ids
         }, {backend_mod, bs}}
      end
    end
  end

  defp audience(all_meta, id), do: all_meta |> Map.get(id, %{}) |> Map.get(:audience) || :repo

  # A label that normalizes to nothing is kept as stored.
  defp normalize_tag(tag) do
    case TagDeduplicator.normalize_label(tag.label) do
      "" ->
        tag

      label ->
        aliases =
          tag.aliases
          |> Enum.map(&TagDeduplicator.normalize_label/1)
          |> Enum.uniq()
          |> Enum.reject(&(&1 in ["", label]))

        %{tag | label: label, aliases: aliases}
    end
  end

  # Tags changed only by `normalize_tag/1`, written back without re-embedding.
  defp renamed(tags, originals, rewrites, changed_survivors) do
    rewritten = MapSet.new(changed_survivors, & &1.id)

    Enum.filter(tags, fn tag ->
      not Map.has_key?(rewrites, tag.id) and not MapSet.member?(rewritten, tag.id) and
        tag != Map.fetch!(originals, tag.id)
    end)
  end

  # Returns `%{loser_id => survivor_id}` for one audience. Tags without any
  # word in their key are left alone: an empty word list would be a subset of
  # every other tag.
  defp find_merges(tags, propositions, opts) do
    entries =
      tags
      |> Enum.map(fn tag ->
        key = match_key(tag.label)
        %{tag: tag, key: key, tokens: String.split(key)}
      end)
      |> Enum.reject(&(&1.tokens == []))

    equal = merge_equal_keys(entries)

    judged =
      entries
      |> Enum.reject(&Map.has_key?(equal, &1.tag.id))
      |> merge_judged(propositions, opts)

    # A key-equal survivor may itself have lost to a fuller label.
    equal
    |> Map.new(fn {loser_id, survivor_id} ->
      {loser_id, Map.get(judged, survivor_id, survivor_id)}
    end)
    |> Map.merge(judged)
  end

  # Short words are left alone so acronyms such as "iOS" and "IO" stay apart.
  # NOTE: Inflex maps "https" to "http" and "nats" to "nat", and "caches" to
  # "cach" (missing "cache"); add an exception list if such cases show up.
  defp match_key(label) do
    label
    |> TagDeduplicator.normalize_label()
    |> String.split()
    |> Enum.map_join(" ", &singularize/1)
  end

  defp singularize(word) do
    if String.length(word) > 3, do: Inflex.singularize(word), else: word
  end

  defp merge_equal_keys(entries) do
    entries
    |> Enum.group_by(& &1.key)
    |> Enum.reduce(%{}, fn {_key, group}, rewrites ->
      [survivor | losers] = Enum.sort_by(group, &survivor_rank/1)
      Enum.reduce(losers, rewrites, &Map.put(&2, &1.tag.id, survivor.tag.id))
    end)
  end

  # Most linked first, then oldest, then smallest id.
  defp survivor_rank(%{tag: tag}) do
    created = if tag.created_at, do: DateTime.to_unix(tag.created_at, :microsecond), else: 0
    {-membership_count(tag), created, tag.id}
  end

  defp membership_count(tag), do: tag |> NodeProtocol.links(:membership) |> MapSet.size()

  # A tag that already won or lost in this run is not judged again, so no
  # chains form inside one run; the next run picks up what is left.
  # NOTE: the candidate scan is quadratic in tags per audience; index tags by
  # token if consolidation gets slow on large repos.
  defp merge_judged(entries, propositions, opts) do
    {rewrites, _winners} =
      Enum.reduce(entries, {%{}, MapSet.new()}, fn entry, {rewrites, winners} = acc ->
        with false <- MapSet.member?(winners, entry.tag.id),
             [_ | _] = candidates <- candidates_for(entry, entries, rewrites),
             {:match, winner} <- judge(entry, candidates, propositions, opts) do
          {Map.put(rewrites, entry.tag.id, winner.tag.id), MapSet.put(winners, winner.tag.id)}
        else
          _ -> acc
        end
      end)

    rewrites
  end

  defp candidates_for(entry, entries, rewrites) do
    entries
    |> Enum.reject(&Map.has_key?(rewrites, &1.tag.id))
    |> Enum.filter(&candidate?(entry.tokens, &1.tokens))
    |> Enum.sort_by(&{-membership_count(&1.tag), &1.tag.id})
    |> Enum.take(@max_candidates)
  end

  defp candidate?(short, long), do: strict_subset?(short, long) or initialism?(short, long)

  defp strict_subset?(short, long), do: length(short) < length(long) and short -- long == []

  # "mcp" against ["model", "context", "protocol"]
  defp initialism?([word], [_, _ | _] = long), do: word == Enum.map_join(long, &String.first/1)
  defp initialism?(_short, _long), do: false

  defp judge(entry, candidates, propositions, opts) do
    config = Keyword.fetch!(opts, :config)

    messages =
      MergeTag.build_messages(%{
        tag: prompt_entry(entry, propositions),
        candidates: Enum.map(candidates, &prompt_entry(&1, propositions)),
        overlay: Config.resolve_overlay(config, :merge_tag)
      })

    with {:ok, %LLM.Response{content: content}} <-
           ModelCall.chat_structured(
             Keyword.get(opts, :model_context),
             Keyword.fetch!(opts, :llm),
             :merge_tag,
             messages,
             MergeTag.schema(),
             Config.llm_opts(config, :merge_tag, [])
           ),
         {:ok, {:match, index}} <- MergeTag.parse_response(content),
         %{} = winner <- Enum.at(candidates, index - 1) do
      {:match, winner}
    else
      {:ok, :none} ->
        :none

      nil ->
        :none

      error ->
        Logger.warning("tag merge decision failed, keeping tags apart: #{inspect(error)}")
        :none
    end
  end

  defp prompt_entry(%{tag: tag}, propositions) do
    facts =
      tag
      |> NodeProtocol.links(:membership)
      |> Enum.flat_map(&List.wrap(Map.get(propositions, &1)))
      |> Enum.take(@facts_per_label)

    %{label: tag.label, facts: facts}
  end

  # Survivors whose aliases changed, re-embedded from label plus aliases.
  defp rebuild_survivors(rewrites, tags_by_id, opts) do
    changed =
      rewrites
      |> Enum.group_by(fn {_loser, survivor} -> survivor end, fn {loser, _survivor} -> loser end)
      |> Enum.sort()
      |> Enum.flat_map(fn {survivor_id, loser_ids} ->
        survivor = Map.fetch!(tags_by_id, survivor_id)
        losers = loser_ids |> Enum.sort() |> Enum.map(&Map.fetch!(tags_by_id, &1))
        aliases = merged_aliases(survivor, losers)
        if aliases == survivor.aliases, do: [], else: [%{survivor | aliases: aliases}]
      end)

    embed(changed, opts)
  end

  defp merged_aliases(survivor, losers) do
    survivor_key = TagDeduplicator.normalize_label(survivor.label)

    (survivor.aliases ++ Enum.flat_map(losers, &[&1.label | &1.aliases]))
    |> Enum.uniq()
    |> Enum.reject(&(TagDeduplicator.normalize_label(&1) == survivor_key))
  end

  defp embed([], _opts), do: {:ok, []}

  defp embed(survivors, opts) do
    texts = Enum.map(survivors, &Enum.join([&1.label | &1.aliases], ", "))

    with {:ok, %Embedding.Response{vectors: vectors}} <-
           ModelCall.embed_batch(
             Keyword.get(opts, :model_context),
             Keyword.fetch!(opts, :embedding),
             :merge_tag,
             texts,
             Config.embedding_opts(Keyword.fetch!(opts, :config))
           ) do
      {:ok, Enum.zip_with(survivors, vectors, &%{&1 | embedding: &2})}
    end
  end

  defp build_changeset(changed_survivors, rewrites, tags_by_id) do
    changeset = Enum.reduce(changed_survivors, Changeset.new(), &Changeset.add_node(&2, &1))

    for {loser_id, survivor_id} <- rewrites,
        {edge_type, linked_ids} <- NodeProtocol.links(Map.fetch!(tags_by_id, loser_id)),
        linked_id <- linked_ids,
        target_id = Map.get(rewrites, linked_id, linked_id),
        target_id != survivor_id,
        reduce: changeset do
      acc -> Changeset.add_link(acc, survivor_id, target_id, edge_type)
    end
  end

  defp merge_metadata(rewrites, all_meta) do
    rewrites
    |> Enum.sort()
    |> Enum.reduce(%{}, fn {loser_id, survivor_id}, acc ->
      case Map.get(all_meta, loser_id) do
        nil ->
          acc

        loser_meta ->
          survivor_meta =
            Map.get(acc, survivor_id) || Map.get(all_meta, survivor_id, NodeMetadata.new())

          Map.put(acc, survivor_id, NodeMetadata.merge(survivor_meta, loser_meta))
      end
    end)
  end

  defp apply_if_nonempty(%Changeset{additions: [], links: []}, _mod, bs), do: {:ok, bs}
  defp apply_if_nonempty(changeset, mod, bs), do: mod.apply_changeset(changeset, bs)

  defp update_if_nonempty(meta, _mod, bs) when map_size(meta) == 0, do: {:ok, bs}
  defp update_if_nonempty(meta, mod, bs), do: mod.update_metadata(meta, bs)
end
