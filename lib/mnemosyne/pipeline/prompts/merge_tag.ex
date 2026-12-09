defmodule Mnemosyne.Pipeline.Prompts.MergeTag do
  @moduledoc """
  Prompt for deciding whether a short tag names the same entity as one
  of several fuller candidate tags.

  The model sees the short tag and every candidate together, each with a
  few facts linked to it, so it can refuse when the facts do not settle
  the question or when more than one candidate fits.

  Returns structured output via `chat_structured/3` using a Zoi schema.
  """

  @behaviour Mnemosyne.Prompt

  alias Mnemosyne.Errors.Invalid.PromptError

  @doc "Returns the Zoi schema for structured LLM output validation."
  @spec schema :: Zoi.Type.t()
  def schema, do: Zoi.map(%{match: Zoi.integer()}, coerce: true)

  @doc """
  Builds the system and user messages for the tag merge prompt.

  `tag` and each entry of `candidates` are `%{label: String.t(), facts: [String.t()]}`.
  Candidates are numbered from 1 in list order.
  """
  @impl true
  @spec build_messages(map()) :: [map()]
  def build_messages(%{tag: tag, candidates: candidates} = variables) do
    overlay = if variables[:overlay], do: "\n\n#{variables.overlay}", else: ""

    numbered =
      candidates
      |> Enum.with_index(1)
      |> Enum.map_join("\n\n", fn {candidate, index} ->
        "#{index}. #{format_entry(candidate)}"
      end)

    [
      %{
        role: :system,
        content:
          """
          You are given a short label used as an index over a memory graph, and a
          numbered list of longer candidate labels. Each label comes with facts
          that were filed under it.

          Decide whether the short label and exactly one candidate refer to the
          SAME real-world entity (the same person, organization, product or
          concept), so that the two labels should become one.

          Rules:
          - Decide from the facts, not from the labels alone. A shared word or
            matching initials is not enough.
          - Answer 0 when the facts do not establish that the short label and a
            candidate are the same entity.
          - Answer 0 when more than one candidate could be the same entity.
          - Answer 0 when the short label is a broader or different concept than
            the candidate (for example "API" and "API key").

          Return a JSON object with:
          - "match": the number of the matching candidate, or 0 for none\
          """ <> overlay
      },
      %{
        role: :user,
        content: """
        Short label: #{format_entry(tag)}

        Candidates:

        #{numbered}\
        """
      }
    ]
  end

  @doc "Parses the selected candidate number from the LLM response."
  @impl true
  @spec parse_response(map()) ::
          {:ok, {:match, pos_integer()} | :none} | {:error, PromptError.t()}
  def parse_response(%{match: 0}), do: {:ok, :none}

  def parse_response(%{match: match}) when is_integer(match) and match > 0,
    do: {:ok, {:match, match}}

  def parse_response(_) do
    {:error, PromptError.exception(prompt: :merge_tag, reason: :invalid_match)}
  end

  defp format_entry(%{label: label, facts: []}), do: "\"#{label}\"\n  (no facts)"

  defp format_entry(%{label: label, facts: facts}) do
    "\"#{label}\"\n" <> Enum.map_join(facts, "\n", &"  - #{&1}")
  end
end
