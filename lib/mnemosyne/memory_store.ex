defmodule Mnemosyne.MemoryStore do
  @moduledoc """
  GenServer owning the graph backend state.

  Uses a two-lane queue for concurrent operations:
  - **Write lane**: serialized queue for changesets, ingestion commits, and deletions.
    Only one write runs at a time; others enqueue.
  - **Maintenance lane**: single slot for consolidation (semantic or tag), decay,
    validation and repair operations. A trigger that finds the slot occupied or
    promised to a pass waiting behind a write, or a protected repo with an
    active write or ingestion, gets an `AccessError` with reason
    `:maintenance_busy`; nothing is silently dropped.
  - **Recall lane**: multiple concurrent retrieval+reasoning tasks (unchanged).

  Changeset and node-deletion tasks return deltas. Commits, forgets and legacy
  maintenance can return whole backend states, so they hold the write lane
  until adoption. Recall access updates and individual incremental maintenance
  callbacks use the same lane. Incremental model decisions never hold it.

  On backends implementing `Mnemosyne.MaintenanceBackend`, tag and semantic
  consolidation triggers run one bounded `Mnemosyne.Maintenance` batch in the
  maintenance slot without holding the write lane. Its completion event reports
  that batch and adds `remaining?` to the event metadata.

  Writes never call models. Intent similarity waits for maintenance. Backends
  implementing `Mnemosyne.MaintenanceBackend` resolve stored tag owners inside
  their commit; for other backends the store reuses exact tags before writing.
  """
  use GenServer

  require Logger

  alias Mnemosyne.AccessControl
  alias Mnemosyne.AccessControl.View
  alias Mnemosyne.Errors.Framework.NotFoundError
  alias Mnemosyne.Errors.Framework.PipelineError
  alias Mnemosyne.Errors.Invalid.AccessError
  alias Mnemosyne.Errors.Invalid.IngestionError
  alias Mnemosyne.Graph
  alias Mnemosyne.Graph.Node
  alias Mnemosyne.IngestionReceipt
  alias Mnemosyne.Maintenance
  alias Mnemosyne.Maintenance.Runner
  alias Mnemosyne.MaintenanceBackend
  alias Mnemosyne.ModelCall.Context
  alias Mnemosyne.NodeMetadata
  alias Mnemosyne.Notifier
  alias Mnemosyne.Pipeline.Decay
  alias Mnemosyne.Pipeline.EpisodicValidation
  alias Mnemosyne.Pipeline.Forget
  alias Mnemosyne.Pipeline.GraphRepair
  alias Mnemosyne.Pipeline.Ingestion
  alias Mnemosyne.Pipeline.Reasoning
  alias Mnemosyne.Pipeline.RecallResult
  alias Mnemosyne.Pipeline.Retrieval
  alias Mnemosyne.Pipeline.Retrieval.TouchedNode
  alias Mnemosyne.Pipeline.SemanticConsolidator
  alias Mnemosyne.Pipeline.TagConsolidator
  alias Mnemosyne.Pipeline.TagDeduplicator
  alias Mnemosyne.Telemetry

  # -- Client API --

  @default_hibernate_after :timer.seconds(60)

  @doc """
  Starts the store. `:hibernate_after` (milliseconds, default 60s) hibernates the
  process once its mailbox has been idle that long, releasing heap left behind by
  task results and replies. Pass `:infinity` to disable.
  """
  def start_link(opts) do
    name = Keyword.fetch!(opts, :name)
    hibernate_after = Keyword.get(opts, :hibernate_after, @default_hibernate_after)
    GenServer.start_link(__MODULE__, opts, name: name, hibernate_after: hibernate_after)
  end

  @doc "Stores a complete trajectory or returns an error without exposing partial memory."
  @spec ingest(GenServer.server(), Mnemosyne.Trajectory.t(), keyword()) ::
          {:ok, IngestionReceipt.t()} | {:error, Mnemosyne.Errors.error()}
  def ingest(server, trajectory, opts \\ []) do
    with {:ok, digest} <- Ingestion.prepare(trajectory) do
      GenServer.call(server, {:ingest, trajectory, digest, opts}, :infinity)
    end
  end

  @doc "Applies a changeset to the graph via the backend."
  @spec apply_changeset(GenServer.server(), Graph.Changeset.t()) ::
          :ok | {:error, AccessError.t()}
  def apply_changeset(server, changeset) do
    GenServer.call(server, {:apply_changeset, changeset})
  end

  @doc """
  Returns the current in-memory graph.

  Only works with backends that expose a `:graph` field in their state
  (e.g. `InMemory`). Returns an empty graph for other backends.
  """
  @spec get_graph(GenServer.server()) :: Graph.t() | {:error, AccessError.t()}
  def get_graph(server) do
    GenServer.call(server, :get_graph)
  end

  @doc """
  Runs async retrieval + reasoning and returns the result.

  With `reasoning: false` no summary is generated: `reasoned` is `nil` and the
  touched nodes listed in `reasoned_ids` carry their `node`.
  """
  @spec recall(GenServer.server(), String.t(), keyword()) ::
          {:ok, RecallResult.t()} | {:error, Mnemosyne.Errors.error()}
  def recall(server, query, opts \\ []) do
    augmented_query = augment_query_with_context(Keyword.get(opts, :context), query)

    GenServer.call(
      server,
      {:recall, augmented_query, Keyword.delete(opts, :context)},
      :timer.seconds(120)
    )
  end

  @doc "Removes nodes from the graph via the backend."
  @spec delete_nodes(GenServer.server(), [String.t()]) :: :ok | {:error, AccessError.t()}
  def delete_nodes(server, node_ids) do
    GenServer.call(server, {:delete_nodes, node_ids})
  end

  @doc "Removes everything an ingestion produced and frees its source ID."
  @spec forget(GenServer.server(), String.t(), keyword()) ::
          {:ok, Forget.result()} | {:error, Mnemosyne.Errors.error()}
  def forget(server, source_id, opts \\ []) do
    GenServer.call(server, {:forget, source_id, opts}, :infinity)
  end

  @doc "Consolidates near-duplicate semantic nodes."
  @spec consolidate_semantics(GenServer.server(), keyword()) :: :ok | {:error, term()}
  def consolidate_semantics(server, opts \\ []) do
    GenServer.call(server, {:maintenance, :consolidate_semantics, opts})
  end

  @doc "Merges tags that name the same entity."
  @spec consolidate_tags(GenServer.server(), keyword()) :: :ok | {:error, term()}
  def consolidate_tags(server, opts \\ []) do
    GenServer.call(server, {:maintenance, :consolidate_tags, opts})
  end

  @doc "Prunes low-utility nodes via decay scoring."
  @spec decay_nodes(GenServer.server(), keyword()) :: :ok | {:error, AccessError.t()}
  def decay_nodes(server, opts \\ []) do
    GenServer.call(server, {:maintenance, :decay_nodes, opts})
  end

  @doc "Validates episodic grounding and penalizes weakly grounded nodes."
  @spec validate_episodic(GenServer.server(), keyword()) :: :ok | {:error, AccessError.t()}
  def validate_episodic(server, opts \\ []) do
    GenServer.call(server, {:maintenance, :validate_episodic, opts})
  end

  @doc "Strips dangling link references and deletes orphaned routing nodes."
  @spec repair_graph(GenServer.server(), keyword()) :: :ok | {:error, AccessError.t()}
  def repair_graph(server, opts \\ []) do
    GenServer.call(server, {:maintenance, :repair_graph, opts})
  end

  @doc "Fetches a single node by ID from the backend."
  @spec get_node(GenServer.server(), String.t(), keyword()) ::
          {:ok, struct() | nil} | {:error, term()}
  def get_node(server, node_id, opts \\ []) do
    GenServer.call(server, {:authorized_read, {:get_node, node_id}, opts})
  end

  @doc "Fetches all nodes of the given types from the backend."
  @spec get_nodes_by_type(GenServer.server(), [atom()], keyword()) ::
          {:ok, [struct()]} | {:error, term()}
  def get_nodes_by_type(server, types, opts \\ []) do
    GenServer.call(server, {:authorized_read, {:get_nodes_by_type, types}, opts})
  end

  @doc "Fetches metadata for the given node IDs."
  @spec get_metadata(GenServer.server(), [String.t()], keyword()) ::
          {:ok, %{String.t() => Mnemosyne.NodeMetadata.t()}} | {:error, term()}
  def get_metadata(server, node_ids, opts \\ []) do
    GenServer.call(server, {:authorized_read, {:get_metadata, node_ids}, opts})
  end

  @doc "Fetches nodes by their IDs from the backend."
  @spec get_nodes(GenServer.server(), [String.t()], keyword()) ::
          {:ok, [struct()]} | {:error, term()}
  def get_nodes(server, node_ids, opts \\ []) do
    GenServer.call(server, {:authorized_read, {:get_linked_nodes, node_ids}, opts})
  end

  @doc false
  @deprecated "Use get_nodes/3; it fetches by ID and does not traverse links"
  def get_linked_nodes(server, node_ids, opts \\ []), do: get_nodes(server, node_ids, opts)

  @doc "Resolves node IDs to the `Source` nodes they were derived from. See `Mnemosyne.get_sources/3`."
  @spec get_sources(GenServer.server(), [String.t()], keyword()) ::
          {:ok, [struct()]} | {:error, term()}
  def get_sources(server, node_ids, opts \\ []) do
    GenServer.call(server, {:authorized_read, {:get_sources, node_ids}, opts})
  end

  @doc """
  Fetches the most recently created nodes of the given types, sorted by creation time.

  Returns up to `top_k` nodes paired with their metadata, newest first.
  Defaults to semantic and procedural node types.
  """
  @spec latest(GenServer.server(), pos_integer(), keyword()) ::
          {:ok, [{struct(), Mnemosyne.NodeMetadata.t()}]} | {:error, term()}
  def latest(server, top_k, opts \\ []) do
    GenServer.call(server, {:latest, top_k, opts})
  end

  # -- Server Callbacks --

  @impl true
  def init(opts) do
    {backend_mod, backend_opts} = Keyword.fetch!(opts, :backend)
    repo_id = Keyword.get(opts, :repo_id)
    backend_opts = Keyword.put_new(backend_opts, :repo_id, repo_id)

    with {:ok, access_control} <- AccessControl.new(Keyword.get(opts, :access_control)),
         {:ok, backend_state} <- backend_mod.init(backend_opts) do
      state = %{
        repo_id: Keyword.get(opts, :repo_id),
        access_control: access_control,
        telemetry_labels: Keyword.get(opts, :telemetry_labels, %{}),
        backend: {backend_mod, backend_state},
        config: Keyword.fetch!(opts, :config),
        llm: Keyword.fetch!(opts, :llm),
        embedding: Keyword.fetch!(opts, :embedding),
        notifier: Keyword.get(opts, :notifier, Mnemosyne.Notifier.Noop),
        task_supervisor: Keyword.fetch!(opts, :task_supervisor),
        pending_ingestions: %{},
        ingestion_tasks: %{},
        pending_recalls: %{},
        batch_tasks: %{},
        batch_key: make_ref(),
        write_queue: :queue.new(),
        write_active: nil,
        maintenance_active: nil,
        trigger_active: nil
      }

      {:ok, state}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_cast({:apply_changeset, _changeset}, %{access_control: control} = state)
      when not is_nil(control), do: {:noreply, state}

  def handle_cast({:apply_changeset, changeset}, state) do
    {:noreply, enqueue_or_dispatch_write({:apply_changeset, changeset, nil}, state)}
  end

  @impl true
  def handle_cast({:delete_nodes, _node_ids}, %{access_control: control} = state)
      when not is_nil(control), do: {:noreply, state}

  def handle_cast({:delete_nodes, node_ids}, state) do
    {:noreply, enqueue_or_dispatch_write({:delete_nodes, node_ids, nil}, state)}
  end

  @maintenance_operations [
    :consolidate_semantics,
    :consolidate_tags,
    :decay_nodes,
    :validate_episodic,
    :repair_graph
  ]

  @impl true
  def handle_cast({operation, opts}, state) when operation in @maintenance_operations do
    case admit_maintenance(operation, opts, state) do
      {:ok, state} -> {:noreply, state}
      {:error, _} -> {:noreply, state}
    end
  end

  @impl true
  def handle_call({:maintenance, operation, opts}, _from, state)
      when operation in @maintenance_operations do
    case admit_maintenance(operation, opts, state) do
      {:ok, state} -> {:reply, :ok, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:maintenance_batch, op, opts}, from, state)
      when op in [:tags, :intents, :semantics, :pending] do
    {module, _} = state.backend

    with {:ok, batch_opts} <- Maintenance.options(op, opts),
         :ok <-
           AccessControl.member(
             state.access_control,
             Keyword.get(opts, :authorization),
             state.repo_id
           ) do
      case MaintenanceBackend.execution(module) do
        :caller ->
          execute = batch_execution(op, batch_opts, caller_dispatch(state.backend), state)
          {:reply, {:caller, execute}, state}

        :store when op == :pending ->
          {:noreply, enqueue_or_dispatch_write({:batch_callback, :pending, [], from}, state)}

        :store ->
          dispatch = store_dispatch(self(), state.batch_key)
          execute = batch_execution(op, batch_opts, dispatch, state)
          task = Task.Supervisor.async_nolink(state.task_supervisor, execute)
          {:noreply, put_in(state.batch_tasks[task.ref], from)}

        :unsupported ->
          {:reply, {:error, :unsupported_backend}, state}
      end
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:maintenance_batch, _, _}, _from, state),
    do: {:reply, {:error, :invalid_options}, state}

  def handle_call({:batch_callback, key, name, args}, from, %{batch_key: key} = state)
      when is_list(args) do
    {:noreply, enqueue_or_dispatch_write({:batch_callback, name, args, from}, state)}
  end

  def handle_call({:batch_callback, _, _, _}, _from, state),
    do: {:reply, {:error, :unauthorized_callback}, state}

  def handle_call({:delete_nodes, _ids}, _from, %{access_control: control} = state)
      when not is_nil(control) do
    {:reply, {:error, AccessError.exception(reason: :raw_deletion_disabled)}, state}
  end

  def handle_call({:delete_nodes, ids}, _from, state) do
    {:reply, :ok, enqueue_or_dispatch_write({:delete_nodes, ids, nil}, state)}
  end

  def handle_call({:forget, source_id, _opts}, _from, state)
      when is_map_key(state.pending_ingestions, source_id) do
    error = IngestionError.exception(source_id: source_id, reason: :ingestion_in_progress)
    {:reply, {:error, error}, state}
  end

  def handle_call({:forget, source_id, opts}, from, state) do
    case authorize_forget(source_id, opts, state) do
      :ok -> {:noreply, enqueue_or_dispatch_write({:forget, source_id, from}, state)}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  @impl true
  def handle_call({:apply_changeset, _changeset}, _from, %{access_control: control} = state)
      when not is_nil(control) do
    {:reply, {:error, AccessError.exception(reason: :raw_changeset_disabled)}, state}
  end

  def handle_call({:apply_changeset, changeset}, _from, state) do
    {:reply, :ok, enqueue_or_dispatch_write({:apply_changeset, changeset, nil}, state)}
  end

  @impl true
  def handle_call({:ingest, trajectory, _digest, opts}, from, state) do
    with {:ok, trajectory} <- authorize_ingestion(trajectory, opts, state),
         {:ok, digest} <- Ingestion.prepare(trajectory) do
      admit_or_join_ingestion(trajectory, digest, opts, from, state)
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  @impl true
  def handle_call(:get_graph, _from, %{access_control: control} = state)
      when not is_nil(control) do
    {:reply, {:error, AccessError.exception(reason: :raw_graph_disabled)}, state}
  end

  def handle_call(:get_graph, _from, state) do
    {_backend_mod, backend_state} = state.backend
    {:reply, Map.get(backend_state, :graph, Graph.new()), state}
  end

  @impl true
  def handle_call({:authorized_read, request, opts}, _from, state) do
    result =
      with {:ok, backend} <- read_backend(state, opts) do
        read_request(request, backend)
      end

    {:reply, result, state}
  end

  def handle_call({operation, _argument} = request, from, state)
      when operation in [:get_node, :get_nodes_by_type, :get_metadata, :get_linked_nodes] do
    handle_call({:authorized_read, request, []}, from, state)
  end

  @impl true
  def handle_call({:latest, _top_k, opts} = request, from, state) do
    handle_call({:authorized_read, request, opts}, from, state)
  end

  @impl true
  def handle_call({:recall, query, opts}, from, state) do
    source_id = Keyword.get(opts, :source_id)
    task = spawn_recall_task(state, query, opts)
    pending = Map.put(state.pending_recalls, task.ref, {from, query, source_id})
    {:noreply, %{state | pending_recalls: pending}}
  end

  @impl true
  def handle_info({ref, result}, state) when is_reference(ref) do
    cond do
      match?({^ref, _}, state.write_active) ->
        handle_write_complete(ref, result, state)

      match?({^ref, _}, state.maintenance_active) ->
        handle_maintenance_complete(ref, result, state)

      match?({^ref, _}, state.trigger_active) ->
        finish_trigger(ref, result, state)

      Map.has_key?(state.batch_tasks, ref) ->
        finish_batch(ref, result, state)

      Map.has_key?(state.ingestion_tasks, ref) ->
        handle_ingestion_complete(ref, result, state)

      Map.has_key?(state.pending_recalls, ref) ->
        handle_recall_complete(ref, result, state)

      true ->
        Logger.warning("Received result for unknown task ref: #{inspect(ref)}")
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    crashed = {:error, PipelineError.exception(reason: {:task_crashed, reason})}

    cond do
      match?({^ref, _}, state.write_active) ->
        handle_write_crash(ref, reason, state)

      match?({^ref, _}, state.maintenance_active) ->
        handle_maintenance_crash(ref, reason, state)

      match?({^ref, _}, state.trigger_active) ->
        finish_trigger(ref, crashed, state)

      Map.has_key?(state.batch_tasks, ref) ->
        finish_batch(ref, crashed, state)

      Map.has_key?(state.ingestion_tasks, ref) ->
        handle_ingestion_crash(ref, reason, state)

      Map.has_key?(state.pending_recalls, ref) ->
        handle_recall_crash(ref, reason, state)

      true ->
        Logger.warning(
          "Received DOWN for unknown task ref: #{inspect(ref)}, reason: #{inspect(reason)}"
        )

        {:noreply, state}
    end
  end

  @impl true
  def handle_info(msg, state) do
    Logger.debug("MemoryStore received unexpected message: #{inspect(msg)}")
    {:noreply, state}
  end

  # -- Private: Ingestion --

  defp authorize_forget(_source_id, _opts, %{access_control: nil}), do: :ok

  defp authorize_forget(source_id, opts, state) do
    {backend_mod, backend_state} = state.backend

    case backend_mod.get_ingestion(source_id, backend_state) do
      {:ok, nil, _} ->
        AccessControl.member(
          state.access_control,
          Keyword.get(opts, :authorization),
          state.repo_id
        )

      {:ok, record, _} ->
        AccessControl.authorize(
          state.access_control,
          Keyword.get(opts, :authorization),
          state.repo_id,
          :ingest,
          %{id: source_id, audience: Map.get(record, :audience), node_type: :trajectory}
        )

      {:error, _} = error ->
        error
    end
  end

  defp authorize_ingestion(%{audience: nil} = trajectory, _opts, %{access_control: nil}),
    do: {:ok, trajectory}

  defp authorize_ingestion(_trajectory, _opts, %{access_control: nil}),
    do: {:error, AccessError.exception(reason: :access_control_required)}

  defp authorize_ingestion(trajectory, opts, state) do
    with {:ok, audience} <- AccessControl.normalize_audience(trajectory.audience),
         :ok <-
           AccessControl.authorize(
             state.access_control,
             Keyword.get(opts, :authorization),
             state.repo_id,
             :ingest,
             %{id: trajectory.source_id, audience: audience, node_type: :trajectory}
           ) do
      {:ok, %{trajectory | audience: audience}}
    end
  end

  defp admit_or_join_ingestion(trajectory, digest, opts, from, state) do
    source_id = trajectory.source_id

    case Map.get(state.pending_ingestions, source_id) do
      %{digest: ^digest} = pending ->
        pending = %{pending | waiters: [from | pending.waiters]}
        {:noreply, put_in(state.pending_ingestions[source_id], pending)}

      %{digest: _other_digest} ->
        error = source_conflict(source_id)
        notify_ingestion_failure(source_id, error, state)
        {:reply, error, state}

      nil ->
        admit_ingestion(trajectory, digest, opts, from, state)
    end
  end

  defp admit_ingestion(trajectory, digest, opts, from, state) do
    {backend_mod, backend_state} = state.backend
    fingerprint_version = Ingestion.fingerprint_version()

    case backend_mod.get_ingestion(trajectory.source_id, backend_state) do
      {:ok,
       %{
         fingerprint_version: version,
         payload_digest: stored_digest,
         receipt: receipt
       }, _backend_state}
      when version == fingerprint_version and stored_digest == digest ->
        {:reply, {:ok, receipt}, state}

      {:ok, nil, _backend_state} ->
        {:noreply, start_ingestion(trajectory, digest, opts, from, state)}

      {:ok, _record, _backend_state} ->
        error = source_conflict(trajectory.source_id)
        notify_ingestion_failure(trajectory.source_id, error, state)
        {:reply, error, state}

      {:error, _reason} = error ->
        notify_ingestion_failure(trajectory.source_id, error, state)
        {:reply, error, state}
    end
  end

  defp start_ingestion(trajectory, digest, opts, from, state) do
    execution_opts =
      opts
      |> Keyword.put_new(:config, state.config)
      |> Keyword.put_new(:llm, state.llm)
      |> Keyword.put_new(:embedding, state.embedding)
      |> Keyword.put(:repo_id, state.repo_id)
      |> Keyword.put(:audience, trajectory.audience)
      |> Keyword.put(:access_control, state.access_control)
      |> Keyword.put(:model_context, model_context(state, :ingest, trajectory.source_id))

    task =
      Task.Supervisor.async_nolink(state.task_supervisor, fn ->
        Ingestion.run(trajectory, execution_opts)
      end)

    pending = %{
      digest: digest,
      waiters: [from],
      task_ref: task.ref,
      execution_opts: execution_opts
    }

    %{
      state
      | pending_ingestions: Map.put(state.pending_ingestions, trajectory.source_id, pending),
        ingestion_tasks: Map.put(state.ingestion_tasks, task.ref, trajectory.source_id)
    }
  end

  defp handle_ingestion_complete(ref, {:ok, changeset}, state) do
    Process.demonitor(ref, [:flush])
    source_id = Map.fetch!(state.ingestion_tasks, ref)
    %{digest: digest, execution_opts: opts} = Map.fetch!(state.pending_ingestions, source_id)
    changeset = Graph.Changeset.with_audience(changeset, Keyword.get(opts, :audience))
    operation = {:commit_ingestion, source_id, digest, changeset}
    {:noreply, enqueue_or_dispatch_write(operation, state)}
  end

  defp handle_ingestion_complete(ref, {:error, _reason} = error, state) do
    Process.demonitor(ref, [:flush])
    source_id = Map.fetch!(state.ingestion_tasks, ref)
    notify_ingestion_failure(source_id, error, state)
    {:noreply, complete_ingestion(state, source_id, error)}
  end

  defp handle_ingestion_crash(ref, reason, state) do
    source_id = Map.fetch!(state.ingestion_tasks, ref)
    error = {:error, PipelineError.exception(reason: {:task_crashed, reason})}
    notify_ingestion_failure(source_id, error, state)
    {:noreply, complete_ingestion(state, source_id, error)}
  end

  defp source_conflict(source_id) do
    {:error, IngestionError.exception(source_id: source_id, reason: :source_conflict)}
  end

  defp notify_ingestion_success(receipt, state) do
    Notifier.safe_notify(
      state.notifier,
      state.repo_id,
      {:trajectory_ingested, receipt,
       Map.put(ingestion_metadata(state, receipt.source_id), :node_ids, receipt.node_ids)}
    )
  end

  defp notify_ingestion_failure(source_id, {:error, reason}, state) do
    Notifier.safe_notify(
      state.notifier,
      state.repo_id,
      {:trajectory_ingestion_failed, source_id, reason, ingestion_metadata(state, source_id)}
    )
  end

  defp ingestion_metadata(state, source_id), do: %{repo_id: state.repo_id, source_id: source_id}

  # -- Private: Write Lane --

  defp enqueue_or_dispatch_write(operation, state) do
    new_state =
      if state.write_active || state.maintenance_active do
        queue = :queue.in(operation, state.write_queue)
        %{state | write_queue: queue}
      else
        start_write(operation, state)
      end

    emit_queue_telemetry(new_state, :enqueue)
    new_state
  end

  defp dispatch_write(state) do
    new_state =
      case :queue.out(state.write_queue) do
        {{:value, operation}, queue} ->
          start_write(operation, %{state | write_queue: queue, write_active: nil})

        {:empty, _queue} ->
          %{state | write_active: nil}
      end

    emit_queue_telemetry(new_state, :dispatch)
    new_state
  end

  defp start_write({:record_access, ids}, state) do
    dispatch_write(%{state | backend: update_access_metadata(ids, state.backend)})
  end

  defp start_write({:legacy_maintenance, operation, opts}, state) do
    active = spawn_maintenance_task({operation, opts, nil}, state)
    state = %{state | maintenance_active: active}
    emit_queue_telemetry(state, :maintenance_start)
    state
  end

  defp start_write({:batch_callback, name, args, from}, state) do
    {reply, backend} = batch_callback(state.backend, name, args)
    GenServer.reply(from, reply)
    dispatch_write(%{state | backend: backend})
  end

  defp start_write(operation, state) do
    {ref, operation} = spawn_write_task(operation, state)
    %{state | write_active: {ref, operation}}
  end

  defp spawn_write_task({:apply_changeset, changeset, from}, state) do
    backend = state.backend
    opts = [repo_id: state.repo_id]

    task =
      Task.Supervisor.async_nolink(state.task_supervisor, fn ->
        with {:ok, merged_cs} <- deduplicate_tags(changeset, backend, opts) do
          {:ok, {:apply_changeset, merged_cs}}
        end
      end)

    {task.ref, {:apply_changeset, from}}
  end

  defp spawn_write_task({:commit_ingestion, source_id, digest, changeset}, state) do
    backend = state.backend
    pending = Map.fetch!(state.pending_ingestions, source_id)

    task =
      Task.Supervisor.async_nolink(state.task_supervisor, fn ->
        with {:ok, merged_cs} <- deduplicate_tags(changeset, backend, pending.execution_opts) do
          audience = Keyword.get(pending.execution_opts, :audience)
          merged_cs = Graph.Changeset.with_audience(merged_cs, audience)
          commit_ingestion_to_backend(source_id, digest, audience, merged_cs, backend)
        end
      end)

    {task.ref, {:commit_ingestion, source_id}}
  end

  defp spawn_write_task({:delete_nodes, node_ids, from}, state) do
    task =
      Task.Supervisor.async_nolink(state.task_supervisor, fn ->
        {:ok, {:delete_nodes, node_ids}}
      end)

    {task.ref, {:delete_nodes, from}}
  end

  defp spawn_write_task({:forget, source_id, from}, state) do
    backend = state.backend
    metadata = ingestion_metadata(state, source_id)

    task =
      Task.Supervisor.async_nolink(state.task_supervisor, fn ->
        Telemetry.span([:ingestion, :forget], metadata, fn -> run_forget(source_id, backend) end)
      end)

    {task.ref, {:forget, from}}
  end

  defp run_forget(source_id, backend) do
    case Forget.forget(source_id, backend: backend) do
      {:ok, result, backend} ->
        {{:ok, {:forget, result, backend}}, %{deleted: length(result.deleted_ids)}}

      {:error, _} = error ->
        {error, %{}}
    end
  end

  defp deduplicate_tags(changeset, {module, _} = backend, opts) do
    lookup_backend =
      cond do
        capable?(module) -> {:ok, nil}
        Keyword.get(opts, :access_control) -> View.scope(backend, Keyword.fetch!(opts, :audience))
        true -> {:ok, backend}
      end

    with {:ok, lookup_backend} <- lookup_backend do
      TagDeduplicator.deduplicate(changeset, Keyword.put(opts, :backend, lookup_backend))
    end
  end

  defp capable?(module), do: MaintenanceBackend.execution(module) != :unsupported

  defp handle_write_complete(ref, result, state) do
    Process.demonitor(ref, [:flush])
    {_ref, operation} = state.write_active

    case {result, operation} do
      {{:ok, {:apply_changeset, merged_cs}}, {:apply_changeset, from}} ->
        apply_changeset_to_backend(merged_cs, from, state)

      {{:ok, {:commit_ingestion, source_id, status, receipt, backend}},
       {:commit_ingestion, source_id}} ->
        complete_commit(source_id, status, receipt, backend, state)

      {{:ok, {:delete_nodes, node_ids}}, {:delete_nodes, from}} ->
        delete_nodes_from_backend(node_ids, from, state)

      {{:ok, {:forget, result, backend}}, {:forget, from}} ->
        complete_forget(result, backend, from, state)

      {{:error, %NotFoundError{}} = error, {:forget, from}} ->
        reply_and_dispatch(from, error, state)

      {{:error, reason} = error, {:commit_ingestion, source_id}} ->
        Logger.error("Write task failed (commit_ingestion): #{inspect(reason)}")
        {:noreply, fail_ingestion_and_dispatch(source_id, error, state)}

      {{:error, reason} = error, {op_type, from}} ->
        Logger.error("Write task failed (#{op_type}): #{inspect(reason)}")
        notify_write_failure(op_type, reason, state)
        reply_and_dispatch(from, error, state)
    end
  end

  # Runs inside the write task; the store adopts the returned backend state.
  defp commit_ingestion_to_backend(source_id, digest, audience, merged_cs, backend) do
    {backend_mod, backend_state} = backend

    receipt = %IngestionReceipt{
      source_id: source_id,
      node_ids: Enum.map(merged_cs.additions, &Mnemosyne.Graph.Node.id/1),
      stored_at: DateTime.utc_now()
    }

    record = %{
      source_id: source_id,
      payload_digest: digest,
      fingerprint_version: Ingestion.fingerprint_version(),
      audience: audience,
      receipt: receipt
    }

    case backend_mod.commit_ingestion(record, merged_cs, backend_state) do
      {:ok, status, authoritative_receipt, final_bs} ->
        {:ok,
         {:commit_ingestion, source_id, status, authoritative_receipt, {backend_mod, final_bs}}}

      {:error, _reason} = error ->
        error
    end
  end

  defp complete_commit(source_id, status, receipt, backend, state) do
    new_state = %{state | backend: backend}
    if status == :inserted, do: notify_ingestion_success(receipt, new_state)
    {:noreply, complete_committed_ingestion(source_id, receipt, new_state)}
  end

  defp apply_changeset_to_backend(merged_cs, from, state) do
    {backend_mod, backend_state} = state.backend

    with {:ok, new_bs} <- backend_mod.apply_changeset(merged_cs, backend_state),
         {:ok, final_bs} <- maybe_update_metadata(backend_mod, merged_cs.metadata, new_bs) do
      Notifier.safe_notify(state.notifier, state.repo_id, {:changeset_applied, merged_cs, %{}})
      if from, do: GenServer.reply(from, :ok)
      {:noreply, dispatch_write(%{state | backend: {backend_mod, final_bs}})}
    else
      {:error, reason} = error ->
        Logger.error("Backend apply_changeset failed: #{inspect(reason)}")
        notify_write_failure(:apply_changeset, reason, state)
        reply_and_dispatch(from, error, state)
    end
  end

  defp delete_nodes_from_backend(node_ids, from, state) do
    {backend_mod, backend_state} = state.backend

    case backend_mod.delete_nodes(node_ids, backend_state) do
      {:ok, new_bs} ->
        Notifier.safe_notify(state.notifier, state.repo_id, {:nodes_deleted, node_ids, %{}})
        if from, do: GenServer.reply(from, :ok)
        {:noreply, dispatch_write(%{state | backend: {backend_mod, new_bs}})}

      {:error, reason} = error ->
        Logger.error("Backend delete_nodes failed: #{inspect(reason)}")
        notify_write_failure(:delete_nodes, reason, state)
        reply_and_dispatch(from, error, state)
    end
  end

  defp complete_forget(result, backend, from, state) do
    Notifier.safe_notify(
      state.notifier,
      state.repo_id,
      {:ingestion_forgotten, result, ingestion_metadata(state, result.source_id)}
    )

    GenServer.reply(from, {:ok, result})
    {:noreply, dispatch_write(%{state | backend: backend})}
  end

  defp reply_and_dispatch(from, error, state) do
    if from, do: GenServer.reply(from, error)
    {:noreply, dispatch_write(%{state | write_active: nil})}
  end

  defp notify_write_failure(operation, reason, state) do
    Notifier.safe_notify(
      state.notifier,
      state.repo_id,
      {:write_failed, operation, reason, %{}}
    )
  end

  defp handle_write_crash(ref, reason, state) do
    Process.demonitor(ref, [:flush])
    {_ref, operation} = state.write_active

    case operation do
      {:commit_ingestion, source_id} ->
        Logger.error("Write task crashed (commit_ingestion): #{inspect(reason)}")
        error = {:error, PipelineError.exception(reason: {:task_crashed, reason})}
        {:noreply, fail_ingestion_and_dispatch(source_id, error, state)}

      {op_type, from} ->
        Logger.error("Write task crashed (#{op_type}): #{inspect(reason)}")

        Notifier.safe_notify(
          state.notifier,
          state.repo_id,
          {:write_crashed, op_type, reason, %{}}
        )

        if from do
          GenServer.reply(
            from,
            {:error, PipelineError.exception(reason: {:task_crashed, reason})}
          )
        end

        {:noreply, dispatch_write(%{state | write_active: nil})}
    end
  end

  defp complete_committed_ingestion(source_id, receipt, state) do
    state
    |> complete_ingestion(source_id, {:ok, receipt})
    |> dispatch_write()
  end

  defp fail_ingestion_and_dispatch(source_id, error, state) do
    notify_ingestion_failure(source_id, error, state)

    state
    |> complete_ingestion(source_id, error)
    |> Map.put(:write_active, nil)
    |> dispatch_write()
  end

  defp complete_ingestion(state, source_id, result) do
    {pending, pending_ingestions} = Map.pop!(state.pending_ingestions, source_id)
    Enum.each(pending.waiters, &GenServer.reply(&1, result))

    %{
      state
      | pending_ingestions: pending_ingestions,
        ingestion_tasks: Map.delete(state.ingestion_tasks, pending.task_ref)
    }
  end

  # -- Private: Maintenance Lane --

  defp finish_batch(ref, reply, state) do
    Process.demonitor(ref, [:flush])
    {from, tasks} = Map.pop!(state.batch_tasks, ref)
    GenServer.reply(from, reply)
    {:noreply, %{state | batch_tasks: tasks}}
  end

  # Caller-owned backends persist changes themselves; the connection context is immutable.
  defp caller_dispatch(backend) do
    fn name, args -> elem(batch_callback(backend, name, args), 0) end
  end

  defp store_dispatch(store, key) do
    fn name, args -> GenServer.call(store, {:batch_callback, key, name, args}, :infinity) end
  end

  defp batch_execution(:pending, _opts, dispatch, _state), do: fn -> dispatch.(:pending, []) end

  defp batch_execution(op, opts, dispatch, state) do
    trusted = [
      config: state.config,
      llm: state.llm,
      embedding: state.embedding,
      model_context: model_context(state, consolidation(op))
    ]

    fn -> Runner.run(op, opts ++ trusted, dispatch) end
  end

  defp consolidation(:tags), do: :consolidate_tags
  defp consolidation(:intents), do: :consolidate_intents
  defp consolidation(:semantics), do: :consolidate_semantics

  @batch_callbacks MaintenanceBackend.behaviour_info(:callbacks) -- [maintenance_execution: 0]

  defp batch_callback({module, bs} = backend, name, args) do
    if {name, length(args) + 1} in @batch_callbacks do
      case apply(module, name, args ++ [bs]) do
        {:ok, value, updated} -> {{:ok, value}, {module, updated}}
        {:ok, updated} -> {:ok, {module, updated}}
        {:error, _} = error -> {error, backend}
      end
    else
      {{:error, :invalid_callback}, backend}
    end
  end

  @trigger_batches %{
    consolidate_tags: {:tags, [], [:tag_consolidator, :consolidate]},
    consolidate_semantics: {:semantics, [:threshold], [:consolidator, :consolidate]}
  }

  defp admit_maintenance(operation, opts, state) do
    with :ok <-
           AccessControl.member(
             state.access_control,
             Keyword.get(opts, :authorization),
             state.repo_id
           ) do
      {module, _} = state.backend

      cond do
        maintenance_busy?(state) ->
          {:error, AccessError.exception(reason: :maintenance_busy)}

        Map.has_key?(@trigger_batches, operation) and capable?(module) ->
          start_trigger(operation, opts, state)

        true ->
          {:ok, enqueue_or_dispatch_write({:legacy_maintenance, operation, opts}, state)}
      end
    end
  end

  # A legacy pass waiting behind a write already owns the slot.
  defp maintenance_busy?(state) do
    protected_write? =
      state.access_control != nil and
        (state.write_active != nil or map_size(state.pending_ingestions) > 0)

    state.maintenance_active != nil or state.trigger_active != nil or protected_write? or
      :queue.any(&match?({:legacy_maintenance, _, _}, &1), state.write_queue)
  end

  # The batch reaches the backend through the write lane, so it must not hold that lane.
  defp start_trigger(operation, opts, state) do
    {op, accepted, span} = Map.fetch!(@trigger_batches, operation)
    {module, _} = state.backend

    with {:ok, batch_opts} <- Maintenance.options(op, Keyword.take(opts, accepted)) do
      dispatch =
        if MaintenanceBackend.execution(module) == :caller,
          do: caller_dispatch(state.backend),
          else: store_dispatch(self(), state.batch_key)

      execute = batch_execution(op, batch_opts, dispatch, state)
      metadata = %{repo_id: state.repo_id}

      task =
        Task.Supervisor.async_nolink(state.task_supervisor, fn ->
          Telemetry.span(span, metadata, fn -> trigger_measurements(execute.()) end)
        end)

      state = %{state | trigger_active: {task.ref, operation}}
      emit_queue_telemetry(state, :maintenance_start)
      {:ok, state}
    end
  end

  defp trigger_measurements({:ok, {result, deleted_ids}} = reply),
    do: {reply, %{checked: result.checked, deleted: length(deleted_ids)}}

  defp trigger_measurements(error), do: {error, %{}}

  defp finish_trigger(ref, reply, state) do
    Process.demonitor(ref, [:flush])
    {_ref, operation} = state.trigger_active

    case reply do
      {:ok, {result, deleted_ids}} ->
        stats = %{
          checked: result.checked,
          deleted: length(deleted_ids),
          merged: result.merged,
          deleted_ids: deleted_ids,
          remaining?: result.remaining?
        }

        notify_maintenance(operation, stats, state)

      {:error, reason} ->
        Logger.error("#{operation} batch failed: #{inspect(reason)}")
    end

    state = %{state | trigger_active: nil}
    emit_queue_telemetry(state, :maintenance_complete)
    {:noreply, state}
  end

  defp spawn_maintenance_task({:consolidate_semantics, opts, from}, state) do
    span = [:consolidator, :consolidate]

    spawn_consolidation(
      :consolidate_semantics,
      span,
      &SemanticConsolidator.consolidate/1,
      opts,
      from,
      state
    )
  end

  defp spawn_maintenance_task({:consolidate_tags, opts, from}, state) do
    span = [:tag_consolidator, :consolidate]

    spawn_consolidation(
      :consolidate_tags,
      span,
      &TagConsolidator.consolidate/1,
      opts,
      from,
      state
    )
  end

  defp spawn_maintenance_task({:decay_nodes, opts, from}, state) do
    backend = state.backend
    config = state.config
    repo_id = state.repo_id

    task =
      Task.Supervisor.async_nolink(state.task_supervisor, fn ->
        decay_opts = Keyword.merge(opts, backend: backend, config: config)

        Telemetry.span([:decay, :prune], %{repo_id: repo_id}, fn ->
          run_maintenance(&Decay.decay/1, decay_opts)
        end)
      end)

    {task.ref, {:decay_nodes, from}}
  end

  defp spawn_maintenance_task({:validate_episodic, opts, from}, state) do
    backend = state.backend
    config = state.config
    repo_id = state.repo_id

    task =
      Task.Supervisor.async_nolink(state.task_supervisor, fn ->
        validation_opts = Keyword.merge(opts, backend: backend, config: config)

        Telemetry.span([:episodic_validation, :validate], %{repo_id: repo_id}, fn ->
          run_validation(&EpisodicValidation.validate/1, validation_opts)
        end)
      end)

    {task.ref, {:validate_episodic, from}}
  end

  defp spawn_maintenance_task({:repair_graph, opts, from}, state) do
    backend = state.backend
    repo_id = state.repo_id

    task =
      Task.Supervisor.async_nolink(state.task_supervisor, fn ->
        repair_opts = Keyword.put(opts, :backend, backend)

        Telemetry.span([:graph_repair, :repair], %{repo_id: repo_id}, fn ->
          run_repair(&GraphRepair.repair/1, repair_opts)
        end)
      end)

    {task.ref, {:repair_graph, from}}
  end

  defp spawn_consolidation(operation, span, consolidate, opts, from, state) do
    backend = state.backend
    config = state.config
    repo_id = state.repo_id
    llm = state.llm
    embedding = state.embedding
    context = model_context(state, operation)
    access_control = state.access_control

    task =
      Task.Supervisor.async_nolink(state.task_supervisor, fn ->
        consolidation_opts =
          opts
          |> Keyword.merge(backend: backend, config: config, llm: llm, embedding: embedding)
          |> Keyword.put(:access_control, access_control)
          |> Keyword.put(:model_context, context)

        Telemetry.span(span, %{repo_id: repo_id}, fn ->
          run_maintenance(consolidate, consolidation_opts)
        end)
      end)

    {task.ref, {operation, from}}
  end

  defp run_maintenance(fun, opts) do
    case fun.(opts) do
      {:ok, result, updated_backend} ->
        {{:ok, result, updated_backend}, %{checked: result.checked, deleted: result.deleted}}

      {:error, _} = error ->
        {error, %{}}
    end
  end

  defp run_validation(fun, opts) do
    case fun.(opts) do
      {:ok, result, updated_backend} ->
        {{:ok, result, updated_backend},
         %{checked: result.checked, penalized: result.penalized, orphaned: result.orphaned}}

      {:error, _} = error ->
        {error, %{}}
    end
  end

  defp run_repair(fun, opts) do
    case fun.(opts) do
      {:ok, result, updated_backend} ->
        {{:ok, result, updated_backend},
         %{
           checked: result.checked,
           repaired_nodes: result.repaired_nodes,
           dangling_refs: result.dangling_refs,
           orphans_deleted: result.orphans_deleted
         }}

      {:error, _} = error ->
        {error, %{}}
    end
  end

  defp handle_maintenance_complete(ref, result, state) do
    Process.demonitor(ref, [:flush])
    {_ref, {op_type, from}} = state.maintenance_active

    new_state =
      case result do
        {:ok, op_result, updated_backend} ->
          notify_maintenance(op_type, op_result, state)
          if from, do: GenServer.reply(from, {:ok, op_result})
          %{state | backend: updated_backend, maintenance_active: nil}

        {:error, _} = error ->
          if from, do: GenServer.reply(from, error)
          %{state | maintenance_active: nil}
      end

    new_state = dispatch_write(new_state)
    emit_queue_telemetry(new_state, :maintenance_complete)
    {:noreply, new_state}
  end

  defp handle_maintenance_crash(ref, reason, state) do
    Process.demonitor(ref, [:flush])
    {_ref, {_op_type, from}} = state.maintenance_active

    Logger.error("Maintenance task crashed: #{inspect(reason)}")

    if from do
      GenServer.reply(from, {:error, PipelineError.exception(reason: {:task_crashed, reason})})
    end

    new_state = %{state | maintenance_active: nil}
    new_state = dispatch_write(new_state)
    emit_queue_telemetry(new_state, :maintenance_complete)
    {:noreply, new_state}
  end

  defp notify_maintenance(:consolidate_semantics, result, state),
    do: notify_consolidation(:consolidation_completed, result, state)

  defp notify_maintenance(:consolidate_tags, result, state),
    do: notify_consolidation(:tag_consolidation_completed, result, state)

  defp notify_maintenance(:decay_nodes, result, state) do
    Notifier.safe_notify(
      state.notifier,
      state.repo_id,
      {:decay_completed,
       %{checked: result.checked, deleted: result.deleted, deleted_ids: result.deleted_ids}, %{}}
    )
  end

  defp notify_maintenance(:repair_graph, result, state) do
    Notifier.safe_notify(
      state.notifier,
      state.repo_id,
      {:repair_completed,
       %{
         checked: result.checked,
         repaired_nodes: result.repaired_nodes,
         dangling_refs: result.dangling_refs,
         orphans_deleted: result.orphans_deleted,
         orphan_ids: result.orphan_ids
       }, %{}}
    )
  end

  defp notify_maintenance(:validate_episodic, result, state) do
    Notifier.safe_notify(
      state.notifier,
      state.repo_id,
      {:validation_completed,
       %{checked: result.checked, penalized: result.penalized, orphaned: result.orphaned}, %{}}
    )
  end

  # -- Private: Recall Lane --

  defp handle_recall_complete(ref, result, state) do
    {{from, query, source_id}, pending} = Map.pop(state.pending_recalls, ref)
    Process.demonitor(ref, [:flush])
    metadata = %{source_id: source_id}

    case result do
      {:ok, %RecallResult{} = recall_result, accessed_ids} ->
        metadata = Map.put(metadata, :trace, recall_result.trace)

        Notifier.safe_notify(
          state.notifier,
          state.repo_id,
          {:recall_executed, query, {:ok, recall_result}, metadata}
        )

        GenServer.reply(from, {:ok, recall_result})

        state = %{state | pending_recalls: pending}
        {:noreply, enqueue_or_dispatch_write({:record_access, accessed_ids}, state)}

      {:error, reason} ->
        Logger.warning("Recall failed for query #{inspect(query)}: #{inspect(reason)}")

        Notifier.safe_notify(
          state.notifier,
          state.repo_id,
          {:recall_failed, query, reason, metadata}
        )

        GenServer.reply(from, {:error, reason})
        {:noreply, %{state | pending_recalls: pending}}
    end
  end

  defp handle_recall_crash(ref, reason, state) do
    {{from, _query, _source_id}, pending} = Map.pop(state.pending_recalls, ref)
    GenServer.reply(from, {:error, PipelineError.exception(reason: {:task_crashed, reason})})
    {:noreply, %{state | pending_recalls: pending}}
  end

  # -- Private: Common --

  defp spawn_recall_task(state, query, opts) do
    config = state.config
    llm = state.llm
    embedding = state.embedding
    value_fn = config.value_function
    max_hops = Keyword.get(opts, :max_hops, 2)
    source_id = Keyword.get(opts, :source_id)
    read_state = Map.take(state, [:backend, :access_control, :repo_id])
    repo_id = state.repo_id
    verbosity = config.trace_verbosity
    context = model_context(state, :recall, source_id)
    reasoning? = Keyword.get(opts, :reasoning, true)

    retrieval_opts = [
      repo_id: repo_id,
      source_id: source_id,
      llm: llm,
      embedding: embedding,
      value_function: value_fn,
      config: config,
      max_hops: max_hops,
      model_context: context
    ]

    reasoning_opts = [
      repo_id: repo_id,
      source_id: source_id,
      llm: llm,
      query: query,
      config: config,
      model_context: context,
      now: Keyword.get(opts, :now)
    ]

    Task.Supervisor.async_nolink(state.task_supervisor, fn ->
      with {:ok, backend} <- read_backend(read_state, opts),
           {:ok, result, trace} <-
             Retrieval.retrieve(query, Keyword.put(retrieval_opts, :backend, backend)),
           {:ok, reasoned} <- maybe_reason(reasoning?, result, reasoning_opts) do
        reasoned_ids = Reasoning.reasoned_ids(result, config)

        returned_ids = returned_ids(reasoning?, reasoned_ids)

        touched_nodes =
          result.candidates
          |> Map.values()
          |> List.flatten()
          |> Enum.map(&touched_node(&1, returned_ids, verbosity))
          |> Enum.sort_by(& &1.score, :desc)

        {:ok,
         %RecallResult{
           reasoned: reasoned,
           reasoned_ids: reasoned_ids,
           touched_nodes: touched_nodes,
           trace: trace
         }, accessed_ids(reasoned_ids, result.support)}
      end
    end)
  end

  # Without a reasoner the caller reads the nodes itself, so they ship with the result.
  defp returned_ids(true, _reasoned_ids), do: MapSet.new()

  defp returned_ids(false, reasoned_ids),
    do: reasoned_ids |> Map.values() |> List.flatten() |> MapSet.new()

  defp touched_node(candidate, returned_ids, verbosity) do
    if MapSet.member?(returned_ids, Node.id(candidate.node)),
      do: TouchedNode.from_tagged(candidate, :detailed),
      else: TouchedNode.from_tagged(candidate, verbosity)
  end

  defp maybe_reason(true, result, opts), do: Reasoning.reason(result, opts)
  defp maybe_reason(false, _result, _opts), do: {:ok, nil}

  # Access is recorded only for nodes the reasoner read, plus the semantic
  # nodes that produced reasoned episodic results.
  defp accessed_ids(reasoned_ids, support) do
    ids = reasoned_ids |> Map.values() |> List.flatten()
    Enum.uniq(ids ++ Enum.flat_map(ids, &Map.get(support, &1, [])))
  end

  defp read_backend(%{access_control: nil, backend: backend}, _opts), do: {:ok, backend}

  defp read_backend(state, opts) do
    authorization = Keyword.get(opts, :authorization)

    with :ok <- AccessControl.member(state.access_control, authorization, state.repo_id) do
      View.build(state.backend, fn node, metadata ->
        AccessControl.allowed?(state.access_control, authorization, state.repo_id, :read, %{
          id: Mnemosyne.Graph.Node.id(node),
          audience: Map.get(metadata || %{}, :audience),
          node_type: Mnemosyne.Graph.Node.node_type(node)
        })
      end)
    end
  end

  defp read_request({:latest, top_k, opts}, backend) do
    types = Keyword.get(opts, :types, [:semantic, :procedural])

    with {:ok, pairs} <- fetch_nodes_with_metadata(types, backend) do
      {:ok,
       pairs
       |> Enum.sort_by(fn {_node, meta} -> meta.created_at end, {:desc, DateTime})
       |> Enum.take(top_k)}
    end
  end

  # Provenance links run semantic/procedural -> episodic -> source.
  defp read_request({:get_sources, node_ids}, backend) do
    nodes = fetch_nodes(node_ids, backend)
    {derived, direct} = Enum.split_with(nodes, &(Node.node_type(&1) in [:semantic, :procedural]))
    episodes = direct ++ fetch_provenance(derived, :episodic, backend)
    sources = Enum.filter(direct, &(Node.node_type(&1) == :source))

    {:ok, Enum.uniq_by(sources ++ fetch_provenance(episodes, :source, backend), &Node.id/1)}
  end

  defp read_request({operation, argument}, {module, backend_state}) do
    result =
      case operation do
        :get_node -> module.get_node(argument, backend_state)
        :get_nodes_by_type -> module.get_nodes_by_type(argument, backend_state)
        :get_metadata -> module.get_metadata(argument, backend_state)
        :get_linked_nodes -> module.get_linked_nodes(argument, nil, backend_state)
      end

    case result do
      {:ok, value, _backend_state} -> {:ok, value}
      {:error, _} = error -> error
    end
  end

  defp fetch_nodes(ids, {module, backend_state}) do
    {:ok, nodes, _} = module.get_linked_nodes(Enum.uniq(ids), nil, backend_state)
    nodes
  end

  defp fetch_provenance(nodes, type, backend) do
    nodes
    |> Enum.filter(&(Node.node_type(&1) != :source))
    |> Enum.flat_map(&(&1 |> Node.links(:provenance) |> MapSet.to_list()))
    |> fetch_nodes(backend)
    |> Enum.filter(&(Node.node_type(&1) == type))
  end

  defp fetch_nodes_with_metadata(types, {backend_mod, backend_state}) do
    with {:ok, nodes, _bs} <- backend_mod.get_nodes_by_type(types, backend_state),
         node_ids = Enum.map(nodes, &Mnemosyne.Graph.Node.id/1),
         {:ok, metadata_map, _bs} <- backend_mod.get_metadata(node_ids, backend_state) do
      pairs =
        nodes
        |> Enum.map(fn node -> {node, Map.get(metadata_map, Mnemosyne.Graph.Node.id(node))} end)
        |> Enum.filter(fn {_node, meta} -> meta != nil end)

      {:ok, pairs}
    end
  end

  # Capable backends already persisted the metadata in apply_changeset/2.
  defp maybe_update_metadata(backend_mod, metadata, bs) do
    if map_size(metadata) == 0 or capable?(backend_mod),
      do: {:ok, bs},
      else: backend_mod.update_metadata(metadata, bs)
  end

  defp update_access_metadata([], backend), do: backend

  defp update_access_metadata(ids, {backend_mod, backend_state} = backend) do
    case record_access(ids, backend_mod, backend_state) do
      {:ok, bs} ->
        {backend_mod, bs}

      {:error, reason} ->
        Logger.warning("Failed to update access metadata: #{inspect(reason)}")
        backend
    end
  end

  defp record_access(ids, backend_mod, backend_state) do
    if function_exported?(backend_mod, :record_access, 3),
      do: backend_mod.record_access(ids, DateTime.utc_now(), backend_state),
      else: rewrite_access(ids, backend_mod, backend_state)
  end

  defp rewrite_access(ids, backend_mod, backend_state) do
    with {:ok, current, bs} <- backend_mod.get_metadata(ids, backend_state) do
      updated = Map.new(current, fn {id, meta} -> {id, NodeMetadata.record_access(meta)} end)
      backend_mod.update_metadata(updated, bs)
    end
  end

  defp emit_queue_telemetry(state, event) do
    :telemetry.execute(
      [:mnemosyne, :memory_store, :queue],
      %{
        write_queue_size: :queue.len(state.write_queue),
        write_active: if(state.write_active, do: 1, else: 0),
        maintenance_active: if(state.maintenance_active || state.trigger_active, do: 1, else: 0),
        pending_recalls: map_size(state.pending_recalls)
      },
      %{repo_id: state.repo_id, event: event}
    )
  end

  defp notify_consolidation(event, result, state) do
    Notifier.safe_notify(
      state.notifier,
      state.repo_id,
      {event,
       %{
         checked: result.checked,
         deleted: result.deleted,
         merged: result.merged,
         deleted_ids: result.deleted_ids
       }, Map.take(result, [:remaining?])}
    )
  end

  defp model_context(state, operation, source_id \\ nil) do
    %Context{
      repo_id: state.repo_id,
      labels: state.telemetry_labels,
      operation: operation,
      source_id: source_id
    }
  end

  defp augment_query_with_context(nil, query), do: query

  defp augment_query_with_context(%{goal: goal, recent_steps: steps}, query)
       when is_binary(goal) and is_list(steps) do
    recent_steps =
      steps
      |> Enum.map(fn %{observation: observation, action: action}
                     when is_binary(observation) and is_binary(action) ->
        "- #{observation} -> #{action}"
      end)
      |> Enum.take(-3)

    case recent_steps do
      [] -> "Goal: #{goal}\n\nQuery: #{query}"
      steps -> "Goal: #{goal}\nRecent context:\n#{Enum.join(steps, "\n")}\n\nQuery: #{query}"
    end
  end
end
