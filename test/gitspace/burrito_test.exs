defmodule Gitspace.BurritoTest do
  use ExUnit.Case, async: true

  test "wait-clean stops on a hard mv failure instead of retrying forever" do
    root =
      Path.join(System.tmp_dir!(), "gitspace-burrito-cache-#{System.unique_integer([:positive])}")

    cache = Path.join(root, "cache")
    bin = Path.join(root, "bin")
    File.mkdir_p!(cache)
    File.mkdir_p!(bin)
    File.write!(Path.join(cache, "payload"), "x\n")

    mv = Path.join(bin, "mv")
    File.write!(mv, "#!/bin/sh\nexit 1\n")
    File.chmod!(mv, 0o755)
    on_exit(fn -> File.rm_rf!(root) end)

    script = Path.expand("scripts/burrito-cache.sh")
    path = bin <> ":" <> (System.get_env("PATH") || "")

    {output, status} =
      System.cmd("sh", [script, "wait-clean", cache, ""],
        env: [
          {"PATH", path},
          {"GITSPACE_CACHE_CLEAN_ATTEMPTS", "2"},
          {"GITSPACE_CACHE_CLEAN_DELAY", "0.01"}
        ],
        stderr_to_stdout: true
      )

    assert status != 0
    assert output =~ "could not move Burrito cache aside"
    assert File.dir?(cache)
  end

  test "normalizes plain release arguments to strings" do
    assert Gitspace.Burrito.arguments([~c"ls", "status", ~c"--json"]) == [
             "ls",
             "status",
             "--json"
           ]
  end
end
