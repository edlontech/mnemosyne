defmodule Mnemosyne.GraphBackends.Persistence.DETS do
  @moduledoc """
  DETS-backed persistence for the InMemory graph backend.

  Stores nodes as `{node_id, node_struct}` records. Secondary indexes
  are rebuilt on load via `Graph.put_node/2`. Ingestion records are kept
  separately as `{{:ingestion, source_id}, record}` rows. Maintenance work is
  kept as `{{:work, subject_id}, entry}` rows plus a `{:work_version, version}`
  marker, and never loaded as graph nodes.

  DETS has no transactions. Each call writes its rows and then synchronizes,
  so a crash between two calls can persist one without the other.
  """

  alias Mnemosyne.Graph
  alias Mnemosyne.Graph.Node, as: NodeProtocol
  alias Mnemosyne.Graph.Node.Tag

  @default_path "mnemosyne.dets"
  @work_version 1

  @doc "Opens the DETS file at the configured path, returning a handle map."
  @spec init(keyword()) :: {:ok, map()} | {:error, term()}
  def init(opts) do
    path = opts |> Keyword.get(:path, @default_path) |> String.to_charlist()

    case :dets.open_file(path, type: :set, auto_save: 60_000) do
      {:ok, ref} -> {:ok, %{ref: ref, path: path}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Reads all records from DETS and rebuilds a graph, metadata map, and ingestion map.

  Node records are stored as `{id, node}` tuples, metadata records as
  `{{:meta, id}, metadata}` tuples, and ingestion records as
  `{{:ingestion, source_id}, record}` tuples.
  """
  @spec load(map()) :: {:ok, Graph.t(), map(), map()} | {:error, term()}
  def load(%{ref: ref}) do
    {graph, metadata, ingestions} =
      :dets.foldl(
        fn
          {{:meta, id}, meta}, {g, m, i} ->
            {g, Map.put(m, id, Map.put_new(meta, :custom, %{})), i}

          {{:ingestion, source_id}, record}, {g, m, i} ->
            {g, m, Map.put(i, source_id, record)}

          {{:work, _id}, _entry}, acc ->
            acc

          {:work_version, _version}, acc ->
            acc

          {_id, %Tag{} = tag}, {g, m, i} ->
            {Graph.put_node(g, Map.put_new(tag, :aliases, [])), m, i}

          {_id, node}, {g, m, i} ->
            {Graph.put_node(g, node), m, i}
        end,
        {Graph.new(), %{}, %{}},
        ref
      )

    {:ok, graph, metadata, ingestions}
  rescue
    e -> {:error, e}
  end

  @doc "Persists changeset additions and links to DETS."
  @spec save(Mnemosyne.Graph.Changeset.t(), map()) :: :ok | {:error, term()}
  def save(changeset, %{ref: ref}) do
    with :ok <- insert_nodes(changeset.additions, ref),
         :ok <- persist_links(changeset.links, ref) do
      :dets.sync(ref)
    end
  end

  @doc """
  Persists a new ingestion with its graph and metadata changes.

  The ingestion row is written last as the commit marker and the table is then
  synchronized. DETS has no transactions, so a write failure before the marker
  may leave partial graph or metadata rows for a later load.
  """
  @spec commit_ingestion(
          Mnemosyne.GraphBackend.ingestion_record(),
          Mnemosyne.Graph.Changeset.t(),
          map()
        ) :: :ok | {:error, term()}
  def commit_ingestion(record, changeset, %{ref: ref}) do
    with :ok <- insert_nodes(changeset.additions, ref),
         :ok <- persist_links(changeset.links, ref),
         :ok <- insert_metadata(changeset.metadata, ref),
         :ok <- :dets.insert(ref, {{:ingestion, record.source_id}, record}) do
      :dets.sync(ref)
    end
  rescue
    exception -> {:error, exception}
  catch
    :exit, reason -> {:error, reason}
  end

  @doc """
  Removes nodes by ID from DETS and strips any back-references to those IDs
  from every surviving node's link sets. Without the strip pass, surviving
  rows retain dangling references that re-materialize on reload.
  """
  @spec delete([String.t()], map()) :: :ok | {:error, term()}
  def delete([], _state), do: :ok

  def delete(node_ids, %{ref: ref}) do
    dead = MapSet.new(node_ids)

    with :ok <- strip_dead_refs(ref, dead),
         :ok <- delete_keys(node_ids, ref) do
      :dets.sync(ref)
    end
  end

  @doc "Removes the `{:ingestion, source_id}` record from DETS."
  @spec delete_ingestion(String.t(), map()) :: :ok | {:error, term()}
  def delete_ingestion(source_id, %{ref: ref}) do
    with :ok <- :dets.delete(ref, {:ingestion, source_id}), do: :dets.sync(ref)
  end

  @doc "Persists metadata entries as `{{:meta, id}, metadata}` records."
  @spec save_metadata(%{String.t() => struct()}, map()) :: :ok | {:error, term()}
  def save_metadata(entries, %{ref: ref}) do
    with :ok <- insert_metadata(entries, ref), do: :dets.sync(ref)
  end

  @doc "Removes metadata entries by node ID from DETS."
  @spec delete_metadata([String.t()], map()) :: :ok | {:error, term()}
  def delete_metadata(node_ids, %{ref: ref}) do
    with :ok <- delete_keys(Enum.map(node_ids, &{:meta, &1}), ref), do: :dets.sync(ref)
  end

  @doc """
  Reads maintenance work rows as `{subject_id, entry}` pairs.

  Returns `{:ok, :legacy}` when the file has no work marker yet, so the caller
  must seed work from the graph once with `seed_work/2`.
  """
  @spec load_work(map()) :: {:ok, :legacy | [{String.t(), map()}]} | {:error, term()}
  def load_work(%{ref: ref}) do
    case :dets.lookup(ref, :work_version) do
      [] -> {:ok, :legacy}
      [{:work_version, @work_version}] -> work_rows(ref)
      [{:work_version, version}] -> {:error, {:unsupported_work_version, version}}
      {:error, _} = error -> error
    end
  rescue
    exception -> {:error, exception}
  catch
    :exit, reason -> {:error, reason}
  end

  @doc "Upserts and deletes work rows by subject ID, then synchronizes."
  @spec save_work([{String.t(), map()}], [String.t()], map()) :: :ok | {:error, term()}
  def save_work(entries, deleted_ids, %{ref: ref}) do
    with :ok <- :dets.insert(ref, for({id, entry} <- entries, do: {{:work, id}, entry})),
         :ok <- delete_keys(Enum.map(deleted_ids, &{:work, &1}), ref) do
      :dets.sync(ref)
    end
  rescue
    exception -> {:error, exception}
  catch
    :exit, reason -> {:error, reason}
  end

  @doc """
  Writes the initial work rows of a legacy file, then the work marker.

  The marker is written only after the rows are synchronized, so an interrupted
  upgrade seeds again on the next load instead of losing work.
  """
  @spec seed_work([{String.t(), map()}], map()) :: :ok | {:error, term()}
  def seed_work(entries, %{ref: ref} = state) do
    with :ok <- save_work(entries, [], state),
         :ok <- :dets.insert(ref, {:work_version, @work_version}) do
      :dets.sync(ref)
    end
  rescue
    exception -> {:error, exception}
  catch
    :exit, reason -> {:error, reason}
  end

  defp work_rows(ref) do
    case :dets.match(ref, {{:work, :"$1"}, :"$2"}) do
      rows when is_list(rows) -> {:ok, Enum.map(rows, fn [id, entry] -> {id, entry} end)}
      {:error, _} = error -> error
    end
  end

  defp insert_metadata(entries, ref) do
    Enum.reduce_while(entries, :ok, fn {id, meta}, :ok ->
      case :dets.insert(ref, {{:meta, id}, meta}) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp insert_nodes(additions, ref) do
    Enum.reduce_while(additions, :ok, fn node, :ok ->
      id = NodeProtocol.id(node)

      case :dets.insert(ref, {id, node}) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp persist_links(links, ref) do
    Enum.reduce_while(links, :ok, fn {id_a, id_b, type}, :ok ->
      with :ok <- update_link(ref, id_a, id_b, type),
           :ok <- update_link(ref, id_b, id_a, type) do
        {:cont, :ok}
      else
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp update_link(ref, node_id, linked_id, type) do
    case :dets.lookup(ref, node_id) do
      [{^node_id, node}] ->
        updated_links =
          Map.update(node.links, type, MapSet.new([linked_id]), &MapSet.put(&1, linked_id))

        updated = %{node | links: updated_links}
        :dets.insert(ref, {node_id, updated})

      [] ->
        :ok

      {:error, _} = error ->
        error
    end
  end

  defp delete_keys(keys, ref) do
    Enum.reduce_while(keys, :ok, fn key, :ok ->
      case :dets.delete(ref, key) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp strip_dead_refs(ref, dead) do
    updates =
      :dets.foldl(
        fn record, acc -> collect_strip(record, dead, acc) end,
        [],
        ref
      )

    Enum.reduce_while(updates, :ok, fn node, :ok ->
      case :dets.insert(ref, {NodeProtocol.id(node), node}) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp collect_strip({{:meta, _id}, _meta}, _dead, acc), do: acc

  defp collect_strip({id, %{links: links} = node}, dead, acc) when is_binary(id) do
    if MapSet.member?(dead, id), do: acc, else: maybe_strip(node, links, dead, acc)
  end

  defp collect_strip(_other, _dead, acc), do: acc

  defp maybe_strip(node, links, dead, acc) do
    stripped = Map.new(links, fn {type, ids} -> {type, MapSet.difference(ids, dead)} end)
    if stripped == links, do: acc, else: [%{node | links: stripped} | acc]
  end
end
