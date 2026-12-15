defmodule Mnemosyne.DecayPolicyTest do
  use ExUnit.Case, async: true

  alias Mnemosyne.DecayPolicy
  alias Mnemosyne.NodeMetadata
  alias Mnemosyne.Pipeline.Decay

  defmodule Indexed do
    def decay_batch(request, state), do: {:ok, request, state}
  end

  test "passes a bounded request and the pruning threshold, not the recall threshold" do
    config = %Mnemosyne.Config{
      llm: %{},
      embedding: %{},
      value_function: %{params: %{semantic: %{beta: 2.0}}}
    }

    assert {:ok, request, {Indexed, :store}} =
             Decay.decay(
               backend: {Indexed, :store},
               config: config,
               batch_size: 10
             )

    assert request.batch_size == 10
    assert request.policies.semantic == %{DecayPolicy.default() | beta: 2.0}
    assert request.policies.procedural == DecayPolicy.default()
  end

  test "the exact half-life survives equality, including subsecond timestamps" do
    start = ~U[2025-01-01 10:00:00.123456Z]
    meta = NodeMetadata.new(created_at: start, access_count: 5)
    policy = %{DecayPolicy.default() | threshold: 0.25}
    half = DateTime.add(start, 90, :day)
    refute DecayPolicy.expired?(meta, policy, half)
    first = DateTime.add(half, 1, :second)
    assert DecayPolicy.expired?(meta, policy, first)
    assert DecayPolicy.deadline(meta, policy) == DateTime.to_unix(first, :microsecond)
  end
end
