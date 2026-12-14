defmodule Mnemosyne.GraphBackends.LocalWorkTest do
  use ExUnit.Case, async: true

  alias Mnemosyne.Graph
  alias Mnemosyne.Graph.Changeset
  alias Mnemosyne.Graph.Node.Episodic
  alias Mnemosyne.Graph.Node.Intent
  alias Mnemosyne.Graph.Node.Semantic
  alias Mnemosyne.Graph.Node.Tag
  alias Mnemosyne.GraphBackends.InMemory.Work
  alias Mnemosyne.GraphBackends.Persistence.DETS

  @moduletag :tmp_dir

  defp legacy_file(path) do
    {:ok, ps} = DETS.init(path: path)

    changeset =
      Changeset.new()
      |> Changeset.add_node(%Tag{id: "t1", label: "elixir"})
      |> Changeset.add_node(%Tag{id: "t2", label: "erlang"})
      |> Changeset.add_node(%Intent{id: "i1", description: "deploy"})
      |> Changeset.add_node(%Semantic{id: "s1", proposition: "a", confidence: 0.9})
      |> Changeset.add_node(%Semantic{id: "s2", proposition: "b", confidence: 0.9})
      |> Changeset.add_node(%Episodic{
        id: "e1",
        observation: "o",
        action: "a",
        state: "s",
        subgoal: "g",
        reward: 0.5,
        trajectory_id: "traj"
      })
      |> Changeset.add_link("t1", "s1", :membership)

    :ok = DETS.save(changeset, ps)
    :ok = :dets.close(ps.ref)
  end

  defp open(path) do
    {:ok, ps} = DETS.init(path: path)
    {:ok, graph, _metadata, _ingestions} = DETS.load(ps)
    {:ok, work} = Work.load(ps, graph)
    {ps, graph, work}
  end

  defp item(id, operation, revision, opts \\ []) do
    %{
      id: id,
      operation: operation,
      revision: revision,
      lease_token: "token",
      leased_until: 0,
      dependencies: Keyword.get(opts, :dependencies, %{}),
      negative_digest: Keyword.get(opts, :negative_digest)
    }
  end

  defp counts(tags, intents, semantics), do: %{tags: tags, intents: intents, semantics: semantics}

  test "reopen_does_not_reseed_drained_work", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "legacy.dets")
    legacy_file(path)

    {ps, _graph, work} = open(path)
    assert Work.counts(work) == counts(2, 1, 2)
    assert work.revisions == %{"t1" => 1, "t2" => 1, "i1" => 1, "s1" => 1, "s2" => 1}
    :ok = :dets.close(ps.ref)

    {ps, graph, work} = open(path)
    assert Enum.sort(Map.keys(graph.nodes)) == ["e1", "i1", "s1", "s2", "t1", "t2"]
    assert graph.nodes["t1"].links.membership == MapSet.new(["s1"])
    assert work.revisions["t1"] == 1

    work = work |> Work.touch(:tags, "t1") |> Work.touch(:tags, "t1")
    assert Work.counts(work) == counts(2, 1, 2)
    assert work.pending.tags["t1"] == 3

    assert {:error, :stale} = Work.complete(work, item("t1", :tags, 1))

    assert {:error, :stale} =
             Work.complete(work, item("i1", :intents, 1, dependencies: %{"t1" => 1}))

    {:ok, work} = Work.complete(work, item("t2", :tags, 1, negative_digest: "neg"))
    abandoned = item("s1", :semantics, 1)
    work = Work.remove(work, "s2")

    assert :ok = Work.save(work, ps)
    :ok = :dets.close(ps.ref)

    {ps, graph, work} = open(path)
    assert map_size(graph.nodes) == 6
    assert Work.counts(work) == counts(1, 1, 1)
    assert work.revisions == %{"t1" => 3, "t2" => 1, "i1" => 1, "s1" => 1}
    assert work.negatives == %{"t2" => "neg"}

    {:ok, work} = Work.complete(work, abandoned)
    {:ok, work} = Work.complete(work, item("t1", :tags, 3))
    {:ok, work} = Work.complete(work, item("i1", :intents, 1, dependencies: %{"t1" => 3}))
    assert :ok = Work.save(work, ps)
    :ok = :dets.close(ps.ref)

    {ps, _graph, work} = open(path)
    assert Work.counts(work) == counts(0, 0, 0)
    assert work.revisions == %{"t1" => 3, "t2" => 1, "i1" => 1, "s1" => 1}

    work = Work.touch(work, :tags, "t2")
    assert work.revisions["t2"] == 2
    assert work.negatives == %{}
    :ok = :dets.close(ps.ref)
  end

  test "without persistence work seeds from the graph and saves nothing" do
    graph = Graph.put_node(Graph.new(), %Tag{id: "t1", label: "elixir"})

    assert {:ok, work} = Work.load(nil, graph)
    assert Work.counts(work) == counts(1, 0, 0)
    assert :ok = work |> Work.touch(:tags, "t1") |> Work.save(nil)
  end

  test "save writes only the subjects changed since the last save", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "incremental.dets")
    legacy_file(path)
    {ps, _graph, work} = open(path)

    :ok = :dets.delete(ps.ref, {:work, "t2"})
    work = Work.touch(work, :tags, "t1")
    :ok = Work.save(work, ps)
    :ok = :dets.delete(ps.ref, {:work, "t1"})
    :ok = work |> Work.saved() |> Work.touch(:intents, "i1") |> Work.save(ps)
    :ok = :dets.close(ps.ref)

    {ps, _graph, work} = open(path)
    assert work.revisions == %{"i1" => 2, "s1" => 1, "s2" => 1}
    :ok = :dets.close(ps.ref)
  end

  test "storage errors surface from load and save", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "closed.dets")
    legacy_file(path)
    {ps, graph, work} = open(path)
    :ok = :dets.close(ps.ref)

    assert {:error, _} = Work.load(ps, graph)
    assert {:error, _} = work |> Work.touch(:tags, "t1") |> Work.save(ps)
  end
end
