# Graph Maintenance

Mnemosyne provides maintenance operations for pruning low-utility nodes, validating episodic grounding, and repairing dangling links. These operations use existing graph data and do not call model providers.

## Node Decay

```elixir
{:ok, summary} = Mnemosyne.decay_nodes("my-repo")
```

Decay scores the selected node types using recency, frequency, and reward without query relevance:

```
score = recency_factor * frequency_factor * reward_factor
```

Indexed backends process **one batch per call**, not the entire repo. The defaults are 500 candidates, a threshold of `0.1`, and types `[:semantic, :procedural]`. A node at the threshold survives. The batch also removes Tags and Intents left without links by those deletions. Use `repair_graph/2` for unrelated orphans.

```elixir
def drain_decay(repo, cursor \\ nil) do
  case Mnemosyne.decay_nodes(repo, batch_size: 100, cursor: cursor) do
    {:ok, %{cursor: nil}} -> :ok
    {:ok, %{cursor: next}} -> drain_decay(repo, next)
    {:error, reason} -> {:error, reason}
  end
end
```

`decay_nodes/2` waits for the batch to finish. Its summary includes `checked`, `deleted`, `deleted_ids`, `more?` and `cursor`. A job runner can save the opaque cursor string for its next job instead of looping. Stop at `cursor: nil`. Keep the repo and scoring options unchanged and supply authorization on each call. A malformed or mismatched cursor returns `{:error, :invalid_cursor}`.

The cursor resumes after the last processed key using the first batch's cutoff time. It does not freeze the graph. Nodes inserted behind the cursor and later expirations wait for the next pass. Start periodic passes without a cursor. The limit excludes newly orphaned routing nodes, which also appear in `deleted_ids`.

The index predicts the first second below the threshold from the last access (or metadata creation time). A write refreshes the deadline. The backend checks the actual score again before deleting. Missing metadata still scores zero.

- Ecto checks at most 500 candidates per call and reports that count in `checked`. Changing a policy or threshold can require multiple batches of rechecks even if nothing is deleted. Keep the options stable while draining.
- InMemory builds the index on first use, after a restart, or when a type's policy changes. `checked` counts the selected population, not just due nodes. Deleting a batch still scans survivors to clean up links.
- Custom backends without `decay_batch/2` retain the original full pass and global orphan cleanup.

```elixir
# More aggressive pruning
{:ok, summary} = Mnemosyne.decay_nodes("my-repo", threshold: 0.2)

# Only semantic nodes
{:ok, summary} = Mnemosyne.decay_nodes("my-repo", node_types: [:semantic])
```

The scoring parameters (`lambda`, `k`, `base_floor`, and `beta`) come from each node type's value-function config.

## Episodic Validation

`Mnemosyne.validate_episodic("my-repo")` follows provenance links from semantic and procedural nodes to their source evidence. It lowers the cumulative reward of nodes with weak or missing grounding; it does not delete them.

## Graph Repair

`Mnemosyne.repair_graph("my-repo")` removes link references to missing nodes and prunes orphaned Tag and Intent routing nodes. Use it when the graph may contain stale link IDs.

## Admission and Completion

Decay returns the completed summary and also emits `:decay_completed`. Only validation and repair return `:ok` on acceptance; use the [Notifier](notifier.md) events `:validation_completed` and `:repair_completed` to observe completion. Pass `supervisor:` when using a custom supervisor. For protected repos, pass trusted `authorization:` as described in [Access Control](access-control.md#maintenance-and-backends).

The repo accepts only one of these operations at a time. A second request while one is queued or running returns `{:error, %Mnemosyne.Errors.Invalid.AccessError{reason: :maintenance_busy}}`. In an unprotected repo, an accepted operation can wait behind a write. In a protected repo, an active write or ingestion also causes a busy error.

## Permanent Source Identity

Ingestion records are permanent control records outside the graph. Decay, direct node deletion, and graph repair do not clear a source ID.

If nodes listed in an ingestion receipt are removed, submitting the same repo-scoped source and payload again returns the exact original receipt. It does not recreate the removed memory. Reusing that source ID with a different payload still returns a source-conflict error. To remove an ingestion record deliberately, use `Mnemosyne.forget/3`.

## Next Steps

- [Core Concepts](core-concepts.md)
- [Retrieval and Recall](retrieval-and-recall.md)
- [Custom Backends](custom-backends.md)
- [Notifier](notifier.md)
