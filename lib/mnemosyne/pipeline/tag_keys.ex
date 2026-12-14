defmodule Mnemosyne.Pipeline.TagKeys do
  @moduledoc """
  Lexical keys shared by tag deduplication, tag consolidation and the
  backends that index tags.

  A label is normalized by lowercasing it and treating whitespace, hyphens
  and underscores as one separator. Its singular key also singularizes every
  word longer than three characters with `Inflex`, so short acronyms such as
  "iOS" and "IO" stay apart. Tokens and initials come from the singular key.
  """

  @typedoc "Kind of a lexical index entry."
  @type kind :: :label | :alias | :singular | :token | :initials

  @doc "Returns the stored form of a tag label."
  @spec normalize(String.t()) :: String.t()
  def normalize(label) do
    label
    |> String.downcase()
    |> String.split(~r/[\s_-]+/u, trim: true)
    |> Enum.join(" ")
  end

  @doc """
  Returns the normalized label with every word longer than three characters
  singularized. Tags with equal singular keys name the same entity.
  """
  # NOTE: Inflex maps "https" to "http" and "nats" to "nat", and "caches" to
  # "cach" (missing "cache"); add an exception list if such cases show up.
  @spec singular(String.t()) :: String.t()
  def singular(label) do
    label
    |> normalize()
    |> String.split()
    |> Enum.map_join(" ", &singularize/1)
  end

  defp singularize(word) do
    if String.length(word) > 3, do: Inflex.singularize(word), else: word
  end

  @doc """
  Returns the lexical index entries of a tag.

  The normalized label, each normalized alias other than the label, the
  singular key, each distinct singular token and, for labels of two or more
  words, their initials. Empty values are dropped, so a label that
  normalizes to nothing only yields its aliases. Tags stored before
  `aliases` existed may pass `nil`. Exact ownership is not decided here.
  """
  @spec entries(String.t(), [String.t()] | nil) :: [{kind(), String.t()}]
  def entries(label, aliases) do
    label = normalize(label)
    tokens = tokens(label)

    ([label: label] ++
       Enum.map(List.wrap(aliases), &{:alias, normalize(&1)}) ++
       [singular: Enum.join(tokens, " ")] ++
       Enum.map(tokens, &{:token, &1}) ++
       initials(tokens))
    |> Enum.reject(fn {kind, value} -> value == "" or (kind == :alias and value == label) end)
    |> Enum.uniq()
  end

  defp initials([_, _ | _] = tokens), do: [initials: Enum.map_join(tokens, &String.first/1)]
  defp initials(_tokens), do: []

  @doc """
  Returns true when the `short` tag may name the same entity as the longer
  `long` tag, so a model should judge the pair.

  Holds when the singular tokens of `short` are a strict subset of those of
  `long` ("John" and "John Doe"), or when the single word of `short` spells
  the initials of `long` ("MCP" and "Model Context Protocol"). Takes labels,
  or token lists from `singular/1` when comparing many pairs.
  """
  @spec candidate?(String.t() | [String.t()], String.t() | [String.t()]) :: boolean()
  def candidate?(short, long) when is_binary(short) and is_binary(long),
    do: candidate?(tokens(short), tokens(long))

  def candidate?([], long) when is_list(long), do: false

  def candidate?(short, long) when is_list(short) and is_list(long),
    do: strict_subset?(short, long) or initialism?(short, long)

  defp tokens(label), do: label |> singular() |> String.split()

  defp strict_subset?(short, long), do: length(short) < length(long) and short -- long == []

  defp initialism?([word], [_, _ | _] = long), do: word == Enum.map_join(long, &String.first/1)
  defp initialism?(_short, _long), do: false
end
