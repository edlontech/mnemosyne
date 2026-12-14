defmodule Mnemosyne.Pipeline.IntentMerger do
  @moduledoc """
  Deduplicates intent nodes in a changeset against both the existing
  graph and other intents within the same batch.

  Matching uses raw cosine similarity between intent embeddings, both
  against stored intents and within the batch, so the configured
  thresholds are independent of value-function metadata factors.

  Applies three strategies based on cosine similarity thresholds:
  - Below merge threshold: keep the new intent as-is
  - Between merge and identity thresholds: LLM-merge descriptions, re-embed
  - Above identity threshold: drop duplicate, rewrite links to existing intent
  """

  require Logger

  alias Mnemosyne.Config
  alias Mnemosyne.Graph.Changeset
  alias Mnemosyne.Graph.Node.Intent
  alias Mnemosyne.Graph.Similarity
  alias Mnemosyne.ModelCall
  alias Mnemosyne.NodeMetadata
  alias Mnemosyne.Pipeline.Prompts.MergeIntent, as: MergePrompt

  @doc """
  Merges intent nodes in the changeset, deduplicating against graph and batch.

  ## Options

  - `:backend` - `{module, state}` tuple for the graph backend
  - `:llm` - LLM adapter module
  - `:embedding` - embedding adapter module
  - `:config` - `%Config{}` with threshold settings
  - `:llm_opts` - additional options passed to the LLM adapter
  - `:embedding_opts` - additional options passed to the embedding adapter
  """
  @spec merge(Changeset.t(), keyword()) :: {:ok, Changeset.t()} | {:error, term()}
  def merge(%Changeset{} = changeset, opts) do
    {intents, other_nodes} = Enum.split_with(changeset.additions, &match?(%Intent{}, &1))

    if intents == [] do
      {:ok, changeset}
    else
      repo_id = Keyword.get(opts, :repo_id)

      result =
        Mnemosyne.Telemetry.span(
          [:intent_merger, :merge],
          %{repo_id: repo_id, intent_count: length(intents)},
          fn ->
            {backend_mod, backend_state} = Keyword.fetch!(opts, :backend)
            config = Keyword.fetch!(opts, :config)

            process_intents(
              intents,
              backend_mod,
              backend_state,
              opts,
              config,
              changeset.metadata
            )
          end
        )

      case result do
        {:ok, {merged_intents, link_rewrites, updated_metadata}} ->
          rewritten_links = rewrite_links(changeset.links, link_rewrites)

          {:ok,
           %Changeset{
             changeset
             | additions: other_nodes ++ merged_intents,
               links: rewritten_links,
               metadata: updated_metadata
           }}

        {:error, _reason} = error ->
          error
      end
    end
  end

  defp process_intents(intents, backend_mod, backend_state, opts, config, metadata) do
    Enum.reduce_while(intents, {:ok, {[], %{}, %{}, metadata}}, fn intent, {:ok, acc} ->
      {acc_intents, acc_rewrites, seen, acc_meta} = acc

      with {:ok, graph_match} <- find_graph_match(intent, backend_mod, backend_state),
           batch_match = find_batch_match(intent, seen),
           strategy = classify_match(pick_best_match(graph_match, batch_match), config),
           {:ok, acc_meta} <- load_match_metadata(strategy, acc_meta, backend_mod, backend_state) do
        result =
          apply_strategy(
            strategy,
            intent,
            {acc_intents, acc_rewrites, seen, acc_meta},
            opts
          )

        {:cont, {:ok, result}}
      else
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, {final_intents, rewrites, _seen, updated_metadata}} ->
        result = {:ok, {Enum.reverse(final_intents), rewrites, updated_metadata}}
        {result, %{merged: length(final_intents), rewrites: map_size(rewrites)}}

      {:error, _reason} = error ->
        {error, %{merged: 0, rewrites: 0}}
    end
  end

  defp apply_strategy(
         :no_match,
         intent,
         {acc_intents, acc_rewrites, seen, meta},
         _opts
       ) do
    {[intent | acc_intents], acc_rewrites, Map.put(seen, intent.id, intent), meta}
  end

  defp apply_strategy(
         {:identity, existing},
         intent,
         {acc_intents, acc_rewrites, seen, meta},
         _opts
       ) do
    updated_meta = propagate_reward(meta, intent.id, existing.id)
    {acc_intents, Map.put(acc_rewrites, intent.id, existing.id), seen, updated_meta}
  end

  defp apply_strategy(
         {:merge, existing},
         intent,
         {acc_intents, acc_rewrites, seen, meta},
         opts
       ) do
    case llm_merge(intent, existing, opts) do
      {:ok, merged} ->
        updated_meta = propagate_reward(meta, intent.id, merged.id)
        seen = Map.put(seen, merged.id, merged)
        rewrites = Map.put(acc_rewrites, intent.id, merged.id)
        {replace_or_add(acc_intents, merged), rewrites, seen, updated_meta}

      :error ->
        updated_meta = propagate_reward(meta, intent.id, existing.id)
        {acc_intents, Map.put(acc_rewrites, intent.id, existing.id), seen, updated_meta}
    end
  end

  defp load_match_metadata(:no_match, metadata, _mod, _state), do: {:ok, metadata}

  defp load_match_metadata({_strategy, existing}, metadata, mod, state) do
    if Map.has_key?(metadata, existing.id) do
      {:ok, metadata}
    else
      with {:ok, stored_metadata, _state} <- mod.get_metadata([existing.id], state) do
        {:ok, Map.merge(stored_metadata, metadata)}
      end
    end
  end

  defp propagate_reward(metadata, source_id, target_id) do
    case Map.get(metadata, source_id) do
      %NodeMetadata{cumulative_reward: reward, reward_count: rc} = source_meta ->
        target_meta = Map.get(metadata, target_id, NodeMetadata.new())

        target_meta =
          if rc > 0, do: NodeMetadata.update_reward(target_meta, reward), else: target_meta

        updated_target = NodeMetadata.merge_custom(target_meta, source_meta)

        metadata
        |> Map.delete(source_id)
        |> Map.put(target_id, updated_target)

      _ ->
        Map.delete(metadata, source_id)
    end
  end

  defp find_graph_match(intent, backend_mod, backend_state) do
    case backend_mod.get_nodes_by_type([:intent], backend_state) do
      {:ok, stored, _state} -> {:ok, most_similar(intent, stored)}
      {:error, _reason} = error -> error
    end
  end

  defp find_batch_match(intent, seen), do: most_similar(intent, Map.values(seen))

  defp most_similar(_intent, []), do: nil

  defp most_similar(intent, candidates) do
    candidates
    |> Enum.filter(&(&1.embedding != nil))
    |> Enum.map(&{&1, Similarity.cosine_similarity(intent.embedding, &1.embedding)})
    |> Enum.filter(fn {_node, score} -> is_float(score) end)
    |> Enum.max_by(&elem(&1, 1), fn -> nil end)
  end

  defp pick_best_match(nil, nil), do: nil
  defp pick_best_match(match, nil), do: match
  defp pick_best_match(nil, match), do: match

  defp pick_best_match({_n1, s1} = m1, {_n2, s2} = m2) do
    if s1 >= s2, do: m1, else: m2
  end

  defp classify_match(nil, _config), do: :no_match

  defp classify_match({node, score}, config) do
    case classify(score, config) do
      :no_match -> :no_match
      strategy -> {strategy, node}
    end
  end

  @doc """
  Classifies a raw cosine `score` against the configured thresholds:
  `:identity` reuses the existing intent, `:merge` asks the model to
  synthesize both descriptions.
  """
  @spec classify(float(), Config.t()) :: :identity | :merge | :no_match
  def classify(score, config) do
    cond do
      score >= config.intent_identity_threshold -> :identity
      score >= config.intent_merge_threshold -> :merge
      true -> :no_match
    end
  end

  defp llm_merge(new_intent, %Intent{} = existing, opts) do
    case synthesize(existing.description, new_intent.description, opts) do
      {:ok, description, embedding} ->
        {:ok, %Intent{existing | description: description, embedding: embedding}}

      error ->
        Logger.warning("intent merge failed, keeping new intent: #{inspect(error)}")
        :error
    end
  end

  @doc """
  Asks the model to merge the `existing` and `new` intent descriptions and
  embeds the result.

  Returns `{:ok, description, embedding}` or `{:error, reason}` when a model
  or embedding call fails or its answer is malformed.
  """
  @spec synthesize(String.t(), String.t(), keyword()) ::
          {:ok, String.t(), [float()]} | {:error, term()}
  def synthesize(existing, new, opts) do
    llm = Keyword.fetch!(opts, :llm)
    embedding = Keyword.fetch!(opts, :embedding)
    config = Keyword.fetch!(opts, :config)
    model_context = Keyword.get(opts, :model_context)

    messages =
      MergePrompt.build_messages(%{
        existing_intent: existing,
        new_intent: new,
        overlay: Config.resolve_overlay(config, :merge_intent)
      })

    llm_opts = Config.llm_opts(config, :merge_intent, Keyword.get(opts, :llm_opts, []))
    embedding_opts = Config.embedding_opts(config) ++ Keyword.get(opts, :embedding_opts, [])

    with {:ok, %{content: content}} <-
           ModelCall.chat_structured(
             model_context,
             llm,
             :merge_intent,
             messages,
             MergePrompt.schema(),
             llm_opts
           ),
         {:ok, merged_desc} <- MergePrompt.parse_response(content),
         {:ok, %{vectors: [new_embedding]}} <-
           ModelCall.embed_batch(
             model_context,
             embedding,
             :merge_intent,
             [merged_desc],
             embedding_opts
           ) do
      {:ok, merged_desc, new_embedding}
    else
      {:error, _reason} = error -> error
      {:ok, %{vectors: _}} -> {:error, :invalid_embedding_response}
    end
  end

  defp replace_or_add(intents, merged) do
    if Enum.any?(intents, &(&1.id == merged.id)) do
      Enum.map(intents, fn
        %Intent{id: id} when id == merged.id -> merged
        other -> other
      end)
    else
      [merged | intents]
    end
  end

  defp rewrite_links(links, rewrites) when map_size(rewrites) == 0, do: links

  defp rewrite_links(links, rewrites) do
    Enum.map(links, fn {from, to, type} ->
      {Map.get(rewrites, from, from), Map.get(rewrites, to, to), type}
    end)
  end
end
