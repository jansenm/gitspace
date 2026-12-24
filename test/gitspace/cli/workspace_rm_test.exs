defmodule Gitspace.CLI.WorkspaceRmTest do
  use Gitspace.IndexCase, async: false

  import Ecto.Query

  alias Gitspace.{Config, Fixtures, Git, Projects, Repos, Teardown, TeardownJournal, Workspaces}
  alias Gitspace.Git.Worktree
  alias Gitspace.Index.{Checkout, WorkspaceMember}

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

    for name <- ["a", "b"] do
      source = Fixtures.source_repo!()
      {:ok, _} = Repos.add(config, Fixtures.repo_url(source), name: name)
    end

    {_, 0} = cli(["project", "new", "vemags", "--repo", "a", "--repo", "b"])
    {_, 0} = cli(["co", "vemags@main", "--topic", "dev", "--json"])

    {:ok, config: config}
  end

  test "workspace rm refuses from inside workspace root, subdirectory or member checkout", %{
    config: config
  } do
    {:ok, workspace} = Workspaces.get(config, "vemags@dev")
    ws_root = Path.dirname(workspace.marker_path)
    subdir = Path.join(ws_root, "reviews")
    File.mkdir_p!(subdir)
    [member_a | _] = workspace.members

    for dir <- [ws_root, subdir, member_a.checkout.path] do
      File.cd!(dir, fn ->
        {output, 5} = cli(["workspace", "rm", "vemags@dev", "--force", "--yes", "--json"])
        error = Jason.decode!(output)["error"]
        assert error["code"] == "refused"
        assert error["message"] =~ "from inside"
      end)

      assert {:ok, _} = Workspaces.get(config, "vemags@dev")
    end

    # dry-run is allowed as a preview even from inside the workspace.
    File.cd!(member_a.checkout.path, fn ->
      {output, 0} = cli(["workspace", "rm", "vemags@dev", "--dry-run", "--json"])
      assert length(Jason.decode!(output)["data"]["removed"]) == 2
    end)
  end

  test "workspace rm refuses member removal from inside that member checkout", %{config: config} do
    {:ok, workspace} = Workspaces.get(config, "vemags@dev")
    member_a = Enum.find(workspace.members, &(&1.name == "a"))

    File.cd!(member_a.checkout.path, fn ->
      {output, 5} = cli(["workspace", "rm", "vemags@dev:a", "--force", "--yes", "--json"])
      error = Jason.decode!(output)["error"]
      assert error["code"] == "refused"
      assert error["message"] =~ "member a"
    end)

    assert {:ok, still} = Workspaces.get(config, "vemags@dev")
    assert Enum.map(still.members, & &1.name) |> Enum.sort() == ["a", "b"]
  end

  test "workspace rm '.' inside a member resolves the workspace and still refuses via CWD guard",
       %{
         config: config
       } do
    {:ok, workspace} = Workspaces.get(config, "vemags@dev")
    member_a = Enum.find(workspace.members, &(&1.name == "a"))

    File.cd!(member_a.checkout.path, fn ->
      {refused, 5} = cli(["workspace", "rm", ".", "--force", "--yes", "--json"])
      assert Jason.decode!(refused)["error"]["code"] == "refused"
      assert Jason.decode!(refused)["error"]["message"] =~ "workspace vemags@dev"

      {dry, 0} = cli(["workspace", "rm", ".", "--dry-run", "--json"])
      data = Jason.decode!(dry)["data"]
      assert data["member"] == nil
      assert Enum.map(data["removed"], & &1["name"]) |> Enum.sort() == ["a", "b"]
    end)

    assert {:ok, _} = Workspaces.get(config, "vemags@dev")
  end

  test "workspace destroy refuses from inside workspace or member checkout even with --force", %{
    config: config
  } do
    {:ok, workspace} = Workspaces.get(config, "vemags@dev")
    ws_root = Path.dirname(workspace.marker_path)
    member_a = Enum.find(workspace.members, &(&1.name == "a"))

    for dir <- [ws_root, member_a.checkout.path] do
      File.cd!(dir, fn ->
        {output, 5} = cli(["workspace", "destroy", ".", "--force", "--json"])
        error = Jason.decode!(output)["error"]
        assert error["code"] == "refused"
        assert error["message"] =~ "refusing to destroy workspace"
      end)

      assert {:ok, _} = Workspaces.get(config, "vemags@dev")
    end
  end

  test "rejects combining --destroy and --no-destroy" do
    {output, 2} =
      cli(["workspace", "rm", "vemags@dev", "--destroy", "--no-destroy", "--dry-run", "--json"])

    assert Jason.decode!(output)["error"]["code"] == "usage"
  end

  test "reports the branches that remain after removal", %{config: config} do
    {dry, 0} = cli(["workspace", "rm", "vemags@dev", "--dry-run", "--json"])
    planned = Jason.decode!(dry)["data"]

    assert Enum.sort_by(planned["branches"], & &1["repo"]) == [
             %{"repo" => "a", "name" => "feature/dev"},
             %{"repo" => "b", "name" => "feature/dev"}
           ]

    {output, 0} = cli(["workspace", "rm", "vemags@dev", "--yes"])
    assert output =~ "branches kept"
    assert output =~ "a:feature/dev"
    assert output =~ "b:feature/dev"

    for name <- ["a", "b"] do
      assert {:ok, repo} = Repos.get(config, name)

      assert Git.run!(["rev-parse", "--verify", "refs/heads/feature/dev"], cd: repo.bare_path)
             |> String.trim() != ""
    end
  end

  test "workspace rm works when the workspace directory is already gone", %{config: config} do
    {:ok, workspace} = Workspaces.get(config, "vemags@dev")
    workspace_dir = Path.dirname(workspace.marker_path)
    File.rm_rf!(workspace_dir)
    refute File.dir?(workspace_dir)

    {output, 0} = cli(["workspace", "rm", "vemags@dev", "--yes", "--json"])
    data = Jason.decode!(output)["data"]

    assert data["tombstoned"]
    assert data["failures"] == []
    assert {:error, _} = Workspaces.get(config, "vemags@dev")
    assert Workspaces.list(config) == []
  end

  test "archives the workspace marker in trash before tombstoning", %{config: config} do
    {:ok, workspace} = Workspaces.get(config, "vemags@dev")
    workspace_dir = Path.dirname(workspace.marker_path)
    marker_path = workspace.marker_path

    {_, 0} = cli(["workspace", "rm", "vemags@dev", "--yes", "--json"])

    refute File.exists?(marker_path)

    backups =
      Path.wildcard(Path.join([config.data_dir, "trash", "workspaces", "**", ".gitspace.json"]),
        match_dot: true
      )

    assert [backup] = backups
    assert Jason.decode!(File.read!(backup))["workspace"] == "vemags@dev"
    refute File.exists?(workspace_dir)
  end

  test "--delete-branch deletes branches whose commits are reachable elsewhere", %{config: config} do
    {dry, 0} = cli(["workspace", "rm", "vemags@dev", "--delete-branch", "--dry-run", "--json"])
    planned = Jason.decode!(dry)["data"]

    assert Enum.sort_by(planned["deleted_branches"], & &1["repo"]) == [
             %{"repo" => "a", "name" => "feature/dev", "forced" => false},
             %{"repo" => "b", "name" => "feature/dev", "forced" => false}
           ]

    assert planned["branches"] == []

    {output, 0} = cli(["workspace", "rm", "vemags@dev", "--delete-branch", "--yes"])
    assert output =~ "branches deleted"
    assert output =~ "a:feature/dev"
    assert output =~ "b:feature/dev"

    for name <- ["a", "b"] do
      assert {:ok, repo} = Repos.get(config, name)

      assert {:error, _} =
               Git.run(["rev-parse", "--verify", "refs/heads/feature/dev"], cd: repo.bare_path)
    end
  end

  test "--delete-branch keeps a branch with commits that exist only here", %{config: config} do
    {:ok, workspace} = Workspaces.get(config, "vemags@dev")
    member = Enum.find(workspace.members, &(&1.name == "a"))
    Fixtures.configure_user(member.checkout.path)
    Fixtures.write(member.checkout.path, "local.txt", "local\n")
    Fixtures.commit!(member.checkout.path, "left behind")

    assert {:ok, plan} = Gitspace.Teardown.plan(config, workspace, delete_branch: true)

    assert Enum.map(plan.delete_branches, & &1.repo) == ["b"]

    assert Enum.find(plan.branches, &(&1.repo == "a")).reason ==
             "has commits that exist only here"
  end

  test "--delete-branch --force anchors and deletes a branch with local-only commits", %{
    config: config
  } do
    {:ok, workspace} = Workspaces.get(config, "vemags@dev")
    member = Enum.find(workspace.members, &(&1.name == "a"))
    path = member.checkout.path
    Fixtures.configure_user(path)
    Fixtures.write(path, "local.txt", "local\n")
    Fixtures.commit!(path, "left behind")
    sha = Git.run!(["rev-parse", "HEAD"], cd: path) |> String.trim()

    {:ok, repo} = Repos.get(config, "a")

    {output, 0} =
      cli(["workspace", "rm", "vemags@dev", "--delete-branch", "--force", "--yes", "--json"])

    data = Jason.decode!(output)["data"]
    branch = Enum.find(data["deleted_branches"], &(&1["repo"] == "a"))

    assert branch["forced"]
    assert branch["keep_ref"] =~ "refs/gitspace/keep/branch/"

    assert {:error, _} =
             Git.run(["rev-parse", "--verify", "refs/heads/feature/dev"], cd: repo.bare_path)

    assert Git.run!(["rev-parse", branch["keep_ref"]], cd: repo.bare_path) |> String.trim() == sha
  end

  test "--delete-branch prunes a stale worktree entry before deleting the branch", %{
    config: config
  } do
    {:ok, workspace} = Workspaces.get(config, "vemags@dev")
    member = Enum.find(workspace.members, &(&1.name == "a"))
    File.rm_rf!(member.checkout.path)

    {:ok, repo} = Repos.get(config, "a")

    {output, 0} =
      cli(["workspace", "rm", "vemags@dev", "--delete-branch", "--force", "--yes", "--json"])

    data = Jason.decode!(output)["data"]

    assert Enum.any?(
             data["deleted_branches"],
             &(&1["repo"] == "a" and &1["name"] == "feature/dev")
           )

    assert data["failures"] == []

    assert {:error, _} =
             Git.run(["rev-parse", "--verify", "refs/heads/feature/dev"], cd: repo.bare_path)
  end

  test "--delete-branch never deletes the default branch", %{config: config} do
    {_, 0} = cli(["co", "a@main", "--json"])

    {output, 0} = cli(["workspace", "rm", "a@main", "--delete-branch", "--yes", "--json"])
    data = Jason.decode!(output)["data"]

    assert data["deleted_branches"] == []

    kept = Enum.find(data["branches"], &(&1["repo"] == "a" and &1["name"] == "main"))
    assert kept["reason"] == "default branch"

    {:ok, repo} = Repos.get(config, "a")

    assert Git.run!(["rev-parse", "--verify", "refs/heads/main"], cd: repo.bare_path)
           |> String.trim() != ""
  end

  test "refuses to start teardown when the journal cannot be written", %{config: config} do
    {:ok, workspace} = Workspaces.get(config, "vemags@dev")
    journal_path = TeardownJournal.path(config, workspace.id)
    File.mkdir_p!(journal_path)

    try do
      {output, 1} = cli(["workspace", "rm", "vemags@dev", "--yes", "--json"])
      assert Jason.decode!(output)["error"]["message"] =~ "teardown journal"

      assert {:ok, _} = Workspaces.get(config, "vemags@dev")
      assert File.dir?(Path.join([config.projects_root, "vemags", "dev", "a"]))
    after
      File.rm_rf!(journal_path)
    end
  end

  test "resumes teardown after the worktree was removed", %{config: config} do
    {:ok, workspace} = Workspaces.get(config, "vemags@dev")
    {:ok, plan} = Teardown.plan(config, workspace, delete_branch: true)
    assert :ok = TeardownJournal.save(config, workspace, plan.targets)

    member = Enum.find(workspace.members, &(&1.name == "a"))
    {:ok, repo} = Repos.get(config, "a")
    {:ok, _} = Worktree.remove(repo.bare_path, member.checkout.path, force: true)

    {output, 0} = cli(["workspace", "rm", "vemags@dev", "--delete-branch", "--yes", "--json"])
    data = Jason.decode!(output)["data"]

    assert data["tombstoned"]

    for name <- ["a", "b"] do
      {:ok, repo} = Repos.get(config, name)

      assert {:error, _} =
               Git.run(["rev-parse", "--verify", "refs/heads/feature/dev"], cd: repo.bare_path)
    end

    assert TeardownJournal.load(config, workspace.id) == nil
  end

  test "resumes teardown after membership was removed but branch deletion was pending", %{
    config: config
  } do
    {:ok, workspace} = Workspaces.get(config, "vemags@dev")
    {:ok, plan} = Teardown.plan(config, workspace, delete_branch: true)
    assert :ok = TeardownJournal.save(config, workspace, plan.targets)

    member = Enum.find(workspace.members, &(&1.name == "a"))
    {:ok, repo} = Repos.get(config, "a")
    {:ok, _} = Worktree.remove(repo.bare_path, member.checkout.path, force: true)
    Repo.delete_all(from(m in WorkspaceMember, where: m.id == ^member.id))

    assert Repo.get_by(Checkout, path: member.checkout.path)

    {output, 0} = cli(["workspace", "rm", "vemags@dev", "--delete-branch", "--yes", "--json"])
    data = Jason.decode!(output)["data"]

    assert data["tombstoned"]
    refute Repo.get_by(Checkout, path: member.checkout.path)

    for name <- ["a", "b"] do
      {:ok, repo} = Repos.get(config, name)

      assert {:error, _} =
               Git.run(["rev-parse", "--verify", "refs/heads/feature/dev"], cd: repo.bare_path)
    end

    assert TeardownJournal.load(config, workspace.id) == nil
  end

  test "branch deletion failure keeps the branch and reports a partial tombstone", %{
    config: config
  } do
    {:ok, workspace} = Workspaces.get(config, "vemags@dev")
    {:ok, repo_a} = Repos.get(config, "a")
    lock = Path.join(repo_a.bare_path, "refs/heads/feature/dev.lock")
    File.mkdir_p!(Path.dirname(lock))
    File.write!(lock, "")

    try do
      {output, 7} = cli(["workspace", "rm", "vemags@dev", "--delete-branch", "--yes", "--json"])
      data = Jason.decode!(output)["data"]

      assert data["tombstoned"]

      assert Enum.any?(data["failures"], fn failure ->
               failure["repo"] == "a" and failure["reason"] =~ "branch kept" and
                 failure["hint"] =~ "workspace removal continues"
             end)

      assert Git.run!(["rev-parse", "--verify", "refs/heads/feature/dev"], cd: repo_a.bare_path)

      {:ok, repo_b} = Repos.get(config, "b")

      assert {:error, _} =
               Git.run(["rev-parse", "--verify", "refs/heads/feature/dev"], cd: repo_b.bare_path)

      assert TeardownJournal.load(config, workspace.id) == nil
    after
      File.rm(lock)
    end
  end

  test "dry-run reports the plan without changing anything", %{config: config} do
    {output, 0} = cli(["workspace", "rm", "vemags@dev", "--dry-run", "--json"])
    data = Jason.decode!(output)["data"]

    assert data["dry_run"]
    assert Enum.map(data["removed"], & &1["action"]) == ["would remove", "would remove"]
    assert Enum.sort(Enum.map(data["removed"], & &1["name"])) == ["a", "b"]
    assert File.dir?(Path.join([config.projects_root, "vemags", "dev", "a"]))
    assert {:ok, _} = Workspaces.get(config, "vemags@dev")
  end

  test "removes one member and keeps the workspace", %{config: config} do
    {output, 0} = cli(["workspace", "rm", "vemags@dev:a", "--yes", "--json"])
    data = Jason.decode!(output)["data"]

    assert [member] = data["removed"]
    assert member["name"] == "a"
    refute File.exists?(Path.join([config.projects_root, "vemags", "dev", "a"]))
    assert File.dir?(Path.join([config.projects_root, "vemags", "dev", "b"]))

    assert {:ok, workspace} = Workspaces.get(config, "vemags@dev")
    assert Enum.map(workspace.members, & &1.name) == ["b"]

    marker = Gitspace.Marker.read!(Path.join([config.projects_root, "vemags", "dev"]))
    assert Enum.map(marker["members"], & &1["name"]) == ["b"]
  end

  test "removing the last member tombstones the workspace", %{config: config} do
    {_, 0} = cli(["workspace", "rm", "vemags@dev:a", "--yes"])
    {output, 0} = cli(["workspace", "rm", "vemags@dev:b", "--yes", "--json"])
    data = Jason.decode!(output)["data"]

    assert data["tombstoned"]
    assert data["directory_removed"]
    assert data["project_directory_removed"]
    assert data["project_path"] == Path.join(config.projects_root, "vemags")
    refute File.exists?(Path.join([config.projects_root, "vemags", "dev"]))
    refute File.exists?(Path.join(config.projects_root, "vemags"))
    assert {:error, _} = Workspaces.get(config, "vemags@dev")
    assert Workspaces.list(config) == []
    assert {:ok, _} = Projects.get(config, "vemags")
  end

  test "removes a whole workspace but keeps the project definition", %{config: config} do
    dir = Path.join([config.projects_root, "vemags", "dev"])
    {output, 0} = cli(["workspace", "rm", "vemags@dev", "--yes", "--json"])
    data = Jason.decode!(output)["data"]

    assert data["tombstoned"]
    assert data["project_directory_removed"]
    assert data["project_path"] == Path.join(config.projects_root, "vemags")
    refute File.exists?(dir)
    refute File.exists?(Path.join(config.projects_root, "vemags"))
    assert {:ok, _} = Projects.get(config, "vemags")
    assert Workspaces.list(config) == []
  end

  test "removes workspace env files and prunes the empty topic directory", %{config: config} do
    dir = Path.join([config.projects_root, "vemags", "dev"])

    for name <- Gitspace.Prune.workspace_files() do
      File.write!(Path.join(dir, name), "TOKEN=value\n")
    end

    {output, 0} = cli(["workspace", "rm", "vemags@dev", "--yes", "--json"])
    data = Jason.decode!(output)["data"]

    assert data["directory_removed"]
    refute data["directory_kept"]

    backups =
      Path.wildcard(
        Path.join([config.data_dir, "trash", "workspaces", "**", "*"]),
        match_dot: true
      )
      |> Enum.filter(&File.regular?/1)
      |> Map.new(&{Path.basename(&1), File.read!(&1)})

    for name <- Gitspace.Prune.workspace_files() do
      assert backups[name] == "TOKEN=value\n"
    end

    assert backups[".gitspace.json"]

    assert data["files_removed"]
           |> Enum.map(&Path.basename/1)
           |> Enum.sort() == Enum.sort(Gitspace.Prune.workspace_files())

    refute File.exists?(dir)
    refute File.exists?(Path.join(config.projects_root, "vemags"))
  end

  test "keeps a topic directory that still has other content", %{config: config} do
    dir = Path.join([config.projects_root, "vemags", "dev"])
    notes = Path.join(dir, "notes.txt")
    File.write!(notes, "keep me\n")

    {output, 0} = cli(["workspace", "rm", "vemags@dev", "--yes", "--json"])
    data = Jason.decode!(output)["data"]

    refute data["directory_removed"]
    assert data["directory_kept"]
    assert File.read!(notes) == "keep me\n"
  end

  test "borrowed members are unlinked, not deleted", %{config: config} do
    {_, 0} = cli(["co", "a@main", "--topic", "holder", "--as-is", "--json"])

    {_, 0} =
      cli([
        "workspace",
        "new",
        "vemags@borrow",
        "--own",
        "b",
        "--borrow",
        "a@main",
        "--json"
      ])

    borrowed_path = Path.join([config.projects_root, "a", "holder", "a"])
    link = Path.join([config.projects_root, "vemags", "borrow", "a"])

    assert {:ok, ^borrowed_path} = File.read_link(link)

    {output, 0} = cli(["workspace", "rm", "vemags@borrow:a", "--yes", "--json"])
    data = Jason.decode!(output)["data"]

    assert [member] = data["removed"]
    assert member["action"] == "unlinked"
    assert data["branches"] == []
    assert {:error, :enoent} = File.lstat(link)
    assert File.dir?(borrowed_path)
    assert {:ok, workspace} = Workspaces.get(config, "vemags@borrow")
    assert Enum.map(workspace.members, & &1.name) == ["b"]
  end

  test "borrow links the checkout and recreates a missing link", %{config: config} do
    {_, 0} = cli(["co", "a@main", "--json"])

    {_, 0} =
      cli(["workspace", "new", "vemags@links", "--borrow", "a@main", "--json"])

    target = Path.join([config.projects_root, "a", "main", "a"])
    link = Path.join([config.projects_root, "vemags", "links", "a"])

    assert {:ok, ^target} = File.read_link(link)

    File.rm!(link)

    {_, 0} = cli(["workspace", "new", "vemags@links", "--borrow", "a@main", "--json"])
    assert {:ok, ^target} = File.read_link(link)

    File.rm!(link)
    File.mkdir_p!(link)

    {output, _code} =
      cli(["workspace", "new", "vemags@links", "--borrow", "a@main", "--json"])

    assert Jason.decode!(output)["error"]["code"] == "conflict"
  end

  test "removing a workspace removes borrowed links but keeps the checkouts", %{
    config: config
  } do
    {_, 0} = cli(["co", "a@main", "--json"])
    {_, 0} = cli(["workspace", "new", "vemags@both", "--borrow", "a@main", "--json"])

    target = Path.join([config.projects_root, "a", "main", "a"])
    link = Path.join([config.projects_root, "vemags", "both", "a"])

    assert {:ok, ^target} = File.read_link(link)

    {_, 0} = cli(["workspace", "rm", "vemags@both", "--yes"])

    assert {:error, :enoent} = File.lstat(link)
    assert File.dir?(target)
    refute File.exists?(Path.join([config.projects_root, "vemags", "both"]))
  end

  test "refuses risky members, then archives and removes with --force", %{config: config} do
    dirty = Path.join([config.projects_root, "vemags", "dev", "a", "notes.txt"])
    File.write!(dirty, "important\n")

    {output, 5} = cli(["workspace", "rm", "vemags@dev", "--yes", "--json"])
    error = Jason.decode!(output)["error"]
    assert error["code"] == "refused"
    assert error["hint"] =~ "--force"
    assert File.exists?(dirty)

    {output, 0} = cli(["workspace", "rm", "vemags@dev", "--force", "--yes", "--json"])
    data = Jason.decode!(output)["data"]

    assert data["tombstoned"]
    refute File.exists?(dirty)
    assert File.dir?(Path.join(config.data_dir, "trash"))

    trash_files =
      Path.wildcard(Path.join([config.data_dir, "trash", "**", "*"]), match_dot: true)
      |> Enum.map(&Path.basename/1)

    assert "info.json" in trash_files
    assert "untracked.tar.gz" in trash_files
  end

  test "keeps a project directory that has other content", %{config: config} do
    project_dir = Path.join(config.projects_root, "vemags")
    notes = Path.join(project_dir, "notes.txt")
    File.write!(notes, "do not lose me\n")

    {output, 0} = cli(["workspace", "rm", "vemags@dev", "--yes", "--json"])
    data = Jason.decode!(output)["data"]

    assert data["tombstoned"]
    refute data["project_directory_removed"]
    assert File.dir?(project_dir)
    assert File.read!(notes) == "do not lose me\n"
  end

  test "dry-run does not touch the project directory", %{config: config} do
    {output, 0} = cli(["workspace", "rm", "vemags@dev", "--dry-run", "--json"])
    data = Jason.decode!(output)["data"]

    refute data["project_directory_removed"]
    assert File.dir?(Path.join(config.projects_root, "vemags"))
    assert File.dir?(Path.join([config.projects_root, "vemags", "dev"]))
  end

  test "requires confirmation in non-interactive mode" do
    {output, 6} = cli(["workspace", "rm", "vemags@dev", "--json"])
    assert Jason.decode!(output)["error"]["code"] == "confirmation_required"
  end

  test "unknown members are exit 3" do
    {output, 3} = cli(["workspace", "rm", "vemags@dev:nope", "--yes", "--json"])
    assert Jason.decode!(output)["error"]["code"] == "not_found"
  end

  defp cli(args) do
    {code, output} = ExUnit.CaptureIO.with_io(fn -> Gitspace.CLI.run(args) end)
    {output, code}
  end
end
