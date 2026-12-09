defmodule Mnemosyne.Config do
  use ZoiDefstruct

  alias Mnemosyne.Errors.Invalid.ConfigError
  alias Mnemosyne.ValueFunction
  alias Zoi.Types.Union

  @llm_schema Zoi.object(
                %{
                  model:
                    Zoi.string(
                      description:
                        "The LLM model identifier (e.g. `\"gpt-4o\"`, `\"claude-sonnet-4-20250514\"`)"
                    ),
                  opts:
                    Zoi.default(Zoi.map(), %{},
                      description:
                        "Additional options forwarded to the LLM adapter (temperature, max_tokens, etc.)"
                    )
                },
                description: "Default LLM configuration applied to all pipeline steps"
              )

  @embedding_schema Zoi.object(
                      %{
                        model:
                          Zoi.string(
                            description:
                              "The embedding model identifier (e.g. `\"text-embedding-3-small\"`, `\"e5-base-v2\"`)"
                          ),
                        opts:
                          Zoi.default(Zoi.map(), %{},
                            description: "Additional options forwarded to the embedding adapter"
                          )
                      },
                      description: "Default embedding model configuration for vector generation"
                    )

  @decision_schema Zoi.object(
                     %{
                       model:
                         Zoi.string(
                           description:
                             "The decision model identifier (e.g. `\"typesafe:jev-latest\"`)"
                         ),
                       opts:
                         Zoi.default(Zoi.map(), %{},
                           description: "Additional options forwarded to the LLM adapter"
                         )
                     },
                     description: "Decision model configuration"
                   )

  @backend_schema Zoi.object(
                    %{
                      module: Zoi.atom(description: "GraphBackend implementation module"),
                      opts:
                        Zoi.default(Zoi.map(), %{},
                          description: "Options passed to backend init/1"
                        )
                    },
                    description: "Graph backend configuration"
                  )

  @default_recency_lambda ValueFunction.default_recency_lambda()
  @vf_base_default %{
    threshold: 0.0,
    top_k: 20,
    lambda: @default_recency_lambda,
    k: 5,
    base_floor: 0.3,
    beta: 1.0
  }

  @vf_entry_schema Zoi.object(%{
                     threshold: Zoi.default(Zoi.float(), 0.0),
                     top_k: Zoi.default(Zoi.integer(), 20),
                     lambda: Zoi.default(Zoi.float(), @default_recency_lambda),
                     k: Zoi.default(Zoi.integer(), 5),
                     base_floor: Zoi.default(Zoi.float(), 0.3),
                     beta: Zoi.default(Zoi.float(), 1.0)
                   })

  @vf_param_defaults %{
    semantic: %{@vf_base_default | threshold: 0.3},
    procedural: %{@vf_base_default | threshold: 0.3, top_k: 10},
    episodic: %{@vf_base_default | threshold: 0.3, top_k: 30},
    subgoal: %{@vf_base_default | threshold: 0.3, top_k: 10},
    tag: %{@vf_base_default | threshold: 0.5, top_k: 10},
    source: %{@vf_base_default | top_k: 50},
    intent: %{@vf_base_default | threshold: 0.5, top_k: 10}
  }

  @vf_safe_default @vf_base_default

  @vf_params_schema Zoi.default(
                      Zoi.map(Zoi.atom(), @vf_entry_schema,
                        description: "Per-node-type value function parameters"
                      ),
                      @vf_param_defaults
                    )

  @vf_schema Zoi.default(
               Zoi.object(
                 %{
                   module:
                     Zoi.default(
                       Zoi.atom(
                         description:
                           "Module implementing the ValueFunction behaviour for scoring nodes"
                       ),
                       Mnemosyne.ValueFunction.Default
                     ),
                   params: @vf_params_schema
                 },
                 description: "Value function module and per-node-type scoring parameters"
               ),
               %{module: Mnemosyne.ValueFunction.Default, params: @vf_param_defaults}
             )

  @override_schema Zoi.map(
                     Zoi.atom(),
                     Zoi.object(%{
                       model:
                         Zoi.optional(
                           Zoi.string(description: "Override model for this pipeline step")
                         ),
                       opts:
                         Zoi.optional(
                           Zoi.map(description: "Override options merged with default LLM opts")
                         )
                     }),
                     description: "Per-step LLM overrides keyed by pipeline step atom"
                   )
                   |> Zoi.default(%{})

  @config_schema Zoi.object(%{
                   llm: @llm_schema,
                   embedding: @embedding_schema,
                   overrides: @override_schema,
                   decision:
                     Zoi.default(Zoi.optional(@decision_schema), nil,
                       description:
                         "Optional decision model answering yes/no questions with probabilities. When set, it replaces the hop-control, reward and return-scoring LLM calls, reranks recalled candidates, and gates fact extraction. Requires an LLM adapter implementing `evaluate/3`"
                     ),
                   fact_gate_threshold:
                     Zoi.default(Zoi.float(), 0.2,
                       description:
                         "With a decision model, steps whose probability of holding information worth remembering falls below this value skip fact extraction. `0.0` disables the gate"
                     ),
                   rerank_threshold:
                     Zoi.default(Zoi.optional(Zoi.float()), nil,
                       description:
                         "With a decision model, judged recall candidates whose probability of helping answer the query falls below this value are dropped. `nil` uses each node type's value-function threshold, which is calibrated for cosine relevance rather than probability"
                     ),
                   backend: Zoi.optional(@backend_schema),
                   value_function: @vf_schema,
                   episodic_validation:
                     Zoi.default(Zoi.optional(Zoi.map()), nil,
                       description:
                         "Optional map with :validation_threshold, :orphan_penalty, :weak_grounding_penalty"
                     ),
                   intent_merge_threshold:
                     Zoi.default(Zoi.float(), 0.8,
                       description:
                         "Cosine similarity threshold above which incoming intents are merged via LLM rewrite"
                     ),
                   intent_identity_threshold:
                     Zoi.default(Zoi.float(), 0.95,
                       description:
                         "Cosine similarity threshold above which incoming intents are silently deduplicated"
                     ),
                   segmentation_threshold:
                     Zoi.default(Zoi.float(), 0.75,
                       description:
                         "Cosine similarity between adjacent subgoal embeddings below which ingestion starts a new trajectory segment. Depends on the embedding model: lower it for models whose similarities run low"
                     ),
                   refinement_budget:
                     Zoi.default(Zoi.non_negative(Zoi.integer()), 1,
                       description:
                         "Maximum number of per-hop tag refinement LLM calls per recall. Capped at max_hops at runtime."
                     ),
                   trace_verbosity:
                     Zoi.default(
                       Union.new([Zoi.literal(:summary), Zoi.literal(:detailed)], []),
                       :summary,
                       description:
                         "Verbosity level for pipeline trace data in notifications (:summary or :detailed)"
                     ),
                   extraction_profile:
                     Zoi.default(Zoi.optional(Zoi.any()), nil,
                       description:
                         "Optional ExtractionProfile for domain-specific prompt overlays"
                     ),
                   procedural_extraction:
                     Zoi.default(Zoi.boolean(), true,
                       description:
                         "When false, ingestion skips procedural memory extraction (no Procedural or Intent nodes)"
                     )
                 })

  defstruct(
    llm: @llm_schema,
    embedding: @embedding_schema,
    overrides: @override_schema,
    decision:
      Zoi.default(Zoi.optional(@decision_schema), nil,
        description:
          "Optional decision model answering yes/no questions with probabilities. When set, it replaces the hop-control, reward and return-scoring LLM calls, reranks recalled candidates, and gates fact extraction. Requires an LLM adapter implementing `evaluate/3`"
      ),
    fact_gate_threshold:
      Zoi.default(Zoi.float(), 0.2,
        description:
          "With a decision model, steps whose probability of holding information worth remembering falls below this value skip fact extraction. `0.0` disables the gate"
      ),
    rerank_threshold:
      Zoi.default(Zoi.optional(Zoi.float()), nil,
        description:
          "With a decision model, judged recall candidates whose probability of helping answer the query falls below this value are dropped. `nil` uses each node type's value-function threshold, which is calibrated for cosine relevance rather than probability"
      ),
    backend: Zoi.optional(@backend_schema),
    value_function: @vf_schema,
    episodic_validation:
      Zoi.default(Zoi.optional(Zoi.map()), nil,
        description:
          "Optional map with :validation_threshold, :orphan_penalty, :weak_grounding_penalty"
      ),
    intent_merge_threshold:
      Zoi.default(Zoi.float(), 0.8,
        description:
          "Cosine similarity threshold above which incoming intents are merged via LLM rewrite"
      ),
    intent_identity_threshold:
      Zoi.default(Zoi.float(), 0.95,
        description:
          "Cosine similarity threshold above which incoming intents are silently deduplicated"
      ),
    segmentation_threshold:
      Zoi.default(Zoi.float(), 0.75,
        description:
          "Cosine similarity between adjacent subgoal embeddings below which ingestion starts a new trajectory segment. Depends on the embedding model: lower it for models whose similarities run low"
      ),
    refinement_budget:
      Zoi.default(Zoi.non_negative(Zoi.integer()), 1,
        description:
          "Maximum number of per-hop tag refinement LLM calls per recall. Capped at max_hops at runtime."
      ),
    trace_verbosity:
      Zoi.default(
        Union.new([Zoi.literal(:summary), Zoi.literal(:detailed)], []),
        :summary,
        description:
          "Verbosity level for pipeline trace data in notifications (:summary or :detailed)"
      ),
    extraction_profile:
      Zoi.default(Zoi.optional(Zoi.any()), nil,
        description: "Optional ExtractionProfile for domain-specific prompt overlays"
      ),
    procedural_extraction:
      Zoi.default(Zoi.boolean(), true,
        description:
          "When false, ingestion skips procedural memory extraction (no Procedural or Intent nodes)"
      )
  )

  @moduledoc """
  Unified configuration for Mnemosyne LLM and embedding settings.

  Holds default model configuration for LLM and embedding calls,
  plus per-step overrides that merge on top of defaults. Configuration
  is validated at load time using Zoi schemas to catch misconfiguration early.

  ## Fields

  #{Zoi.describe(@config_schema)}

  ## Override Resolution

  When a live pipeline step (for example, `:get_semantic` or `:reason_semantic`)
  has an entry in `:overrides`, the override's `:model` replaces the default and
  its `:opts` are merged with the base LLM opts. This lets you use a cheaper model
  for simple extraction steps while keeping a powerful model for reasoning.

  ## Examples

  Minimal configuration with defaults:

      config = %Mnemosyne.Config{
        llm: %{model: "gpt-4o", opts: %{}},
        embedding: %{model: "text-embedding-3-small", opts: %{}}
      }

  With per-step overrides:

      config = %Mnemosyne.Config{
        llm: %{model: "gpt-4o", opts: %{temperature: 0.7}},
        embedding: %{model: "text-embedding-3-small", opts: %{}},
        overrides: %{
          get_semantic: %{model: "gpt-4o-mini"},
          reason_semantic: %{opts: %{temperature: 0.0}}
        }
      }

  Loading from application environment:

      # In config/config.exs
      config :mnemosyne, :config,
        llm: %{model: "gpt-4o", opts: %{temperature: 0.7}},
        embedding: %{model: "text-embedding-3-small", opts: %{}}

      # At runtime
      {:ok, config} = Mnemosyne.Config.from_env()
  """

  @doc """
  Returns the LLM model and opts for the given pipeline step, applying any overrides.

  Looks up the `step` atom in `config.overrides`. If an override exists, its
  `:model` replaces the base model (when present) and its `:opts` are merged
  on top of the base opts. When no override exists, the base LLM config is
  returned as-is.

  ## Examples

      iex> config = %Mnemosyne.Config{
      ...>   llm: %{model: "gpt-4o", opts: %{temperature: 0.7}},
      ...>   embedding: %{model: "e5-base-v2", opts: %{}},
      ...>   overrides: %{get_semantic: %{model: "gpt-4o-mini"}}
      ...> }
      iex> Mnemosyne.Config.resolve(config, :get_semantic)
      %{model: "gpt-4o-mini", opts: %{temperature: 0.7}}
      iex> Mnemosyne.Config.resolve(config, :get_plan)
      %{model: "gpt-4o", opts: %{temperature: 0.7}}
  """
  @spec resolve(t(), atom()) :: %{model: String.t(), opts: map()}
  def resolve(%__MODULE__{} = config, step) do
    base = %{model: config.llm.model, opts: config.llm.opts}

    case Map.get(config.overrides, step) do
      nil ->
        base

      override ->
        %{
          model: override[:model] || base.model,
          opts: Map.merge(base.opts, override[:opts] || %{})
        }
    end
  end

  @doc """
  Returns the value function params for a given node type.

  Looks up the type in `config.value_function.params` and merges with
  per-type defaults. Returns safe defaults for unknown types.
  """
  @spec resolve_value_function(t(), atom()) :: map()
  def resolve_value_function(%__MODULE__{} = config, node_type) do
    type_default = Map.get(@vf_param_defaults, node_type, @vf_safe_default)
    config_override = Map.get(config.value_function.params, node_type, %{})
    base = Map.merge(type_default, config_override)

    profile_override =
      case config.extraction_profile do
        nil -> %{}
        profile -> Map.get(profile.value_function_overrides, node_type, %{})
      end

    Map.merge(base, profile_override)
  end

  @doc """
  Returns the embedding model and opts from the config.

  Unlike `resolve/2`, embeddings have no per-step overrides since the same
  embedding model must be used consistently across the entire knowledge graph
  to keep vector spaces comparable.
  """
  @spec resolve_embedding(t()) :: %{model: String.t(), opts: map()}
  def resolve_embedding(%__MODULE__{} = config) do
    %{model: config.embedding.model, opts: config.embedding.opts}
  end

  @doc """
  Returns the overlay text for a given pipeline step, or nil if no profile or overlay exists.
  """
  @spec resolve_overlay(t() | nil, atom()) :: String.t() | nil
  def resolve_overlay(nil, _step), do: nil
  def resolve_overlay(%__MODULE__{extraction_profile: nil}, _step), do: nil

  def resolve_overlay(%__MODULE__{extraction_profile: profile}, step) do
    Map.get(profile.overlays, step)
  end

  @doc """
  Returns LLM keyword opts for a pipeline step, merging overrides with base opts.

  Resolves the model and opts for the given `step`, then flattens the result
  into a keyword list suitable for passing directly to an LLM adapter call.
  The `base_opts` (typically pipeline-specific options like prompt messages)
  are appended after the resolved config options.

  Returns `base_opts` unchanged when config is `nil`, allowing callers to
  work without configuration.
  """
  @spec llm_opts(t() | nil, atom(), keyword()) :: keyword()
  def llm_opts(nil, _step, base_opts), do: base_opts

  def llm_opts(%__MODULE__{} = config, step, base_opts) do
    resolved = resolve(config, step)
    [model: resolved.model] ++ Map.to_list(resolved.opts) ++ base_opts
  end

  @doc """
  Returns decision-model keyword opts, or `nil` when no decision model is configured.

  Pipeline steps use the `nil` to fall back to their LLM prompt.
  """
  @spec decision_opts(t() | nil) :: keyword() | nil
  def decision_opts(%__MODULE__{decision: %{model: model} = decision}),
    do: [model: model] ++ Map.to_list(Map.get(decision, :opts, %{}))

  def decision_opts(_config), do: nil

  @doc """
  Returns embedding keyword opts from the config as a flat keyword list.

  Returns an empty list when config is `nil`, allowing callers to work
  without configuration.
  """
  @spec embedding_opts(t() | nil) :: keyword()
  def embedding_opts(nil), do: []

  def embedding_opts(%__MODULE__{} = config) do
    resolved = resolve_embedding(config)
    [model: resolved.model] ++ Map.to_list(resolved.opts)
  end

  @doc """
  Loads and validates config from the `:mnemosyne` application environment.

  Reads the `:config` key under the `:mnemosyne` application and validates it
  against the Zoi schema. Returns `{:error, ConfigError}` when the key is
  missing or the data fails validation.

  ## Examples

      # When configured:
      {:ok, %Mnemosyne.Config{}} = Mnemosyne.Config.from_env()

      # When missing:
      {:error, %Mnemosyne.Errors.Invalid.ConfigError{reason: :no_config}} = Mnemosyne.Config.from_env()
  """
  @spec from_env() :: {:ok, t()} | {:error, ConfigError.t()}
  def from_env do
    case Application.get_env(:mnemosyne, :config) do
      nil -> {:error, ConfigError.exception(reason: :no_config)}
      raw -> Zoi.parse(t(), raw)
    end
  end
end
