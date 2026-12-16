# End-to-end CLI overhead benchmark. Run with:
#
#   mix run bench/bench_cli.exs
#
# This measures in-process command overhead (argument parsing, completion cache
# lookup and the local fast path) separately from BEAM startup time.

alias Gitspace.{CLI, Checkouts, Config, Index, Inventory, Repos}

Application.ensure_all_started(:gitspace)

capture = fn fun ->
  previous = Process.group_leader()
  {:ok, device} = StringIO.open("")
  Process.group_leader(self(), device)

  try do
    fun.()
  after
    Process.group_leader(self(), previous)
  end
end

time = fn label, fun ->
  {us, result} = :timer.tc(fun)
  IO.puts("#{String.pad_trailing(label, 28)} #{Float.round(us / 1000, 1)} ms")
  result
end

tmp = Path.join(System.tmp_dir!(), "gitspace-cli-bench-#{System.system_time(:millisecond)}")
File.rm_rf!(tmp)
File.mkdir_p!(tmp)

config = %Config{
  path: Path.join(tmp, "config.toml"),
  data_dir: Path.join(tmp, "data"),
  projects_root: Path.join(tmp, "work")
}

File.mkdir_p!(config.data_dir)
File.mkdir_p!(config.projects_root)
:ok = Config.save(config)
previous = System.get_env("GITSPACE_CONFIG")
System.put_env("GITSPACE_CONFIG", config.path)

try do
  time.("cli --version", fn -> capture.(fn -> CLI.run(["--version"]) end) end)

  time.("cli help", fn -> capture.(fn -> CLI.run(["help"]) end) end)

  time.("completion cold", fn ->
    capture.(fn -> CLI.run(["__complete", "1", "co", ""]) end)
  end)

  # A cache hit must not parse the config or start/query the SQLite index.
  Index.stop()

  result =
    time.("completion cache hit", fn ->
      capture.(fn -> CLI.run(["__complete", "1", "co", ""]) end)
    end)

  IO.puts("cache hit started index: #{Index.started?()} (result #{inspect(result)})")

  checkout_count =
    System.get_env("GITSPACE_BENCH_CHECKOUTS", "100")
    |> String.to_integer()

  :ok = Index.ensure_started(config)
  {:ok, repo} = Repos.init_local(config, "bench")
  now = DateTime.utc_now()

  for index <- 1..checkout_count do
    path = Path.join([config.projects_root, "bench", "topic-#{index}", "bench"])

    {:ok, _} =
      Checkouts.ensure_missing(repo, path, %{
        state: "ok",
        last_status_at: now,
        last_seen_at: now,
        dirty: rem(index, 2),
        ahead: 0,
        behind: 0,
        untracked: 0,
        unpushed: 0,
        branch_commits: 0
      })
  end

  time.("inventory ls (#{checkout_count})", fn -> Inventory.ls(config) end)
  time.("inventory inbox (#{checkout_count})", fn -> Inventory.inbox(config) end)

  time.("cli ls --json (#{checkout_count})", fn ->
    capture.(fn -> CLI.run(["ls", "--json"]) end)
  end)
after
  if previous do
    System.put_env("GITSPACE_CONFIG", previous)
  else
    System.delete_env("GITSPACE_CONFIG")
  end

  Index.stop()
  File.rm_rf!(tmp)
end
