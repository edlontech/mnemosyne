defmodule Mnemosyne.Maintenance.Runner do
  @moduledoc """
  Runs one bounded maintenance batch synchronously through a backend dispatcher.

  The dispatcher receives a `Mnemosyne.MaintenanceBackend` callback name and its
  arguments without the state. It owns the state and returns `{:ok, value}` for
  reads, `:ok` for writes and `{:error, reason}` on failure.

  Items are claimed one at a time, so no lease waits on another item's model
  call. Every claim counts against `:batch_size`, including stale and skipped
  items. A merge commits the evidence item, which carries the dependencies the
  candidates observed. A `:stale` conflict counts as a skip. The runner never
  starts another batch; `remaining?` comes from `work_available?`, not from a
  backlog count.

  Emits `[:mnemosyne, :maintenance, :batch, :start | :stop | :exception]` with
  `repo_id` and `operation` metadata. Stop measurements are `checked`, `merged`,
  `skipped`, `stale`, `failures` and `model_calls`; stop metadata adds `status`.
  The events carry no content and no IDs.

  ## Options

    * `:batch_size` - maximum number of claims, a positive integer (required)
    * `:model_context` - `%Mnemosyne.ModelCall.Context{}` attributing the
      batch and its model calls (required)
    * the `Mnemosyne.Maintenance.Policy` options. All options are also passed
      to the backend's `candidates/3`.
  """

  alias Mnemosyne.Maintenance.Policy
  alias Mnemosyne.Maintenance.Result
  alias Mnemosyne.MaintenanceBackend
  alias Mnemosyne.ModelCall.Context
  alias Mnemosyne.Telemetry

  require Logger

  @operations [:tags, :intents, :semantics]
  @tally %{merged: 0, skipped: 0, stale: 0, deleted: []}

  @type dispatch :: (atom(), list() -> term())

  @doc """
  Examines at most `:batch_size` claims of `operation` and returns the result
  with the IDs deleted by its merges.
  """
  @spec run(MaintenanceBackend.op(), keyword(), dispatch()) ::
          {:ok, {Result.t(), [MaintenanceBackend.id()]}} | {:error, term()}
  def run(operation, opts, dispatch) when operation in @operations and is_function(dispatch, 2) do
    %Context{repo_id: repo_id} = context = Keyword.fetch!(opts, :model_context)
    batch_size = Keyword.fetch!(opts, :batch_size)

    if not (is_integer(batch_size) and batch_size > 0) do
      raise ArgumentError, "batch_size must be a positive integer, got: #{inspect(batch_size)}"
    end

    Telemetry.span([:maintenance, :batch], %{repo_id: repo_id, operation: operation}, fn ->
      counter = :counters.new(1, [])
      opts = Keyword.put(opts, :model_context, %{context | call_counter: counter})
      {reply, tally} = batch(operation, batch_size, opts, dispatch, @tally)

      {status, _} = reply

      measurements = %{
        checked: tally.merged + tally.skipped,
        merged: tally.merged,
        skipped: tally.skipped,
        stale: tally.stale,
        failures: if(status == :error, do: 1, else: 0),
        model_calls: :counters.get(counter, 1)
      }

      {finish(reply, measurements, tally.deleted), measurements, %{status: status}}
    end)
  end

  defp batch(operation, 0, _opts, dispatch, tally),
    do: {dispatch.(:work_available?, [operation]), tally}

  defp batch(operation, allowance, opts, dispatch, tally) do
    case dispatch.(:claim_work, [operation, 1]) do
      {:ok, []} ->
        {dispatch.(:work_available?, [operation]), tally}

      {:ok, [item]} ->
        case examine(item, opts, dispatch) do
          {:error, _} = error ->
            release(item, dispatch)
            {error, tally}

          outcome ->
            batch(operation, allowance - 1, opts, dispatch, count(tally, outcome))
        end

      {:error, _} = error ->
        {error, tally}
    end
  end

  defp examine(item, opts, dispatch) do
    case dispatch.(:candidates, [item, opts]) do
      {:ok, evidence} -> settle(Policy.decide(evidence, opts), evidence.item, dispatch)
      {:error, :stale} -> :stale
      {:error, _} = error -> error
    end
  end

  defp settle({:merge, decision}, item, dispatch),
    do: written(dispatch.(:commit_merge, [item, decision]), {:merged, decision.loser})

  defp settle({:keep, item}, _claimed, dispatch),
    do: written(dispatch.(:complete_work, [item]), :skipped)

  defp settle({:error, _} = error, _claimed, _dispatch), do: error

  defp written(:ok, outcome), do: outcome
  defp written({:error, :stale}, _outcome), do: :stale
  defp written({:error, _} = error, _outcome), do: error

  # The backend delays the retry; a failed release leaves the lease to expire.
  defp release(item, dispatch) do
    case dispatch.(:release_work, [item]) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("could not release #{item.operation} maintenance work: #{inspect(reason)}")
    end
  end

  defp count(tally, {:merged, loser}),
    do: %{tally | merged: tally.merged + 1, deleted: [loser | tally.deleted]}

  defp count(tally, :skipped), do: %{tally | skipped: tally.skipped + 1}

  defp count(tally, :stale), do: %{tally | skipped: tally.skipped + 1, stale: tally.stale + 1}

  defp finish({:ok, remaining?}, measurements, deleted) do
    result = %Result{
      checked: measurements.checked,
      merged: measurements.merged,
      skipped: measurements.skipped,
      remaining?: remaining?
    }

    {:ok, {result, Enum.reverse(deleted)}}
  end

  defp finish({:error, _} = error, _measurements, _deleted), do: error
end
