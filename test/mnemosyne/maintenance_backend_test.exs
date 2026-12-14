defmodule Mnemosyne.MaintenanceBackendTest do
  use ExUnit.Case, async: true

  alias Mnemosyne.MaintenanceBackend

  defmodule Partial do
    def maintenance_execution, do: raise("must not run before checking all callbacks")
    def pending(state), do: {:ok, %{}, state}
  end

  for {backend, mode} <- [{Store, :store}, {Caller, :caller}, {Invalid, :unknown}] do
    defmodule backend do
      def maintenance_execution, do: unquote(mode)
      def claim_work(_, _, state), do: {:ok, [], state}
      def candidates(_, _, _), do: {:error, :stale}
      def commit_merge(_, _, _), do: {:error, :stale}
      def complete_work(_, _), do: {:error, :stale}
      def release_work(_, _), do: {:error, :stale}
      def pending(state), do: {:ok, %{tags: 0, intents: 0, semantics: 0}, state}
      def work_available?(_, state), do: {:ok, false, state}
    end
  end

  test "partial_callback_set_is_unsupported" do
    assert MaintenanceBackend.execution(Store) == :store
    assert MaintenanceBackend.execution(Caller) == :caller

    for backend <- [Partial, Invalid, String, MissingBackend] do
      assert MaintenanceBackend.execution(backend) == :unsupported
    end
  end
end
