defmodule Mnemosyne.Pipeline.DecayCursor do
  @moduledoc false

  @type key :: {String.t(), String.t(), integer(), String.t()}

  @doc "Encodes the fixed cutoff and the last processed key, not the lookahead row."
  @spec encode(key() | nil, DateTime.t(), term()) :: String.t() | nil
  def encode(nil, _, _), do: nil

  def encode({type, policy, deadline, id}, cutoff, scope) do
    data = JSON.encode!([DateTime.to_unix(cutoff, :microsecond), type, policy, deadline, id])
    Base.url_encode64(checksum(scope, data) <> data, padding: false)
  end

  @doc "Rejects mismatched options and future cutoffs before the backend can delete anything."
  @spec decode(String.t() | nil, term()) ::
          {:ok, DateTime.t(), key() | nil} | {:error, :invalid_cursor}
  def decode(nil, _), do: {:ok, DateTime.utc_now(), nil}

  def decode(token, scope) when is_binary(token) do
    with {:ok, <<digest::binary-size(32), data::binary>>} <-
           Base.url_decode64(token, padding: false),
         ^digest <- checksum(scope, data),
         {:ok, [time, type, policy, deadline, id]}
         when is_integer(time) and is_binary(type) and is_binary(policy) and is_integer(deadline) and
                is_binary(id) <- JSON.decode(data),
         {:ok, cutoff} <- DateTime.from_unix(time, :microsecond),
         true <- time > 0 and time <= System.system_time(:microsecond) do
      {:ok, cutoff, {type, policy, deadline, id}}
    else
      _ -> {:error, :invalid_cursor}
    end
  end

  def decode(_, _), do: {:error, :invalid_cursor}

  defp checksum(scope, data) do
    :crypto.hash(:sha256, [:erlang.term_to_binary({:decay_v1, scope}, [:deterministic]), data])
  end
end
