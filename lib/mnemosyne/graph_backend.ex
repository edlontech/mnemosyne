defmodule Mnemosyne.GraphBackend do
  @moduledoc """
  Behaviour for unified graph persistence and querying backends.

  Implementations handle storing, retrieving, and querying knowledge graph
  nodes through a single interface, replacing the separate Storage and
  in-memory Graph modules with a database-agnostic contract.

  ## Callbacks

  - `init/1` - Initialize the backend with configuration options.
  - `apply_changeset/2` - Persist a batch of node additions and links.
  - `get_ingestion/2` - Fetch a durable ingestion record by source ID.
  - `commit_ingestion/3` - Compare-and-set graph changes and an ingestion record, reporting whether it inserted or found an equal record.
  - `delete_ingestion/2` - Remove a durable ingestion record by source ID so the source can be ingested again.
  - `delete_nodes/2` - Remove nodes by their IDs.
  - `find_candidates/6` - Query for nodes matching type/embedding/tag criteria.
  - `get_node/2` - Fetch a single node by ID.
  - `get_linked_nodes/3` - Fetch linked nodes, optionally filtered by edge type.
  - `get_tags_by_labels/2` (optional) - Fetch the stored Tags whose label or
    any alias equals one of the given labels, which
    `Mnemosyne.Pipeline.TagDeduplicator` normalizes before saving.
    Without it, tag deduplication loads every stored Tag.
  - `get_nearest_nodes/5` (optional) - Fetch the nodes among the given IDs and
    node types, at most `limit` nearest (cosine) to each vector. Without it,
    recall loads every node linked from the Tags and Intents it routes through.
  - `record_access/3` (optional) - Atomically add one access at the given time
    to the stored metadata of the given IDs, skipping IDs without metadata.
    Without it, recall reads the metadata and writes back whole records.
  - `atomic_ingestion?/0` (optional) - Return `true` when the backend owns
    exact tag reuse and metadata writes, as described below.

  ## Write ownership

  Writes never merge intents or call models. Backends whose
  `atomic_ingestion?/0` returns `true` own exact tag reuse atomically:
  `apply_changeset/2` and `commit_ingestion/3` receive changesets already
  normalized by `Mnemosyne.Pipeline.TagDeduplicator.batch/1`, rewrite each new
  tag to the stored tag owning its normalized label or alias in the same
  audience, and persist the changeset metadata themselves; the store does not
  call `update_metadata/2` afterwards. `commit_ingestion/3` returns the final
  receipt without replaced IDs. Other backends receive changesets the store
  already resolved, and their stored metadata is written again with
  `update_metadata/2` after `apply_changeset/2`.

  Read callbacks (`find_candidates`, `get_node`, `get_linked_nodes`, `get_ingestion`)
  return state
  for interface uniformity but must not rely on state mutation — callers may
  discard the returned state in read-only contexts.

  Backends used with access control must persist `NodeMetadata.audience`, preserve
  it during usage updates, and reject changes to an assigned
  audience. An absent audience is public, equivalent to `:repo`. Protected reads
  enumerate built-in node types to create an authorized snapshot before scoring.
  """

  alias Mnemosyne.Graph.Changeset
  alias Mnemosyne.Graph.Edge

  @type state :: term()
  @type scored_node :: {struct(), float()}
  @type ingestion_record :: %{
          optional(:audience) => Mnemosyne.AccessControl.audience() | nil,
          source_id: String.t(),
          payload_digest: binary(),
          fingerprint_version: pos_integer(),
          receipt: Mnemosyne.IngestionReceipt.t()
        }

  @callback init(opts :: keyword()) ::
              {:ok, state()} | {:error, Mnemosyne.Errors.error()}

  @callback apply_changeset(Changeset.t(), state()) ::
              {:ok, state()} | {:error, Mnemosyne.Errors.error()}

  @callback get_ingestion(String.t(), state()) ::
              {:ok, ingestion_record() | nil, state()} | {:error, Mnemosyne.Errors.error()}

  @callback commit_ingestion(ingestion_record(), Changeset.t(), state()) ::
              {:ok, :inserted | :existing, Mnemosyne.IngestionReceipt.t(), state()}
              | {:error, Mnemosyne.Errors.error()}

  @callback delete_ingestion(String.t(), state()) ::
              {:ok, state()} | {:error, Mnemosyne.Errors.error()}

  @callback delete_nodes([String.t()], state()) ::
              {:ok, state()} | {:error, Mnemosyne.Errors.error()}

  @callback find_candidates(
              node_types :: [atom()],
              query_embedding :: [float()],
              tag_embeddings :: [[float()]],
              value_fn_config :: %{module: module(), params: %{atom() => map()}},
              opts :: keyword(),
              state()
            ) ::
              {:ok, [scored_node()], state()} | {:error, Mnemosyne.Errors.error()}

  @callback get_node(String.t(), state()) ::
              {:ok, struct() | nil, state()}

  @callback get_linked_nodes([String.t()], Edge.edge_type() | nil, state()) ::
              {:ok, [struct()], state()}

  @callback get_metadata([String.t()], state()) ::
              {:ok, %{String.t() => struct()}, state()}

  @callback update_metadata(%{String.t() => struct()}, state()) ::
              {:ok, state()} | {:error, Mnemosyne.Errors.error()}

  @callback delete_metadata([String.t()], state()) ::
              {:ok, state()}

  @callback get_nodes_by_type(node_types :: [atom()], state()) ::
              {:ok, [struct()], state()} | {:error, Mnemosyne.Errors.error()}

  @callback get_tags_by_labels(labels :: [String.t()], state()) ::
              {:ok, [Mnemosyne.Graph.Node.Tag.t()], state()} | {:error, Mnemosyne.Errors.error()}

  @callback get_nearest_nodes(
              ids :: [String.t()],
              node_types :: [atom()],
              vectors :: [[float()]],
              limit :: pos_integer(),
              state()
            ) ::
              {:ok, [struct()], state()}

  @callback record_access([String.t()], DateTime.t(), state()) ::
              {:ok, state()} | {:error, Mnemosyne.Errors.error()}

  @callback atomic_ingestion?() :: boolean()

  @doc """
  Optionally process one indexed batch. Recheck current utility before deleting
  nodes and metadata, prune affected routing orphans, and preserve receipts.
  Seek strictly past `position` at the supplied cutoff. Return `next_key` as
  `{type, policy_key, deadline, id}` for the last processed candidate if more
  remain, or `nil` at the end of the pass.
  """
  @callback decay_batch(
              %{
                position: Mnemosyne.Pipeline.DecayCursor.key() | nil,
                policies: %{atom() => Mnemosyne.DecayPolicy.t()},
                now: DateTime.t(),
                batch_size: pos_integer()
              },
              state()
            ) ::
              {:ok,
               %{
                 checked: non_neg_integer(),
                 deleted: non_neg_integer(),
                 deleted_ids: [String.t()],
                 next_key: Mnemosyne.Pipeline.DecayCursor.key() | nil,
                 more?: boolean()
               }, state()}
              | {:error, term()}

  @optional_callbacks decay_batch: 2,
                      get_tags_by_labels: 2,
                      get_nearest_nodes: 5,
                      record_access: 3,
                      atomic_ingestion?: 0
end
