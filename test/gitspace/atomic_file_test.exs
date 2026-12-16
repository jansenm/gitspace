defmodule Gitspace.AtomicFileTest do
  use ExUnit.Case, async: true

  import Bitwise, only: [band: 2]

  alias Gitspace.{AtomicFile, Fixtures}

  test "concurrent writers leave a complete file and no temporary files" do
    dir = Fixtures.tmp_dir!("atomic")
    path = Path.join(dir, "data.txt")

    payloads =
      for i <- 1..20 do
        String.duplicate("writer-#{i}-", 1_000) <> "end"
      end

    results =
      payloads
      |> Task.async_stream(fn payload -> AtomicFile.write(path, payload) end,
        max_concurrency: 20,
        ordered: false
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.all?(results, &(&1 == :ok))
    assert File.read!(path) in payloads
    assert Path.wildcard(path <> ".tmp-*") == []
  end

  test "sets and preserves file modes" do
    dir = Fixtures.tmp_dir!("atomic-mode")
    path = Path.join(dir, "secret.txt")

    assert :ok = AtomicFile.write(path, "secret\n", mode: 0o600)
    assert band(File.stat!(path).mode, 0o777) == 0o600

    assert :ok = AtomicFile.write(path, "updated\n")
    assert band(File.stat!(path).mode, 0o777) == 0o600
    assert File.read!(path) == "updated\n"
  end

  test "failed replacement cleans up its temporary file" do
    dir = Fixtures.tmp_dir!("atomic-error")
    path = Path.join(dir, "target")
    File.mkdir_p!(path)

    assert {:error, _reason} = AtomicFile.write(path, "data\n")
    assert Path.wildcard(path <> ".tmp-*") == []
  end
end
