defmodule Mnemosyne.Graph.Node.Tag do
  @moduledoc """
  Tag node used to label and categorize other nodes in the graph.

  `aliases` holds the labels of tags that were merged into this one, so
  those labels keep resolving to it.
  """
  alias Mnemosyne.Graph.Edge

  @enforce_keys [:id, :label]
  defstruct [
    :id,
    :label,
    aliases: [],
    embedding: nil,
    links: Edge.empty_links(),
    created_at: nil
  ]

  @type t :: %__MODULE__{
          id: String.t(),
          label: String.t(),
          aliases: [String.t()],
          embedding: [float()] | nil,
          links: %{Edge.edge_type() => MapSet.t()},
          created_at: DateTime.t() | nil
        }

  defimpl Mnemosyne.Graph.Node do
    def id(node), do: node.id
    def embedding(node), do: node.embedding
    def links(node), do: node.links
    def links(node, type), do: Map.get(node.links, type, MapSet.new())
    def node_type(_node), do: :tag
  end
end
