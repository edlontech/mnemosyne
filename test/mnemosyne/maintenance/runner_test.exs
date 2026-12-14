defmodule Mnemosyne.Maintenance.RunnerTest do
  use ExUnit.Case, async: true
  use Mimic

  alias Mnemosyne.Config
  alias Mnemosyne.LLM
  alias Mnemosyne.Maintenance.Result
  alias Mnemosyne.Maintenance.Runner
  alias Mnemosyne.MockEmbedding
  alias Mnemosyne.MockLLM
  alias Mnemosyne.ModelCall.Context

  setup :set_mimic_from_context

  @config %Config{
    llm: %{model: "test:model", opts: %{}},
    embedding: %{model: "test:embed", opts: %{}},
    overrides: %{},
    value_function: %{module: Mnemosyne.ValueFunction.Default, params: %{}},
    intent_merge_threshold: 0.8,
    intent_identity_threshold: 0.95
  }

  @context %Context{repo_id: "repo", operation: :maintenance}
  @opts [config: @config, llm: MockLLM, embedding: MockEmbedding, model_context: @context]

  defp tag(id, label, fields \\ []) do
    Map.merge(
      %{
        id: id,
        label: label,
        aliases: [],
        facts: [],
        membership_count: 0,
        revision: 1,
        audience: nil,
        created_at: nil,
        negative_digest: nil
      },
      Map.new(fields)
    )
  end

  defp item(id) do
    %{
      id: id,
      operation: :tags,
      revision: 1,
      lease_token: "lease_#{id}",
      leased_until: 0,
      dependencies: %{},
      negative_digest: nil
    }
  end

  defp evidence(subject, candidates) do
    deps = Map.new(candidates, &{&1.id, &1.revision})
    %{item: %{item(subject.id) | dependencies: deps}, subject: subject, candidates: candidates}
  end

  # Fake backend: claims pop the queue without dependencies, which only the
  # candidates add. Writes succeed unless `overrides` names a `{callback, id}`
  # reply. Every call is reported to the test.
  defp dispatcher(queue, overrides \\ %{}) do
    {:ok, agent} = Agent.start_link(fn -> queue end)
    parent = self()

    fn name, args ->
      send(parent, {:dispatch, name, args})

      case {name, args} do
        {:claim_work, [:tags, 1]} ->
          claimed = Agent.get_and_update(agent, &Enum.split(&1, 1))
          {:ok, Enum.map(claimed, &%{&1.item | dependencies: %{}})}

        {:candidates, [%{id: id}, _opts]} ->
          Map.get(overrides, {:candidates, id}, {:ok, Enum.find(queue, &(&1.item.id == id))})

        {:work_available?, [:tags]} ->
          {:ok, Agent.get(agent, &(&1 != []))}

        {write, [%{id: id} | _]} when write in [:commit_merge, :complete_work, :release_work] ->
          Map.get(overrides, {write, id}, :ok)
      end
    end
  end

  def forward_batch(_event, measurements, metadata, parent),
    do: send(parent, {:batch, measurements, metadata})

  defp attach_batch_stop do
    handler = "runner-test-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:mnemosyne, :maintenance, :batch, :stop],
      &__MODULE__.forward_batch/4,
      self()
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp claims do
    Stream.repeatedly(fn ->
      receive do
        {:dispatch, :claim_work, args} -> args
      after
        0 -> nil
      end
    end)
    |> Enum.take_while(& &1)
  end

  test "a terminated worker cannot leave a batch counter registered globally" do
    parent = self()

    worker =
      spawn(fn ->
        Runner.run(:tags, [batch_size: 1] ++ @opts, fn :claim_work, _ ->
          send(parent, :claiming)
          Process.sleep(:infinity)
        end)
      end)

    monitor = Process.monitor(worker)
    assert_receive :claiming
    Process.exit(worker, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}

    refute Enum.any?(
             :telemetry.list_handlers([:mnemosyne, :model, :call, :start]),
             &match?(%{config: {^worker, _}}, &1)
           )
  end

  test "examines_at_most_batch_size" do
    attach_batch_stop()

    stub(MockLLM, :chat_structured, fn _messages, _schema, _opts ->
      {:ok, %LLM.Response{content: %{match: 0}, model: "test", usage: %{}}}
    end)

    merge = evidence(tag("t_cat", "Cat"), [tag("t_cats", "cat", membership_count: 3)])
    stale = %{item: item("t_gone")}
    judged = evidence(tag("t_john", "John"), [tag("t_doe", "John Doe")])
    untouched = evidence(tag("t_next", "Next"), [])

    dispatch =
      dispatcher([merge, stale, judged, untouched], %{{:candidates, "t_gone"} => {:error, :stale}})

    assert Runner.run(:tags, [batch_size: 3] ++ @opts, dispatch) ==
             {:ok, {%Result{checked: 3, merged: 1, skipped: 2, remaining?: true}, ["t_cat"]}}

    assert claims() == [[:tags, 1], [:tags, 1], [:tags, 1]]

    assert_received {:dispatch, :commit_merge, [committed, %{survivor: "t_cats", loser: "t_cat"}]}
    assert committed.dependencies == %{"t_cats" => 1}

    assert_received {:dispatch, :complete_work, [%{id: "t_john", negative_digest: digest}]}
    assert is_binary(digest)

    refute_received {:dispatch, :candidates, [%{id: "t_next"}, _]}
    refute_received {:dispatch, :release_work, _}
    refute_received {:dispatch, :pending, _}

    assert_received {:batch, measurements, metadata}

    assert Map.take(measurements, [:checked, :merged, :skipped, :stale, :failures, :model_calls]) ==
             %{checked: 3, merged: 1, skipped: 2, stale: 1, failures: 0, model_calls: 1}

    assert metadata == %{repo_id: "repo", operation: :tags, status: :ok}
  end

  test "examines_at_most_batch_size handles empty work" do
    dispatch = dispatcher([])

    assert Runner.run(:tags, [batch_size: 5] ++ @opts, dispatch) ==
             {:ok, {%Result{checked: 0, merged: 0, skipped: 0, remaining?: false}, []}}

    assert claims() == [[:tags, 1]]

    assert_raise ArgumentError, fn -> Runner.run(:tags, [batch_size: 0] ++ @opts, dispatch) end
  end

  test "failure_after_commit_keeps_progress" do
    attach_batch_stop()

    stub(MockLLM, :chat_structured, fn _messages, _schema, _opts ->
      Task.async(fn ->
        :telemetry.execute([:mnemosyne, :model, :call, :start], %{}, %{repo_id: "other"})
      end)
      |> Task.await()

      {:error, :timeout}
    end)

    merge = evidence(tag("t_cat", "Cat"), [tag("t_cats", "cat", membership_count: 3)])
    failing = evidence(tag("t_john", "John"), [tag("t_doe", "John Doe")])
    untouched = evidence(tag("t_next", "Next"), [])

    dispatch = dispatcher([merge, failing, untouched])

    assert Runner.run(:tags, [batch_size: 5] ++ @opts, dispatch) == {:error, :timeout}

    assert claims() == [[:tags, 1], [:tags, 1]]
    assert_received {:dispatch, :commit_merge, [%{id: "t_cat"}, _decision]}
    assert_received {:dispatch, :release_work, [%{id: "t_john", lease_token: "lease_t_john"}]}
    refute_received {:dispatch, :release_work, _}
    refute_received {:dispatch, :complete_work, _}
    refute_received {:dispatch, :commit_merge, _}
    refute_received {:dispatch, :work_available?, _}

    assert_received {:batch, measurements, %{status: :error}}

    assert Map.take(measurements, [:checked, :merged, :skipped, :stale, :failures, :model_calls]) ==
             %{checked: 1, merged: 1, skipped: 0, stale: 0, failures: 1, model_calls: 1}
  end

  test "failure_after_commit_keeps_progress releases on storage errors" do
    merge = evidence(tag("t_cat", "Cat"), [tag("t_cats", "cat", membership_count: 3)])
    unread = evidence(tag("t_solo", "Solo"), [])

    dispatch =
      dispatcher([merge], %{{:commit_merge, "t_cat"} => {:error, :busy}})

    assert Runner.run(:tags, [batch_size: 5] ++ @opts, dispatch) == {:error, :busy}
    assert_received {:dispatch, :release_work, [%{id: "t_cat"}]}

    dispatch = dispatcher([unread], %{{:candidates, "t_solo"} => {:error, :closed}})

    assert Runner.run(:tags, [batch_size: 5] ++ @opts, dispatch) == {:error, :closed}
    assert_received {:dispatch, :release_work, [%{id: "t_solo"}]}
  end
end
