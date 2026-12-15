defmodule Mnemosyne.Pipeline.Decay do
  @moduledoc """
  Maintenance module that prunes low-utility nodes from the knowledge graph.

  Scores candidates of specified types using a relevance-free decay formula
  (recency * frequency * reward) and deletes those scoring below a threshold.
  After deletion, cleans up orphaned Tags and Intents that have no remaining
  children.
  """

  alias Mnemosyne.DecayPolicy
  alias Mnemosyne.Graph.Node, as: NodeProtocol
  alias Mnemosyne.Graph.Node.Helpers, as: NodeHelpers

  alias Mnemosyne.Pipeline.DecayCursor

  @type summary :: %{
          checked: non_neg_integer(),
          deleted: non_neg_integer(),
          deleted_ids: [String.t()],
          cursor: String.t() | nil,
          more?: boolean()
        }

  @default_threshold 0.1
  @default_types [:semantic, :procedural]

  @doc """
  Runs one indexed batch, or a full pass on legacy backends.

  ## Options

    * `:backend` - `{module, state}` tuple (required)
    * `:config` - `%Mnemosyne.Config{}` (required)
    * `:batch_size` - indexed candidate limit (default 500)
    * `:cursor` - resume after the last processed key at the original cutoff
    * `:threshold` - minimum score to survive (default `#{@default_threshold}`)
    * `:node_types` - list of node type atoms (default `#{inspect(@default_types)}`)

  Returns `{:ok, summary, {backend_mod, new_state}}`. Indexed summaries
  include `more?` to signal that the caller should schedule another batch.
  """
  @spec decay(keyword()) :: {:ok, summary(), {module(), term()}} | {:error, term()}
  def decay(opts) do
    {backend_mod, backend_state} = Keyword.fetch!(opts, :backend)
    config = Keyword.fetch!(opts, :config)
    threshold = Keyword.get(opts, :threshold, @default_threshold)
    node_types = Keyword.get(opts, :node_types, @default_types)
    policies = Map.new(node_types, &{&1, DecayPolicy.resolve(config, &1, threshold)})
    batch_size = Keyword.get(opts, :batch_size, 500)
    cursor = Keyword.get(opts, :cursor)

    cond do
      not is_integer(batch_size) or batch_size < 1 ->
        {:error, :invalid_batch_size}

      not is_number(threshold) ->
        {:error, :invalid_threshold}

      Code.ensure_loaded?(backend_mod) and function_exported?(backend_mod, :decay_batch, 2) ->
        scope = {backend_mod, Keyword.get(opts, :repo_id), policies}

        with {:ok, cutoff, position} <- DecayCursor.decode(cursor, scope),
             request = %{
               policies: policies,
               batch_size: batch_size,
               now: cutoff,
               position: position
             },
             {:ok, stats, bs} <- backend_mod.decay_batch(request, backend_state) do
          {key, stats} = Map.pop(stats, :next_key)
          token = DecayCursor.encode(key, cutoff, scope)
          {:ok, Map.merge(stats, %{cursor: token, more?: not is_nil(token)}), {backend_mod, bs}}
        end

      not is_nil(cursor) ->
        {:error, :invalid_cursor}

      true ->
        scan(backend_mod, backend_state, policies, DateTime.utc_now())
    end
  end

  defp scan(backend_mod, backend_state, policies, now) do
    node_types = Map.keys(policies)

    with {:ok, nodes, bs} <- backend_mod.get_nodes_by_type(node_types, backend_state),
         node_ids = Enum.map(nodes, &NodeProtocol.id/1),
         {:ok, all_meta, bs} <- backend_mod.get_metadata(node_ids, bs) do
      to_delete =
        nodes
        |> Enum.filter(fn node ->
          id = NodeProtocol.id(node)
          type = NodeProtocol.node_type(node)
          meta = Map.get(all_meta, id)
          DecayPolicy.expired?(meta, Map.fetch!(policies, type), now)
        end)
        |> Enum.map(&NodeProtocol.id/1)

      with {:ok, bs} <- backend_mod.delete_nodes(to_delete, bs),
           {:ok, bs} <- backend_mod.delete_metadata(to_delete, bs),
           {:ok, orphan_ids, bs} <- prune_orphaned_routing_nodes(backend_mod, bs) do
        all_deleted = to_delete ++ orphan_ids

        {:ok,
         %{
           deleted: length(all_deleted),
           checked: length(nodes),
           deleted_ids: all_deleted,
           cursor: nil,
           more?: false
         }, {backend_mod, bs}}
      end
    end
  end

  @doc "Deletes Tags and Intents that have no remaining links, returning their IDs."
  @spec prune_orphaned_routing_nodes(module(), term()) ::
          {:ok, [String.t()], term()} | {:error, term()}
  def prune_orphaned_routing_nodes(backend_mod, bs) do
    with {:ok, routing_nodes, bs} <- backend_mod.get_nodes_by_type([:tag, :intent], bs) do
      delete_orphans(routing_nodes, backend_mod, bs)
    end
  end

  @doc """
  Like `prune_orphaned_routing_nodes/2`, but only checks the nodes in
  `candidate_ids`, so the cost follows the candidates instead of the repo size.
  """
  @spec prune_orphaned_routing_nodes(module(), term(), [String.t()]) ::
          {:ok, [String.t()], term()} | {:error, term()}
  def prune_orphaned_routing_nodes(backend_mod, bs, candidate_ids) do
    {:ok, nodes, bs} = backend_mod.get_linked_nodes(candidate_ids, nil, bs)
    routing_nodes = Enum.filter(nodes, &(NodeProtocol.node_type(&1) in [:tag, :intent]))
    delete_orphans(routing_nodes, backend_mod, bs)
  end

  defp delete_orphans(routing_nodes, backend_mod, bs) do
    orphans =
      routing_nodes
      |> Enum.filter(&(NodeHelpers.all_linked_ids(&1) |> MapSet.size() == 0))
      |> Enum.map(&NodeProtocol.id/1)

    with {:ok, bs} <- backend_mod.delete_nodes(orphans, bs),
         {:ok, bs} <- backend_mod.delete_metadata(orphans, bs) do
      {:ok, orphans, bs}
    end
  end
end
