defmodule Mnemosyne.DecayPolicy do
  @moduledoc """
  Computes the first instant a node's utility falls strictly below the pruning
  threshold. Backends can index the deadline, but must recheck the current
  metadata under the same write lock that protects deletion.
  """

  alias Mnemosyne.Config
  alias Mnemosyne.NodeMetadata
  alias Mnemosyne.ValueFunction

  @type t :: %{
          lambda: number(),
          k: number(),
          base_floor: number(),
          beta: number(),
          threshold: number()
        }
  @never 9_223_372_036_854_775_807
  @always -9_223_372_036_854_775_808

  @doc "Default policy for newly indexed nodes."
  @spec default() :: t()
  def default do
    %{
      lambda: ValueFunction.default_recency_lambda(),
      k: 5,
      base_floor: 0.3,
      beta: 1.0,
      threshold: 0.1
    }
  end

  @doc "Resolves type and profile overrides, ignoring retrieval's separate threshold."
  @spec resolve(Config.t(), atom(), number()) :: t()
  def resolve(config, type, threshold) do
    params = Config.resolve_value_function(config, type)
    Map.put(Map.take(params, [:lambda, :k, :base_floor, :beta]), :threshold, threshold)
  end

  @doc "First eligible Unix microsecond, with signed bigint extremes for always and never."
  @spec deadline(NodeMetadata.t() | nil, t()) :: integer()
  def deadline(_, %{threshold: t}) when t <= 0, do: @never
  def deadline(nil, _), do: @always

  def deadline(meta, policy) do
    weight = weight(meta, policy)

    cond do
      weight < policy.threshold ->
        @always

      policy.lambda <= 0 ->
        @never

      true ->
        seconds = floor(:math.log(weight / policy.threshold) * 3600 / policy.lambda)
        # DateTime.diff/3 uses whole seconds. Check the boundary with the same
        # comparison as pruning so logarithm rounding cannot strand a survivor.
        first = if below?(seconds, weight, policy), do: seconds, else: seconds + 1
        min(@never, DateTime.to_unix(reference(meta), :microsecond) + first * 1_000_000)
    end
  end

  @doc "Checks the utility at a single batch timestamp, independently of the index."
  @spec expired?(NodeMetadata.t() | nil, t(), DateTime.t()) :: boolean()
  def expired?(nil, policy, _), do: policy.threshold > 0

  def expired?(meta, policy, now) do
    below?(DateTime.diff(now, reference(meta), :second), weight(meta, policy), policy)
  end

  defp reference(meta), do: meta.last_accessed_at || meta.created_at

  defp below?(seconds, weight, policy) do
    :math.exp(-policy.lambda * (seconds / 3600.0)) * weight < policy.threshold
  end

  defp weight(meta, policy) do
    count = meta.access_count
    frequency = max(policy.base_floor, count / (count + policy.k))
    frequency * reward(meta, policy.beta)
  end

  defp reward(%{reward_count: 0}, _), do: 1.0
  defp reward(meta, beta), do: 1.0 / (1.0 + :math.exp(-beta * NodeMetadata.avg_reward(meta)))
end
