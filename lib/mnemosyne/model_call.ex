defmodule Mnemosyne.ModelCall.Context do
  @moduledoc "Trusted repository attribution for a model call."

  @enforce_keys [:repo_id, :operation]
  defstruct [:repo_id, :operation, :source_id, :call_counter, labels: %{}]

  @type scalar_label :: String.t() | atom() | number() | boolean()

  @type t :: %__MODULE__{
          repo_id: String.t(),
          operation: atom(),
          source_id: String.t() | nil,
          call_counter: :counters.counters_ref() | nil,
          labels: %{optional(String.t() | atom()) => scalar_label()}
        }
end

defmodule Mnemosyne.ModelCall do
  @moduledoc "Emits repository-attributed telemetry around model adapter calls."

  alias Mnemosyne.Embedding
  alias Mnemosyne.LLM
  alias Mnemosyne.ModelCall.Context
  alias Mnemosyne.Telemetry

  @token_keys [
    :input_tokens,
    :output_tokens,
    :cache_creation_input_tokens,
    :cache_read_input_tokens,
    :reasoning_tokens
  ]
  @cost_keys [
    :input_cost,
    :output_cost,
    :cache_read_cost,
    :cache_write_cost,
    :reasoning_cost,
    :total_cost
  ]

  @doc "Invokes an LLM chat call with optional repository-attributed telemetry."
  @spec chat(Context.t() | nil, module(), atom(), [LLM.message()], keyword()) ::
          {:ok, LLM.Response.t()} | {:error, term()}
  def chat(context, adapter, step, messages, opts),
    do: invoke(context, :llm, :chat, adapter, step, opts, fn -> adapter.chat(messages, opts) end)

  @doc "Invokes a structured LLM chat call with optional repository-attributed telemetry."
  @spec chat_structured(Context.t() | nil, module(), atom(), [LLM.message()], term(), keyword()) ::
          {:ok, LLM.Response.t()} | {:error, term()}
  def chat_structured(context, adapter, step, messages, schema, opts),
    do:
      invoke(context, :llm, :chat_structured, adapter, step, opts, fn ->
        adapter.chat_structured(messages, schema, opts)
      end)

  @doc """
  Asks a decision model yes/no `questions` about `state` with optional repository-attributed
  telemetry. The response `content` maps each answered question to its probability of "yes".
  """
  @spec evaluate(
          Context.t() | nil,
          module(),
          atom(),
          String.t() | map() | list(),
          %{String.t() => String.t()},
          keyword()
        ) :: {:ok, LLM.Response.t()} | {:error, term()}
  def evaluate(context, adapter, step, state, questions, opts),
    do:
      invoke(context, :llm, :evaluate, adapter, step, opts, fn ->
        adapter.evaluate(state, questions, opts)
      end)

  @doc """
  Invokes one embedding call with optional repository-attributed telemetry.

  Adds `purpose: :query | :document` to the adapter opts (see `embed_purpose/1`)
  so adapters for asymmetric models can embed queries and documents differently.
  """
  @spec embed(Context.t() | nil, module(), atom(), String.t(), keyword()) ::
          {:ok, Embedding.Response.t()} | {:error, term()}
  def embed(context, adapter, step, text, opts) do
    opts = Keyword.put_new(opts, :purpose, embed_purpose(step))
    invoke(context, :embedding, :embed, adapter, step, opts, fn -> adapter.embed(text, opts) end)
  end

  @doc "Invokes a batched embedding call with optional repository-attributed telemetry."
  @spec embed_batch(Context.t() | nil, module(), atom(), [String.t()], keyword()) ::
          {:ok, Embedding.Response.t()} | {:error, term()}
  def embed_batch(context, adapter, step, texts, opts) do
    opts = Keyword.put_new(opts, :purpose, embed_purpose(step))

    invoke(context, :embedding, :embed_batch, adapter, step, opts, fn ->
      adapter.embed_batch(texts, opts)
    end)
  end

  @query_steps [:retrieval, :retrieval_focus, :get_refined_query]

  @doc "Returns `:query` for retrieval-time embedding steps and `:document` for everything else."
  @spec embed_purpose(atom()) :: :query | :document
  def embed_purpose(step) when step in @query_steps, do: :query
  def embed_purpose(_step), do: :document

  defp invoke(nil, _kind, _callback, _adapter, _step, _opts, fun), do: fun.()

  defp invoke(%Context{} = context, kind, callback, adapter, step, opts, fun) do
    metadata = %{
      repo_id: context.repo_id,
      labels: context.labels,
      operation: context.operation,
      source_id: context.source_id,
      kind: kind,
      callback: callback,
      adapter: adapter,
      step: step,
      requested_model: Keyword.get(opts, :model)
    }

    if context.call_counter, do: :counters.add(context.call_counter, 1, 1)

    Telemetry.span([:model, :call], metadata, fn ->
      result = fun.()
      {measurements, terminal_metadata} = terminal_fields(result, metadata.requested_model)
      {result, measurements, terminal_metadata}
    end)
  end

  defp terminal_fields({:ok, response}, requested_model) when is_map(response) do
    usage = Map.get(response, :usage)
    response_model = Map.get(response, :model) || requested_model

    metadata = %{status: :ok, response_model: response_model}

    metadata =
      case usage do
        %{currency: currency} when is_binary(currency) -> Map.put(metadata, :currency, currency)
        _ -> metadata
      end

    {usage_measurements(usage), metadata}
  end

  defp terminal_fields({:error, _reason}, requested_model) do
    {%{}, %{status: :error, response_model: requested_model}}
  end

  defp terminal_fields(_result, requested_model) do
    {%{}, %{status: :ok, response_model: requested_model}}
  end

  defp usage_measurements(usage) when is_map(usage) do
    usage
    |> Map.take(@token_keys ++ @cost_keys)
    |> Map.filter(&valid_measurement?/1)
  end

  defp usage_measurements(_usage), do: %{}

  defp valid_measurement?({key, value}) when key in @token_keys,
    do: is_integer(value) and value >= 0

  defp valid_measurement?({key, value}) when key in @cost_keys, do: is_number(value)
end
