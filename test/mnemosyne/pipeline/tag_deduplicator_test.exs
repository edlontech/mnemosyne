defmodule Mnemosyne.Pipeline.TagDeduplicatorTest do
  use ExUnit.Case, async: true
  use Mimic

  alias Mnemosyne.Errors.Framework.StorageError
  alias Mnemosyne.Graph.Changeset
  alias Mnemosyne.Graph.Node.Semantic
  alias Mnemosyne.Graph.Node.Tag
  alias Mnemosyne.GraphBackends.InMemory
  alias Mnemosyne.NodeMetadata
  alias Mnemosyne.Pipeline.TagDeduplicator

  setup :set_mimic_from_context

  @backend_state %InMemory{}
  @base_opts [backend: {InMemory, @backend_state}, repo_id: "test_repo"]

  defp make_tag(id, label) do
    %Tag{id: id, label: label, embedding: [0.1, 0.2, 0.3]}
  end

  defp make_semantic(id) do
    %Semantic{id: id, proposition: "test fact", confidence: 1.0, embedding: [0.1, 0.2]}
  end

  describe "deduplicate/2 with no tags" do
    test "returns changeset unchanged" do
      sem = make_semantic("sem_1")
      cs = Changeset.add_node(Changeset.new(), sem)

      assert {:ok, result} = TagDeduplicator.deduplicate(cs, @base_opts)
      assert result.additions == cs.additions
    end
  end

  describe "deduplicate/2 intra-batch" do
    test "collapses tags with same normalized label within the batch" do
      tag1 = make_tag("tag_1", "Database")
      tag2 = make_tag("tag_2", "database")
      sem = make_semantic("sem_1")

      cs =
        Changeset.new()
        |> Changeset.add_node(tag1)
        |> Changeset.add_node(tag2)
        |> Changeset.add_node(sem)
        |> Changeset.add_link("tag_1", "sem_1", :membership)
        |> Changeset.add_link("tag_2", "sem_1", :membership)

      InMemory
      |> expect(:get_nodes_by_type, fn [:tag], @backend_state ->
        {:ok, [], @backend_state}
      end)

      assert {:ok, result} = TagDeduplicator.deduplicate(cs, @base_opts)

      tag_additions = Enum.filter(result.additions, &match?(%Tag{}, &1))
      assert length(tag_additions) == 1

      [kept_tag] = tag_additions
      assert Enum.all?(result.links, fn {from, _to, _type} -> from == kept_tag.id end)
    end

    test "preserves metadata for kept tag and drops replaced tag metadata" do
      tag1 = make_tag("tag_1", "Elixir")
      tag2 = make_tag("tag_2", "elixir")

      cs =
        Changeset.new()
        |> Changeset.add_node(tag1)
        |> Changeset.add_node(tag2)
        |> Changeset.put_metadata("tag_1", NodeMetadata.new())
        |> Changeset.put_metadata("tag_2", NodeMetadata.new())

      InMemory
      |> expect(:get_nodes_by_type, fn [:tag], @backend_state ->
        {:ok, [], @backend_state}
      end)

      assert {:ok, result} = TagDeduplicator.deduplicate(cs, @base_opts)

      [kept] = Enum.filter(result.additions, &match?(%Tag{}, &1))
      assert Map.has_key?(result.metadata, kept.id)

      dropped_id = if kept.id == "tag_1", do: "tag_2", else: "tag_1"
      refute Map.has_key?(result.metadata, dropped_id)
    end
  end

  describe "deduplicate/2 label normalization" do
    setup do
      {:ok, backend} = InMemory.init([])
      %{opts: [backend: {InMemory, backend}]}
    end

    defp surviving_labels(labels, opts) do
      changeset = %Changeset{
        additions:
          labels
          |> Enum.with_index()
          |> Enum.map(fn {label, i} -> make_tag("tag_#{i}", label) end)
      }

      assert {:ok, result} = TagDeduplicator.deduplicate(changeset, opts)
      Enum.map(result.additions, & &1.label)
    end

    test "collapses case and separator variants", %{opts: opts} do
      for labels <- [
            ["feature flag", "Feature-Flag"],
            ["feature flag", "feature_flag"],
            ["feature flag", "feature   flag"],
            ["api", "API"]
          ] do
        assert surviving_labels(labels, opts) == [hd(labels)]
      end
    end

    test "stores the normalized label", %{opts: opts} do
      assert surviving_labels(["  Feature-Flags "], opts) == ["feature flags"]
    end

    test "keeps plural, short-word and unrelated labels distinct", %{opts: opts} do
      for labels <- [
            ["io", "ios"],
            ["new", "news"],
            ["feature flag", "feature"],
            ["feature flag", "feature flags"]
          ] do
        assert surviving_labels(labels, opts) == labels
      end
    end

    test "matches a variant against an existing normalized graph tag", %{opts: opts} do
      {InMemory, backend} = opts[:backend]

      {:ok, backend} =
        InMemory.apply_changeset(
          %Changeset{additions: [make_tag("tag_existing", "feature flags")]},
          backend
        )

      assert surviving_labels(["Feature-Flags"], backend: {InMemory, backend}) == []
    end
  end

  describe "deduplicate/2 aliases" do
    defp backend_with(tags) do
      {:ok, backend} = InMemory.init([])
      {:ok, backend} = InMemory.apply_changeset(%Changeset{additions: tags}, backend)
      [backend: {InMemory, backend}]
    end

    defp linked_changeset(label) do
      Changeset.new()
      |> Changeset.add_node(make_tag("tag_new", label))
      |> Changeset.add_node(make_semantic("sem_1"))
      |> Changeset.add_link("tag_new", "sem_1", :membership)
    end

    test "a new tag matching a stored alias resolves to the stored tag" do
      stored = %Tag{id: "tag_mcp", label: "model context protocol", aliases: ["mcp"]}

      assert {:ok, result} =
               TagDeduplicator.deduplicate(linked_changeset("MCP"), backend_with([stored]))

      assert Enum.filter(result.additions, &match?(%Tag{}, &1)) == []
      assert result.links == [{"tag_mcp", "sem_1", :membership}]
    end

    test "alias matching uses the normalized label" do
      stored = %Tag{id: "tag_ff", label: "toggle", aliases: ["feature flags"]}

      assert {:ok, result} =
               TagDeduplicator.deduplicate(
                 linked_changeset("Feature-Flags"),
                 backend_with([stored])
               )

      assert result.links == [{"tag_ff", "sem_1", :membership}]
    end

    test "a stored label wins over another tag's alias" do
      # Ids chosen so either map insertion order would let the alias win by accident.
      for {label_id, alias_id} <- [{"tag_a", "tag_z"}, {"tag_z", "tag_a"}] do
        stored = [
          %Tag{id: label_id, label: "john"},
          %Tag{id: alias_id, label: "john doe", aliases: ["john"]}
        ]

        assert {:ok, result} =
                 TagDeduplicator.deduplicate(linked_changeset("John"), backend_with(stored))

        assert result.links == [{label_id, "sem_1", :membership}]
      end
    end

    test "tolerates a stored tag without the aliases field" do
      stored = Map.delete(make_tag("tag_old", "database"), :aliases)

      assert {:ok, result} =
               TagDeduplicator.deduplicate(linked_changeset("Database"), backend_with([stored]))

      assert result.links == [{"tag_old", "sem_1", :membership}]
    end

    test "normalize_label/1" do
      assert TagDeduplicator.normalize_label("Feature-Flags") == "feature flags"
      assert TagDeduplicator.normalize_label("  ") == ""
    end
  end

  describe "deduplicate/2 against graph" do
    defmodule KeyLookupBackend do
      @moduledoc false
      def get_tags_by_labels(labels, {pid, tags}) do
        send(pid, {:labels, labels})
        {:ok, tags, {pid, tags}}
      end

      def get_nodes_by_type(_types, _state), do: raise("must not load every tag")
      def get_metadata(_ids, state), do: {:ok, %{}, state}
    end

    test "asks a backend with get_tags_by_labels/2 only for the new tags' labels" do
      stored = make_tag("tag_ff", "feature flags")

      changeset =
        Changeset.new()
        |> Changeset.add_node(make_tag("tag_new", "Feature-Flags"))
        |> Changeset.add_node(make_tag("tag_other", "Rollouts"))
        |> Changeset.add_node(make_semantic("sem_1"))
        |> Changeset.add_link("tag_new", "sem_1", :membership)

      assert {:ok, result} =
               TagDeduplicator.deduplicate(changeset,
                 backend: {KeyLookupBackend, {self(), [stored]}}
               )

      assert_received {:labels, labels}
      assert Enum.sort(labels) == ["feature flags", "rollouts"]
      assert result.links == [{"tag_ff", "sem_1", :membership}]
      assert ["rollouts"] = for(%Tag{label: label} <- result.additions, do: label)
    end

    test "reuses existing graph tag instead of creating new one" do
      existing_tag = make_tag("tag_existing", "database")
      new_tag = make_tag("tag_new", "Database")
      sem = make_semantic("sem_1")

      cs =
        Changeset.new()
        |> Changeset.add_node(new_tag)
        |> Changeset.add_node(sem)
        |> Changeset.add_link("tag_new", "sem_1", :membership)

      InMemory
      |> expect(:get_nodes_by_type, fn [:tag], @backend_state ->
        {:ok, [existing_tag], @backend_state}
      end)

      assert {:ok, result} = TagDeduplicator.deduplicate(cs, @base_opts)

      tag_additions = Enum.filter(result.additions, &match?(%Tag{}, &1))
      assert tag_additions == []

      assert {"tag_existing", "sem_1", :membership} in result.links
    end

    test "batch duplicates resolve links and metadata to the graph tag regardless of ID order" do
      existing = make_tag("tag_existing", "postgres")
      semantic = make_semantic("sem_1")
      semantic_metadata = NodeMetadata.new()

      {:ok, backend} = InMemory.init([])
      {:ok, backend} = InMemory.apply_changeset(%Changeset{additions: [existing]}, backend)

      for {first_id, second_id} <- [{"tag_a", "tag_z"}, {"tag_z", "tag_a"}] do
        changeset = %Changeset{
          additions: [
            make_tag(first_id, "Postgres"),
            make_tag(second_id, " postgres "),
            semantic
          ],
          links: [
            {first_id, semantic.id, :membership},
            {second_id, semantic.id, :membership},
            {semantic.id, first_id, :membership},
            {semantic.id, second_id, :membership}
          ],
          metadata: %{
            first_id => NodeMetadata.new(cumulative_reward: 0.25, reward_count: 1),
            second_id => NodeMetadata.new(cumulative_reward: 0.75, reward_count: 1),
            semantic.id => semantic_metadata
          }
        }

        assert {:ok, result} =
                 TagDeduplicator.deduplicate(changeset, backend: {InMemory, backend})

        assert result.additions == [semantic]
        assert Enum.sort(Map.keys(result.metadata)) == ["sem_1", "tag_existing"]
        assert result.metadata[semantic.id] == semantic_metadata

        assert %NodeMetadata{cumulative_reward: 1.0, reward_count: 2} =
                 result.metadata[existing.id]

        assert Enum.sort(result.links) == [
                 {"sem_1", "tag_existing", :membership},
                 {"tag_existing", "sem_1", :membership}
               ]
      end
    end

    test "keeps tag when no graph match exists" do
      new_tag = make_tag("tag_new", "elixir")
      sem = make_semantic("sem_1")

      cs =
        Changeset.new()
        |> Changeset.add_node(new_tag)
        |> Changeset.add_node(sem)
        |> Changeset.add_link("tag_new", "sem_1", :membership)

      InMemory
      |> expect(:get_nodes_by_type, fn [:tag], @backend_state ->
        {:ok, [], @backend_state}
      end)

      assert {:ok, result} = TagDeduplicator.deduplicate(cs, @base_opts)

      tag_additions = Enum.filter(result.additions, &match?(%Tag{}, &1))
      assert [%Tag{id: "tag_new"}] = tag_additions
    end
  end

  describe "deduplicate/2 link deduplication" do
    test "removes duplicate links after rewriting" do
      tag1 = make_tag("tag_1", "Database")
      tag2 = make_tag("tag_2", "database")
      sem = make_semantic("sem_1")

      cs =
        Changeset.new()
        |> Changeset.add_node(tag1)
        |> Changeset.add_node(tag2)
        |> Changeset.add_node(sem)
        |> Changeset.add_link("tag_1", "sem_1", :membership)
        |> Changeset.add_link("tag_2", "sem_1", :membership)

      InMemory
      |> expect(:get_nodes_by_type, fn [:tag], @backend_state ->
        {:ok, [], @backend_state}
      end)

      assert {:ok, result} = TagDeduplicator.deduplicate(cs, @base_opts)
      assert length(result.links) == 1
    end
  end

  describe "deduplicate/2 reward propagation" do
    test "propagates reward from replaced tag to surviving tag" do
      tag1 = make_tag("tag_1", "Database")
      tag2 = make_tag("tag_2", "database")

      cs =
        Changeset.new()
        |> Changeset.add_node(tag1)
        |> Changeset.add_node(tag2)
        |> Changeset.put_metadata(
          "tag_1",
          NodeMetadata.new(cumulative_reward: 0.8, reward_count: 1)
        )
        |> Changeset.put_metadata(
          "tag_2",
          NodeMetadata.new(cumulative_reward: 0.6, reward_count: 1)
        )

      InMemory
      |> expect(:get_nodes_by_type, fn [:tag], @backend_state ->
        {:ok, [], @backend_state}
      end)

      assert {:ok, result} = TagDeduplicator.deduplicate(cs, @base_opts)

      [kept] = Enum.filter(result.additions, &match?(%Tag{}, &1))
      meta = result.metadata[kept.id]
      assert %NodeMetadata{} = meta
      assert meta.cumulative_reward > 0.0
      assert meta.reward_count > 0
    end

    test "propagates reward from batch tag to existing graph tag" do
      existing_tag = make_tag("tag_existing", "database")
      new_tag = make_tag("tag_new", "Database")

      cs =
        Changeset.new()
        |> Changeset.add_node(new_tag)
        |> Changeset.put_metadata(
          "tag_new",
          NodeMetadata.new(cumulative_reward: 0.7, reward_count: 1)
        )

      InMemory
      |> expect(:get_nodes_by_type, fn [:tag], @backend_state ->
        {:ok, [existing_tag], @backend_state}
      end)

      assert {:ok, result} = TagDeduplicator.deduplicate(cs, @base_opts)

      refute Map.has_key?(result.metadata, "tag_new")
      target_meta = result.metadata["tag_existing"]
      assert %NodeMetadata{cumulative_reward: 0.7, reward_count: 1} = target_meta
    end

    test "drops metadata without propagation when reward_count is 0" do
      tag1 = make_tag("tag_1", "Elixir")
      tag2 = make_tag("tag_2", "elixir")

      cs =
        Changeset.new()
        |> Changeset.add_node(tag1)
        |> Changeset.add_node(tag2)
        |> Changeset.put_metadata("tag_1", NodeMetadata.new())
        |> Changeset.put_metadata("tag_2", NodeMetadata.new())

      InMemory
      |> expect(:get_nodes_by_type, fn [:tag], @backend_state ->
        {:ok, [], @backend_state}
      end)

      assert {:ok, result} = TagDeduplicator.deduplicate(cs, @base_opts)

      [kept] = Enum.filter(result.additions, &match?(%Tag{}, &1))
      assert Map.has_key?(result.metadata, kept.id)
      dropped_id = if kept.id == "tag_1", do: "tag_2", else: "tag_1"
      refute Map.has_key?(result.metadata, dropped_id)
    end
  end

  describe "deduplicate/2 error handling" do
    test "propagates backend read errors" do
      tag = make_tag("tag_1", "database")
      error = StorageError.exception(operation: :get_nodes_by_type, reason: :unavailable)
      cs = Changeset.add_node(Changeset.new(), tag)

      InMemory
      |> expect(:get_nodes_by_type, fn [:tag], @backend_state ->
        {:error, error}
      end)

      assert {:error, ^error} = TagDeduplicator.deduplicate(cs, @base_opts)
    end
  end
end
