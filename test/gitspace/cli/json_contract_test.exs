defmodule Gitspace.CLI.JsonContractTest do
  use Gitspace.IndexCase, async: false

  alias Gitspace.{Config, Fixtures, Projects, Repos}
  alias Gitspace.CLI.Spec

  setup %{config: config} do
    :ok = Config.save(config)
    previous = System.get_env("GITSPACE_CONFIG")
    System.put_env("GITSPACE_CONFIG", config.path)
    System.delete_env("GITSPACE_DATA")
    System.delete_env("GITSPACE_PROJECTS_ROOT")

    on_exit(fn ->
      if previous do
        System.put_env("GITSPACE_CONFIG", previous)
      else
        System.delete_env("GITSPACE_CONFIG")
      end

      System.delete_env("GITSPACE_DATA")
      System.delete_env("GITSPACE_PROJECTS_ROOT")
    end)

    source = Fixtures.source_repo!()
    {:ok, _} = Repos.add(config, Fixtures.repo_url(source), name: "demo")
    {:ok, _} = Projects.create(config, "demo", repo: ["demo"])
    {_, 0} = cli(["co", "demo@main", "--topic", "dev", "--json"])

    {:ok, config: config}
  end

  test "success envelopes follow the documented schema for read commands" do
    cases = [
      {["--json"], ~w(counts needs working snoozed include_snoozed refresh)},
      {["ls", "--json"], ~w(checkouts paths)},
      {["workspace", "ls", "--json"], ~w(workspaces)},
      {["project", "ls", "--json"], ~w(projects)},
      {["repo", "ls", "--json"], ~w(repositories)},
      {["show", "demo@dev", "--json"], ~w(workspace)},
      {["status", "demo@dev", "--json"], ~w(workspace refreshed)},
      {["path", "demo@dev", "--json"], ~w(path kind target)},
      {["log", "demo@dev", "--json"], ~w(target directions limit entries)},
      {["doctor", "--json"], ~w(checks fixes reindex summary ready)},
      {["config", "list", "--json"], ~w(config_path configured values sources)},
      {["hooks", "ls", "demo@dev", "--json"], ~w(workspace hooks)},
      {["tasks", "ls", "demo@dev", "--json"], ~w(workspace tasks)},
      {
        ["env", "demo@dev", "--json"],
        ~w(mode path context entries files layers watch warnings)
      }
    ]

    for {args, fields} <- cases do
      {output, code} = cli(args)
      assert code == 0, "#{inspect(args)} exited #{code}: #{output}"
      decoded = decode_success!(output)
      assert is_map(decoded["data"])

      for field <- fields do
        assert Map.has_key?(decoded["data"], field),
               "#{inspect(args)} is missing data.#{field}"
      end

      refute Map.has_key?(decoded["data"], "verbose"),
             "#{inspect(args)} should not expose renderer metadata in JSON"

      refute Map.has_key?(decoded["data"], "verbose_level"),
             "#{inspect(args)} should not expose renderer metadata in JSON"
    end
  end

  test "failure envelopes follow the documented schema and exit codes" do
    cases = [
      {["workspace", "ls", "--nope", "--json"], 2, "usage"},
      {["show", "missing", "--json"], 3, "not_found"},
      {["repo", "init", "demo", "--json"], 4, "conflict"},
      {["workspace", "rm", "demo@dev", "--json"], 6, "confirmation_required"},
      {["config", "export", "--json"], 2, "usage"},
      {["shell", "--json"], 2, "usage"},
      {["env", "--shell", "--json"], 2, "usage"}
    ]

    for {args, expected_code, expected_error} <- cases do
      {output, code} = cli(args)
      assert code == expected_code, "#{inspect(args)} exited #{code}: #{output}"
      decoded = decode_error!(output)
      assert decoded["error"]["code"] == expected_error

      assert decoded["error"] |> Map.keys() |> Enum.sort() ==
               ["code", "details", "hint", "message"]

      assert is_map(decoded["error"]["details"]) or is_nil(decoded["error"]["details"])
    end
  end

  test "not configured and invalid configuration use exit 7 with their error codes", %{
    config: config
  } do
    missing = Path.join(config.data_dir, "missing.toml")

    try do
      System.put_env("GITSPACE_CONFIG", missing)
      {output, 7} = cli(["ls", "--json"])
      decoded = decode_error!(output)
      assert decoded["error"]["code"] == "not_configured"
    after
      System.put_env("GITSPACE_CONFIG", config.path)
    end

    bundle = Path.join(config.data_dir, "bad-bundle.json")
    File.write!(bundle, Jason.encode!(%{"app" => "gitspace", "schema_version" => 99}))

    {output, 7} = cli(["config", "import", bundle, "--yes", "--json"])
    decoded = decode_error!(output)
    assert decoded["error"]["code"] == "invalid_config"
  end

  test "partial CLI results keep data, exit 7 and the underlying member error", %{
    config: config
  } do
    other = Fixtures.source_repo!()
    {:ok, _} = Repos.add(config, Fixtures.repo_url(other), name: "other")

    {output, 7} =
      cli([
        "workspace",
        "new",
        "partial",
        "--own",
        "demo",
        "--own",
        "other@missing-ref",
        "--json"
      ])

    decoded = Jason.decode!(output)

    assert Map.keys(decoded) |> Enum.sort() == [
             "data",
             "error",
             "ok",
             "partial",
             "schema_version"
           ]

    assert decoded["partial"] == true
    assert decoded["ok"] == false
    assert decoded["data"]["workspace"] == "demo@partial"
    assert decoded["error"]["code"] == "partial"

    assert [%{"repo" => "other", "code" => "not_found"}] =
             decoded["error"]["details"]["failures"]
  end

  test "every visible command emits the standard JSON error envelope for a bad option" do
    commands =
      Spec.commands()
      |> Enum.reject(&(&1.hidden or &1.group == :meta))

    assert Enum.map(commands, & &1.name) |> Enum.sort() ==
             ~w(base checkout completion config direnv doctor env exec fetch hooks link log ls path project push rebase repo run scan setup shell show status tasks unlink workspace)

    for command <- commands do
      {output, code} = cli([command.name, "--nope", "--json"])
      assert code == 2, "#{command.name} exited #{code}: #{output}"
      decoded = decode_error!(output)
      assert decoded["error"]["code"] == "usage", "#{command.name}: #{output}"
    end
  end

  defp decode_success!(output) do
    decoded = Jason.decode!(output)
    assert Map.keys(decoded) |> Enum.sort() == ["data", "ok", "schema_version"]
    assert decoded["schema_version"] == 1
    assert decoded["ok"] == true
    decoded
  end

  defp decode_error!(output) do
    decoded = Jason.decode!(output)
    assert Map.keys(decoded) |> Enum.sort() == ["error", "ok", "schema_version"]
    assert decoded["schema_version"] == 1
    assert decoded["ok"] == false
    assert is_binary(decoded["error"]["message"])
    decoded
  end

  defp cli(args) do
    {code, output} = ExUnit.CaptureIO.with_io(fn -> Gitspace.CLI.run(args) end)
    {output, code}
  end
end
