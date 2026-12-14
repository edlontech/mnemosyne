defmodule Mnemosyne.Maintenance.Result do
  @moduledoc """
  Outcome of one completed batch. `checked` equals `merged + skipped`;
  skips include no match, superseded work and deleted subjects. `remaining?`
  indicates immediately claimable work, not leased or delayed items.
  """
  defstruct checked: 0, merged: 0, skipped: 0, remaining?: false

  @type t :: %__MODULE__{
          checked: non_neg_integer(),
          merged: non_neg_integer(),
          skipped: non_neg_integer(),
          remaining?: boolean()
        }
end
