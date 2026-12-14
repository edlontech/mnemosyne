defmodule Mnemosyne.TestLegacyBackend do
  @moduledoc """
  `Mnemosyne.GraphBackends.InMemory` behind only the `Mnemosyne.GraphBackend`
  callbacks, like a backend without incremental maintenance support. Calls go
  through `InMemory`, so its Mimic stubs apply.
  """
  @behaviour Mnemosyne.GraphBackend

  alias Mnemosyne.GraphBackends.InMemory

  defdelegate init(opts), to: InMemory
  defdelegate apply_changeset(changeset, state), to: InMemory
  defdelegate get_ingestion(source, state), to: InMemory
  defdelegate commit_ingestion(record, changeset, state), to: InMemory
  defdelegate delete_ingestion(source, state), to: InMemory
  defdelegate delete_nodes(ids, state), to: InMemory
  defdelegate find_candidates(types, query, tags, config, opts, state), to: InMemory
  defdelegate get_node(id, state), to: InMemory
  defdelegate get_linked_nodes(ids, type, state), to: InMemory
  defdelegate get_nodes_by_type(types, state), to: InMemory
  defdelegate get_metadata(ids, state), to: InMemory
  defdelegate update_metadata(metadata, state), to: InMemory
  defdelegate delete_metadata(ids, state), to: InMemory
end
