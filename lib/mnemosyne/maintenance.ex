defmodule Mnemosyne.Maintenance do
  @moduledoc """
  Synchronous, application-scheduled graph maintenance. Each consolidation call
  runs one batch. `remaining?` means more work can be claimed now; `pending/2`
  also counts leased and delayed work. Unsupported backends return an error
  rather than scanning the graph.

  All operations accept `:supervisor` and require `:authorization` (trusted
  repo membership) on protected repos. `:batch_size` must be an integer from
  1 to 1,000. Only semantic consolidation accepts `:threshold`, from 0 to 1.
  """

  alias Mnemosyne.Errors.Framework.NotFoundError
  alias Mnemosyne.Maintenance.Result
  alias Mnemosyne.Maintenance.Runner
  alias Mnemosyne.MaintenanceBackend
  alias Mnemosyne.Pipeline.SemanticConsolidator

  @doc "Examines one batch of pending tags (default 50)."
  @spec consolidate_tags(String.t(), keyword()) :: {:ok, Result.t()} | {:error, term()}
  def consolidate_tags(repo_id, opts \\ []), do: consolidate(repo_id, :tags, opts)

  @doc "Examines one batch of pending intents (default 50)."
  @spec consolidate_intents(String.t(), keyword()) :: {:ok, Result.t()} | {:error, term()}
  def consolidate_intents(repo_id, opts \\ []), do: consolidate(repo_id, :intents, opts)

  @doc "Examines one batch of pending semantics (default 25, similarity `:threshold` 0.7)."
  @spec consolidate_semantics(String.t(), keyword()) :: {:ok, Result.t()} | {:error, term()}
  def consolidate_semantics(repo_id, opts \\ []), do: consolidate(repo_id, :semantics, opts)

  @doc "Counts outstanding maintenance items by operation."
  @spec pending(String.t(), keyword()) :: {:ok, MaintenanceBackend.counts()} | {:error, term()}
  def pending(repo_id, opts \\ []), do: request(repo_id, :pending, opts)

  defp consolidate(repo_id, op, opts) do
    with {:ok, {result, _deleted_ids}} <- request(repo_id, op, opts), do: {:ok, result}
  end

  defp request(repo_id, op, opts) do
    with true <- Keyword.keyword?(opts),
         sup = Keyword.get(opts, :supervisor, Mnemosyne.Supervisor),
         true <- is_atom(sup) and sup not in [nil, true, false],
         registry when is_pid(registry) <-
           Process.whereis(Mnemosyne.Supervisor.repo_registry_name(sup)),
         {:ok, pid} <- Mnemosyne.lookup_repo(repo_id, opts) do
      case GenServer.call(pid, {:maintenance_batch, op, opts}, :infinity) do
        {:caller, execute} -> execute.()
        reply -> reply
      end
    else
      nil -> {:error, NotFoundError.exception(resource: :repo, id: repo_id)}
      false -> {:error, :invalid_options}
      {:error, _} = error -> error
    end
  end

  @doc false
  @spec options(MaintenanceBackend.op() | :pending, keyword()) ::
          {:ok, keyword()} | {:error, :invalid_options}
  def options(op, opts) do
    with true <- Keyword.keyword?(opts),
         {:ok, parsed} <- Keyword.validate(opts, [:authorization, :supervisor] ++ defaults(op)),
         size = Keyword.get(parsed, :batch_size, 1),
         true <- is_integer(size) and size in 1..1_000,
         threshold = Keyword.get(parsed, :threshold, 0),
         true <- is_number(threshold) and threshold >= 0 and threshold <= 1 do
      {:ok, Keyword.take(parsed, [:batch_size, :threshold])}
    else
      _ -> {:error, :invalid_options}
    end
  end

  defp defaults(:pending), do: []

  defp defaults(:semantics),
    do: [batch_size: 25, threshold: SemanticConsolidator.default_threshold()]

  defp defaults(op) when op in [:tags, :intents], do: [batch_size: 50]

  @doc false
  @spec run_batch(MaintenanceBackend.op(), keyword(), map()) ::
          {:ok, {Result.t(), [String.t()]}} | {:error, term()}
  def run_batch(op, opts, context) do
    with {:ok, opts} <- options(op, opts) do
      trusted = Map.take(context, [:config, :embedding, :llm, :model_context])
      Runner.run(op, Keyword.merge(opts, Map.to_list(trusted)), context.dispatch)
    end
  end
end
