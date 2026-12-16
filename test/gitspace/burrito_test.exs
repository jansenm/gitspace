defmodule Gitspace.BurritoTest do
  use ExUnit.Case, async: true

  test "normalizes plain release arguments to strings" do
    assert Gitspace.Burrito.arguments([~c"ls", "status", ~c"--json"]) == [
             "ls",
             "status",
             "--json"
           ]
  end
end
