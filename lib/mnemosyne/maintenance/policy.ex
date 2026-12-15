defmodule Mnemosyne.Maintenance.Policy do
  @moduledoc """
  Decides one maintenance item from its bounded evidence, without graph reads.

  Reuses the consolidators' keys, prompts, thresholds and survivor rules on
  projected candidates. Only candidates other than the subject and in its
  audience (`nil` counts as `:repo`) are eligible.

    * Tags: equal singular keys merge without a model call into the most
      linked, then oldest, then smallest ID. Otherwise the subject is judged
      as the short label against its fuller candidates, or, when it has none,
      its top-ranked shorter candidate is judged against the fuller tags in
      the evidence. Prompts hold at most five candidates and three facts per
      label. The fuller label survives, and the survivor is re-embedded only
      when its aliases change.
    * Intents: the nearest raw cosine candidate is reused above the identity
      threshold and synthesized by the model above the merge threshold. The
      older intent survives, then the smaller ID.
    * Semantics: the strongest candidate above the threshold is prompted in
      chronological order and the higher decay score survives.

  A rejection returns `{:keep, item}` with a negative digest of the operation,
  the ordered prompt inputs, the participants' revisions and the policy
  settings. The model is not asked again while the subject or a participant
  carries that digest. Failed or malformed model and embedding calls return
  `{:error, reason}` and are never recorded as rejections.

  ## Options

    * `:config` - `%Mnemosyne.Config{}` (required)
    * `:llm` - LLM adapter module (required)
    * `:embedding` - embedding adapter module (required)
    * `:model_context` - `%Mnemosyne.ModelCall.Context{}` for model telemetry
    * `:threshold` - semantic similarity a pair must exceed (default `0.7`)
  """

  alias Mnemosyne.Config
  alias Mnemosyne.MaintenanceBackend
  alias Mnemosyne.Pipeline.IntentMerger
  alias Mnemosyne.Pipeline.SemanticConsolidator
  alias Mnemosyne.Pipeline.TagConsolidator
  alias Mnemosyne.Pipeline.TagKeys

  @doc """
  Returns `{:merge, decision}` for an approved merge, `{:keep, item}` with the
  observed dependencies and, when judged, the negative digest, or
  `{:error, reason}` when a model or embedding call fails.
  """
  @spec decide(MaintenanceBackend.evidence(), keyword()) ::
          {:merge, MaintenanceBackend.decision()}
          | {:keep, MaintenanceBackend.item()}
          | {:error, term()}
  def decide(%{item: item, subject: subject, candidates: candidates}, opts) do
    audience = audience(subject)
    eligible = Enum.filter(candidates, &(&1.id != subject.id and audience(&1) == audience))

    case decide_operation(item.operation, subject, eligible, opts) do
      {:keep, digest} ->
        observed = Map.new([subject | candidates], &{&1.id, &1.revision})

        {:keep,
         %{item | dependencies: Map.merge(observed, item.dependencies), negative_digest: digest}}

      decided ->
        decided
    end
  end

  defp decide_operation(:tags, subject, candidates, opts) do
    subject = tag_entry(subject)
    entries = candidates |> Enum.map(&tag_entry/1) |> Enum.reject(&(&1.tokens == []))

    equal = Enum.filter(entries, &(&1.key == subject.key))

    cond do
      subject.tokens == [] -> {:keep, nil}
      equal == [] -> judge_tags(subject, entries, opts)
      true -> merge_equal(subject, equal, opts)
    end
  end

  defp decide_operation(:intents, subject, candidates, opts) do
    with %{} = candidate <- nearest(candidates, fn _score -> true end),
         strategy when strategy != :no_match <-
           IntentMerger.classify(candidate.score, Keyword.fetch!(opts, :config)) do
      [survivor, loser] = Enum.sort_by([subject, candidate], &age_rank/1)
      merge_intents(strategy, survivor, loser, opts)
    else
      _ -> {:keep, nil}
    end
  end

  defp decide_operation(:semantics, subject, candidates, opts) do
    threshold = Keyword.get(opts, :threshold, SemanticConsolidator.default_threshold())

    case nearest(candidates, &(&1 > threshold)) do
      nil -> {:keep, nil}
      candidate -> judge_semantics(subject, candidate, threshold, opts)
    end
  end

  defp tag_entry(projection) do
    tag =
      TagConsolidator.normalize_tag(%{
        id: projection.id,
        label: projection.label,
        aliases: Map.get(projection, :aliases) || []
      })

    key = TagKeys.singular(tag.label)
    members = Map.get(projection, :membership_count, 0)

    Map.merge(tag, %{
      key: key,
      tokens: String.split(key),
      facts: Map.get(projection, :facts, []),
      revision: projection.revision,
      negative_digest: projection.negative_digest,
      rank: TagConsolidator.survivor_rank(members, projection.created_at, projection.id),
      fuzzy_rank: {-members, projection.id}
    })
  end

  defp merge_equal(subject, equal, opts) do
    [survivor, next | _rest] = Enum.sort_by([subject | equal], & &1.rank)
    loser = if survivor.id == subject.id, do: next, else: subject
    merge_tags(survivor, loser, opts)
  end

  defp judge_tags(subject, entries, opts) do
    case orient(subject, entries) do
      nil -> {:keep, nil}
      {short, fuller} -> judge_tags(subject, short, fuller, opts)
    end
  end

  defp judge_tags(subject, short, fuller, opts) do
    prompt = TagConsolidator.prompt(prompt_entry(short), Enum.map(fuller, &prompt_entry/1))
    digest = digest(:tags, prompt, [short | fuller], :merge_tag, nil, opts)

    if suppressed?(digest, [subject, short | fuller]) do
      {:keep, digest}
    else
      case TagConsolidator.judge(prompt, opts) do
        {:ok, :none} -> {:keep, digest}
        {:ok, {:match, index}} -> merge_tags(Enum.at(fuller, index - 1), short, opts)
        {:error, _reason} = error -> error
      end
    end
  end

  # The short label is judged against its fuller tags in the evidence.
  defp orient(subject, entries) do
    case fuller_than(subject, entries) do
      [] -> orient_shorter(subject, entries)
      fuller -> {subject, fuller}
    end
  end

  defp orient_shorter(subject, entries) do
    case Enum.filter(entries, &TagKeys.candidate?(&1.tokens, subject.tokens)) do
      [] ->
        nil

      shorter ->
        short = Enum.min_by(shorter, & &1.fuzzy_rank)
        {short, fuller_than(short, [subject | entries])}
    end
  end

  defp fuller_than(short, entries) do
    entries
    |> Enum.filter(&TagKeys.candidate?(short.tokens, &1.tokens))
    |> Enum.sort_by(& &1.fuzzy_rank)
    |> Enum.take(5)
  end

  defp prompt_entry(entry), do: %{label: entry.label, facts: entry.facts}

  defp merge_tags(survivor, loser, opts) do
    aliases = TagConsolidator.merged_aliases(survivor, [loser])
    decision = %{survivor: survivor.id, loser: loser.id, label: survivor.label, aliases: aliases}

    if aliases == survivor.aliases do
      {:merge, decision}
    else
      with {:ok, [%{embedding: embedding}]} <-
             TagConsolidator.embed([%{label: survivor.label, aliases: aliases}], opts) do
        {:merge, Map.put(decision, :embedding, embedding)}
      end
    end
  end

  defp merge_intents(:identity, survivor, loser, _opts),
    do: {:merge, %{survivor: survivor.id, loser: loser.id}}

  defp merge_intents(:merge, survivor, loser, opts) do
    with {:ok, description, embedding} <-
           IntentMerger.synthesize(survivor.description, loser.description, opts) do
      {:merge,
       %{
         survivor: survivor.id,
         loser: loser.id,
         description: description,
         embedding: embedding
       }}
    end
  end

  defp age_rank(%{created_at: nil, id: id}), do: {0, id}
  defp age_rank(%{created_at: created, id: id}), do: {DateTime.to_unix(created, :microsecond), id}

  defp judge_semantics(subject, candidate, threshold, opts) do
    [a, b] = Enum.sort_by([subject, candidate], & &1.id)
    metadata = %{a.id => Map.get(a, :metadata), b.id => Map.get(b, :metadata)}
    {earlier, later} = SemanticConsolidator.order_by_creation(a, b, metadata)
    inputs = {earlier.proposition, later.proposition}
    digest = digest(:semantics, inputs, [a, b], :merge_semantic, threshold, opts)

    if suppressed?(digest, [a, b]) do
      {:keep, digest}
    else
      case SemanticConsolidator.judge(earlier.proposition, later.proposition, opts) do
        {:ok, :keep_both} ->
          {:keep, digest}

        {:ok, {:merge, statement, embedding}} ->
          params = SemanticConsolidator.decay_params(Keyword.fetch!(opts, :config))
          {survivor, loser} = SemanticConsolidator.pick_winner_loser(a.id, b.id, metadata, params)

          {:merge,
           %{survivor: survivor, loser: loser, proposition: statement, embedding: embedding}}

        {:error, _reason} = error ->
          error
      end
    end
  end

  # Strongest qualifying score, smallest ID on a tie. A missing score means
  # a missing embedding.
  defp nearest(candidates, qualifies?) do
    candidates
    |> Enum.filter(&(is_number(Map.get(&1, :score)) and qualifies?.(&1.score)))
    |> Enum.min_by(&{-&1.score, &1.id}, fn -> nil end)
  end

  defp audience(projection), do: projection.audience || :repo

  defp suppressed?(digest, participants),
    do: Enum.any?(participants, &(&1.negative_digest == digest))

  defp digest(operation, inputs, participants, step, threshold, opts) do
    config = Keyword.fetch!(opts, :config)
    revisions = participants |> Enum.map(&{&1.id, &1.revision}) |> Enum.sort()

    settings =
      {Config.llm_opts(config, step, []), Config.resolve_overlay(config, step), threshold}

    term = {operation, inputs, revisions, settings}
    :crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic]))
  end
end
