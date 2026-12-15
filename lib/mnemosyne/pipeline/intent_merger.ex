defmodule Mnemosyne.Pipeline.IntentMerger do
  @moduledoc """
  Building blocks for merging similar intents, used by
  `Mnemosyne.Maintenance.Policy`. Writes never merge intents; similar intents
  are kept until `Mnemosyne.Maintenance.consolidate_intents/2` runs.

  Matching uses raw cosine similarity between intent embeddings, so the
  configured thresholds are independent of value-function metadata factors:

  - Below the merge threshold: both intents are kept
  - Between the merge and identity thresholds: the model merges the
    descriptions and the result is re-embedded
  - At or above the identity threshold: the existing intent is reused
  """

  alias Mnemosyne.Config
  alias Mnemosyne.ModelCall
  alias Mnemosyne.Pipeline.Prompts.MergeIntent, as: MergePrompt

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
end
