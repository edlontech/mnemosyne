defmodule Mnemosyne.GraphBackends.InMemory.DecayIndex do
  @moduledoc false

  alias Mnemosyne.DecayPolicy
  alias Mnemosyne.Graph
  alias Mnemosyne.Graph.Node, as: NodeProtocol

  @typedoc """
  Per node type: the policy its deadlines were computed for, `{deadline, id}`
  pairs ordered earliest first, and each indexed ID's deadline.
  """
  @type t :: %{
          atom() => %{
            policy: DecayPolicy.t(),
            queue: :gb_sets.set({integer(), String.t()}),
            deadlines: %{String.t() => integer()}
          }
        }

  @doc "Builds every policy type whose index is missing or was built for another policy."
  @spec ensure(t(), %{atom() => DecayPolicy.t()}, Graph.t(), map()) :: t()
  def ensure(index, policies, graph, metadata) do
    Enum.reduce(policies, index, fn {type, policy}, acc ->
      case acc do
        %{^type => %{policy: ^policy}} ->
          acc

        _ ->
          ids = Map.get(graph.by_type, type, MapSet.new())
          Map.put(acc, type, build(policy, ids, metadata))
      end
    end)
  end

  @doc """
  Recomputes the deadlines of `ids` from the current graph and metadata.
  IDs missing from the graph or of an unindexed type are dropped.
  """
  @spec refresh(t(), [String.t()], Graph.t(), map()) :: t()
  def refresh(index, _ids, _graph, _metadata) when map_size(index) == 0, do: index

  def refresh(index, ids, graph, metadata) do
    Enum.reduce(ids, index, fn id, acc ->
      acc = Map.new(acc, fn {type, entry} -> {type, delete(entry, id)} end)
      node = Graph.get_node(graph, id)
      type = node && NodeProtocol.node_type(node)

      case acc do
        %{^type => entry} -> Map.put(acc, type, insert(entry, id, Map.get(metadata, id)))
        _ -> acc
      end
    end)
  end

  @doc "Seeks strictly past the cursor, yielding due deadline and ID pairs."
  @spec due(t(), atom(), integer(), tuple() | nil) :: Enumerable.t({integer(), String.t()})
  def due(index, type, now_us, position) do
    queue = Map.fetch!(index, type).queue

    iterator =
      if position, do: :gb_sets.iterator_from(position, queue), else: :gb_sets.iterator(queue)

    iterator
    |> Stream.unfold(fn iterator ->
      case :gb_sets.next(iterator) do
        {{deadline, _} = key, next} when deadline <= now_us -> {key, next}
        _ -> nil
      end
    end)
    |> Stream.drop_while(&(&1 == position))
  end

  defp build(policy, ids, metadata) do
    deadlines = Map.new(ids, &{&1, DecayPolicy.deadline(Map.get(metadata, &1), policy)})
    queue = deadlines |> Enum.map(fn {id, deadline} -> {deadline, id} end) |> :gb_sets.from_list()
    %{policy: policy, queue: queue, deadlines: deadlines}
  end

  defp insert(entry, id, meta) do
    deadline = DecayPolicy.deadline(meta, entry.policy)

    %{
      entry
      | queue: :gb_sets.add({deadline, id}, entry.queue),
        deadlines: Map.put(entry.deadlines, id, deadline)
    }
  end

  defp delete(entry, id) do
    case Map.pop(entry.deadlines, id) do
      {nil, _} ->
        entry

      {deadline, deadlines} ->
        %{entry | queue: :gb_sets.delete({deadline, id}, entry.queue), deadlines: deadlines}
    end
  end
end
