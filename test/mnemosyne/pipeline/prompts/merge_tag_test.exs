defmodule Mnemosyne.Pipeline.Prompts.MergeTagTest do
  use ExUnit.Case, async: true

  alias Mnemosyne.Errors.Invalid.PromptError
  alias Mnemosyne.Pipeline.Prompts.MergeTag

  @variables %{
    tag: %{label: "John", facts: ["John approved the rollout"]},
    candidates: [
      %{label: "John Doe", facts: ["John Doe leads the platform team"]},
      %{label: "John Smith", facts: []}
    ]
  }

  describe "build_messages/1" do
    test "numbers candidates from 1 with their facts" do
      assert [%{role: :system, content: system}, %{role: :user, content: user}] =
               MergeTag.build_messages(@variables)

      assert system =~ ~s("match")
      assert user =~ "John approved the rollout"
      assert user =~ "John Doe leads the platform team"

      assert [_, after_first] = String.split(user, ~s(1. "John Doe"), parts: 2)
      assert after_first =~ ~s(2. "John Smith")
    end

    test "prints a placeholder for an entry without facts" do
      [_, %{content: user}] = MergeTag.build_messages(@variables)

      assert [_, after_second] = String.split(user, ~s(2. "John Smith"), parts: 2)
      assert after_second =~ "(no facts)"
    end

    test "appends overlay to system message when provided" do
      [%{content: system}, _] =
        MergeTag.build_messages(Map.put(@variables, :overlay, "Be conservative."))

      assert system =~ "Be conservative."
    end
  end

  describe "parse_response/1" do
    test "zero means no candidate matches" do
      assert {:ok, :none} = MergeTag.parse_response(%{match: 0})
    end

    test "a positive integer selects that candidate" do
      assert {:ok, {:match, 2}} = MergeTag.parse_response(%{match: 2})
    end

    test "rejects anything else" do
      for response <- [%{match: -1}, %{match: "1"}, %{}] do
        assert {:error, %PromptError{prompt: :merge_tag, reason: :invalid_match}} =
                 MergeTag.parse_response(response)
      end
    end
  end
end
