defmodule Gitspace.TargetsResolutionTest do
  use Gitspace.IndexCase, async: false

  alias Gitspace.{Config, Fixtures, Projects, Repos, Targets}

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
