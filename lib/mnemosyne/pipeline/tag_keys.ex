defmodule Mnemosyne.Pipeline.TagKeys do
  @moduledoc """
  Exact label keys shared by tag deduplication and the backends that index
  tags.

  A label is normalized by lowercasing it and treating whitespace, hyphens
  and underscores as one separator. Tags match only by equal normalized
  label or alias.
  """

  @typedoc "Kind of a lexical index entry."
  @type kind :: :label | :alias

  @doc "Returns the stored form of a tag label."
  @spec normalize(String.t()) :: String.t()
  def normalize(label) do
    label
    |> String.downcase()
    |> String.split(~r/[\s_-]+/u, trim: true)
    |> Enum.join(" ")
  end

  @doc """
  Returns the exact index entries of a tag: the normalized label and each
  normalized alias other than the label.

  Empty values are dropped, so a label that normalizes to nothing only
  yields its aliases. Tags stored before `aliases` existed may pass `nil`.
  Exact ownership is not decided here.
  """
  @spec entries(String.t(), [String.t()] | nil) :: [{kind(), String.t()}]
  def entries(label, aliases) do
    label = normalize(label)

    [{:label, label} | Enum.map(List.wrap(aliases), &{:alias, normalize(&1)})]
    |> Enum.reject(fn {kind, value} -> value == "" or (kind == :alias and value == label) end)
    |> Enum.uniq()
  end

  @doc """
  Returns the sort key of a tag competing to own a label: most linked
  first, then oldest (an unknown creation time counts as oldest), then
  smallest ID.
  """
  @spec owner_rank(non_neg_integer(), DateTime.t() | nil, String.t()) ::
          {integer(), integer(), String.t()}
  def owner_rank(membership_count, created_at, id) do
    created = if created_at, do: DateTime.to_unix(created_at, :microsecond), else: 0
    {-membership_count, created, id}
  end
end
