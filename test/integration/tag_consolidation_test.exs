defmodule Mnemosyne.Integration.TagConsolidationTest do
  use Mnemosyne.IntegrationCase, async: false
  use AssertEventually, timeout: 2_000, interval: 50

  @moduletag :tmp_dir

  alias Mnemosyne.Graph
  alias Mnemosyne.Graph.Changeset
  alias Mnemosyne.Graph.Node.Semantic
  alias Mnemosyne.Graph.Node.Tag

  @repo "integration"

  # Each tag with the facts filed under it. The graph is seeded directly so the
  # only model-dependent step is the merge decision itself.
  @seed [
    {"t_priya", "Priya",
     [
       "Priya leads the payments platform team at Northwind",
       "Priya approved the Q3 billing migration plan"
     ]},
    {"t_priya_raman", "Priya Raman",
     [
       "Priya Raman leads the payments platform team at Northwind",
       "Priya Raman signed off the Q3 billing migration plan"
     ]},
    {"t_mcp", "MCP",
     [
       "The MCP server exposes tools, resources and prompts to AI clients",
       "MCP is an open standard for connecting AI assistants to external tools"
     ]},
    {"t_mcp_full", "Model Context Protocol",
     [
       "Model Context Protocol is an open standard for connecting AI assistants to external tools",
       "A Model Context Protocol server exposes tools, resources and prompts"
     ]},
    {"t_alex", "Alex", ["Alex asked for a status update in the weekly sync"]},
    {"t_alex_chen", "Alex Chen",
     ["Alex Chen is a data engineer on the analytics team in Toronto"]},
    {"t_alex_moreno", "Alex Moreno",
     ["Alex Moreno is the legal counsel who reviews vendor contracts in Madrid"]}
  ]

  defp seed_changeset do
    Enum.reduce(@seed, Changeset.new(), fn {tag_id, label, facts}, cs ->
      cs = Changeset.add_node(cs, %Tag{id: tag_id, label: label})

      facts
      |> Enum.with_index()
      |> Enum.reduce(cs, fn {fact, index}, acc ->
        fact_id = "#{tag_id}_fact_#{index}"

        acc
        |> Changeset.add_node(%Semantic{id: fact_id, proposition: fact, confidence: 1.0})
        |> Changeset.add_link(tag_id, fact_id, :membership)
      end)
    end)
  end

  defp tags_by_id do
    @repo |> Mnemosyne.get_graph() |> Graph.nodes_by_type(:tag) |> Map.new(&{&1.id, &1})
  end

  defp await_consolidation do
    test_pid = self()
    handler_id = "tag-consolidation-integration-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:mnemosyne, :tag_consolidator, :consolidate, :stop],
      fn _event, measurements, _metadata, _config ->
        send(test_pid, {:consolidated, measurements})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    assert :ok = Mnemosyne.consolidate_tags(@repo)
    assert_receive {:consolidated, measurements}, 90_000
    measurements
  end

  @tag timeout: 180_000
  test "merges tags naming the same entity with a real LLM and remembers the aliases" do
    assert :ok = Mnemosyne.apply_changeset(@repo, seed_changeset())
    assert_eventually(map_size(tags_by_id()) == 7)

    assert %{checked: 7, deleted: 2} = await_consolidation()

    # A partial name and an acronym merge into the fuller label; an ambiguous
    # first name with two unrelated candidates is left alone.
    assert_eventually(
      tags_by_id() |> Map.keys() |> Enum.sort() ==
        ["t_alex", "t_alex_chen", "t_alex_moreno", "t_mcp_full", "t_priya_raman"]
    )

    tags = tags_by_id()

    for {survivor_id, loser_id, alias_label} <- [
          {"t_priya_raman", "t_priya", "Priya"},
          {"t_mcp_full", "t_mcp", "MCP"}
        ] do
      survivor = tags[survivor_id]
      assert survivor.aliases == [alias_label]

      assert survivor.links.membership ==
               MapSet.new(
                 for owner <- [survivor_id, loser_id], i <- 0..1, do: "#{owner}_fact_#{i}"
               )

      # Seeded tags had no embedding, so this one came from the real embedding model.
      assert [value | _] = survivor.embedding
      assert is_float(value)
    end

    # Alias memory: a later write that uses the merged label attaches to the
    # survivor on the write lane, with no new tag and no model call.
    later =
      Changeset.new()
      |> Changeset.add_node(%Tag{id: "t_later", label: "mcp"})
      |> Changeset.add_node(%Semantic{
        id: "later_fact",
        proposition: "The MCP inspector lists the tools a server exposes",
        confidence: 1.0
      })
      |> Changeset.add_link("t_later", "later_fact", :membership)

    assert :ok = Mnemosyne.apply_changeset(@repo, later)

    assert_eventually(MapSet.member?(tags_by_id()["t_mcp_full"].links.membership, "later_fact"))
    refute Map.has_key?(tags_by_id(), "t_later")
  end
end
