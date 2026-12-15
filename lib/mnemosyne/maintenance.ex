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
    with {:ok, pid} <- locate(repo_id, opts) do
      case GenServer.call(pid, {:maintenance_batch, op, opts}, :infinity) do
        {:caller, execute} -> execute.()
        reply -> reply
      end
    end
  end

  # A supervisor that is not running has no repos, rather than crashing the lookup.
  defp locate(repo_id, opts) do
    with {:ok, sup} <- supervisor(opts) do
      if Process.whereis(Mnemosyne.Supervisor.repo_registry_name(sup)),
        do: Mnemosyne.lookup_repo(repo_id, opts),
        else: {:error, NotFoundError.exception(resource: :repo, id: repo_id)}
    end
  end

  defp supervisor(opts) do
    with true <- Keyword.keyword?(opts),
         sup when is_atom(sup) and sup not in [nil, true, false] <-
           Keyword.get(opts, :supervisor, Mnemosyne.Supervisor) do
      {:ok, sup}
    else
      _ -> {:error, :invalid_options}
    end
  end

  @doc false
  @spec options(MaintenanceBackend.op() | :pending, keyword()) ::
          {:ok, keyword()} | {:error, :invalid_options}
  def options(op, opts) do
    with true <- Keyword.keyword?(opts),
         {:ok, parsed} <- Keyword.validate(opts, [:authorization, :supervisor] ++ defaults(op)),
         settings = Keyword.take(parsed, [:batch_size, :threshold]),
         true <- Enum.all?(settings, &valid?/1) do
      {:ok, settings}
    else
      _ -> {:error, :invalid_options}
    end
  end

  defp valid?({:batch_size, size}), do: size in 1..1_000

  defp valid?({:threshold, threshold}),
    do: is_number(threshold) and threshold >= 0 and threshold <= 1

  defp defaults(:pending), do: []

  defp defaults(:semantics),
    do: [batch_size: 25, threshold: SemanticConsolidator.default_threshold()]

  defp defaults(op) when op in [:tags, :intents], do: [batch_size: 50]
end
