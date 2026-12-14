defmodule Mnemosyne.MaintenanceBackend do
  @moduledoc """
  Optional capability for incremental graph maintenance. Implement all callbacks
  together. Store-owned backends serialize mutations against live state; caller-owned
  backends use an immutable connection context and persist changes themselves.

  A claim returns an empty list when nothing is immediately available. Candidates
  must be scoped before ranking. No callback may keep locks or a connection across
  a model call. Complete or merge only if the lease and all observed revisions
  still match. Return `{:error, :stale}` on a conditional conflict, not on a
  storage failure. Release delays retry and must never release a replacement lease.
  """
  @type op :: :tags | :intents | :semantics
  @type id :: String.t()
  @type state :: term()
  @type read(value) :: {:ok, value, state()} | {:error, term()}
  @type write :: {:ok, state()} | {:error, term()}
  @typedoc "All outstanding work, including leased and delayed items."
  @type counts :: %{
          tags: non_neg_integer(),
          intents: non_neg_integer(),
          semantics: non_neg_integer()
        }

  @typedoc "Lease for one generation. Candidates add dependency revisions; policy may add a rejection digest."
  @type item :: %{
          id: id(),
          operation: op(),
          revision: non_neg_integer(),
          lease_token: binary(),
          leased_until: integer(),
          dependencies: %{id() => non_neg_integer()},
          negative_digest: binary() | nil
        }

  @typedoc "Projected decision inputs only. Facts are at most three ordered propositions per tag."
  @type projection :: %{
          optional(:label) => String.t(),
          optional(:aliases) => [String.t()],
          optional(:facts) => [String.t()],
          optional(:membership_count) => non_neg_integer(),
          optional(:description) => String.t(),
          optional(:proposition) => String.t(),
          optional(:metadata) => Mnemosyne.NodeMetadata.t(),
          optional(:score) => float(),
          id: id(),
          revision: non_neg_integer(),
          audience: Mnemosyne.AccessControl.audience() | nil,
          created_at: DateTime.t() | nil,
          negative_digest: binary() | nil
        }
  @typedoc "Ranked same-audience matches: at most five tags or one vector neighbor."
  @type evidence :: %{item: item(), subject: projection(), candidates: [projection()]}

  @typedoc "Approved survivor fields only. Merge current counters and edges in storage."
  @type decision :: %{
          optional(:label) => String.t(),
          optional(:aliases) => [String.t()],
          optional(:description) => String.t(),
          optional(:proposition) => String.t(),
          optional(:embedding) => [float()],
          survivor: id(),
          loser: id()
        }

  @callback maintenance_execution() :: :store | :caller
  @callback claim_work(op(), pos_integer(), state()) :: read([item()])
  @callback candidates(item(), keyword(), state()) :: read(evidence())
  @callback commit_merge(item(), decision(), state()) :: write()
  @callback complete_work(item(), state()) :: write()
  @callback release_work(item(), state()) :: write()
  @callback pending(state()) :: read(counts())
  @callback work_available?(op(), state()) :: read(boolean())

  @doc "Returns the execution owner only for complete implementations."
  @spec execution(module()) :: :store | :caller | :unsupported
  def execution(backend) do
    with true <- Code.ensure_loaded?(backend),
         true <-
           Enum.all?(__MODULE__.behaviour_info(:callbacks), fn {name, arity} ->
             function_exported?(backend, name, arity)
           end),
         mode when mode in [:store, :caller] <- backend.maintenance_execution() do
      mode
    else
      _ -> :unsupported
    end
  end
end
