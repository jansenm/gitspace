defmodule Gitspace.CLI.OutputTest do
  use ExUnit.Case, async: true

  alias Gitspace.{Error}
  alias Gitspace.CLI.Output

  test "json_safe rejects unsupported runtime values instead of emitting null" do
    assert_raise ArgumentError, ~r/unsupported value in JSON output/, fn ->
      Output.json_safe(%{value: self()})
    end

    assert_raise ArgumentError, ~r/unsupported value in JSON output/, fn ->
      Output.json_safe(fn -> :ok end)
    end

    assert Output.json_safe(%{at: ~U[2026-01-01 00:00:00Z], list: [1, true, nil]}) ==
             %{at: "2026-01-01T00:00:00Z", list: [1, true, nil]}
  end

  test "partial results always exit 7 and preserve the underlying error code" do
    data = %{entries: [%{status: :conflict}]}
    error = Error.new(:conflict, "rebase conflict")

    {code, json} =
      ExUnit.CaptureIO.with_io(fn ->
        Output.emit({:partial, data, fn _ -> :ok end, error}, %{json: true})
      end)

    assert code == 7
    decoded = Jason.decode!(json)
    assert decoded["partial"] == true
    assert decoded["error"]["code"] == "conflict"

    parent = self()

    text =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        send(
          parent,
          {:code, Output.emit({:partial, data, fn _ -> :ok end, error}, %{json: false})}
        )
      end)

    assert_receive {:code, 7}
    assert text =~ "rebase conflict"
  end
end
