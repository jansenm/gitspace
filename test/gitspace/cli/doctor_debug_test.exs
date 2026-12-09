defmodule Gitspace.CLI.DoctorDebugTest do
  use ExUnit.Case, async: false

  test "doctor debug prints build metadata" do
    {code, output} = ExUnit.CaptureIO.with_io(fn -> Gitspace.CLI.run(["doctor", "debug"]) end)

    assert code == 0
    assert output =~ "gitspace "
    assert output =~ "branch:"
    assert output =~ "commit:"
    assert output =~ "built at:"
    assert output =~ "source:"
  end

  test "doctor debug returns the same fields as JSON" do
    {code, output} =
      ExUnit.CaptureIO.with_io(fn -> Gitspace.CLI.run(["doctor", "debug", "--json"]) end)

    assert code == 0
    data = Jason.decode!(output)["data"]

    assert is_binary(data["version"])
    assert is_binary(data["branch"])
    assert is_binary(data["commit"])
    assert is_binary(data["built_at"])
    assert data["source"] in ["source", "release"]
    assert is_binary(data["elixir"])
    assert is_binary(data["otp"])
  end
end
