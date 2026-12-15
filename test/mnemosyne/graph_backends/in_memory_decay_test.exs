defmodule Mnemosyne.GraphBackends.InMemoryDecayTest do
  use ExUnit.Case, async: true

  alias Mnemosyne.DecayPolicy
  alias Mnemosyne.Graph.Changeset
  alias Mnemosyne.Graph.Node.Procedural
  alias Mnemosyne.Graph.Node.Semantic
  alias Mnemosyne.Graph.Node.Tag
  alias Mnemosyne.GraphBackends.InMemory
  alias Mnemosyne.NodeMetadata

  # With the default policy an unused, unrewarded node expires about 143 days
  # after its reference time, so stale nodes are due here and recent ones are not.
  @created ~U[2025-01-01 00:00:00Z]
  @recent ~U[2025-06-01 00:00:00Z]
  @after_expiry ~U[2025-07-01 00:00:00Z]

  defp request(now, opts \\ []) do
    %{
      policies: Keyword.get(opts, :policies, %{semantic: DecayPolicy.default()}),
      now: now,
      batch_size: Keyword.get(opts, :batch_size, 500)
    }
  end

  defp semantic(id), do: %Semantic{id: id, proposition: id, confidence: 1.0, embedding: [1.0]}
  defp tag(id), do: %Tag{id: id, label: id, embedding: [1.0]}

  defp procedural(id) do
    %Procedural{
      id: id,
      instruction: id,
      condition: "always",
      expected_outcome: "done",
      embedding: [1.0]
    }
  end

  defp stale, do: NodeMetadata.new(created_at: @created)
  defp recent, do: NodeMetadata.new(created_at: @recent)

  defp build(entries, links \\ []) do
    changeset =
      Enum.reduce(links, changeset(entries), fn {a, b, type}, cs ->
        Changeset.add_link(cs, a, b, type)
      end)

    {:ok, state} = InMemory.init([])
    {:ok, state} = InMemory.apply_changeset(changeset, state)
    state
  end

  defp changeset(entries) do
    Enum.reduce(entries, Changeset.new(), fn {node, meta}, cs ->
      cs |> Changeset.add_node(node) |> Changeset.put_metadata(node.id, meta)
    end)
  end

  defp exists?(state, id), do: match?({:ok, %{id: ^id}, _}, InMemory.get_node(id, state))

  test "drains due nodes of the requested types in bounded batches" do
    state =
      build([
        {semantic("old-1"), stale()},
        {semantic("old-2"), stale()},
        {semantic("old-3"), stale()},
        {semantic("fresh"), recent()},
        {procedural("old-proc"), stale()}
      ])

    assert {:ok, first, state} =
             InMemory.decay_batch(request(@after_expiry, batch_size: 2), state)

    assert %{checked: 4, deleted: 2, more?: true} = first

    assert {:ok, second, state} =
             InMemory.decay_batch(request(@after_expiry, batch_size: 2), state)

    assert %{checked: 2, deleted: 1, more?: false} = second
    assert Enum.sort(first.deleted_ids ++ second.deleted_ids) == ["old-1", "old-2", "old-3"]

    assert {:ok, metadata, _} = InMemory.get_metadata(["old-1", "old-2", "old-3"], state)
    assert metadata == %{}
    assert exists?(state, "fresh")
    assert exists?(state, "old-proc")
  end

  test "prunes only routing nodes orphaned by the batch" do
    state =
      build(
        [
          {semantic("old"), stale()},
          {semantic("fresh"), recent()},
          {tag("only-old"), recent()},
          {tag("shared"), recent()},
          {tag("already-orphaned"), recent()}
        ],
        [
          {"old", "only-old", :membership},
          {"old", "shared", :membership},
          {"fresh", "shared", :membership}
        ]
      )

    assert {:ok, %{deleted: 2, deleted_ids: ["old", "only-old"], more?: false}, state} =
             InMemory.decay_batch(request(@after_expiry), state)

    assert exists?(state, "shared")
    assert exists?(state, "already-orphaned")
  end

  test "writes after the index is built move deadlines before the next batch" do
    state =
      build([
        {semantic("accessed"), stale()},
        {semantic("penalized"), recent()},
        {semantic("unlabeled"), recent()},
        {semantic("removed"), stale()}
      ])

    assert {:ok, %{deleted: 0}, state} = InMemory.decay_batch(request(@created), state)

    accessed = %{stale() | access_count: 1, last_accessed_at: @recent}
    penalized = %{recent() | cumulative_reward: -5.0, reward_count: 1}

    {:ok, state} =
      InMemory.update_metadata(%{"accessed" => accessed, "penalized" => penalized}, state)

    {:ok, state} = InMemory.delete_metadata(["unlabeled"], state)
    {:ok, state} = InMemory.delete_nodes(["removed"], state)
    {:ok, state} = InMemory.apply_changeset(changeset([{semantic("added"), stale()}]), state)

    assert {:ok, %{deleted_ids: deleted_ids, more?: false}, state} =
             InMemory.decay_batch(request(@after_expiry), state)

    assert Enum.sort(deleted_ids) == ["added", "penalized", "unlabeled"]
    assert exists?(state, "accessed")
  end

  test "rebuilds the index when the policy changes" do
    state = build([{semantic("old"), stale()}])
    march = ~U[2025-03-01 00:00:00Z]

    assert {:ok, %{deleted: 0}, state} = InMemory.decay_batch(request(march), state)

    stricter = %{semantic: %{DecayPolicy.default() | threshold: 0.25}}

    assert {:ok, %{deleted_ids: ["old"]}, _} =
             InMemory.decay_batch(request(march, policies: stricter), state)
  end

  defmodule FailingDelete do
    def init(_opts), do: {:ok, nil}
    def load(_ps), do: {:ok, Mnemosyne.Graph.new(), %{}, %{}}
    def save(_changeset, _ps), do: :ok
    def save_metadata(_entries, _ps), do: :ok
    def delete(_ids, _ps), do: {:error, :disk_full}
  end

  test "returns the persistence error instead of reporting deletions" do
    {:ok, state} = InMemory.init(persistence: {FailingDelete, []})
    {:ok, state} = InMemory.apply_changeset(changeset([{semantic("old"), stale()}]), state)

    assert {:error, :disk_full} = InMemory.decay_batch(request(@after_expiry), state)
  end
end
