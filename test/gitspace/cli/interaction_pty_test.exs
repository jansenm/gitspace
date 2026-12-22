defmodule Gitspace.CLI.InteractionPtyTest do
  use Gitspace.IndexCase, async: false
  @moduletag :integration

  alias Gitspace.{Config, Create, Fixtures, Projects, Repos, Workspaces}

  setup %{config: config} do
    :ok = Config.save(config)
    source = Fixtures.source_repo!()
    {:ok, _} = Repos.add(config, Fixtures.repo_url(source), name: "demo")
    {:ok, _} = Projects.create(config, "demo", repo: ["demo"])
    {:ok, _} = Create.co(config, "demo", "main", topic: "progress")
    {:ok, config: config}
  end

  test "confirmation dialog accepts no and yes on a TTY", %{config: config} do
    source = Fixtures.source_repo!()
    {:ok, repo} = Repos.add(config, Fixtures.repo_url(source), name: "prompt-repo")

    {output, status} = run_pty(["repo", "rm", "prompt-repo"], config, input: "n\n")
    assert status == 0
    assert output =~ "remove mirror prompt-repo at #{repo.bare_path}? [y/N]:"
    assert output =~ "__GITSPACE_EXIT__5"
    assert {:ok, _} = Repos.get(config, "prompt-repo")

    {output, status} = run_pty(["repo", "rm", "prompt-repo"], config, input: "y\n")
    assert status == 0
    assert output =~ "remove mirror prompt-repo at #{repo.bare_path}? [y/N]:"
    assert output =~ "__GITSPACE_EXIT__0"
    assert {:error, _} = Repos.get(config, "prompt-repo")
  end

  test "GITSPACE_NO_PROMPT disables confirmation even on a TTY", %{config: config} do
    source = Fixtures.source_repo!()
    {:ok, _} = Repos.add(config, Fixtures.repo_url(source), name: "prompt-repo")

    {output, status} =
      run_pty(["repo", "rm", "prompt-repo"], config,
        input: "y\n",
        env: [{"GITSPACE_NO_PROMPT", "1"}]
      )

    assert status == 0
    refute output =~ "[y/N]"
    assert output =~ "confirmation required without a terminal"
    assert output =~ "__GITSPACE_EXIT__6"
    assert {:ok, _} = Repos.get(config, "prompt-repo")
  end

  test "occupied branch dialog can be cancelled on a TTY", %{config: config} do
    {output, status} =
      run_pty(
        ["co", "demo@main", "--topic", "second", "--branch", "feature/progress"],
        config,
        input: "4\n"
      )

    assert status == 0
    assert output =~ "branch 'feature/progress' is already checked out"
    assert output =~ "4) cancel"
    assert output =~ "__GITSPACE_EXIT__5"
    assert {:error, _} = Workspaces.get(config, "demo@second")
  end

  test "interactive shell runs under a PTY", %{config: config} do
    {output, status} =
      run_pty(["shell", "demo@progress"], config, input: "echo SHELL_INTERACTIVE_OK\nexit\n")

    assert status == 0
    assert output =~ "SHELL_INTERACTIVE_OK"
    assert output =~ "__GITSPACE_EXIT__0"
  end

  test "list colors depend on stdout tty and --no-color", %{config: config} do
    for args <- [["ls"], ["workspace", "ls"], ["repo", "ls"]] do
      {colored, status} = run_pty(args, config, [])
      assert status == 0
      assert colored =~ "\e["

      {piped, status} = run_pty(args, config, stdout_pipe: true)
      assert status == 0
      refute piped =~ "\e["

      {plain, status} = run_pty(args ++ ["--no-color"], config, [])
      assert status == 0
      refute plain =~ "\e["
    end
  end

  test "status colors live counters consistently", %{config: config} do
    {:ok, workspace} = Workspaces.get(config, "demo@progress")
    [member] = workspace.members
    File.write!(Path.join(member.checkout.path, "dirty.txt"), "x\n")

    {output, status} = run_pty(["status", "demo@progress", "--refresh"], config, [])
    assert status == 0
    assert output =~ IO.ANSI.red() <> "1" <> IO.ANSI.reset()

    {alias_output, status} =
      run_pty(["workspace", "status", "demo@progress", "--refresh"], config, [])

    assert status == 0
    assert alias_output =~ IO.ANSI.red() <> "1" <> IO.ANSI.reset()

    {checkout, status} = run_pty(["status", "demo@progress:demo", "--refresh"], config, [])
    assert status == 0
    assert checkout =~ IO.ANSI.red() <> "1" <> IO.ANSI.reset()

    {plain, status} = run_pty(["status", "demo@progress", "--refresh", "--no-color"], config, [])
    assert status == 0
    refute plain =~ "\e["
  end

  test "doctor and inbox use semantic status colors", %{config: config} do
    {doctor, status} = run_pty(["doctor", "check"], config, [])
    assert status == 0
    assert doctor =~ IO.ANSI.green() <> "ok" <> IO.ANSI.reset()

    {doctor_plain, status} = run_pty(["doctor", "check", "--no-color"], config, [])
    assert status == 0
    refute doctor_plain =~ "\e["

    {:ok, workspace} = Workspaces.get(config, "demo@progress")
    [member] = workspace.members
    File.write!(Path.join(member.checkout.path, "dirty.txt"), "x\n")
    {_, 0} = run_pty(["status", "demo@progress", "--refresh"], config, [])

    {inbox, status} = run_pty([], config, [])
    assert status == 0
    assert inbox =~ IO.ANSI.yellow() <> "!" <> IO.ANSI.reset()
  end

  test "ls colors unknown stats yellow like workspace ls", %{config: config} do
    Gitspace.Repo.update_all(Gitspace.Index.Checkout, set: [last_status_at: nil])

    {output, status} = run_pty(["ls"], config, [])
    assert status == 0
    assert output =~ IO.ANSI.yellow() <> "?" <> IO.ANSI.reset()
  end

  test "workspace env edit launches the editor with the terminal", %{config: config} do
    editor = Path.join(Fixtures.tmp_dir!("fake-editor"), "editor.sh")

    File.write!(editor, "#!/bin/sh\nprintf 'FROM_EDITOR=ok\\n' >> \"$1\"\n")
    File.chmod!(editor, 0o755)

    {output, status} =
      run_pty(["workspace", "env", "edit", "demo@progress"], config,
        input: "",
        env: [{"VISUAL", editor}, {"EDITOR", editor}]
      )

    assert status == 0
    assert output =~ "__GITSPACE_EXIT__0"

    assert {:ok, workspace} = Workspaces.get(config, "demo@progress")
    env_path = Path.join(Path.dirname(workspace.marker_path), ".env")
    assert File.read!(env_path) =~ "FROM_EDITOR=ok"
  end

  defp run_pty(args, config, opts) do
    script = System.find_executable("script")
    assert script, "util-linux script(1) is required for this test"

    dir = Fixtures.tmp_dir!("pty-script")
    path = Path.join(dir, "run.exs")
    input_path = Path.join(dir, "input.txt")

    File.write!(path, """
    Application.ensure_all_started(:gitspace)
    code = Gitspace.CLI.run(#{inspect(args)})
    IO.puts("__GITSPACE_EXIT__\#{code}")
    """)

    File.write!(input_path, Keyword.get(opts, :input, ""))

    command =
      Enum.map_join(["elixir" | code_paths() ++ [path]], " ", &shell_quote/1)

    command = if opts[:stdout_pipe], do: command <> " | cat", else: command

    shell_command =
      "#{shell_quote(script)} -qefc #{shell_quote(command)} /dev/null < #{shell_quote(input_path)}"

    env =
      [
        {"GITSPACE_CONFIG", config.path},
        {"GITSPACE_NO_PROMPT", ""}
      ] ++ Keyword.get(opts, :env, [])

    System.cmd("sh", ["-c", shell_command], env: env, stderr_to_stdout: true)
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
