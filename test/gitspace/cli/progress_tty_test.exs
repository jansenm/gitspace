defmodule Gitspace.CLI.ProgressTtyTest do
  use Gitspace.IndexCase, async: false
  @moduletag :integration

  alias Gitspace.{Config, Create, Fixtures, Projects, Repos}

  setup %{config: config} do
    :ok = Config.save(config)
    source = Fixtures.source_repo!()
    {:ok, _} = Repos.add(config, Fixtures.repo_url(source), name: "demo")
    {:ok, _} = Projects.create(config, "demo", repo: ["demo"])
    {:ok, _} = Create.co(config, "demo", "main", topic: "progress")
    {:ok, config: config}
  end

  test "terminal progress is printed for repo fetch and rebase --all", %{config: config} do
    script = System.find_executable("script")
    assert script, "util-linux script(1) is required for this test"

    {fetch_output, fetch_status} = run_pty(script, ["repo", "fetch", "--all"], config)
    assert fetch_status == 0, fetch_output
    assert fetch_output =~ "fetching 1/1 demo ... ok"
    assert fetch_output =~ "fetched 1 repositories"

    {rebase_output, rebase_status} = run_pty(script, ["rebase", "--all"], config)
    assert rebase_status == 0, rebase_output
    assert rebase_output =~ "rebasing 1/1 demo ... ok"
    assert rebase_output =~ ~r/result:\s+up to date/
  end

  test "redirected output stays free of progress lines", %{config: config} do
    {fetch_output, fetch_status} = run_script(["repo", "fetch", "--all"], config)
    assert fetch_status == 0, fetch_output
    refute fetch_output =~ "fetching"
    assert fetch_output =~ "fetched demo"

    {rebase_output, rebase_status} = run_script(["rebase", "--all"], config)
    assert rebase_status == 0, rebase_output
    refute rebase_output =~ "rebasing"
    assert rebase_output =~ ~r/result:\s+up to date/
  end

  defp run_pty(script, args, config) do
    path = script_file(args)

    command =
      Enum.map_join(["elixir" | code_paths() ++ [path]], " ", &shell_quote/1)

    {output, status} =
      System.cmd(script, ["-qefc", command, "/dev/null"],
        env: script_env(config),
        stderr_to_stdout: true
      )

    assert_script_status(output)
    {output, status}
  end

  defp run_script(args, config) do
    path = script_file(args)

    {output, status} =
      System.cmd("elixir", code_paths() ++ [path],
        env: script_env(config),
        stderr_to_stdout: true
      )

    assert_script_status(output)
    {output, status}
  end

  defp script_file(args) do
    dir = Fixtures.tmp_dir!("progress-script")
    path = Path.join(dir, "run.exs")

    File.write!(path, """
    Application.ensure_all_started(:gitspace)
    code = Gitspace.CLI.run(#{inspect(args)})
    IO.puts("__GITSPACE_EXIT__\#{code}")
    """)

    path
  end

  defp script_env(config) do
    [
      {"GITSPACE_CONFIG", config.path},
      {"GITSPACE_NO_PROMPT", "1"}
    ]
  end

  defp assert_script_status(output) do
    assert output =~ "__GITSPACE_EXIT__0", output
  end

  defp code_paths do
    :code.get_path()
    |> Enum.map(&List.to_string/1)
    |> Enum.flat_map(fn path -> ["-pa", path] end)
  end

  defp shell_quote(arg) do
    "'" <> String.replace(arg, "'", "'\"'\"'") <> "'"
  end
end
