# End-to-end CLI overhead benchmark. Run with:
#
#   mix run bench/bench_cli.exs
#
# This measures in-process command overhead (argument parsing, completion cache
# lookup and the local fast path) separately from BEAM startup time.

alias Gitspace.{CLI, Config, Index}

Application.ensure_all_started(:gitspace)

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
  time.("cli --version", fn -> CLI.run(["--version"]) end)
  time.("cli help", fn -> CLI.run(["help"]) end)
  time.("completion cold", fn -> CLI.run(["__complete", "1", "co", ""]) end)

  # A cache hit must not parse the config or start/query the SQLite index.
  Index.stop()
  result = time.("completion cache hit", fn -> CLI.run(["__complete", "1", "co", ""]) end)
  IO.puts("cache hit started index: #{Index.started?()} (#{inspect(result)})")
after
  if previous do
    System.put_env("GITSPACE_CONFIG", previous)
  else
    System.delete_env("GITSPACE_CONFIG")
  end

  Index.stop()
  File.rm_rf!(tmp)
end
