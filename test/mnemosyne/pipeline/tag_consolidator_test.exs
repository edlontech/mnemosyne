defmodule Mnemosyne.Pipeline.TagConsolidatorTest do
  use ExUnit.Case, async: true
  use Mimic

  alias Mnemosyne.Config
  alias Mnemosyne.Embedding
  alias Mnemosyne.Graph.Changeset
  alias Mnemosyne.Graph.Node.Semantic
  alias Mnemosyne.Graph.Node.Tag
  alias Mnemosyne.GraphBackends.InMemory
  alias Mnemosyne.LLM
  alias Mnemosyne.MockEmbedding
  alias Mnemosyne.MockLLM
  alias Mnemosyne.NodeMetadata
  alias Mnemosyne.Pipeline.TagConsolidator

  setup :set_mimic_from_context

  @config %Config{
    llm: %{model: "test:model", opts: %{}},
    embedding: %{model: "test:embed", opts: %{}},
    overrides: %{}
  }

  defp tag(id, label, fields \\ []) do
    struct!(%Tag{id: id, label: label, embedding: [0.1, 0.2]}, fields)
  end

  defp fact(id, proposition) do
    %Semantic{id: id, proposition: proposition, confidence: 1.0, embedding: [0.1, 0.2]}
  end

  defp backend(nodes, links \\ [], metadata \\ %{}) do
    {:ok, bs} = InMemory.init([])
    {:ok, bs} = InMemory.apply_changeset(%Changeset{additions: nodes, links: links}, bs)
    {:ok, bs} = InMemory.update_metadata(metadata, bs)
    bs
  end

  defp consolidate(bs) do
    TagConsolidator.consolidate(
      backend: {InMemory, bs},
      config: @config,
      llm: MockLLM,
      embedding: MockEmbedding
    )
  end

  defp tags(bs) do
    {:ok, tags, _bs} = InMemory.get_nodes_by_type([:tag], bs)
    Enum.sort_by(tags, & &1.id)
  end

  defp forbid_model_calls do
    stub(MockLLM, :chat_structured, fn _, _, _ -> flunk("unexpected LLM call") end)
    stub(MockEmbedding, :embed_batch, fn _, _ -> flunk("unexpected embedding call") end)
  end

  # Answers every merge prompt with `response` and reports the prompt to the test.
  defp stub_llm(response) do
    parent = self()

    stub(MockLLM, :chat_structured, fn [_system, %{content: user}], _schema, _opts ->
      send(parent, {:merge_prompt, user})
      response
    end)
  end

  defp stub_match(match) do
    stub_llm({:ok, %LLM.Response{content: %{match: match}, model: "test", usage: %{}}})
  end

  # "John" and "John Doe", one fact each.
  defp john_backend(extra_nodes \\ [], metadata \\ %{}) do
    backend(
      [
        tag("tag_john", "John"),
        tag("tag_doe", "John Doe"),
        fact("sem_1", "John approved the rollout"),
        fact("sem_2", "John Doe leads the platform team")
      ] ++ extra_nodes,
      [{"tag_john", "sem_1", :membership}, {"tag_doe", "sem_2", :membership}],
      metadata
    )
  end

  describe "consolidate/1 without candidates" do
    test "returns zero counts for a repo with no tags" do
      forbid_model_calls()

      assert {:ok, %{checked: 0, merged: 0, deleted: 0, deleted_ids: []}, {InMemory, _}} =
               consolidate(backend([]))
    end

    test "merges key-equal tags without any model call" do
      forbid_model_calls()

      bs =
        backend(
          [
            tag("tag_a", "feature flag"),
            tag("tag_b", "Feature-Flag"),
            fact("sem_1", "Feature flags gate the rollout"),
            fact("sem_2", "The feature flag defaults to off"),
            fact("sem_3", "Flags are stored in the config service")
          ],
          [
            {"tag_a", "sem_1", :membership},
            {"tag_b", "sem_2", :membership},
            {"tag_b", "sem_3", :membership}
          ]
        )

      assert {:ok, %{checked: 2, merged: 1, deleted: 1, deleted_ids: ["tag_a"]}, {InMemory, bs}} =
               consolidate(bs)

      assert [%Tag{id: "tag_b", label: "feature flag", aliases: []} = survivor] = tags(bs)
      assert survivor.links.membership == MapSet.new(["sem_1", "sem_2", "sem_3"])
    end

    test "merges plural variants without an LLM call and keeps the plural as an alias" do
      stub_llm({:error, :unexpected})

      stub(MockEmbedding, :embed_batch, fn texts, _opts ->
        assert texts == ["feature flag, feature flags"]
        {:ok, %Embedding.Response{vectors: [[0.9, 0.8]], model: "test", usage: %{}}}
      end)

      bs =
        backend(
          [
            tag("tag_a", "Feature Flags"),
            tag("tag_b", "feature flag"),
            fact("sem_1", "one"),
            fact("sem_2", "two")
          ],
          [{"tag_b", "sem_1", :membership}, {"tag_b", "sem_2", :membership}]
        )

      assert {:ok, %{merged: 1, deleted_ids: ["tag_a"]}, {InMemory, bs}} = consolidate(bs)
      assert [%Tag{id: "tag_b", aliases: ["feature flags"]}] = tags(bs)
      refute_received {:merge_prompt, _}
    end

    test "keeps short words and uncountable plurals apart" do
      forbid_model_calls()

      bs =
        backend([
          tag("tag_io", "io"),
          tag("tag_ios", "iOS"),
          tag("tag_new", "new"),
          tag("tag_news", "news")
        ])

      assert {:ok, %{checked: 4, merged: 0}, {InMemory, bs}} = consolidate(bs)
      assert length(tags(bs)) == 4
    end

    test "rewrites stored labels and aliases to normalized form without re-embedding" do
      forbid_model_calls()
      bs = backend([tag("tag_ff", "Feature Flags", aliases: ["Toggles", "feature-flags"])])

      assert {:ok, %{checked: 1, merged: 0}, {InMemory, bs}} = consolidate(bs)

      assert [%Tag{label: "feature flags", aliases: ["toggles"], embedding: [0.1, 0.2]}] =
               tags(bs)
    end

    test "ignores tags with an empty matching key" do
      stub_match(1)
      bs = backend([tag("tag_dash", "-"), tag("tag_underscore", "_"), tag("tag_doe", "John Doe")])

      assert {:ok, %{checked: 3, merged: 0}, {InMemory, bs}} = consolidate(bs)
      assert length(tags(bs)) == 3
      refute_received {:merge_prompt, _}
    end

    test "never pairs tags of different audiences" do
      stub_match(1)

      bs =
        john_backend([], %{
          "tag_john" => NodeMetadata.new(audience: :repo),
          "tag_doe" => NodeMetadata.new(audience: [{"org", "security"}])
        })

      assert {:ok, %{merged: 0}, {InMemory, bs}} = consolidate(bs)
      assert length(tags(bs)) == 2
      refute_received {:merge_prompt, _}
    end
  end

  describe "consolidate/1 with judged candidates" do
    test "merges a partial name into the fuller name" do
      stub_match(1)

      assert {:ok, %{checked: 2, merged: 1, deleted: 1, deleted_ids: ["tag_john"]},
              {InMemory, bs}} = consolidate(john_backend())

      assert [%Tag{id: "tag_doe", label: "john doe", aliases: ["john"]} = survivor] = tags(bs)
      assert survivor.links.membership == MapSet.new(["sem_1", "sem_2"])

      assert_received {:merge_prompt, prompt}
      assert prompt =~ "John approved the rollout"
      assert prompt =~ "John Doe leads the platform team"
    end

    test "merges an acronym into its expansion" do
      stub_match(1)

      bs =
        backend(
          [
            tag("tag_mcp", "MCP"),
            tag("tag_full", "Model Context Protocol"),
            fact("sem_1", "The MCP server exposes tools")
          ],
          [{"tag_mcp", "sem_1", :membership}]
        )

      assert {:ok, %{merged: 1}, {InMemory, bs}} = consolidate(bs)

      assert [%Tag{id: "tag_full", aliases: ["mcp"]} = survivor] = tags(bs)
      assert survivor.links.membership == MapSet.new(["sem_1"])
    end

    test "keeps all tags when the model answers none" do
      stub_match(0)
      bs = john_backend([tag("tag_smith", "John Smith")])

      assert {:ok, %{checked: 3, merged: 0, deleted_ids: []}, {InMemory, bs}} = consolidate(bs)
      assert length(tags(bs)) == 3

      assert_received {:merge_prompt, prompt}
      assert prompt =~ ~s("john doe")
      assert prompt =~ ~s("john smith")
      refute_received {:merge_prompt, _}
    end

    test "treats an out-of-range match as none" do
      stub_match(4)

      assert {:ok, %{merged: 0}, {InMemory, bs}} = consolidate(john_backend())
      assert length(tags(bs)) == 2
    end

    test "keeps both tags when the LLM call fails" do
      stub_llm({:error, :boom})

      assert {:ok, %{merged: 0}, {InMemory, bs}} = consolidate(john_backend())
      assert length(tags(bs)) == 2
    end

    test "judges a tag without linked facts" do
      stub_match(1)

      bs =
        backend(
          [tag("tag_john", "John"), tag("tag_doe", "John Doe"), tag("tag_other", "unrelated")],
          [{"tag_john", "tag_other", :membership}]
        )

      assert {:ok, %{merged: 1}, _} = consolidate(bs)
      assert_received {:merge_prompt, prompt}
      assert prompt =~ ~s|Short label: "john"\n  (no facts)|
    end

    test "chains a key-equal merge into a judged merge" do
      stub_match(1)

      bs =
        backend(
          [
            tag("tag_a", "JOHN"),
            tag("tag_b", "John"),
            tag("tag_c", "John Doe"),
            fact("sem_1", "one"),
            fact("sem_2", "two"),
            fact("sem_3", "three")
          ],
          [
            {"tag_a", "sem_1", :membership},
            {"tag_b", "sem_2", :membership},
            {"tag_c", "sem_3", :membership}
          ]
        )

      assert {:ok, %{deleted: 2, deleted_ids: ["tag_a", "tag_b"]}, {InMemory, bs}} =
               consolidate(bs)

      assert [%Tag{id: "tag_c"} = survivor] = tags(bs)
      assert survivor.links.membership == MapSet.new(["sem_1", "sem_2", "sem_3"])
      assert survivor.aliases == ["john"]
    end

    test "carries the loser's aliases over" do
      stub_match(1)

      bs =
        backend([
          tag("tag_mcp", "MCP", aliases: ["M.C.P."]),
          tag("tag_full", "Model Context Protocol")
        ])

      assert {:ok, %{merged: 1}, {InMemory, bs}} = consolidate(bs)
      assert [%Tag{id: "tag_full", aliases: ["mcp", "m.c.p."]}] = tags(bs)
    end

    test "tolerates stored tags without the aliases field" do
      stub_match(1)

      bs =
        backend([
          Map.delete(tag("tag_john", "John"), :aliases),
          Map.delete(tag("tag_doe", "John Doe"), :aliases)
        ])

      assert {:ok, %{merged: 1}, {InMemory, bs}} = consolidate(bs)
      assert [%Tag{id: "tag_doe", aliases: ["john"]}] = tags(bs)
    end

    test "re-embeds the survivor with its aliases" do
      stub_match(1)

      stub(MockEmbedding, :embed_batch, fn texts, _opts ->
        assert texts == ["john doe, john"]
        {:ok, %Embedding.Response{vectors: [[0.9, 0.8]], model: "test", usage: %{}}}
      end)

      assert {:ok, %{merged: 1}, {InMemory, bs}} = consolidate(john_backend())
      assert [%Tag{id: "tag_doe", embedding: [0.9, 0.8]}] = tags(bs)
    end

    test "writes nothing when embedding fails" do
      stub_match(1)
      stub(MockEmbedding, :embed_batch, fn _texts, _opts -> {:error, :boom} end)
      bs = john_backend()

      reject(&InMemory.apply_changeset/2)
      reject(&InMemory.update_metadata/2)
      reject(&InMemory.delete_nodes/2)
      reject(&InMemory.delete_metadata/2)

      assert {:error, _} = consolidate(bs)
    end

    test "moves metadata to the survivor" do
      stub_match(1)

      bs =
        john_backend([], %{
          "tag_john" =>
            NodeMetadata.new(access_count: 2, cumulative_reward: 0.5, reward_count: 1),
          "tag_doe" => NodeMetadata.new(access_count: 3, cumulative_reward: 1.0, reward_count: 1)
        })

      assert {:ok, %{merged: 1}, {InMemory, bs}} = consolidate(bs)
      assert {:ok, metadata, _} = InMemory.get_metadata(["tag_john", "tag_doe"], bs)

      assert %{
               "tag_doe" => %NodeMetadata{
                 access_count: 5,
                 cumulative_reward: 1.5,
                 reward_count: 2
               }
             } = metadata

      refute Map.has_key?(metadata, "tag_john")
    end
  end
end
