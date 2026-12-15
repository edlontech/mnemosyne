# Mnemosyne

An Elixir implementation of task-agnostic agentic memory for LLM agents, based on the [PlugMem](https://arxiv.org/abs/2603.03296) architecture.

Mnemosyne turns completed agent trajectories into episodic, semantic, and procedural knowledge in a queryable graph. Applications own in-progress work; Mnemosyne accepts complete histories through one blocking ingestion operation.

## Installation

Add `mnemosyne` to your dependencies:

```elixir
def deps do
  [
    {:mnemosyne, "~> 0.12.0-rc.0"} # x-release-please-version
  ]
end
```

## Quick Start

Start Mnemosyne with LLM and embedding adapters:

```elixir
children = [
  {Mnemosyne.Supervisor,
    config: %Mnemosyne.Config{
      llm: %{model: "gpt-4o-mini", opts: %{}},
      embedding: %{model: "text-embedding-3-small", opts: %{}}
    },
    llm: MyApp.LLMAdapter,
    embedding: MyApp.EmbeddingAdapter}
]
```

Open an isolated graph repository:

```elixir
{:ok, _pid} =
  Mnemosyne.open_repo("my-project",
    backend:
      {Mnemosyne.GraphBackends.InMemory,
       persistence:
         {Mnemosyne.GraphBackends.Persistence.DETS,
          path: "priv/memory/my-project.dets"}}
  )
```

Submit a caller-owned complete trajectory. Steps are processed in list order and `metadata` is part of the payload identity.

```elixir
trajectory = %Mnemosyne.Trajectory{
  source_id: "trip-planning-42",
  goal: "Help the user plan a trip",
  steps: [
    %{
      observation: "The user wants to visit Tokyo",
      action: "Asked about travel dates"
    },
    %{
      observation: "The user plans to travel next March for two weeks",
      action: "Suggested a two-week itinerary"
    }
  ],
  metadata: %{agent: "planner", schema: 1}
}

{:ok, %Mnemosyne.IngestionReceipt{} = receipt} =
  Mnemosyne.ingest("my-project", trajectory)
```

`ingest/3` returns only after storage succeeds and the receipt's nodes are query-visible. A retry with the same repo, `source_id`, and payload returns the exact original receipt, including `node_ids` and `stored_at`. Reusing that source ID for a different goal, ordered steps, metadata, or fingerprint version returns a source-conflict error.

Trajectory metadata is also stored on each extracted node as `Mnemosyne.NodeMetadata.custom`. Retrieve it with `Mnemosyne.get_metadata("my-project", receipt.node_ids)`. It does not affect recall filtering or scoring and is not sent to LLMs. See [Custom Node Metadata](guides/trajectory-ingestion.md#custom-node-metadata) for merge behavior.

Recall stored knowledge later:

```elixir
{:ok, memories} =
  Mnemosyne.recall("my-project", "What are the user's travel preferences?")
```

For an active task, pass caller-owned context explicitly. Context affects the query but is not stored; `source_id` is optional correlation metadata.

```elixir
{:ok, memories} =
  Mnemosyne.recall("my-project", "What should I ask next?",
    source_id: "trip-planning-43",
    context: %{
      goal: "Plan the user's next trip",
      recent_steps: [
        %{
          observation: "The user is considering Kyoto",
          action: "Compared seasonal weather"
        }
      ]
    }
  )
```

## Memory Model

- **Episodic memory** records observation-action-reward experience.
- **Semantic memory** stores factual propositions distilled from experience.
- **Procedural memory** stores reusable instructions with conditions and outcomes.
- **Tags** and **Intents** route retrieval through related knowledge.
- **Source** nodes preserve provenance to the caller's stable source ID.

During ingestion, Mnemosyne creates an internal episode, annotates each ordered step, detects coherent extraction boundaries, and produces one graph changeset. The repository's `MemoryStore` serializes the final write while extraction for different source IDs can run concurrently.

## Sensitive Memories

Repos can opt into Cedar authorization with `access_control: [policy: :membership_and_audience]` when opened. Protected trajectories require an explicit, immutable audience; the application supplies trusted identity and membership through `authorization:` on ingestion and reads. Custom Cedar audience policies are supported without bypassing repo membership.

See [Access Control](guides/access-control.md) for setup, protected API boundaries, and custom-backend limitations.

## Ingestion Guarantees

Source IDs are stable and repo-scoped: the same string can identify independent payloads in different repositories. Equal concurrent calls for a pending source coalesce into one extraction and receive the same receipt. The first admitted call supplies the execution configuration for that shared work.

Per-call `config`, `llm`, `embedding`, and `llm_opts` change ingestion execution only. The config supplies options for ordinary trajectory embedding calls. Intent merging runs separately using the repository configuration, not per-call `embedding_opts`. None of these options enter payload identity or rebuild an already stored source. Applications own unfinished steps, recovery after an error, and concurrency policy before submitting complete trajectories.

## Architecture

```mermaid
graph TD
    Agent[Your Agent] -->|open_repo / ingest / recall| API[Mnemosyne API]
    API --> RepoSup[RepoSupervisor\nDynamicSupervisor]
    RepoSup --> Store1[MemoryStore\nProject A]
    RepoSup --> Store2[MemoryStore\nProject B]
    Store2 --> Backend2[GraphBackend]
    Store1 --> Ingestion[Ingestion Pipeline]
    Ingestion --> Episode[Episode Pipeline]
    Episode --> Structuring[Structuring Pipeline]
    Structuring -->|Changeset| Store1
    Store1 --> WriteLane[Write lane\nfinal merging + receipt + record + CAS]
    WriteLane --> Backend1[GraphBackend]
    Store1 --> Retrieval[Retrieval + Reasoning]
    Retrieval --> Backend1
```

Each repository has its own `MemoryStore` and backend. The built-in `InMemory` backend can persist to DETS; custom backends implement `Mnemosyne.GraphBackend`.

## Maintenance and Events

Schedule `Mnemosyne.Maintenance.consolidate_tags/2`, `consolidate_intents/2` and `consolidate_semantics/2` in your application. Each waits for one [bounded batch](guides/graph-maintenance.md#run-one-batch). Ingestion still resolves exact tags but no longer merges similar intents. Without maintenance they remain separate. The top-level tag and semantic triggers acknowledge admission only and return an error when busy.

`Mnemosyne.decay_nodes/2` removes low-utility graph nodes. Ingestion identity records remain after graph deletion or decay, so retrying a deleted source returns its original receipt rather than recreating memory. `Mnemosyne.forget/3` is the explicit undo: it deletes the nodes an ingestion produced, prunes orphaned tags and intents, and removes the identity record so the source ID can be ingested again.

`Mnemosyne.Notifier` emits authoritative ingestion, recall, graph-write, and maintenance outcomes. Notifier failures are isolated from memory operations.

## Guides

- [Getting Started](guides/getting-started.md)
- [Core Concepts](guides/core-concepts.md)
- [Trajectory Ingestion](guides/trajectory-ingestion.md)
- [Extraction Profiles](guides/extraction-profiles.md)
- [Retrieval and Recall](guides/retrieval-and-recall.md)
- [Access Control](guides/access-control.md)
- [Custom Backends](guides/custom-backends.md)
- [Custom Adapters](guides/custom-adapters.md)
- [Multi-Repository Isolation](guides/multi-repo.md)
- [Graph Maintenance](guides/graph-maintenance.md)
- [Notifier](guides/notifier.md)

## Acknowledgments

Inspired by [PlugMem: A Task-Agnostic Plugin Memory Module for LLM Agents](https://arxiv.org/abs/2603.03296) by Ke Yang et al.
