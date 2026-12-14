# Graph Maintenance

Mnemosyne records pending work. Your application decides when to run it. Ingestion stores the graph before returning, but it does not wait for similarity checks or merge decisions. Without a worker, similar Intents can coexist indefinitely.

## Run one batch

```elixir
alias Mnemosyne.Maintenance

{:ok, counts} = Maintenance.pending("my-repo")
{:ok, tags} = Maintenance.consolidate_tags("my-repo", batch_size: 50)
{:ok, intents} = Maintenance.consolidate_intents("my-repo", batch_size: 50)
{:ok, facts} = Maintenance.consolidate_semantics("my-repo", batch_size: 25)
```

These are the default batch sizes. Choose `1..1000`. Pass `supervisor:` for a custom supervisor and trusted `authorization:` for a protected repo. Membership is required for both work and counts. Each call waits for storage and examines at most the batch size, including stale items. `checked` equals `merged + skipped`. A skip can mean no match, deletion or a superseded claim.

`remaining?` means more work can be claimed **now**. `pending/2` counts all outstanding `tags`, `intents` and `semantics`, including delayed and leased items. On `{:error, reason}`, retry the operation: earlier merges stand and a failed item can become available later. Model calls may repeat after a crash. InMemory with DETS saves pending work across normal restarts but cannot commit graph and work records as one transaction.

## Scheduling with Oban

Oban is optional. This example belongs in an application that already uses it. `MyApp.Memory.open_scope/1` is application code: resolve the trusted tenant, open the correct repo and return its ID and options (`supervisor:` and `authorization:`). Never put credentials or authorization claims in job arguments.

```elixir
defmodule MyApp.DrainMemory do
  use Oban.Worker, queue: :maintenance
  alias Mnemosyne.Maintenance

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"scope" => scope, "operation" => operation}}) do
    with {:ok, repo_id, opts} <- MyApp.Memory.open_scope(scope),
         {:ok, result} <- run(operation, repo_id, opts) do
      if result.remaining?, do: {:snooze, 1}, else: :ok
    end
  end

  defp run("tags", id, opts), do: Maintenance.consolidate_tags(id, opts)
  defp run("intents", id, opts), do: Maintenance.consolidate_intents(id, opts)
  defp run("semantics", id, opts), do: Maintenance.consolidate_semantics(id, opts)
end
```

The `with` returns errors to [Oban for retry](https://hexdocs.pm/oban/Oban.Worker.html). Enqueue after ingestion and run a periodic sweep over every managed scope and all three operations. A sweep recovers missed notifications, expired leases and delayed failures even when the last batch returned `remaining?: false`. Job uniqueness at insertion does not prevent concurrent execution.

## Tag Consolidation

```elixir
:ok = Mnemosyne.consolidate_tags("my-repo")
```

Ingestion already reuses a Tag when a new label differs only by case or separators, or matches an alias. Tag consolidation handles what that cannot: plural forms, different labels for the same entity, and duplicates already in the graph. Tags are compared inside one audience, in two steps:

- Tags whose labels differ only by case, separators or plural form are matched without an LLM call. Changing the survivor's aliases still requires an embedding. Plurals are detected by singularizing each word longer than three characters with [Inflex](https://hex.pm/packages/inflex), so short acronyms such as "IO" and "iOS" stay apart.
- A Tag whose words are a subset of a longer Tag ("John" and "John Doe"), or that spells its initials ("MCP" and "Model Context Protocol"), is sent to the LLM with at most five eligible candidates and up to three facts linked to each label. The LLM picks one candidate or none.

For a confirmed fuzzy match the fuller label survives. For equal keys, the most linked Tag wins, then the oldest, then the smallest ID. It receives the other Tag's links and metadata, stores the merged label in its `aliases`, and is re-embedded from its label and aliases. From then on, ingestion attaches that alias to the surviving Tag without an LLM call.

A merge cannot be undone, and a learned alias applies to every later use of that label. The LLM is told to answer "none" when the facts do not settle the question or when several candidates fit, so an ambiguous "John" stays a separate Tag. Incremental backends remember negative decisions so unchanged evidence need not be judged again. New evidence can reopen a decision. Labels with no lexical relation ("k8s" and "Kubernetes") are not compared.

The prompt step is `:merge_tag`, for model overrides and profile overlays. Completion is reported as `:tag_consolidation_completed` with `checked`, `merged`, `deleted` and `deleted_ids`.

## Intent Consolidation

`Mnemosyne.Maintenance.consolidate_intents/2` compares the nearest same-audience intent by raw cosine similarity. `intent_identity_threshold` controls direct reuse and `intent_merge_threshold` controls model synthesis and re-embedding. These checks are deferred even for intents extracted in the same batch.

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

Prefer tags before semantics. A tag merge can create shared neighborhoods and requeue affected facts, so a later sweep also handles the reverse order.

The top-level `Mnemosyne.consolidate_tags/2` and `Mnemosyne.consolidate_semantics/2` calls shown above are compatibility triggers. `:ok` means admission only. A busy slot returns an error. On capable backends each runs one pending batch and reports `remaining?` in completion metadata. Neither forces re-evaluation nor drains a backlog. Use `Mnemosyne.Maintenance` for scheduled jobs.

Backends without the [maintenance capability](custom-backends.md#incremental-maintenance) keep legacy tag and semantic triggers. Batch calls and counts return `{:error, :unsupported_backend}` instead of scanning. Intent merging does not return to the write path.

## Next Steps

- [Core Concepts](core-concepts.md)
- [Retrieval and Recall](retrieval-and-recall.md)
- [Custom Backends](custom-backends.md)
- [Notifier](notifier.md)
