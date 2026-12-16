defmodule Gitspace.ErrorTest do
  use ExUnit.Case, async: true

  alias Gitspace.Error

  test "all documented error codes map to their stable exit codes" do
    expected = %{
      error: 1,
      usage: 2,
      not_found: 3,
      ambiguous: 3,
      conflict: 4,
      branch_occupied: 4,
      refused: 5,
      confirmation_required: 6,
      partial: 7,
      not_configured: 7,
      invalid_config: 7
    }

    assert Error.exit_codes() == expected

    for {code, exit_code} <- expected do
      error = Error.new(code, "message", hint: "hint", details: %{a: 1})
      assert error.code == code
      assert error.exit_code == exit_code
      assert Error.exit_code(error) == exit_code
      assert error.hint == "hint"
      assert error.details == %{a: 1}
    end
  end

  test "unknown error code atoms are rejected loudly" do
    code = String.to_atom("notfound")

    assert_raise ArgumentError, ~r/unknown gitspace error code: :notfound/, fn ->
      Error.new(code, "typo")
    end
  end
end
