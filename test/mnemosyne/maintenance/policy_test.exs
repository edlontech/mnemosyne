defmodule Mnemosyne.Maintenance.PolicyTest do
  use ExUnit.Case, async: true
  use Mimic

  alias Mnemosyne.Config
  alias Mnemosyne.Embedding
  alias Mnemosyne.LLM
  alias Mnemosyne.Maintenance.Policy
  alias Mnemosyne.MockEmbedding
  alias Mnemosyne.MockLLM
  alias Mnemosyne.NodeMetadata

  setup :set_mimic_from_context

  @config %Config{
    llm: %{model: "test:model", opts: %{}},
    embedding: %{model: "test:embed", opts: %{}},
    overrides: %{},
    value_function: %{module: Mnemosyne.ValueFunction.Default, params: %{}},
    intent_merge_threshold: 0.8,
    intent_identity_threshold: 0.95
  }

  @opts [config: @config, llm: MockLLM, embedding: MockEmbedding]

  defp evidence(operation, subject, candidates) do
    item = %{
      id: subject.id,
      operation: operation,
      revision: 1,
      lease_token: "lease",
      leased_until: 0,
      dependencies: %{},
      negative_digest: nil
    }

    %{item: item, subject: subject, candidates: candidates}
  end

  defp node(id, fields) do
    Map.merge(
      %{id: id, revision: 1, audience: nil, created_at: nil, negative_digest: nil},
      Map.new(fields)
    )
  end

  defp tag(id, label, fields \\ []) do
    node(id, [label: label, aliases: [], facts: [], membership_count: 0] ++ fields)
  end

  defp fact(id, proposition, metadata, fields \\ []) do
    node(id, [proposition: proposition, metadata: metadata] ++ fields)
  end

  defp forbid_model_calls do
    stub(MockLLM, :chat_structured, fn _, _, _ -> flunk("unexpected LLM call") end)
    stub(MockEmbedding, :embed, fn _, _ -> flunk("unexpected embedding call") end)
    stub(MockEmbedding, :embed_batch, fn _, _ -> flunk("unexpected embedding call") end)
  end

  defp respond(content) do
    parent = self()

    stub(MockLLM, :chat_structured, fn [_system, %{content: user}], _schema, _opts ->
      send(parent, {:prompt, user})
      {:ok, %LLM.Response{content: content, model: "test", usage: %{}}}
    end)
  end

  defp embed_as(vector) do
    parent = self()

    reply = fn texts ->
      send(parent, {:embedded, texts})
      vectors = Enum.map(texts, fn _ -> vector end)
      {:ok, %Embedding.Response{vectors: vectors, model: "test", usage: %{}}}
    end

    stub(MockEmbedding, :embed_batch, fn texts, _ -> reply.(texts) end)
    stub(MockEmbedding, :embed, fn text, _ -> reply.([text]) end)
  end

  test "decide_without_graph_reads" do
    forbid_model_calls()
    older = ~U[2026-01-01 00:00:00Z]

    exact =
      evidence(:tags, tag("tag_s", "Feature-Flag", membership_count: 1), [
        tag("tag_team", "feature flag", membership_count: 9, audience: :team),
        tag("tag_b", "feature flag", membership_count: 3, created_at: ~U[2026-02-01 00:00:00Z]),
        tag("tag_c", "Feature_Flag", membership_count: 3, created_at: older, audience: :repo),
        tag("tag_a", "FEATURE FLAG", membership_count: 3, created_at: older),
        tag("tag_x", "feature flag rollout", membership_count: 50)
      ])

    assert Policy.decide(exact, @opts) ==
             {:merge, %{survivor: "tag_a", loser: "tag_s", label: "feature flag", aliases: []}}

    embed_as([0.5, 0.5])

    plural =
      evidence(:tags, tag("tag_s", "Feature Flag", membership_count: 4, aliases: ["Toggle"]), [
        tag("tag_p", "feature flags", membership_count: 1, aliases: ["Flags"])
      ])

    assert Policy.decide(plural, @opts) ==
             {:merge,
              %{
                survivor: "tag_s",
                loser: "tag_p",
                label: "feature flag",
                aliases: ["toggle", "feature flags", "flags"],
                embedding: [0.5, 0.5]
              }}

    assert_received {:embedded, ["feature flag, toggle, feature flags, flags"]}

    respond(%{match: 2})

    longer =
      for {id, label, members} <- [
            {"t_doe", "John Doe", 6},
            {"t_ray", "John Ray", 2},
            {"t_smith", "John Smith", 5},
            {"t_zed", "John Zed", 1},
            {"t_lee", "John Lee", 4},
            {"t_park", "John Park", 3}
          ] do
        tag(id, label,
          membership_count: members,
          facts: ["#{id}_1", "#{id}_2", "#{id}_3", "#{id}_4"]
        )
      end

    fuzzy =
      evidence(
        :tags,
        tag("t_john", "John", membership_count: 2, facts: ["s_1", "s_2", "s_3", "s_4"]),
        [tag("t_max", "John Max", membership_count: 99, audience: :team), tag("t_jane", "Jane")] ++
          longer
      )

    assert Policy.decide(fuzzy, @opts) ==
             {:merge,
              %{
                survivor: "t_smith",
                loser: "t_john",
                label: "john smith",
                aliases: ["john"],
                embedding: [0.5, 0.5]
              }}

    assert_received {:prompt, prompt}
    assert prompt =~ ~s(Short label: "john"\n  - s_1\n  - s_2\n  - s_3\n)
    assert prompt =~ ~s(1. "john doe"\n  - t_doe_1\n  - t_doe_2\n  - t_doe_3\n\n2. "john smith")
    assert prompt =~ ~s(3. "john lee")
    assert prompt =~ ~s(4. "john park")
    assert prompt =~ ~s(5. "john ray")
    refute prompt =~ "s_4"
    refute prompt =~ "t_doe_4"
    refute prompt =~ "zed"
    refute prompt =~ "max"
    refute prompt =~ "jane"
    assert_received {:embedded, ["john smith, john"]}

    respond(%{match: 1})

    reverse =
      evidence(
        :tags,
        Enum.find(longer, &(&1.id == "t_doe")),
        [
          tag("t_john", "John", membership_count: 2, facts: ["s_1", "s_2", "s_3", "s_4"]),
          tag("t_jd", "JD", membership_count: 1),
          tag("t_d", "Doe", membership_count: 1)
        ] ++ Enum.reject(longer, &(&1.id == "t_doe"))
      )

    assert Policy.decide(reverse, @opts) ==
             {:merge,
              %{
                survivor: "t_doe",
                loser: "t_john",
                label: "john doe",
                aliases: ["john"],
                embedding: [0.5, 0.5]
              }}

    assert_received {:prompt, prompt}
    assert prompt =~ ~s(Short label: "john"\n  - s_1\n  - s_2\n  - s_3\n)
    assert prompt =~ ~s(1. "john doe"\n  - t_doe_1\n  - t_doe_2\n  - t_doe_3\n\n2. "john smith")
    assert prompt =~ ~s(5. "john ray")
    refute prompt =~ "s_4"
    refute prompt =~ "t_doe_4"
    refute prompt =~ "zed"
    refute prompt =~ "jd"

    forbid_model_calls()
    subject = node("int_s", description: "Deploy the app")

    identity =
      evidence(:intents, subject, [
        node("int_team", description: "Hidden", score: 0.99, audience: :team),
        node("int_none", description: "No embedding"),
        node("int_b", description: "Ship the app", score: 0.95),
        node("int_a", description: "Release the app", score: 0.95)
      ])

    assert Policy.decide(identity, @opts) == {:merge, %{survivor: "int_a", loser: "int_s"}}

    older_subject = %{subject | created_at: older}

    newer =
      node("int_a", description: "Release", score: 0.96, created_at: ~U[2026-02-01 00:00:00Z])

    assert Policy.decide(evidence(:intents, older_subject, [newer]), @opts) ==
             {:merge, %{survivor: "int_s", loser: "int_a"}}

    below = evidence(:intents, subject, [node("int_a", description: "Release", score: 0.7999)])

    assert {:keep, %{dependencies: %{"int_s" => 1, "int_a" => 1}, negative_digest: nil}} =
             Policy.decide(below, @opts)

    respond(%{merged_intent: "Deploy and release the app"})
    embed_as([0.3])
    merge = evidence(:intents, subject, [node("int_a", description: "Release it", score: 0.8)])

    assert Policy.decide(merge, @opts) ==
             {:merge,
              %{
                survivor: "int_a",
                loser: "int_s",
                description: "Deploy and release the app",
                embedding: [0.3]
              }}

    assert_received {:prompt, prompt}
    assert prompt =~ "Existing intent: Release it\n\nNew intent: Deploy the app"

    respond(%{relationship: "UPDATE_SAME_FACT", merged_statement: "Runs Postgres 16"})
    embed_as([0.9])

    popular =
      NodeMetadata.new(created_at: older)
      |> Map.merge(%{access_count: 20, last_accessed_at: DateTime.utc_now()})

    semantic =
      evidence(
        :semantics,
        fact(
          "sem_new",
          "Upgraded to Postgres 16",
          NodeMetadata.new(created_at: ~U[2026-03-01 00:00:00Z])
        ),
        [
          fact("sem_team", "Hidden", NodeMetadata.new(created_at: older),
            score: 0.99,
            audience: :team
          ),
          fact("sem_edge", "At threshold", NodeMetadata.new(created_at: older), score: 0.7),
          fact("sem_low", "Weaker", NodeMetadata.new(created_at: older), score: 0.75),
          fact("sem_old", "Runs Postgres 15", popular, score: 0.9)
        ]
      )

    assert Policy.decide(semantic, @opts) ==
             {:merge,
              %{
                survivor: "sem_old",
                loser: "sem_new",
                proposition: "Runs Postgres 16",
                embedding: [0.9]
              }}

    assert_received {:prompt, prompt}

    assert prompt =~
             "Information 1 (Earlier Information): Runs Postgres 15\n\n" <>
               "Information 2 (Later Information): Upgraded to Postgres 16"

    assert_received {:embedded, ["Runs Postgres 16"]}

    forbid_model_calls()
    at_threshold = %{semantic | candidates: Enum.slice(semantic.candidates, 0, 2)}
    assert {:keep, %{negative_digest: nil}} = Policy.decide(at_threshold, @opts)
  end

  test "rejection_is_not_provider_failure" do
    john = tag("tag_john", "John", facts: ["John approved the rollout"])
    doe = tag("tag_doe", "John Doe", revision: 2, facts: ["John Doe leads the platform team"])

    respond(%{match: 0})
    assert {:keep, kept} = Policy.decide(evidence(:tags, john, [doe]), @opts)
    assert_received {:prompt, _}
    assert kept.dependencies == %{"tag_john" => 1, "tag_doe" => 2}
    assert <<_::binary-size(32)>> = digest = kept.negative_digest

    forbid_model_calls()
    rejected_john = %{john | negative_digest: digest}

    assert {:keep, %{negative_digest: ^digest}} =
             Policy.decide(evidence(:tags, doe, [rejected_john]), @opts)

    assert {:keep, %{negative_digest: ^digest}} =
             Policy.decide(evidence(:tags, rejected_john, [doe]), @opts)

    respond(%{match: 0})

    assert {:keep, %{negative_digest: changed}} =
             Policy.decide(evidence(:tags, rejected_john, [%{doe | revision: 3}]), @opts)

    assert_received {:prompt, _}
    refute changed == digest

    other_settings =
      Keyword.put(@opts, :config, %{@config | llm: %{model: "test:other", opts: %{}}})

    assert {:keep, %{negative_digest: other}} =
             Policy.decide(evidence(:tags, rejected_john, [doe]), other_settings)

    assert_received {:prompt, _}
    refute other == digest

    same_time = NodeMetadata.new(created_at: ~U[2026-01-01 00:00:00Z])
    sem_a = fact("sem_a", "Deploys run on Fridays", same_time)
    sem_b = fact("sem_b", "The team owns a cat", same_time)
    respond(%{relationship: "WEAK_RELATED_STITCH_RISK", merged_statement: ""})

    assert {:keep, %{negative_digest: from_a}} =
             Policy.decide(evidence(:semantics, sem_a, [Map.put(sem_b, :score, 0.9)]), @opts)

    assert {:keep, %{negative_digest: from_b}} =
             Policy.decide(evidence(:semantics, sem_b, [Map.put(sem_a, :score, 0.9)]), @opts)

    assert_received {:prompt, prompt_a}
    assert_received {:prompt, prompt_b}
    assert prompt_a == prompt_b
    assert from_a == from_b

    forbid_model_calls()
    rejected_a = Map.put(%{sem_a | negative_digest: from_a}, :score, 0.9)

    assert {:keep, %{negative_digest: ^from_a}} =
             Policy.decide(evidence(:semantics, sem_b, [rejected_a]), @opts)

    respond(%{match: 2})
    assert {:error, _} = Policy.decide(evidence(:tags, john, [doe]), @opts)

    respond(%{relationship: "UNKNOWN", merged_statement: "x"})

    assert {:error, _} =
             Policy.decide(evidence(:semantics, sem_a, [Map.put(sem_b, :score, 0.9)]), @opts)

    stub(MockLLM, :chat_structured, fn _, _, _ -> {:error, :timeout} end)
    assert {:error, :timeout} = Policy.decide(evidence(:tags, john, [doe]), @opts)

    assert {:error, :timeout} =
             Policy.decide(evidence(:semantics, sem_a, [Map.put(sem_b, :score, 0.9)]), @opts)

    intent = node("int_s", description: "Deploy")
    near = node("int_a", description: "Release", score: 0.9)
    assert {:error, :timeout} = Policy.decide(evidence(:intents, intent, [near]), @opts)

    stub(MockEmbedding, :embed, fn _, _ -> {:error, :embedding_down} end)
    stub(MockEmbedding, :embed_batch, fn _, _ -> {:error, :embedding_down} end)
    respond(%{relationship: "UPDATE_SAME_FACT", merged_statement: "Merged"})

    assert {:error, :embedding_down} =
             Policy.decide(evidence(:semantics, sem_a, [Map.put(sem_b, :score, 0.9)]), @opts)

    respond(%{merged_intent: "Deploy and release"})
    assert {:error, :embedding_down} = Policy.decide(evidence(:intents, intent, [near]), @opts)

    respond(%{match: 1})
    assert {:error, :embedding_down} = Policy.decide(evidence(:tags, john, [doe]), @opts)

    respond(%{match: 0})

    assert {:keep, %{negative_digest: ^digest}} =
             Policy.decide(evidence(:tags, john, [doe]), @opts)
  end
end
