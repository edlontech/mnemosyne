defmodule Mnemosyne.Pipeline.TagKeysTest do
  use ExUnit.Case, async: true

  alias Mnemosyne.Graph.Changeset
  alias Mnemosyne.Graph.Node.Semantic
  alias Mnemosyne.Graph.Node.Tag
  alias Mnemosyne.NodeMetadata
  alias Mnemosyne.Pipeline.TagDeduplicator
  alias Mnemosyne.Pipeline.TagKeys

  test "keys_match_existing_tag_rules" do
    assert TagKeys.entries("Feature-Flags", ["feature_flags", "Toggles", " ", "TOGGLES"]) == [
             label: "feature flags",
             alias: "toggles",
             singular: "feature flag",
             token: "feature",
             token: "flag",
             initials: "ff"
           ]

    assert TagKeys.entries("iOS", []) == [label: "ios", singular: "ios", token: "ios"]
    assert TagKeys.entries("news", []) == [label: "news", singular: "news", token: "news"]

    assert TagKeys.entries("data data pipelines", []) == [
             label: "data data pipelines",
             singular: "datum datum pipeline",
             token: "datum",
             token: "pipeline",
             initials: "ddp"
           ]

    assert TagKeys.entries("Database", nil) == TagKeys.entries("Database", [])
    assert TagKeys.entries(" -_ ", ["MCP", "--"]) == [alias: "mcp"]
    assert TagKeys.entries("", []) == []

    assert TagKeys.candidate?("John", "John Doe")
    refute TagKeys.candidate?("John Doe", "John")
    refute TagKeys.candidate?("John Doe", "john-doe")
    assert TagKeys.candidate?("Feature Flags", "feature flag rollout")
    refute TagKeys.candidate?("io", "ios client")
    assert TagKeys.candidate?("data data", "data data pipeline")
    refute TagKeys.candidate?("data data", "data pipeline cache")
    assert TagKeys.candidate?("MCP", "Model Context Protocol")
    refute TagKeys.candidate?("Model Context Protocol", "MCP")
    refute TagKeys.candidate?("MC", "Model Context Protocol")
    refute TagKeys.candidate?("m", "model")
    refute TagKeys.candidate?(" - ", "model context")
    assert TagKeys.candidate?(["mcp"], ["model", "context", "protocol"])
  end

  test "batch_then_owner_rewrites_once" do
    semantic = %Semantic{id: "sem_1", proposition: "fact", confidence: 1.0, embedding: [0.1]}
    owner_audience = [{"team", "a"}]

    changeset = %Changeset{
      additions: [
        %Tag{id: "tag_a", label: "Postgres"},
        %Tag{id: "tag_b", label: " postgres "},
        %Tag{id: "tag_c", label: "Elixir"},
        semantic
      ],
      links: [
        {"tag_a", "sem_1", :membership},
        {"tag_b", "sem_1", :membership},
        {"sem_1", "tag_b", :membership},
        {"tag_c", "sem_1", :membership}
      ],
      metadata: %{
        "tag_a" =>
          NodeMetadata.new(
            cumulative_reward: 0.25,
            reward_count: 1,
            custom: %{a: 1},
            audience: owner_audience
          ),
        "tag_b" =>
          NodeMetadata.new(
            cumulative_reward: 0.75,
            reward_count: 1,
            custom: %{b: 2, a: 0},
            audience: owner_audience
          ),
        "tag_c" =>
          NodeMetadata.new(cumulative_reward: 0.5, reward_count: 1, audience: owner_audience)
      }
    }

    batched = TagDeduplicator.batch(changeset)

    assert for(%Tag{id: id, label: label} <- batched.additions, do: {id, label}) == [
             {"tag_a", "postgres"},
             {"tag_c", "elixir"}
           ]

    assert %NodeMetadata{cumulative_reward: 1.0, reward_count: 2, custom: %{a: 1, b: 2}} =
             batched.metadata["tag_a"]

    owners = %{"postgres" => "stored_pg", "elixir" => "tag_c"}

    current = %{
      "stored_pg" =>
        NodeMetadata.new(
          cumulative_reward: 1.0,
          reward_count: 1,
          custom: %{a: "stored"},
          audience: owner_audience
        )
    }

    resolved = TagDeduplicator.resolve(batched, owners, current)

    assert Enum.map(resolved.additions, &{&1.__struct__, &1.id}) == [
             {Tag, "tag_c"},
             {Semantic, "sem_1"}
           ]

    assert Enum.sort(resolved.links) == [
             {"sem_1", "stored_pg", :membership},
             {"stored_pg", "sem_1", :membership},
             {"tag_c", "sem_1", :membership}
           ]

    assert Enum.sort(Map.keys(resolved.metadata)) == ["stored_pg", "tag_c"]
    assert resolved.metadata["tag_c"] == changeset.metadata["tag_c"]

    assert %NodeMetadata{
             cumulative_reward: 2.0,
             reward_count: 3,
             custom: %{a: "stored", b: 2},
             audience: ^owner_audience
           } = resolved.metadata["stored_pg"]
  end

  test "batch_and_resolve_keep_audiences_apart" do
    team = [{"org", "team"}]

    changeset = %Changeset{
      additions: [
        %Tag{id: "public_nil", label: "Postgres"},
        %Tag{id: "public_repo", label: "postgres"},
        %Tag{id: "public_bare", label: " postgres"},
        %Tag{id: "team_tag", label: "POSTGRES"}
      ],
      metadata: %{
        "public_nil" => NodeMetadata.new(),
        "public_repo" => NodeMetadata.new(audience: :repo),
        "team_tag" => NodeMetadata.new(audience: team)
      }
    }

    batched = TagDeduplicator.batch(changeset)
    assert Enum.map(batched.additions, & &1.id) == ["public_nil", "team_tag"]

    public =
      TagDeduplicator.resolve(batched, %{"postgres" => "owner_repo"}, %{
        "owner_repo" => NodeMetadata.new(audience: :repo)
      })

    assert Enum.map(public.additions, & &1.id) == ["team_tag"]

    scoped =
      TagDeduplicator.resolve(public, %{"postgres" => "owner_team"}, %{
        "owner_team" => NodeMetadata.new(audience: team)
      })

    assert scoped.additions == []
    assert Enum.sort(Map.keys(scoped.metadata)) == ["owner_repo", "owner_team"]
    assert scoped.metadata["owner_team"].audience == team
  end

  test "resolve_follows_chains_and_keeps_carried_links" do
    semantic = %Semantic{
      id: "sem_1",
      proposition: "fact",
      confidence: 1.0,
      links: %{membership: MapSet.new(["tag_a", "tag_b"])}
    }

    changeset = %Changeset{
      additions: [
        %Tag{id: "tag_a", label: "alpha", links: %{membership: MapSet.new(["sem_1", "sem_2"])}},
        %Tag{id: "tag_b", label: "beta", links: %{membership: MapSet.new(["sem_1"])}},
        %Tag{id: "owner", label: "gamma", links: %{hierarchical: MapSet.new(["tag_a"])}},
        semantic
      ],
      links: [
        {"tag_a", "tag_b", :hierarchical},
        {"sem_1", "tag_a", :membership}
      ],
      metadata: %{
        "tag_a" => NodeMetadata.new(cumulative_reward: 0.25, reward_count: 1),
        "tag_b" => NodeMetadata.new(cumulative_reward: 0.75, reward_count: 1)
      }
    }

    owners = %{"alpha" => "tag_b", "beta" => "owner", "gamma" => "owner"}
    current = %{"owner" => NodeMetadata.new(cumulative_reward: 1.0, reward_count: 1)}

    resolved = TagDeduplicator.resolve(changeset, owners, current)

    assert [%Tag{id: "owner"} = owner, %Semantic{id: "sem_1"} = semantic] = resolved.additions
    assert owner.links == %{hierarchical: MapSet.new()}
    assert semantic.links == %{membership: MapSet.new(["owner"])}

    assert Enum.sort(resolved.links) == [
             {"owner", "sem_1", :membership},
             {"owner", "sem_2", :membership},
             {"sem_1", "owner", :membership}
           ]

    assert Map.keys(resolved.metadata) == ["owner"]
    assert %NodeMetadata{cumulative_reward: 2.0, reward_count: 3} = resolved.metadata["owner"]
  end
end
