# Graph Maintenance

Mnemosyne provides background operations for pruning low-utility nodes, validating episodic grounding, and repairing dangling links. These operations use existing graph data and do not call model providers.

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

## Episodic Validation

`Mnemosyne.validate_episodic("my-repo")` follows provenance links from semantic and procedural nodes to their source evidence. It lowers the cumulative reward of nodes with weak or missing grounding; it does not delete them.

## Graph Repair

`Mnemosyne.repair_graph("my-repo")` removes link references to missing nodes and prunes orphaned Tag and Intent routing nodes. Use it when the graph may contain stale link IDs.

## Admission and Completion

`:ok` means the operation was accepted, not that it finished. To observe completion, use the [Notifier](notifier.md) events `:decay_completed`, `:validation_completed`, and `:repair_completed`. Pass `supervisor:` when using a custom supervisor. For protected repos, pass trusted `authorization:` as described in [Access Control](access-control.md#maintenance-and-backends).

The repo accepts only one of these operations at a time. A second request while one is queued or running returns `{:error, %Mnemosyne.Errors.Invalid.AccessError{reason: :maintenance_busy}}`. In an unprotected repo, an accepted operation can wait behind a write. In a protected repo, an active write or ingestion also causes a busy error.

## Permanent Source Identity

Ingestion records are permanent control records outside the graph. Decay, direct node deletion, and graph repair do not clear a source ID.

If nodes listed in an ingestion receipt are removed, submitting the same repo-scoped source and payload again returns the exact original receipt. It does not recreate the removed memory. Reusing that source ID with a different payload still returns a source-conflict error. To remove an ingestion record deliberately, use `Mnemosyne.forget/3`.

## Next Steps

- [Core Concepts](core-concepts.md)
- [Retrieval and Recall](retrieval-and-recall.md)
- [Custom Backends](custom-backends.md)
- [Notifier](notifier.md)
