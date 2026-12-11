# Graph Maintenance

Mnemosyne provides explicit operations for merging duplicate Tags, merging near-duplicate semantic knowledge and pruning low-utility graph nodes.

## Tag Consolidation

```elixir
:ok = Mnemosyne.consolidate_tags("my-repo")
```

Ingestion already reuses a Tag when a new label differs only by case or separators, or matches an alias. Tag consolidation handles what that cannot: plural forms, different labels for the same entity, and duplicates already in the graph. Tags are compared inside one audience, in two steps:

- Tags whose labels differ only by case, separators or plural form are merged without a model call. Plurals are detected by singularizing each word longer than three characters with [Inflex](https://hex.pm/packages/inflex), so short acronyms such as "IO" and "iOS" stay apart.
- A Tag whose words are a subset of a longer Tag ("John" and "John Doe"), or that spells its initials ("MCP" and "Model Context Protocol"), is sent to the LLM with all its candidates and up to three facts linked to each label. The LLM picks one candidate or none.

The longer label survives. It receives the other Tag's links and metadata, stores the merged label in its `aliases`, and is re-embedded from its label and aliases. From then on, ingestion attaches that alias to the surviving Tag without an LLM call.

A merge cannot be undone, and a learned alias applies to every later use of that label. The LLM is told to answer "none" when the facts do not settle the question or when several candidates fit, so an ambiguous "John" stays a separate Tag. Rejected candidates are judged again on the next run, so the LLM cost grows with the number of short Tags that have longer look-alikes. Labels with no lexical relation ("k8s" and "Kubernetes") are not compared.

The prompt step is `:merge_tag`, for model overrides and profile overlays. Completion is reported as `:tag_consolidation_completed` with `checked`, `merged`, `deleted` and `deleted_ids`.

## Semantic Consolidation

```elixir
:ok = Mnemosyne.consolidate_semantics("my-repo")
```

Consolidation finds semantic nodes connected through shared Tags, compares embeddings, and asks the LLM whether the strongest candidate pair should merge. The higher decay-scored node survives; accepted merged content is re-embedded, links and metadata transfer, and the redundant node is deleted.

The default similarity threshold is `0.7`. Raise it to reduce LLM calls:

```elixir
:ok = Mnemosyne.consolidate_semantics("my-repo", threshold: 0.85)
```

Run consolidation after large ingestion batches that may contain overlapping facts.

## Node Decay

```elixir
:ok = Mnemosyne.decay_nodes("my-repo")
```

Decay scores the selected node types using recency, frequency, and reward without query relevance:

```
score = recency_factor * frequency_factor * reward_factor
```

Nodes below the threshold are deleted, then orphaned Tag and Intent routing nodes are cleaned up.

```elixir
# More aggressive pruning
:ok = Mnemosyne.decay_nodes("my-repo", threshold: 0.2)

# Only semantic nodes
:ok = Mnemosyne.decay_nodes("my-repo", node_types: [:semantic])
```

The scoring parameters (`lambda`, `k`, `base_floor`, and `beta`) come from each node type's value-function config.

## Permanent Source Identity

Maintenance changes graph content only. Ingestion records are permanent control records outside the graph, so consolidation, decay, direct node deletion, and graph repair do not clear a source ID.

If maintenance removes nodes listed in an ingestion receipt, submitting the same repo-scoped source and payload again returns the exact original receipt. It does not recreate the removed memory. Reusing that source ID with a different payload still returns a source-conflict error.

## Operational Ordering

Each repository has one non-queued maintenance slot. If two maintenance operations are requested back to back, the second request is dropped while the first is active.

When several are needed, run tag consolidation first, semantic consolidation second and decay last, triggering each only after the previous one's notifier outcome (`:tag_consolidation_completed`, then `:consolidation_completed`). Merged Tags give semantic consolidation more candidate pairs, since it finds them through shared Tags. Otherwise, invoke the later operations manually. Mnemosyne does not schedule maintenance operations.

## Next Steps

- [Core Concepts](core-concepts.md)
- [Retrieval and Recall](retrieval-and-recall.md)
- [Custom Backends](custom-backends.md)
- [Notifier](notifier.md)
