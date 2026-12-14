defmodule Mnemosyne.GraphBackends.InMemory.Work do
  @moduledoc """
  Local maintenance work for the InMemory backend: subject revisions, the last
  negative digest per subject and pending generations per operation.

  Touching a subject advances its revision, clears its negative digest and
  coalesces it into one pending generation per operation. Completion removes
  that generation only while it and all observed revisions are current.

  Functions are pure; `save/2` persists only the subjects changed since the
  state was loaded or last passed to `saved/1`, one DETS row per subject.
  Leases are never persisted, so a restart returns abandoned claims to the
  pending set. A legacy DETS file is seeded once with every tag, intent and
  semantic node; the work marker then prevents reseeding drained work.

  DETS has no transactions. Graph rows and work rows are written by separate
  calls, so a crash between them can leave work for a deleted subject or a
  graph change without its work. This backend gives no Ecto-style crash
  guarantee.
  """

  alias Mnemosyne.Graph
  alias Mnemosyne.Graph.Node, as: NodeProtocol
  alias Mnemosyne.GraphBackends.Persistence.DETS
  alias Mnemosyne.MaintenanceBackend

  @seeded_types [tag: :tags, intent: :intents, semantic: :semantics]
  @operations Keyword.values(@seeded_types)

  defstruct revisions: %{},
            negatives: %{},
            pending: Map.new(@operations, &{&1, %{}}),
            changed: MapSet.new()

  @type t :: %__MODULE__{
          revisions: %{MaintenanceBackend.id() => pos_integer()},
          negatives: %{MaintenanceBackend.id() => binary()},
          pending: %{MaintenanceBackend.op() => %{MaintenanceBackend.id() => pos_integer()}},
          changed: MapSet.t(MaintenanceBackend.id())
        }

  @doc """
  Loads work from a `Persistence.DETS` handle, or seeds it from `graph` when
  there is no persistence or the file predates work rows.
  """
  @spec load(map() | nil, Graph.t()) :: {:ok, t()} | {:error, term()}
  def load(nil, graph), do: {:ok, saved(seed(graph))}

  def load(persistence, graph) do
    case DETS.load_work(persistence) do
      {:ok, :legacy} ->
        work = seed(graph)

        with :ok <- DETS.seed_work(entries(work, work.changed), persistence),
             do: {:ok, saved(work)}

      {:ok, rows} ->
        {:ok, Enum.reduce(rows, %__MODULE__{}, &put_row/2)}

      {:error, _} = error ->
        error
    end
  end

  @doc "Persists the subjects changed since the last `saved/1`. Without persistence it does nothing."
  @spec save(t(), map() | nil) :: :ok | {:error, term()}
  def save(%__MODULE__{}, nil), do: :ok

  def save(%__MODULE__{changed: changed} = work, persistence) do
    if MapSet.size(changed) == 0 do
      :ok
    else
      {kept, deleted} = Enum.split_with(changed, &Map.has_key?(work.revisions, &1))
      DETS.save_work(entries(work, kept), deleted, persistence)
    end
  end

  @doc "Clears the change set after a successful `save/2`."
  @spec saved(t()) :: t()
  def saved(%__MODULE__{} = work), do: %{work | changed: MapSet.new()}

  @doc "Advances the subject revision and makes it the pending generation for `operation`."
  @spec touch(t(), MaintenanceBackend.op(), MaintenanceBackend.id()) :: t()
  def touch(%__MODULE__{} = work, operation, id)
      when operation in @operations and is_binary(id) do
    revision = Map.get(work.revisions, id, 0) + 1

    %{
      work
      | revisions: Map.put(work.revisions, id, revision),
        negatives: Map.delete(work.negatives, id),
        pending: put_in(work.pending, [operation, id], revision),
        changed: MapSet.put(work.changed, id)
    }
  end

  @doc "Forgets a deleted subject: its revision, negative digest and pending work."
  @spec remove(t(), MaintenanceBackend.id()) :: t()
  def remove(%__MODULE__{} = work, id) do
    if Map.has_key?(work.revisions, id) do
      %{
        work
        | revisions: Map.delete(work.revisions, id),
          negatives: Map.delete(work.negatives, id),
          pending: Map.new(work.pending, fn {op, ids} -> {op, Map.delete(ids, id)} end),
          changed: MapSet.put(work.changed, id)
      }
    else
      work
    end
  end

  @doc """
  Acknowledges the claimed generation and records its negative digest, if any.

  Returns `{:error, :stale}` when the generation was superseded or completed,
  or when an observed dependency revision changed. Lease checks belong to the caller.
  """
  @spec complete(t(), MaintenanceBackend.item()) :: {:ok, t()} | {:error, :stale}
  def complete(%__MODULE__{} = work, %{id: id, operation: operation} = item) do
    if current?(work, item) do
      {:ok,
       %{
         work
         | pending: Map.update!(work.pending, operation, &Map.delete(&1, id)),
           negatives: put_negative(work.negatives, id, item.negative_digest),
           changed: MapSet.put(work.changed, id)
       }}
    else
      {:error, :stale}
    end
  end

  @doc "Counts pending generations per operation, including claimed ones."
  @spec counts(t()) :: MaintenanceBackend.counts()
  def counts(%__MODULE__{pending: pending}) do
    Map.new(pending, fn {op, ids} -> {op, map_size(ids)} end)
  end

  defp seed(graph) do
    for {type, operation} <- @seeded_types,
        node <- Graph.nodes_by_type(graph, type),
        reduce: %__MODULE__{} do
      work -> touch(work, operation, NodeProtocol.id(node))
    end
  end

  defp current?(work, item) do
    get_in(work.pending, [item.operation, item.id]) == item.revision and
      Enum.all?(item.dependencies, fn {id, revision} ->
        Map.get(work.revisions, id, 0) == revision
      end)
  end

  defp entries(work, ids) do
    Enum.map(ids, fn id ->
      pending =
        for {op, generations} <- work.pending, Map.has_key?(generations, id), into: %{} do
          {op, generations[id]}
        end

      {id,
       %{
         revision: Map.fetch!(work.revisions, id),
         negative_digest: Map.get(work.negatives, id),
         pending: pending
       }}
    end)
  end

  defp put_row({id, %{revision: revision, negative_digest: digest, pending: pending}}, work) do
    %{
      work
      | revisions: Map.put(work.revisions, id, revision),
        negatives: put_negative(work.negatives, id, digest),
        pending:
          Enum.reduce(pending, work.pending, fn {op, gen}, acc -> put_in(acc, [op, id], gen) end)
    }
  end

  defp put_negative(negatives, _id, nil), do: negatives

  defp put_negative(negatives, id, digest) when is_binary(digest),
    do: Map.put(negatives, id, digest)
end
