defmodule Gitspace.TargetsResolutionTest do
  use Gitspace.IndexCase, async: false

  alias Gitspace.{Config, Env, Fixtures, Projects, Repos, Targets}

  setup %{config: config} do
    :ok = Config.save(config)
    previous = System.get_env("GITSPACE_CONFIG")
    System.put_env("GITSPACE_CONFIG", config.path)
    System.delete_env("GITSPACE_DATA")
    System.delete_env("GITSPACE_PROJECTS_ROOT")

    on_exit(fn ->
      if previous,
        do: System.put_env("GITSPACE_CONFIG", previous),
        else: System.delete_env("GITSPACE_CONFIG")

      System.delete_env("GITSPACE_DATA")
      System.delete_env("GITSPACE_PROJECTS_ROOT")
    end)

    source = Fixtures.source_repo!()
    {:ok, _repo} = Repos.add(config, Fixtures.repo_url(source), name: "a")
    {:ok, _project} = Projects.create(config, "demo", repo: ["a"])

    project_dir = Path.join(config.projects_root, "demo")
    {_, 0} = cli(["co", "demo@main", "--topic", "dev", "--json"])

    {:ok, workspace} = Gitspace.Workspaces.get(config, "demo@dev")
    [member] = workspace.members
    ws_root = Path.dirname(workspace.marker_path)
    checkout = member.checkout.path
    File.mkdir_p!(Path.join(ws_root, "reviews"))
    File.mkdir_p!(Path.join(checkout, "nested"))
    File.write!(Path.join(checkout, "nested.txt"), "nested\n")

    {:ok,
     config: config,
     workspace: workspace,
     project_dir: project_dir,
     ws_root: ws_root,
     checkout: checkout,
     subdir: Path.join(ws_root, "reviews"),
     member: member}
  end

  defp cli(args) do
    {code, output} = ExUnit.CaptureIO.with_io(fn -> Gitspace.CLI.run(args) end)
    {output, code}
  end

  defp in_dir(dir, fun) do
    File.cd!(dir, fun)
  end

  test "generic resolve keeps checkout-over-workspace-over-project path semantics", %{
    config: config,
    workspace: workspace,
    project_dir: project_dir,
    ws_root: ws_root,
    checkout: checkout,
    subdir: subdir
  } do
    assert {:ok, {:checkout, found}} = in_dir(checkout, fn -> Targets.resolve(config, ".") end)
    assert found.path == checkout

    nested = Path.join(checkout, "nested")

    assert {:ok, {:checkout, found}} =
             in_dir(nested, fn -> Targets.resolve(config, ".") end)

    assert found.path == checkout

    # A file path inside the checkout still resolves to the checkout.
    file_path = Path.join(checkout, "nested.txt")
    assert {:ok, {:checkout, found}} = Targets.resolve(config, file_path)
    assert found.path == checkout

    # A workspace subdirectory (not a checkout) resolves to the workspace.
    assert {:ok, {:workspace, found}} = in_dir(subdir, fn -> Targets.resolve(config, ".") end)
    assert found.name == workspace.name

    assert {:ok, {:workspace, found}} = Targets.resolve(config, subdir)
    assert found.name == workspace.name

    assert {:ok, {:workspace, found}} = Targets.resolve(config, ws_root)
    assert found.name == workspace.name

    assert {:ok, {:project, found}} = in_dir(project_dir, fn -> Targets.resolve(config, ".") end)
    assert found.name == "demo"

    outside = Fixtures.tmp_dir!("outside")
    assert {:error, %{code: :not_found}} = in_dir(outside, fn -> Targets.resolve(config, ".") end)
  end

  test "resolve_workspace accepts workspace forms and maps paths/member checkouts", %{
    config: config,
    workspace: workspace,
    ws_root: ws_root,
    checkout: checkout,
    subdir: subdir
  } do
    for target <- [
          "demo@dev",
          "dev",
          "demo/dev",
          ws_root,
          subdir,
          checkout,
          Path.join(checkout, "nested")
        ] do
      assert {:ok, found} = Targets.resolve_workspace(config, target), "target #{target}"
      assert found.name == workspace.name
    end

    for dir <- [ws_root, subdir, checkout] do
      assert {:ok, found} = in_dir(dir, fn -> Targets.resolve_workspace(config, ".") end)
      assert found.name == workspace.name
    end
  end

  test "resolve_workspace rejects explicit wrong target types with usage errors", %{
    config: config,
    project_dir: project_dir
  } do
    for target <- [
          "demo@dev:a",
          "demo/dev/a",
          "project:demo",
          "repo:a",
          "demo",
          project_dir
        ] do
      case Targets.resolve_workspace(config, target) do
        {:error, %{code: :usage, message: "workspace target required"}} ->
          :ok

        other ->
          flunk("expected usage workspace target required for #{target}, got #{inspect(other)}")
      end
    end

    assert {:error, %{code: :not_found}} = Targets.resolve_workspace(config, "nope")
  end

  test "resolve_workspace_or_member handles explicit members and path-to-workspace", %{
    config: config,
    workspace: workspace,
    checkout: checkout,
    subdir: subdir
  } do
    assert {:ok, {found, member}} = Targets.resolve_workspace_or_member(config, "demo@dev:a")
    assert found.name == workspace.name
    assert member.name == "a"

    assert {:ok, {found, member}} = Targets.resolve_workspace_or_member(config, "demo/dev/a")
    assert found.name == workspace.name
    assert member.name == "a"

    ws_root = Path.dirname(workspace.marker_path)

    for target <- [ws_root, subdir, checkout] do
      assert {:ok, {found, nil}} = Targets.resolve_workspace_or_member(config, target)
      assert found.name == workspace.name
    end

    for dir <- [subdir, checkout] do
      assert {:ok, {found, nil}} =
               in_dir(dir, fn -> Targets.resolve_workspace_or_member(config, ".") end)

      assert found.name == workspace.name
    end

    assert {:error, %{code: :usage, message: "workspace target required"}} =
             Targets.resolve_workspace_or_member(config, "project:demo")

    assert {:error, %{code: :usage, message: "workspace target required"}} =
             Targets.resolve_workspace_or_member(config, "repo:a")

    assert {:error, %{code: :not_found}} =
             Targets.resolve_workspace_or_member(config, "demo@dev:nope")
  end

  test "workspace CLI commands resolve strict workspace targets, including paths and '.'", %{
    workspace: workspace,
    ws_root: ws_root,
    checkout: checkout,
    subdir: subdir
  } do
    {:ok, paths} = Env.workspace_paths(workspace)
    expected_env = Env.workspace_env_path(paths)

    for target <- ["demo@dev", "dev", "demo/dev", ws_root, subdir, checkout] do
      {output, 0} = cli(["workspace", "env", "path", target, "--json"])
      assert Jason.decode!(output)["data"]["path"] == expected_env
    end

    File.cd!(checkout, fn ->
      {output, 0} = cli(["workspace", "env", "path", ".", "--json"])
      assert Jason.decode!(output)["data"]["path"] == expected_env
    end)

    {output, 0} = cli(["workspace", "label", "add", "demo/dev", "two", "--json"])
    assert Jason.decode!(output)["data"]["labels"] == ["two"]

    File.cd!(subdir, fn ->
      {output, 0} = cli(["workspace", "label", "ls", ".", "--json"])
      assert Jason.decode!(output)["data"]["labels"] == ["two"]
    end)

    {output, 0} = cli(["workspace", "edit", subdir, "--description", "edited via path", "--json"])
    assert Jason.decode!(output)["data"]["description"] == "edited via path"

    {output, 0} = cli(["workspace", "snooze", checkout, "--for", "1h", "--json"])
    assert Jason.decode!(output)["data"]["workspace"] == workspace.name

    {output, 0} = cli(["workspace", "unsnooze", "demo/dev", "--json"])
    assert Jason.decode!(output)["data"]["workspace"] == workspace.name

    File.cd!(checkout, fn ->
      {output, 0} = cli(["workspace", "status", ".", "--json"])
      assert Jason.decode!(output)["data"]["workspace"]["name"] == workspace.name
    end)

    for target <- ["demo@dev:a", "project:demo", "repo:a"] do
      {output, 2} = cli(["workspace", "env", "path", target, "--json"])
      assert Jason.decode!(output)["error"]["message"] =~ "workspace target required"

      {output, 2} = cli(["workspace", "status", target, "--json"])
      assert Jason.decode!(output)["error"]["message"] =~ "workspace target required"
    end
  end

  test "workspace add resolves an existing workspace target to its canonical name", %{
    config: config,
    workspace: workspace,
    ws_root: ws_root
  } do
    source_b = Fixtures.source_repo!()
    {:ok, _} = Repos.add(config, Fixtures.repo_url(source_b), name: "b")
    {:ok, _} = Projects.add_members(config, "demo", ["b"])

    {output, 0} = cli(["workspace", "add", ws_root, "--own", "b", "--json"])
    data = Jason.decode!(output)["data"]
    assert data["workspace"] == workspace.name
    assert Enum.map(data["members"], & &1["name"]) |> Enum.sort() == ["a", "b"]

    {output, 2} = cli(["workspace", "add", "project:demo", "--own", "b", "--json"])
    assert Jason.decode!(output)["error"]["message"] =~ "workspace target required"
  end

  test "ls and workspace ls filters resolve workspace/project targets and reject unknown ones", %{
    config: config,
    project_dir: project_dir,
    workspace: workspace,
    ws_root: ws_root,
    checkout: checkout,
    subdir: subdir
  } do
    for target <- ["demo@dev", "dev", "demo/dev", ws_root, subdir, checkout] do
      {output, 0} = cli(["ls", "--workspace", target, "--json"])
      rows = Jason.decode!(output)["data"]["checkouts"]
      assert Enum.map(rows, & &1["workspace"]) == [workspace.name]
    end

    File.cd!(checkout, fn ->
      {output, 0} = cli(["ls", "--workspace", ".", "--json"])

      assert Jason.decode!(output)["data"]["checkouts"] |> hd() |> Map.get("workspace") ==
               workspace.name
    end)

    for target <- ["demo", "project:demo", project_dir] do
      {output, 0} = cli(["ls", "--project", target, "--json"])
      rows = Jason.decode!(output)["data"]["checkouts"]
      assert Enum.map(rows, & &1["workspace"]) == [workspace.name]
    end

    File.cd!(checkout, fn ->
      {output, 0} = cli(["ls", "--project", ".", "--json"])

      assert Jason.decode!(output)["data"]["checkouts"] |> hd() |> Map.get("workspace") ==
               workspace.name
    end)

    {output, 3} = cli(["ls", "--workspace", "nope", "--json"])
    assert Jason.decode!(output)["error"]["code"] == "not_found"

    {output, 3} = cli(["ls", "--project", "nope", "--json"])
    assert Jason.decode!(output)["error"]["code"] == "not_found"

    {output, 2} = cli(["ls", "--workspace", "demo@dev:a", "--json"])
    assert Jason.decode!(output)["error"]["message"] =~ "workspace target required"

    {output, 2} = cli(["ls", "--project", "demo@dev", "--json"])
    assert Jason.decode!(output)["error"]["message"] =~ "project target required"

    for target <- ["demo", "project:demo", project_dir] do
      {output, 0} = cli(["workspace", "ls", "--project", target, "--json"])
      rows = Jason.decode!(output)["data"]["workspaces"]
      assert Enum.map(rows, & &1["name"]) == [workspace.name]
    end

    {output, 3} = cli(["workspace", "ls", "--project", "nope", "--json"])
    assert Jason.decode!(output)["error"]["code"] == "not_found"

    {output, 2} = cli(["workspace", "ls", "--project", "demo@dev", "--json"])
    assert Jason.decode!(output)["error"]["message"] =~ "project target required"

    {output, 0} = cli(["repo", "fetch", project_dir, "--json"])
    assert Jason.decode!(output)["data"]["fetched"] == ["a"]
  end

  test "workspace setup resolves '.' in a member checkout to the workspace", %{checkout: checkout} do
    File.cd!(checkout, fn ->
      {output, 0} = cli(["workspace", "setup", ".", "--json"])
      assert Jason.decode!(output)["ok"]
    end)
  end

  test "project CLI commands resolve project targets via names, project:, paths and '.'", %{
    config: config,
    project_dir: project_dir,
    ws_root: ws_root,
    checkout: checkout,
    subdir: subdir
  } do
    for target <- ["demo", "project:demo", project_dir, ws_root, subdir, checkout] do
      {output, 0} = cli(["project", "show", target, "--json"])
      assert Jason.decode!(output)["data"]["name"] == "demo"
    end

    for dir <- [project_dir, ws_root, subdir, checkout] do
      File.cd!(dir, fn ->
        {output, 0} = cli(["project", "show", "--json"])
        assert Jason.decode!(output)["data"]["name"] == "demo"
      end)
    end

    {output, 0} = cli(["project", "env", "path", project_dir])
    assert String.trim(output) != ""

    {output, 0} = cli(["project", "secret", "path", "project:demo"])
    assert String.trim(output) != ""

    {output, 0} = cli(["project", "config-repo", ws_root, "--json"])
    assert Jason.decode!(output)["data"]["project"] == "demo"

    {output, 0} = cli(["project", "edit", checkout, "--description", "via path", "--json"])
    assert Jason.decode!(output)["data"]["description"] == "via path"

    source_b = Fixtures.source_repo!()
    {:ok, _} = Repos.add(config, Fixtures.repo_url(source_b), name: "b")

    {output, 0} = cli(["project", "add", project_dir, "b", "--json"])
    assert "b" in Enum.map(Jason.decode!(output)["data"]["members"], & &1["slug"])

    {output, 0} = cli(["project", "remove", "project:demo", "b", "--json"])
    refute "b" in Enum.map(Jason.decode!(output)["data"]["members"], & &1["slug"])

    for target <- ["demo@dev", "demo/dev", "demo/dev/a", "demo@dev:a", "repo:a"] do
      {output, 2} = cli(["project", "show", target, "--json"])
      assert Jason.decode!(output)["error"]["message"] =~ "project target required"

      {output, 2} = cli(["project", "edit", target, "--description", "x", "--json"])
      assert Jason.decode!(output)["error"]["message"] =~ "project target required"

      {output, 2} = cli(["project", "add", target, "a", "--json"])
      assert Jason.decode!(output)["error"]["message"] =~ "project target required"

      {output, 2} = cli(["project", "rm", target, "--json"])
      assert Jason.decode!(output)["error"]["message"] =~ "project target required"
    end
  end

  test "resolve_project accepts project forms/paths and rejects workspace/member/repo targets", %{
    config: config,
    project_dir: project_dir,
    ws_root: ws_root,
    checkout: checkout,
    subdir: subdir
  } do
    for target <- ["demo", "project:demo", project_dir] do
      assert {:ok, project} = Targets.resolve_project(config, target), "target #{target}"
      assert project.name == "demo"
    end

    for dir <- [project_dir, ws_root, subdir, checkout] do
      assert {:ok, project} = in_dir(dir, fn -> Targets.resolve_project(config, ".") end)
      assert project.name == "demo"
    end

    for target <- ["demo@dev", "demo/dev", "demo/dev/a", "demo@dev:a", "repo:a"] do
      case Targets.resolve_project(config, target) do
        {:error, %{code: :usage, message: "project target required"}} ->
          :ok

        other ->
          flunk("expected usage project target required for #{target}, got #{inspect(other)}")
      end
    end

    assert {:error, %{code: :not_found}} = Targets.resolve_project(config, "nope")
  end
end
