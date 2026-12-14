defmodule Mnemosyne.GraphBackends.InMemoryMaintenanceTest do
  use ExUnit.Case, async: true
  use Mimic

  alias Mnemosyne.Config
  alias Mnemosyne.Graph.Changeset
  alias Mnemosyne.Graph.Node.Intent
  alias Mnemosyne.Graph.Node.Semantic
  alias Mnemosyne.Graph.Node.Tag
  alias Mnemosyne.GraphBackends.InMemory, as: IM
  alias Mnemosyne.GraphBackends.Persistence.DETS
  alias Mnemosyne.IngestionReceipt
  alias Mnemosyne.Maintenance.Policy
  alias Mnemosyne.MaintenanceBackend
  alias Mnemosyne.MockEmbedding
  alias Mnemosyne.MockLLM
  alias Mnemosyne.NodeMetadata
  alias Mnemosyne.Pipeline.Forget

  setup :set_mimic_from_context

  test "local_claim_is_generation_checked" do
    {:ok, state} = IM.init([])
    cs = Changeset.add_node(Changeset.new(), %Tag{id: "tag", label: "cloud"})
    {:ok, state} = IM.apply_changeset(cs, state)
    assert {:ok, [first], state} = IM.claim_work(:tags, 1, state)
    assert {:ok, %{tags: 1}, ^state} = IM.pending(state)
    assert {:ok, false, ^state} = IM.work_available?(:tags, state)
    assert {:ok, state} = IM.release_work(first, state)
    assert {:ok, false, ^state} = IM.work_available?(:tags, state)

    {:ok, state} =
      IM.apply_changeset(
        Changeset.add_node(Changeset.new(), %Tag{id: "long", label: "cloud native"}),
        state
      )

    assert {:ok, [_, second], state} = IM.claim_work(:tags, 2, state)
    assert second.id == first.id and second.revision > first.revision
    assert second.lease_token != first.lease_token
    assert {:error, :stale} = IM.release_work(first, state)
    assert {:error, :stale} = IM.complete_work(first, state)
    assert {:ok, state} = IM.delete_nodes(["tag"], state)
    assert {:error, :stale} = IM.complete_work(second, state)
    assert {:ok, %{tags: 1}, ^state} = IM.pending(state)
  end

  test "direct writes and committed receipts reuse the exact owner in the incoming audience" do
    private = [{"team", "red"}]
    {:ok, state} = IM.init([])

    {:ok, state} =
      IM.apply_changeset(
        %Changeset{
          additions: [
            %Tag{id: "public", label: "cloud"},
            %Tag{id: "private", label: "platform", aliases: ["Cloud"]}
          ],
          metadata: %{"private" => NodeMetadata.new(audience: private)}
        },
        state
      )

    tag = %Tag{id: "temp", label: "CLOUD"}

    cs = %Changeset{
      additions: [tag, fact("f")],
      links: [{"temp", "f", :membership}],
      metadata: %{
        "temp" => NodeMetadata.new(audience: private, access_count: 7),
        "f" => NodeMetadata.new(audience: private)
      }
    }

    {:ok, direct} = IM.apply_changeset(cs, state)
    assert {:ok, nil, ^direct} = IM.get_node("temp", direct)
    assert direct.metadata["private"].access_count == 7

    receipt = %IngestionReceipt{
      source_id: "source",
      node_ids: ["temp", "f"],
      stored_at: DateTime.utc_now()
    }

    record = %{
      source_id: "source",
      payload_digest: <<1>>,
      fingerprint_version: 1,
      receipt: receipt
    }

    assert {:ok, :inserted, %{node_ids: ["f"]} = receipt, state} =
             IM.commit_ingestion(record, cs, state)

    assert state.graph.nodes["f"].links.membership == MapSet.new(["private"])
    assert {:ok, %{semantics: 1}, ^state} = IM.pending(state)
    assert {:ok, :existing, ^receipt, ^state} = IM.commit_ingestion(record, cs, state)

    assert {:ok, %{deleted_ids: deleted}, {IM, state}} =
             Forget.forget("source", backend: {IM, state})

    assert Enum.sort(deleted) == ["f", "private"]
    assert {:ok, %{semantics: 0, tags: 1}, ^state} = IM.pending(state)
  end

  test "owner election redirects new tags but preserves an in-place update to a legacy duplicate" do
    {:ok, state} = IM.init([])
    t = ~U[2020-01-01 00:00:00Z]
    owner = %Tag{id: "owner", label: "cloud", created_at: t}
    legacy = %Tag{id: "legacy", label: "CLOUD", created_at: DateTime.add(t, 1)}
    {:ok, state} = IM.apply_changeset(%Changeset{additions: [owner, legacy]}, state)

    cs = %Changeset{
      additions: [%{legacy | aliases: ["edit"]}, %Tag{id: "new", label: "Cloud"}, fact("f")],
      links: [{"f", "new", :membership}]
    }

    {:ok, state} = IM.apply_changeset(cs, state)
    assert state.graph.nodes["legacy"].aliases == ["edit"]
    assert state.graph.nodes["f"].links.membership == MapSet.new(["owner"])
    refute Map.has_key?(state.graph.nodes, "new")
  end

  test "vector projections scope before raw cosine ranking and require a shared tag for semantics" do
    {:ok, state} = IM.init([])
    private = NodeMetadata.new(audience: [{"team", "red"}])

    intents =
      for {id, emb} <- [{"a", [1.0, 0.0]}, {"b", [1.0, 0.0]}, {"c", [-1.0, 0.0]}, {"d", nil}],
          do: %Intent{id: id, description: id, embedding: emb}

    tags = [%Tag{id: "tag1", label: "cloud"}, %Tag{id: "tag2", label: "sky"}]
    facts = for id <- ~w(f g h i), do: fact(id)

    links =
      for {id, tag} <- [{"f", "tag1"}, {"g", "tag2"}, {"h", "tag1"}, {"i", "tag1"}],
          do: {id, tag, :membership}

    {:ok, state} =
      IM.apply_changeset(
        %Changeset{
          additions: intents ++ tags ++ facts,
          links: links,
          metadata: %{"b" => private, "h" => private}
        },
        state
      )

    {:ok, [a], state} = IM.claim_work(:intents, 1, state)

    assert {:ok, %{candidates: [%{id: "c", score: -1.0, negative_digest: nil}]}, ^state} =
             IM.candidates(a, [], state)

    {:ok, [f], state} = IM.claim_work(:semantics, 1, state)

    assert {:ok, %{candidates: [%{id: "i", score: 1.0}], item: item}, ^state} =
             IM.candidates(f, [], state)

    assert Enum.sort(Map.keys(item.dependencies)) == ["f", "i"]
    assert {:ok, state} = IM.complete_work(%{item | negative_digest: "rejection"}, state)
    {:ok, items, state} = IM.claim_work(:semantics, 3, state)

    assert {:ok, %{candidates: [%{id: "f", negative_digest: "rejection"}]}, ^state} =
             IM.candidates(List.last(items), [], state)
  end

  @tag :tmp_dir
  test "local_merge_preserves_current_graph", %{tmp_dir: dir} do
    opts = [persistence: {DETS, path: Path.join(dir, "graph.dets")}]
    {:ok, state} = IM.init(opts)
    t1 = %Tag{id: "a", label: "cloud", aliases: ["short"]}
    t2 = %Tag{id: "b", label: "cloud platform", aliases: ["platform"]}

    cs = %Changeset{
      additions: [t1, t2, fact("f"), fact("g")],
      links: [{"a", "f", :membership}, {"b", "g", :membership}, {"a", "b", :sibling}],
      metadata: %{
        "a" => NodeMetadata.new(custom: %{key: :loser, extra: 1}),
        "b" => NodeMetadata.new(custom: %{key: :owner})
      }
    }

    {:ok, state} = IM.apply_changeset(cs, state)
    {:ok, [a], state} = IM.claim_work(:tags, 1, state)
    {:ok, evidence, state} = IM.candidates(a, [], state)
    assert evidence.subject.facts == ["fact f"]
    assert [%{id: "b", facts: ["fact g"]}] = evidence.candidates
    assert Enum.sort(Map.keys(evidence.item.dependencies)) == ~w(a b f g)

    assert {:ok, state} =
             IM.update_metadata(
               %{
                 "a" => %{state.metadata["a"] | access_count: 7},
                 "b" => %{state.metadata["b"] | access_count: 11}
               },
               state
             )

    neighbor = state.graph.nodes["g"]
    neighbor = %{neighbor | links: %{neighbor.links | hierarchical: MapSet.new(["a"])}}

    {:ok, state} =
      IM.apply_changeset(
        %Changeset{additions: [neighbor], links: [{"a", "g", :provenance}]},
        state
      )

    state = drain(:semantics, state)
    assert {:ok, false, _} = IM.work_available?(:semantics, state)

    expect(MockLLM, :chat_structured, fn _, _, _ ->
      {:ok, %Mnemosyne.LLM.Response{content: %{match: 1}, model: "test", usage: %{}}}
    end)

    expect(MockEmbedding, :embed_batch, fn _, _ ->
      {:ok, %Mnemosyne.Embedding.Response{vectors: [[0.0, 1.0]], model: "test", usage: %{}}}
    end)

    config = %Config{
      llm: %{model: "test", opts: %{}},
      embedding: %{model: "test", opts: %{}},
      overrides: %{}
    }

    assert {:merge, decision} =
             Policy.decide(evidence, config: config, llm: MockLLM, embedding: MockEmbedding)

    assert {:ok, state} = IM.commit_merge(evidence.item, decision, state)
    assert {:error, :stale} = IM.commit_merge(evidence.item, decision, state)
    assert :store == MaintenanceBackend.execution(IM)
    assert {:ok, %{semantics: 2, tags: 1}, ^state} = IM.pending(state)
    {DETS, handle} = state.persistence
    :ok = :dets.close(handle.ref)
    {:ok, state} = IM.init(opts)
    {DETS, handle} = state.persistence
    on_exit(fn -> :dets.close(handle.ref) end)
    assert {:ok, %{semantics: 2, tags: 1}, ^state} = IM.pending(state)
    assert state.graph.nodes["a"] == nil and state.metadata["a"] == nil
    assert %{access_count: 18, custom: %{key: :owner, extra: 1}} = state.metadata["b"]
    assert state.graph.nodes["b"].aliases == ["platform", "cloud", "short"]
    assert state.graph.nodes["b"].embedding == [0.0, 1.0]
    assert state.graph.nodes["g"].links.hierarchical == MapSet.new(["b"])
    assert state.graph.nodes["b"].links.hierarchical == MapSet.new(["g"])
    assert state.graph.nodes["g"].links.provenance == MapSet.new(["b"])
    assert state.graph.nodes["f"].links.membership == MapSet.new(["b"])
    assert state.graph.nodes["b"].links.sibling == MapSet.new()
    assert state.graph.nodes["b"].links.membership == MapSet.new(["f", "g"])
    state = drain(:tags, drain(:semantics, state))

    {:ok, state} =
      IM.apply_changeset(
        %Changeset{additions: [state.graph.nodes["b"]], metadata: %{"b" => state.metadata["b"]}},
        state
      )

    assert {:ok, %{semantics: 0, intents: 0, tags: 0}, ^state} = IM.pending(state)
  end

  test "lexical evidence caps candidates and facts after scoping, and edited prompt facts wake the short name" do
    {:ok, state} = IM.init([])
    short = %Tag{id: "a", label: "cloud"}
    tags = for i <- 1..7, do: %Tag{id: "t#{i}", label: "cloud #{i}"}
    facts = for i <- 0..4, do: fact("f#{i}")
    links = for f <- facts, do: {"t2", f.id, :membership}
    private = NodeMetadata.new(audience: [{"team", "red"}])

    {:ok, state} =
      IM.apply_changeset(
        %Changeset{
          additions: [short | tags ++ facts],
          links: links,
          metadata: %{"t1" => private, "f0" => private}
        },
        state
      )

    {:ok, [a], state} = IM.claim_work(:tags, 1, state)
    assert {:ok, evidence, ^state} = IM.candidates(a, [], state)
    assert Enum.map(evidence.candidates, & &1.id) == ~w(t2 t3 t4 t5 t6)
    assert hd(evidence.candidates).facts == ["fact f1", "fact f2", "fact f3"]
    assert Enum.sort(Map.keys(evidence.item.dependencies)) == ~w(a f1 f2 f3 t2 t3 t4 t5 t6)

    {:ok, state} =
      IM.apply_changeset(
        %Changeset{additions: [%{state.graph.nodes["f1"] | proposition: "changed"}]},
        state
      )

    assert {:error, :stale} = IM.complete_work(evidence.item, state)
    assert {:ok, [a], state} = IM.claim_work(:tags, 1, state)

    assert {:ok, %{candidates: [%{facts: ["changed" | _]} | _]}, ^state} =
             IM.candidates(a, [], state)
  end

  @tag :tmp_dir
  test "raw additions without timestamps retain the same age on DETS reopen and replay", %{
    tmp_dir: dir
  } do
    opts = [persistence: {DETS, path: Path.join(dir, "raw.dets")}]
    cs = %Changeset{additions: [fact("f")], metadata: %{"f" => NodeMetadata.new(access_count: 7)}}
    {:ok, state} = IM.init(opts)
    {:ok, state} = IM.apply_changeset(cs, state)
    state = drain(:semantics, state)
    created = state.graph.nodes["f"].created_at
    {DETS, handle} = state.persistence
    :ok = :dets.close(handle.ref)
    {:ok, state} = IM.init(opts)
    {DETS, handle} = state.persistence
    on_exit(fn -> :dets.close(handle.ref) end)
    assert state.graph.nodes["f"].created_at == created
    assert state.metadata["f"].access_count == 7
    {:ok, state} = IM.apply_changeset(cs, state)
    assert {:ok, %{semantics: 0}, ^state} = IM.pending(state)
  end

  defp drain(op, state) do
    {:ok, items, state} = IM.claim_work(op, 100, state)

    Enum.reduce(items, state, fn item, state ->
      {:ok, evidence, state} = IM.candidates(item, [], state)
      {:ok, state} = IM.complete_work(evidence.item, state)
      state
    end)
  end

  defp fact(id),
    do: %Semantic{id: id, proposition: "fact " <> id, confidence: 1.0, embedding: [1.0, 0.0]}
end
