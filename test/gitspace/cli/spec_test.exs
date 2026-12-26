defmodule Gitspace.CLI.SpecTest do
  use ExUnit.Case, async: false

  alias Gitspace.CLI.Spec

  # This suite runs real CLI commands to prove the parsers accept their spec
  # flags, and a mutating command takes the data-directory lock BEFORE it
  # parses anything (`CLI.run_with_lock/2`). Without a config of our own the
  # lock lands next to the developer's `~/.config/gitspace/config.toml`, so
  # the suite fails with "cannot create mutation lock" on any machine where
  # that path is not writable — a red run that says nothing about the code.
  # Point the config (and the data dir it resolves to) at a temp directory
  # for the whole module.
  setup do
    previous = {System.get_env("GITSPACE_CONFIG"), System.get_env("GITSPACE_DATA")}
    root = Gitspace.Fixtures.tmp_dir!("cli-spec")

    System.put_env("GITSPACE_CONFIG", Path.join(root, "config.toml"))
    System.put_env("GITSPACE_DATA", Path.join(root, "data"))

    on_exit(fn ->
      {config, data} = previous

      if config,
        do: System.put_env("GITSPACE_CONFIG", config),
        else: System.delete_env("GITSPACE_CONFIG")

      if data, do: System.put_env("GITSPACE_DATA", data), else: System.delete_env("GITSPACE_DATA")
    end)

    :ok
  end

  test "top help contains every visible command" do
    help = Spec.top_help()

    for command <- Spec.commands(), not command.hidden do
      assert help =~ command.name
    end
  end

  test "completion includes aliases and help but not hidden subcommands" do
    names = Spec.completion_commands()

    assert "checkout" in names
    assert "co" in names
    assert "help" in names
    refute "workspace status" in names

    workspace = Spec.command("workspace")
    visible = Spec.visible_subcommands(workspace) |> Enum.map(& &1.name)

    assert "new" in visible
    assert "add" in visible
    refute "status" in visible
    assert %{name: "status"} = Spec.subcommand("workspace", "status")
  end

  test "flags and value flags come from the spec" do
    assert "--force" in Spec.flag_names("push")
    assert "--force-with-lease" in Spec.flag_names("push")
    refute "--label" in Spec.flag_names("workspace", "add")
    assert "--diff-lines" in Spec.value_flags()
    assert "--output" in Spec.value_flags()
    assert "--older-than" in Spec.value_flags()
  end

  test "the --json exceptions are documented and return a usage error" do
    exceptions = Spec.json_exceptions()
    assert Enum.map(exceptions, & &1.command) == ["shell", "env --shell", "config export"]
    assert Spec.top_help() =~ "JSON EXCEPTIONS"
    assert File.read!("README.md") =~ "`shell`, `env --shell`"
    assert File.read!("man/gitspace.1") =~ "config export"

    for args <- [
          ["shell", "--json"],
          ["env", "--shell", "--json"],
          ["config", "export", "--json"]
        ] do
      {code, output} =
        ExUnit.CaptureIO.with_io(fn -> Gitspace.CLI.run(args) end)

      assert code == 2
      assert Jason.decode!(output)["error"]["code"] == "usage"
    end
  end

  test "every spec flag is documented in command help and the manpage" do
    man = File.read!("man/gitspace.1") |> String.replace("\\-", "-")

    for command <- Spec.commands(), not command.hidden, command.group != :meta do
      help = help_text([command.name])

      for flag <- Spec.flag_names(command.name) do
        assert help =~ flag, "#{command.name} help misses #{flag}"
        assert man =~ flag, "manpage misses #{flag} for #{command.name}"
      end

      for sub <- Spec.visible_subcommands(command), sub.name != "help" do
        sub_help = help_text([command.name, sub.name])

        for flag <- Spec.flag_names(command.name, sub.name) do
          assert sub_help =~ flag, "#{command.name} #{sub.name} help misses #{flag}"
          assert man =~ flag, "manpage misses #{flag} for #{command.name} #{sub.name}"
        end
      end
    end
  end

  test "every spec flag is accepted by its command parser" do
    for command <- Spec.commands(), not command.hidden, command.group != :meta do
      assert_parser_accepts(command.name, [], Spec.flag_options(command.name))

      for sub <- Spec.visible_subcommands(command), sub.name != "help" do
        assert_parser_accepts(
          command.name,
          [sub.name],
          Spec.flag_options(command.name, sub.name)
        )
      end
    end
  end

  defp assert_parser_accepts(command, path, flag_options) do
    for {flag, type} <- flag_options do
      value =
        case type do
          :boolean -> []
          :integer -> ["1"]
          _ -> ["x"]
        end

      args = [command | path] ++ [flag | value] ++ ["--definitely-invalid"]

      {code, stderr} =
        ExUnit.CaptureIO.with_io(:stderr, fn ->
          Gitspace.CLI.run(args)
        end)

      assert code == 2, "#{Enum.join([command | path], " ")} #{flag} exited #{code}"

      assert stderr =~ "unknown option: --definitely-invalid",
             "#{Enum.join([command | path], " ")} did not accept #{flag}: #{stderr}"
    end
  end

  defp help_text(args) do
    {_code, output} = ExUnit.CaptureIO.with_io(fn -> Gitspace.CLI.run(["help" | args]) end)
    output
  end

  test "the JSON contract documents every visible command and deprecated aliases" do
    contract = File.read!("docs/json-contract.md")

    for command <- Spec.commands(), not command.hidden do
      assert contract =~ "`#{command.name}"
    end

    assert contract =~ "deprecated"
    assert contract =~ "schema_version"
    assert contract =~ "json_safe"
  end

  test "the manpage mentions every visible command and subcommand" do
    man = File.read!("man/gitspace.1")

    for command <- Spec.commands(), not command.hidden, command.group != :meta do
      assert man =~ "gitspace #{command.name}"

      for sub <- Spec.visible_subcommands(command), sub.name != "help" do
        assert man =~ "gitspace #{command.name} #{sub.name}"
      end
    end
  end
end
