defmodule Mnemosyne.Pipeline.CustomMetadataMergeTest do
  use ExUnit.Case, async: true
  use Mimic

  alias Mnemosyne.Graph.Changeset
  alias Mnemosyne.Graph.Node.Tag
  alias Mnemosyne.GraphBackends.InMemory
  alias Mnemosyne.NodeMetadata
  alias Mnemosyne.Pipeline.TagDeduplicator

  setup :set_mimic_from_context

  test "tag deduplication combines batch and stored custom maps with survivor keys winning" do
    existing = %Tag{id: "stored", label: "timeouts"}
    first = %Tag{id: "new-1", label: " Timeouts "}
    second = %Tag{id: "new-2", label: "TIMEOUTS"}
    survivor_meta = NodeMetadata.new(custom: %{shared: "survivor", stored: true}, access_count: 7)
    first_meta = NodeMetadata.new(custom: %{shared: "first", first: true})
    second_meta = NodeMetadata.new(custom: %{shared: "second", second: true})

    {:ok, backend} = InMemory.init([])

    {:ok, backend} =
      InMemory.apply_changeset(Changeset.add_node(Changeset.new(), existing), backend)

    {:ok, backend} = InMemory.update_metadata(%{existing.id => survivor_meta}, backend)

    changeset = %Changeset{
      additions: [first, second],
      metadata: %{first.id => first_meta, second.id => second_meta}
    }

    assert {:ok, merged} = TagDeduplicator.deduplicate(changeset, backend: {InMemory, backend})
    assert merged.additions == []
    assert Map.keys(merged.metadata) == ["stored"]

    assert merged.metadata["stored"].custom == %{
             shared: "survivor",
             stored: true,
             first: true,
             second: true
           }

    assert merged.metadata["stored"].access_count == 7

    assert {:ok, batch} = TagDeduplicator.deduplicate(changeset, backend: {InMemory, %InMemory{}})
    assert [%Tag{id: "new-1"}] = batch.additions
    assert batch.metadata["new-1"].custom == %{shared: "first", first: true, second: true}
    refute Map.has_key?(batch.metadata, "new-2")
  end
end
