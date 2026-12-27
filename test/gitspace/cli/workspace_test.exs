defmodule Gitspace.CLI.WorkspaceTest do
  use Gitspace.IndexCase, async: false

  alias Gitspace.{Config, Fixtures, Git, Marker, Repos, Workspaces}
  alias Gitspace.Git.Worktree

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

    source_a = Fixtures.source_repo!(branches: ["hotfix/timeout"], tags: ["v1.0.0"])
    source_b = Fixtures.source_repo!()

    {:ok, _repo_a} = Repos.add(config, Fixtures.repo_url(source_a), name: "a")
    {:ok, _repo_b} = Repos.add(config, Fixtures.repo_url(source_b), name: "b")

    {:ok, config: config, source_a: source_a}
  end

  test "CREATE-15 co --json returns work, path, ref, head and labels" do
    {output, 0} = cli(["co", "a@main", "--label", "one", "--label", "two", "--json"])
    data = Jason.decode!(output)

    assert data["ok"]
    assert data["schema_version"] == 1
    assert data["data"]["work"] == "a@main"
    assert data["data"]["workspace"] == "a@main"
    assert File.exists?(data["data"]["marker_path"])

    assert data["data"]["members"] |> hd() |> Map.get("path") ==
             Path.join([data_root(), "work", "a", "main", "a"])

    assert data["data"]["ref"] == "main"
    assert data["data"]["branch"] == "main"
    assert data["data"]["labels"] == ["one", "two"]
    assert data["data"]["reused"] == false
    assert is_binary(data["data"]["head"])

    {again, 0} = cli(["co", "a@main", "--json"])
    assert Jason.decode!(again)["data"]["reused"] == true
  end

  test "co configures a new topic branch to push to its same-named remote branch" do
    {output, 0} = cli(["co", "a@main", "--topic", "tracked", "--json"])
    member = Jason.decode!(output)["data"]["members"] |> hd()

    path = member["path"]
    branch = member["branch"]
    assert branch == "feature/tracked"

    assert Git.run!(["config", "--get", "branch.#{branch}.remote"], cd: path) |> String.trim() ==
             "origin"

    assert Git.run!(["config", "--get", "branch.#{branch}.merge"], cd: path) |> String.trim() ==
             "refs/heads/#{branch}"

    assert {:ok, _} = Git.run(["-c", "push.default=simple", "push"], cd: path)

    status = Git.Status.read!(path)
    assert status.upstream == "origin/feature/tracked"
    assert status.ahead == 0
  end

  test "co records an explicit base for an existing branch", %{source_a: source_a} do
    {output, 0} = cli(["co", "a@hotfix/timeout", "--base", "main", "--json"])
    data = Jason.decode!(output)["data"]
    member = hd(data["members"])

    assert data["base"] == "main"
    assert member["branch"] == "hotfix/timeout"

    assert Git.run!(["config", "--get", "branch.hotfix/timeout.gitspace-base"],
             cd: member["path"]
           )
           |> String.trim() == "origin/main"

    assert source_a
  end

  test "co --base updates an existing checkout", %{} do
    {_, 0} = cli(["co", "a@hotfix/timeout", "--json"])

    {output, 0} = cli(["co", "a@hotfix/timeout", "--base", "main", "--json"])
    data = Jason.decode!(output)["data"]
    member = hd(data["members"])

    assert data["base"] == "main"
    assert data["reused"] == true

    assert Git.run!(["config", "--get", "branch.hotfix/timeout.gitspace-base"],
             cd: member["path"]
           )
           |> String.trim() == "origin/main"
  end

  test "workspace new --as-is --base records a base for an existing branch" do
    {output, 0} =
      cli([
        "workspace",
        "new",
        "base-topic",
        "--own",
        "a@hotfix/timeout",
        "--as-is",
        "--base",
        "main",
        "--json"
      ])

    data = Jason.decode!(output)["data"]
    member = hd(data["members"])

    assert data["base"] == "main"
    assert member["branch"] == "hotfix/timeout"

    assert Git.run!(["config", "--get", "branch.hotfix/timeout.gitspace-base"],
             cd: member["path"]
           )
           |> String.trim() == "origin/main"
  end

  test "co rejects a base that is not in the mirror" do
    {output, 3} = cli(["co", "a@hotfix/timeout", "--base", "nope", "--json"])
    assert Jason.decode!(output)["error"]["code"] == "not_found"
  end

  test "co rejects --base with a detached checkout" do
    {output, 2} = cli(["co", "a@main", "--detach", "--base", "main", "--json"])
    assert Jason.decode!(output)["error"]["code"] == "usage"
  end

  test "workspace add preserves an existing snooze", %{config: config} do
    {_, 0} = cli(["project", "new", "multi", "--repo", "a", "--repo", "b", "--json"])
    {_, 0} = cli(["co", "multi@main", "--topic", "dev", "--only", "a", "--json"])
    {_, 0} = cli(["workspace", "snooze", "multi@dev", "--for", "1h", "--json"])

    {_, 0} = cli(["workspace", "add", "multi@dev", "--own", "b@main", "--json"])

    {:ok, workspace} = Gitspace.Workspaces.get(config, "multi@dev")
    assert workspace.snoozed_until
    assert length(workspace.members) == 2
  end

  test "workspace new --from starts members from the named workspace" do
    {_, 0} = cli(["project", "new", "multi", "--repo", "a", "--repo", "b", "--json"])

    {_, 0} =
      cli([
        "workspace",
        "new",
        "multi@source",
        "--own",
        "a@hotfix/timeout",
        "--own",
        "b@main",
        "--as-is",
        "--json"
      ])

    {output, 0} =
      cli([
        "workspace",
        "new",
        "multi@target",
        "--own",
        "a",
        "--own",
        "b",
        "--from",
        "source",
        "--json"
      ])

    data = Jason.decode!(output)["data"]
    assert data["from"] == "multi@source"

    members = Map.new(data["members"], &{&1["repo"], &1})
    assert members["a"]["branch"] == "feature/target"
    assert members["a"]["ref"] == "hotfix/timeout"
    assert members["b"]["branch"] == "feature/target"
    assert members["b"]["ref"] == "main"

    {error_output, 2} =
      cli([
        "workspace",
        "new",
        "multi@bad-from",
        "--own",
        "a",
        "--from",
        "multi@source",
        "--json"
      ])

    error = Jason.decode!(error_output)["error"]
    assert error["message"] =~ "--from expects a topic"
  end

  test "workspace new dry-run writes nothing, then creates and reports status" do
    dry_args = [
      "workspace",
      "new",
      "MT-4711",
      "--own",
      "a",
      "--own",
      "b",
      "--label",
      "jira",
      "--description",
      "update dependencies",
      "--dry-run",
      "--json"
    ]

    {output, 0} = cli(dry_args)
    data = Jason.decode!(output)["data"]

    assert data["dry_run"] == true
    assert data["created"] == true
    assert data["workspace"] == "a@MT-4711"
    assert data["labels"] == ["jira"]
    assert Enum.map(data["members"], & &1["action"]) == ["create", "create"]
    refute File.exists?(data["marker_path"])
    refute File.exists?(data["path"])

    {created, 0} = cli(List.delete(dry_args, "--dry-run"))
    created_data = Jason.decode!(created)["data"]

    assert created_data["created"] == true
    assert created_data["dry_run"] == false
    assert File.exists?(created_data["marker_path"])
    assert Enum.all?(created_data["members"], &(&1["action"] == "created"))

    {status, 0} = cli(["workspace", "status", "MT-4711", "--json"])
    workspace = Jason.decode!(status)["data"]["workspace"]
    assert workspace["name"] == "a@MT-4711"
    assert length(workspace["members"]) == 2
  end

  test "CREATE-8 --json does not prompt for an occupied branch and exits 4" do
    {_output, 0} = cli(["co", "a@main"])

    {output, 4} = cli(["workspace", "new", "occupied", "--own", "a@main", "--as-is", "--json"])
    error = Jason.decode!(output)["error"]

    assert error["code"] == "branch_occupied"
    assert error["details"]["branch"] == "main"
    assert error["hint"] =~ "--detach"
    refute File.exists?(Path.join([data_root(), "work", "a", "occupied"]))
  end

  test "CREATE-11 partial creation exits 7 and a re-run completes" do
    {output, 7} =
      cli([
        "workspace",
        "new",
        "partial",
        "--own",
        "a",
        "--own",
        "b@missing-ref",
        "--json"
      ])

    decoded = Jason.decode!(output)
    error = decoded["error"]
    assert decoded["partial"] == true
    assert decoded["data"]["workspace"] == "a@partial"
    assert error["code"] == "partial"
    assert error["details"]["workspace"] == "a@partial"
    assert [member] = error["details"]["members"]
    assert member["repo"] == "a"
    assert [failure] = error["details"]["failures"]
    assert failure["repo"] == "b"
    assert failure["code"] == "not_found"

    marker = Marker.read!(error["details"]["path"])
    assert Enum.map(marker["members"], & &1["repo"]) == ["a"]

    {completed, 0} =
      cli(["workspace", "new", "partial", "--own", "a", "--own", "b", "--json"])

    data = Jason.decode!(completed)["data"]
    actions = Map.new(data["members"], &{&1["repo"], &1["action"]})
    assert actions["a"] == "kept"
    assert actions["b"] == "created"
  end

  test "CREATE-9 duplicate members and --branch with --borrow exit 2" do
    {output, 2} = cli(["workspace", "new", "dup", "--own", "a", "--own", "a", "--json"])
    assert Jason.decode!(output)["error"]["code"] == "usage"

    {output, 2} =
      cli(["workspace", "new", "borrow-branch", "--borrow", "a", "--branch", "x", "--json"])

    assert Jason.decode!(output)["error"]["code"] == "usage"
  end

  test "adopts worktrees left behind before the marker was written", %{config: config} do
    {_, 0} = cli(["project", "new", "a", "--repo", "a", "--repo", "b"])
    work_dir = Path.join([config.projects_root, "a", "orphan"])
    File.mkdir_p!(work_dir)
    {:ok, repo_a} = Repos.get(config, "a")
    {:ok, repo_b} = Repos.get(config, "b")

    {:ok, _} =
      Worktree.add(repo_a.bare_path, Path.join(work_dir, "a"), "origin/main",
        branch: "feature/orphan"
      )

    {:ok, _} =
      Worktree.add(repo_b.bare_path, Path.join(work_dir, "b"), "origin/main",
        branch: "feature/orphan"
      )

    refute File.exists?(Path.join(work_dir, ".gitspace.json"))
    assert {:error, _} = Workspaces.get(config, "a@orphan")

    {output, 0} = cli(["workspace", "new", "orphan", "--own", "a", "--own", "b", "--json"])
    data = Jason.decode!(output)["data"]
    assert Enum.sort(Enum.map(data["members"], & &1["repo"])) == ["a", "b"]
    assert File.exists?(Path.join(work_dir, ".gitspace.json"))
    assert {:ok, workspace} = Workspaces.get(config, "a@orphan")
    assert length(workspace.members) == 2

    {reindex, 0} = cli(["doctor", "reindex", "--json"])
    assert Jason.decode!(reindex)["ok"]
    assert {:ok, _} = Workspaces.get(config, "a@orphan")
  end

  test "rejects an unmanaged non-empty workspace directory", %{config: config} do
    {_, 0} = cli(["project", "new", "a", "--repo", "a"])
    work_dir = Path.join([config.projects_root, "a", "stray"])
    File.mkdir_p!(Path.join(work_dir, "notes"))
    File.write!(Path.join([work_dir, "notes", "keep.txt"]), "keep\n")

    {output, 4} = cli(["workspace", "new", "stray", "--own", "a", "--json"])
    error = Jason.decode!(output)["error"]
    assert error["code"] == "conflict"
    assert "notes" in error["details"]["unexpected"]
    assert File.read!(Path.join([work_dir, "notes", "keep.txt"])) == "keep\n"
  end

  test "CREATE-10 a path conflict exits 4 and leaves the path untouched" do
    path = Path.join([data_root(), "work", "a", "conflict", "a"])
    File.mkdir_p!(path)
    File.write!(Path.join(path, "keep.txt"), "do not overwrite")

    {output, 4} = cli(["workspace", "new", "conflict", "--own", "a", "--json"])
    error = Jason.decode!(output)["error"]

    assert error["code"] == "conflict"
    assert File.read!(Path.join(path, "keep.txt")) == "do not overwrite"
  end

  test "co without a ref checks out the default branch and rejects --branch with --detach" do
    {output, 0} = cli(["co", "a", "--json"])
    data = Jason.decode!(output)["data"]

    assert data["workspace"] == "a@main"
    assert data["topic"] == "main"
    assert data["branch"] == "main"
    assert data["ref"] == nil

    {output, 2} = cli(["co", "a@main", "--branch", "x", "--detach", "--json"])
    assert Jason.decode!(output)["error"]["code"] == "usage"
  end

  test "co reports an unknown repository as not_found" do
    {output, 3} = cli(["co", "nope@main", "--json"])
    assert Jason.decode!(output)["error"]["code"] == "not_found"
  end

  test "CREATE-14 --fetch updates a warm mirror for a missing ref", %{source_a: source_a} do
    Git.run!(["branch", "later"], cd: source_a)

    {output, 3} = cli(["co", "a@later", "--json"])
    assert Jason.decode!(output)["error"]["code"] == "not_found"
    assert Jason.decode!(output)["error"]["hint"] =~ "fetch"

    {created, 0} = cli(["co", "a@later", "--fetch", "--json"])
    data = Jason.decode!(created)["data"]
    assert data["work"] == "a@later"
    assert data["branch"] == "later"
  end

  test "borrowed members keep their existing checkout" do
    {_output, 0} = cli(["co", "a@main"])

    {output, 0} = cli(["workspace", "new", "borrow", "--borrow", "a@main", "--json"])
    data = Jason.decode!(output)["data"]

    assert [member] = data["members"]
    assert member["ownership"] == "borrowed"
    assert member["path"] == Path.join([data_root(), "work", "a", "main", "a"])
    assert member["branch"] == "main"
  end

  test "co --as and workspace --as choose top-level member names" do
    {co, 0} = cli(["co", "a@main", "--as", "checkout", "--json"])
    co_data = Jason.decode!(co)["data"]
    assert co_data["name"] == "checkout"

    assert hd(co_data["members"])["path"] ==
             Path.join([data_root(), "work", "a", "main", "checkout"])

    {created, 0} =
      cli([
        "workspace",
        "new",
        "aliased",
        "--own",
        "b",
        "--as",
        "b=acme",
        "--json"
      ])

    data = Jason.decode!(created)["data"]
    assert [member] = data["members"]
    assert member["name"] == "acme"
    assert member["path"] == Path.join([data_root(), "work", "b", "aliased", "acme"])

    {path_output, 0} = cli(["path", "b@aliased:acme", "--json"])
    assert Jason.decode!(path_output)["data"]["path"] == member["path"]

    {output, 2} =
      cli(["workspace", "new", "bad-as", "--own", "a", "--as", "nope=acme", "--json"])

    assert Jason.decode!(output)["error"]["code"] == "usage"
  end

  test "co --as accepts repo=name for multi-member projects and rejects bare names" do
    {_, 0} = cli(["project", "new", "multi", "--repo", "a", "--repo", "b", "--json"])

    {multi, 0} =
      cli([
        "co",
        "multi@main",
        "--topic",
        "named",
        "--only",
        "a,b",
        "--as",
        "a=x",
        "--as",
        "b=y",
        "--json"
      ])

    multi_data = Jason.decode!(multi)["data"]
    assert Enum.sort(Enum.map(multi_data["members"], & &1["name"])) == ["x", "y"]

    {bare_multi, 2} =
      cli(["co", "multi@main", "--topic", "bare", "--only", "a,b", "--as", "one", "--json"])

    assert Jason.decode!(bare_multi)["error"]["code"] == "usage"

    {bad_selector, 2} =
      cli(["co", "a@main", "--topic", "bad", "--as", "nope=x", "--json"])

    assert Jason.decode!(bad_selector)["error"]["code"] == "usage"
  end

  test "co supports --dry-run and --description" do
    {dry, 0} =
      cli([
        "co",
        "a@main",
        "--topic",
        "planned",
        "--description",
        "planned work",
        "--dry-run",
        "--json"
      ])

    data = Jason.decode!(dry)["data"]
    assert data["dry_run"] == true
    assert data["description"] == "planned work"
    refute File.exists?(data["path"])
  end

  test "co --no-setup skips setup hooks" do
    {output, 0} = cli(["co", "a@main", "--topic", "skip-setup", "--no-setup", "--json"])
    data = Jason.decode!(output)["data"]

    assert data["setup"]["status"] == "skipped"
    assert data["setup"]["reason"] == "--no-setup"
  end

  test "co --topic names the workspace and derives the owned branch" do
    {output, 0} =
      cli(["co", "a@main", "--topic", "JENKINS-42", "--json"])

    data = Jason.decode!(output)["data"]
    assert data["work"] == "a@JENKINS-42"
    assert data["ref"] == "main"
    assert data["branch"] == "feature/JENKINS-42"
    assert hd(data["members"])["path"] == Path.join([data_root(), "work", "a", "JENKINS-42", "a"])

    {again, 0} =
      cli(["co", "a@main", "--topic", "JENKINS-42", "--json"])

    assert Jason.decode!(again)["data"]["reused"] == true

    {conflict, 2} =
      cli(["co", "a@main", "--topic", "JENKINS-42", "--only", "a", "--exclude", "a", "--json"])

    assert Jason.decode!(conflict)["error"]["code"] == "usage"
  end

  test "mutating commands wait on the data lock while reads still work", %{
    config: config
  } do
    {_, 0} = cli(["co", "a@main", "--topic", "locked", "--json"])
    lock_path = Path.join(config.data_dir, ".gitspace.lock")
    assert {:ok, lock} = Gitspace.Lock.acquire(lock_path, timeout: 100)

    previous = System.get_env("GITSPACE_LOCK_TIMEOUT")
    System.put_env("GITSPACE_LOCK_TIMEOUT", "50")

    try do
      {output, 5} = cli(["workspace", "label", "add", "a@locked", "blocked", "--json"])

      assert Jason.decode!(output)["error"]["message"] =~ "mutating"

      {list, 0} = cli(["workspace", "ls", "--json"])
      assert Jason.decode!(list)["ok"]
    after
      if previous,
        do: System.put_env("GITSPACE_LOCK_TIMEOUT", previous),
        else: System.delete_env("GITSPACE_LOCK_TIMEOUT")

      Gitspace.Lock.release(lock)
    end
  end

  test "refreshes and fetches multiple checkouts in parallel without losing results", %{
    config: config
  } do
    {_, 0} = cli(["project", "new", "multi", "--repo", "a", "--repo", "b", "--json"])
    {_, 0} = cli(["co", "multi@main", "--topic", "perf", "--json"])

    {_, _} =
      Gitspace.Repo.update_all(Gitspace.Index.Checkout, set: [last_status_at: nil])

    {output, 0} = cli(["ls", "--refresh", "--json"])
    checkouts = Jason.decode!(output)["data"]["checkouts"]
    assert length(checkouts) == 2
    assert Enum.all?(checkouts, &is_binary(&1["last_status_at"]))

    assert Enum.all?(Gitspace.Checkouts.list(config), &(&1.last_status_at != nil))

    {fetched, 0} = cli(["fetch", "multi@perf", "--json"])
    data = Jason.decode!(fetched)["data"]
    assert Enum.sort(data["fetched"]) == ["a", "b"]
    assert data["failed"] == []
  end

  test "workspace ls rejects removed active and torn-down flags" do
    {output, 2} = cli(["workspace", "ls", "--active", "--json"])
    assert Jason.decode!(output)["error"]["code"] == "usage"

    {output, 2} = cli(["workspace", "ls", "--torn-down", "--json"])
    assert Jason.decode!(output)["error"]["code"] == "usage"
  end

  test "workspace add rejects --from" do
    {_, 0} = cli(["workspace", "new", "a@base", "--own", "a", "--json"])

    {output, 2} =
      cli(["workspace", "add", "a@base", "--own", "a", "--from", "a@base", "--json"])

    assert Jason.decode!(output)["error"]["message"] == "--from only applies to workspace new"
  end

  test "workspace add rejects metadata flags that only apply to workspace new" do
    {_, 0} = cli(["workspace", "new", "a@meta", "--own", "a", "--json"])

    {{:label_code, 2}, label_error} =
      ExUnit.CaptureIO.with_io(:stderr, fn ->
        {:label_code,
         Gitspace.CLI.run(["workspace", "add", "a@meta", "--own", "b", "--label", "x"])}
      end)

    assert label_error =~ "--label only applies to workspace new"

    {{:description_code, 2}, description_error} =
      ExUnit.CaptureIO.with_io(:stderr, fn ->
        {:description_code,
         Gitspace.CLI.run([
           "workspace",
           "add",
           "a@meta",
           "--own",
           "b",
           "--description",
           "nope"
         ])}
      end)

    assert description_error =~ "--description only applies to workspace new"
  end

  test "workspace add only extends an existing workspace" do
    {output, 3} = cli(["workspace", "add", "a@alias", "--own", "a", "--json"])
    error = Jason.decode!(output)["error"]
    assert error["code"] == "not_found"
    assert error["hint"] =~ "workspace new"

    {_, 0} = cli(["workspace", "new", "a@alias", "--own", "a", "--json"])

    {output, 0} = cli(["workspace", "add", "a@alias", "--own", "b", "--json"])
    data = Jason.decode!(output)["data"]

    assert data["workspace"] == "a@alias"
    assert Enum.sort(Enum.map(data["members"], & &1["name"])) == ["a", "b"]
    assert Enum.all?(data["members"], &(&1["branch"] == "feature/alias"))

    {output, 2} = cli(["workspace", "add", "a@alias", "--json"])
    assert Jason.decode!(output)["error"]["code"] == "usage"
  end

  test "workspace new project@topic needs no --project or --branch" do
    {output, 0} =
      cli(["workspace", "new", "a@4711", "--own", "a@main", "--json"])

    data = Jason.decode!(output)["data"]
    assert data["workspace"] == "a@4711"
    assert data["project"] == "a"
    assert data["topic"] == "4711"

    assert [member] = data["members"]
    assert member["branch"] == "feature/4711"
    assert member["ref"] == "main"
    assert member["path"] == Path.join([data_root(), "work", "a", "4711", "a"])
  end

  test "a slashed topic needs no project flag when the project is inferred" do
    {output, 0} =
      cli(["workspace", "new", "4711/sub", "--own", "a@main", "--json"])

    data = Jason.decode!(output)["data"]
    assert data["workspace"] == "a@4711/sub"
    assert data["topic"] == "4711/sub"

    assert [member] = data["members"]
    assert member["branch"] == "feature/4711/sub"
    assert member["path"] == Path.join([data_root(), "work", "a", "4711-sub", "a"])
  end

  test "workspace new --as-is checks the ref out unchanged" do
    {output, 0} =
      cli(["workspace", "new", "a@plain", "--own", "a@main", "--as-is", "--json"])

    assert [member] = Jason.decode!(output)["data"]["members"]
    assert member["branch"] == "main"

    {output, 2} =
      cli([
        "workspace",
        "new",
        "a@plain2",
        "--own",
        "a@main",
        "--as-is",
        "--branch",
        "x",
        "--json"
      ])

    assert Jason.decode!(output)["error"]["code"] == "usage"
  end

  test "workspace new rejects --project and reserved '@'" do
    {output, 2} =
      cli(["workspace", "new", "a@4711", "--project", "a", "--own", "a", "--json"])

    assert Jason.decode!(output)["error"]["code"] == "usage"

    {output, 2} =
      cli(["workspace", "new", "a@b@c", "--own", "a", "--json"])

    assert Jason.decode!(output)["error"]["code"] == "usage"

    {output, 2} = cli(["project", "new", "a@b", "--json"])
    assert Jason.decode!(output)["error"]["code"] == "usage"
  end

  test "bare topic lookup is a suffix match, not a LIKE pattern" do
    {_output, 0} = cli(["co", "a@main", "--topic", "feature_x", "--json"])

    {output, 0} = cli(["workspace", "status", "feature_x", "--json"])
    assert Jason.decode!(output)["data"]["workspace"]["name"] == "a@feature_x"

    {output, 3} = cli(["workspace", "status", "featureX", "--json"])
    assert Jason.decode!(output)["error"]["code"] == "not_found"
  end

  test "co --new-branch is gone" do
    {output, 2} =
      cli(["co", "a@main", "--topic", "x", "--new-branch", "--json"])

    assert Jason.decode!(output)["error"]["code"] == "usage"
  end

  test "label add/rm/set/ls updates the marker and the index", %{config: config} do
    {_, 0} = cli(["co", "a@main", "--label", "one", "--json"])
    dir = Path.join([config.projects_root, "a", "main"])

    {output, 0} = cli(["workspace", "label", "add", "a@main", "two", "three", "--json"])
    assert Jason.decode!(output)["data"]["labels"] == ["one", "two", "three"]

    marker = Marker.read!(dir)
    assert marker["labels"] == ["one", "two", "three"]

    {output, 0} = cli(["workspace", "label", "rm", "a@main", "two", "--json"])
    assert Jason.decode!(output)["data"]["labels"] == ["one", "three"]

    {output, 0} = cli(["workspace", "label", "set", "a@main", "solo", "--json"])
    assert Jason.decode!(output)["data"]["labels"] == ["solo"]

    {output, 0} = cli(["workspace", "label", "set", "a@main", "--json"])
    assert Jason.decode!(output)["data"]["labels"] == []

    {output, 0} = cli(["workspace", "label", "ls", "a@main", "--json"])
    assert Jason.decode!(output)["data"]["labels"] == []
    assert Marker.read!(dir)["labels"] == []

    {_, 0} = cli(["workspace", "label", "set", "a@main", "solo", "--json"])

    {plain, 0} = cli(["workspace", "label", "ls", "a@main"])
    assert plain =~ "WORKSPACE"
    assert plain =~ "LABELS"
    assert plain =~ ~r/a@main\s+solo/

    {overview, 0} = cli(["workspace", "label", "ls", "a@main", "-v"])
    assert overview =~ "a@main\n"
    assert overview =~ ~r/  labels:\s+solo/
    refute overview =~ "description:"
    refute overview =~ "marker:"

    {complete, 0} = cli(["workspace", "label", "ls", "a@main", "-vv"])
    assert complete =~ "workspace:"
    assert complete =~ ~r/  labels:\s+solo/
    assert complete =~ "description:"
    assert complete =~ "marker:"
    assert complete =~ dir

    {output, 2} = cli(["workspace", "label", "add", "a@main", " ", "--json"])
    assert Jason.decode!(output)["error"]["code"] == "usage"
  end

  test "workspace edit changes and clears the description", %{config: config} do
    {_, 0} = cli(["co", "a@main", "--label", "keep", "--json"])
    dir = Path.join([config.projects_root, "a", "main"])

    {output, 0} = cli(["workspace", "edit", "a@main", "--description", "changed", "--json"])
    data = Jason.decode!(output)["data"]
    assert data["description"] == "changed"
    assert data["labels"] == ["keep"]
    assert Marker.read!(dir)["description"] == "changed"
    assert Marker.read!(dir)["labels"] == ["keep"]

    {output, 0} =
      cli(["workspace", "edit", "a@main", "--clear-description", "--json"])

    data = Jason.decode!(output)["data"]
    assert data["description"] == nil
    assert Marker.read!(dir)["description"] == nil
    assert Marker.read!(dir)["labels"] == ["keep"]

    {output, 2} =
      cli(["workspace", "edit", "a@main", "--description", "x", "--clear-description", "--json"])

    assert Jason.decode!(output)["error"]["code"] == "usage"
  end

  test "WS-1/2 workspace status reports three members and member addressing resolves", %{
    config: config
  } do
    source_c = Fixtures.source_repo!()
    {:ok, _repo_c} = Repos.add(config, Fixtures.repo_url(source_c), name: "c")

    {_output, 0} = cli(["co", "c@main"])

    {_output, 0} =
      cli([
        "workspace",
        "new",
        "three",
        "--own",
        "a",
        "--own",
        "b",
        "--borrow",
        "c@main"
      ])

    {output, 0} = cli(["workspace", "status", "three", "--json"])
    workspace = Jason.decode!(output)["data"]["workspace"]

    assert length(workspace["members"]) == 3
    assert workspace["owned"] == 2
    assert workspace["borrowed"] == 1

    Enum.each(workspace["members"], fn member ->
      assert is_binary(member["path"])
      assert is_binary(member["state"])
      assert Map.has_key?(member, "branch")
      assert Map.has_key?(member, "dirty")
      assert Map.has_key?(member, "ahead")
      assert Map.has_key?(member, "behind")
      assert Map.has_key?(member, "unpushed")
    end)

    {path_output, 0} = cli(["path", "three:c", "--json"])

    assert Jason.decode!(path_output)["data"]["path"] ==
             Path.join([data_root(), "work", "c", "main", "c"])
  end

  test "workspace ls reports active workspaces and affected repo counts as JSON" do
    {created, 0} =
      cli(["workspace", "new", "listed", "--own", "a", "--label", "x", "--json"])

    [member] = Jason.decode!(created)["data"]["members"]
    Fixtures.configure_user(member["path"])
    Fixtures.write(member["path"], "local.txt", "local\n")
    Fixtures.commit!(member["path"], "local work")
    Fixtures.write(member["path"], "local.txt", "changed\n")

    {_, 0} = cli(["ls", "--workspace", "a@listed", "--refresh"])

    {output, 0} = cli(["workspace", "ls", "--json"])
    decoded = Jason.decode!(output)
    refute Map.has_key?(decoded["data"], "color")

    assert [workspace] = decoded["data"]["workspaces"]
    assert workspace["name"] == "a@listed"
    assert workspace["labels"] == ["x"]
    assert workspace["members"] == 1
    assert workspace["dirty"] == 1
    assert workspace["ahead"] == 0
    assert workspace["behind"] == 0
    assert workspace["unpushed"] == 1
    assert workspace["branch_commits"] == 1

    {filtered, 0} = cli(["workspace", "ls", "--label", "nope", "--json"])
    assert Jason.decode!(filtered)["data"]["workspaces"] == []

    {projects, 0} = cli(["project", "ls", "--json"])
    project_data = Jason.decode!(projects)["data"]
    refute Map.has_key?(project_data, "color")
    project = Enum.find(project_data["projects"], &(&1["name"] == "a"))
    refute Map.has_key?(project, "dirty")
    refute Map.has_key?(project, "branch_commits")

    {repos, 0} = cli(["repo", "ls", "--json"])
    repo_data = Jason.decode!(repos)["data"]
    refute Map.has_key?(repo_data, "color")
    repo = Enum.find(repo_data["repositories"], &(&1["slug"] == "a"))
    assert repo["dirty"] == 1
    assert repo["branch_commits"] == 1
  end

  test "ls --summary has compact, -v and -vv views with affected-checkout counts" do
    {created, 0} =
      cli(["workspace", "new", "summary", "--own", "a", "--own", "b", "--json"])

    members = Jason.decode!(created)["data"]["members"]
    member_a = Enum.find(members, &(&1["repo"] == "a"))
    member_b = Enum.find(members, &(&1["repo"] == "b"))

    Fixtures.configure_user(member_a["path"])
    Fixtures.write(member_a["path"], "one.txt", "one\n")
    Fixtures.commit!(member_a["path"], "one")
    Fixtures.write(member_a["path"], "two.txt", "two\n")
    Fixtures.commit!(member_a["path"], "two")
    Fixtures.write(member_a["path"], "untracked-a.txt", "new\n")

    Fixtures.write(member_b["path"], "README.md", "changed\n")
    Fixtures.write(member_b["path"], "untracked-b.txt", "new\n")

    {plain, 0} = cli(["ls", "--summary", "--refresh"])
    assert plain =~ "WORKSPACE"
    assert plain =~ "MEMBERS"
    assert plain =~ "DIRTY"
    assert plain =~ "BEHIND"
    assert plain =~ "UNPUSHED"
    assert plain =~ "UNMERGED"
    refute plain =~ "AHEAD"
    refute plain =~ "SNOOZED"
    assert plain =~ ~r/a@summary\s+2\s+2\s+/

    {overview, 0} = cli(["ls", "--summary", "-v", "--refresh"])
    assert overview =~ "a@summary\n"
    assert overview =~ ~r/  members:\s+2 \(2 owned, 0 borrowed\)/
    assert overview =~ ~r/  changes:\s+dirty 2/
    assert overview =~ "unmerged 1"
    refute overview =~ "path:"
    refute overview =~ "description:"
    refute overview =~ "labels:"
    refute overview =~ "snoozed:"

    {complete, 0} = cli(["ls", "--summary", "-vv", "--refresh"])
    assert complete =~ "workspace:"
    assert complete =~ "project:"
    assert complete =~ "topic:"
    assert complete =~ "members:"
    assert complete =~ "owned:"
    assert complete =~ "borrowed:"
    assert complete =~ "stale:"
    assert complete =~ "stats hidden:"
    assert complete =~ "dirty:"
    assert complete =~ "untracked:"
    assert complete =~ "ahead:"
    assert complete =~ "behind:"
    assert complete =~ "unpushed:"
    assert complete =~ "unmerged:"
    assert complete =~ "snoozed:"
    refute complete =~ "path:"
    refute complete =~ "description:"
    refute complete =~ "labels:"
    refute complete =~ "labels"
    refute complete =~ "hash:"

    {json, 0} = cli(["ls", "--summary", "--refresh", "--json"])
    data = Jason.decode!(json)["data"]
    refute Map.has_key?(data, "verbose")
    refute Map.has_key?(data, "verbose_level")
    [summary] = data["workspaces"]
    assert summary["workspace"] == "a@summary"
    assert summary["members"] == 2
    assert summary["owned"] == 2
    assert summary["borrowed"] == 0
    assert summary["dirty"] == 2
    assert summary["untracked"] == 2
    assert summary["branch_commits"] == 1
    refute summary["stale"]
    refute summary["stats_hidden"]
  end

  test "trace and trace-git enable git tracing for list views" do
    {_, 0} = cli(["workspace", "new", "traced", "--own", "a", "--json"])

    for args <- [
          ["--trace-git", "workspace", "ls", "--refresh", "--json"],
          ["workspace", "ls", "--trace", "--refresh", "--json"]
        ] do
      {{code, stderr}, stdout} =
        ExUnit.CaptureIO.with_io(fn ->
          ExUnit.CaptureIO.with_io(:stderr, fn ->
            Gitspace.CLI.run(args)
          end)
        end)

      assert code == 0
      assert stderr =~ "$ ("
      assert stderr =~ "git"
      assert Jason.decode!(stdout)["ok"] == true
    end

    previous = System.get_env("GITSPACE_TRACE_GIT")
    System.put_env("GITSPACE_TRACE_GIT", "1")

    on_exit(fn ->
      if previous do
        System.put_env("GITSPACE_TRACE_GIT", previous)
      else
        System.delete_env("GITSPACE_TRACE_GIT")
      end
    end)

    {{code, stderr}, stdout} =
      ExUnit.CaptureIO.with_io(fn ->
        ExUnit.CaptureIO.with_io(:stderr, fn ->
          Gitspace.CLI.run(["workspace", "ls", "--refresh", "--json"])
        end)
      end)

    assert code == 0
    assert stderr =~ "$ ("
    assert Jason.decode!(stdout)["ok"] == true
  end

  test "workspace ls -v --refresh does not leak git verbose output" do
    {_, 0} = cli(["workspace", "new", "quiet", "--own", "a", "--json"])

    {{code, stderr}, _stdout} =
      ExUnit.CaptureIO.with_io(fn ->
        ExUnit.CaptureIO.with_io(:stderr, fn ->
          Gitspace.CLI.run(["workspace", "ls", "-v", "--refresh"])
        end)
      end)

    assert code == 0
    refute stderr =~ "git"
    refute stderr =~ "$ ("
  end

  test "workspace ls default table and -v/-vv blocks" do
    {created, 0} =
      cli([
        "workspace",
        "new",
        "view",
        "--own",
        "a",
        "--own",
        "b",
        "--label",
        "review",
        "--description",
        "move deploy",
        "--json"
      ])

    members = Jason.decode!(created)["data"]["members"]
    member_a = Enum.find(members, &(&1["repo"] == "a"))
    member_b = Enum.find(members, &(&1["repo"] == "b"))
    Fixtures.write(member_a["path"], "README.md", "changed\n")
    Fixtures.write(member_b["path"], "new.txt", "new\n")

    {refreshed, 0} = cli(["workspace", "ls", "--refresh", "--json"])
    refreshed_ws = Jason.decode!(refreshed)["data"]["workspaces"]
    assert refreshed_ws |> Enum.find(&(&1["name"] == "a@view")) |> Map.get("dirty") == 2

    {plain, 0} = cli(["workspace", "ls"])
    assert plain =~ "NAME"
    assert plain =~ "MEMBERS"
    assert plain =~ "DIRTY"
    assert plain =~ "BEHIND"
    assert plain =~ "UNPUSHED"
    assert plain =~ "UNMERGED"
    assert plain =~ "LABELS"
    refute plain =~ "OWNED"
    refute plain =~ "BORROWED"
    refute plain =~ "AHEAD"
    refute plain =~ "SNOOZED"
    refute plain =~ "DESCRIPTION"
    assert plain =~ ~r/a@view\s+2\s+2\s+/
    assert plain =~ "review"

    {overview, 0} = cli(["workspace", "ls", "-v"])
    assert overview =~ "a@view\n"
    assert overview =~ ~r/  path:\s+/
    assert overview =~ ~r/  description:\s+move deploy/
    assert overview =~ ~r/  members:\s+2 \(2 owned, 0 borrowed\)/
    assert overview =~ ~r/  labels:\s+review/
    assert overview =~ ~r/  changes:\s+dirty 2/
    refute overview =~ "member count:"
    refute overview =~ "feature/view"
    refute overview =~ "snoozed:"

    {short, 0} = cli(["workspace", "ls", "-v"])
    assert short =~ "a@view\n"
    assert short =~ "changes:"

    {complete, 0} = cli(["workspace", "ls", "-vv"])
    assert complete =~ "id:"
    assert complete =~ "name:"
    assert complete =~ "project:"
    assert complete =~ "topic:"
    assert complete =~ "path:"
    assert complete =~ "marker:"
    assert complete =~ "description:"
    assert complete =~ "labels:"
    assert complete =~ "member count:"
    assert complete =~ "dirty:"
    assert complete =~ "untracked:"
    assert complete =~ "ahead:"
    assert complete =~ "behind:"
    assert complete =~ "unpushed:"
    assert complete =~ "unmerged:"
    assert complete =~ "snoozed:"
    assert complete =~ "created:"
    assert complete =~ "members:"
    assert complete =~ ~r/    a\s+owned\s+feature\/view/
    assert complete =~ ~r/    b\s+owned\s+feature\/view/
    refute complete =~ member_a["path"]
    refute complete =~ member_b["path"]

    {json, 0} = cli(["workspace", "ls", "--json"])
    data = Jason.decode!(json)["data"]
    refute Map.has_key?(data, "verbose")
    refute Map.has_key?(data, "verbose_level")
    workspace = Enum.find(data["workspaces"], &(&1["name"] == "a@view"))
    assert workspace["dirty"] == 2
    assert workspace["untracked"] == 1
    assert workspace["project"] == "a"
    assert workspace["topic"] == "view"
    assert length(workspace["member_details"]) == 2

    json_a = Enum.find(workspace["member_details"], &(&1["name"] == "a"))
    assert json_a["ownership"] == "owned"
    assert json_a["branch"] == "feature/view"
    assert json_a["path"] == member_a["path"]
    # The repository's IDENTITY, not its local slug: a consumer that compares
    # two workspaces needs the value that survives an alias change. A
    # `file://` fixture normalizes to its path, so it only has to be a
    # non-empty string that is not the slug.
    assert is_binary(json_a["remote_key"])
    assert json_a["remote_key"] != ""
    assert json_a["remote_key"] != json_a["repo"]

    {repos, 0} = cli(["repo", "ls", "--refresh", "--json"])
    repositories = Jason.decode!(repos)["data"]["repositories"]
    repo_a = Enum.find(repositories, &(&1["slug"] == "a"))
    repo_b = Enum.find(repositories, &(&1["slug"] == "b"))
    assert repo_a["dirty"] == 1
    assert repo_b["dirty"] == 1
    assert repo_b["untracked"] == 1
  end

  test "workspace and repo ls mark stale and missing counts as unknown", %{
    config: config
  } do
    {_, 0} = cli(["workspace", "new", "checked", "--own", "a", "--json"])
    {_, 0} = cli(["ls", "--workspace", "a@checked", "--refresh"])

    old = DateTime.add(DateTime.utc_now(), -7200, :second)
    Gitspace.Repo.update_all(Gitspace.Index.Checkout, set: [last_status_at: old])

    {workspaces, 0} = cli(["workspace", "ls", "--json"])
    assert [workspace] = Jason.decode!(workspaces)["data"]["workspaces"]
    assert workspace["stale"] == true

    {repos, 0} = cli(["repo", "ls", "--json"])
    repo = Enum.find(Jason.decode!(repos)["data"]["repositories"], &(&1["slug"] == "a"))
    assert repo["stale"] == true

    {text, 0} = cli(["workspace", "ls"])
    row = Enum.find(String.split(text, "\n"), &String.starts_with?(&1, "a@checked"))
    assert row =~ "?"

    [checkout] = Gitspace.Checkouts.list(config) |> Enum.filter(&(&1.repository.slug == "a"))
    Gitspace.Checkouts.mark_missing(checkout, "missing")

    [missing] = Gitspace.Checkouts.list(config) |> Enum.filter(&(&1.repository.slug == "a"))
    assert missing.branch_commits == nil

    {workspaces, 0} = cli(["workspace", "ls", "--json"])
    assert [workspace] = Jason.decode!(workspaces)["data"]["workspaces"]
    assert workspace["stale"] == true

    {text, 0} = cli(["workspace", "ls"])
    row = Enum.find(String.split(text, "\n"), &String.starts_with?(&1, "a@checked"))
    assert row =~ "?"
  end

  test "project ls counts workspaces belonging to each project" do
    {_, 0} = cli(["project", "new", "alpha", "--repo", "a"])
    {_, 0} = cli(["project", "new", "beta", "--repo", "a"])
    {_, 0} = cli(["workspace", "new", "alpha@one", "--own", "a", "--json"])
    {_, 0} = cli(["workspace", "new", "beta@two", "--own", "a", "--json"])

    {projects, 0} = cli(["project", "ls", "--json"])
    projects = Jason.decode!(projects)["data"]["projects"]

    alpha = Enum.find(projects, &(&1["name"] == "alpha"))
    beta = Enum.find(projects, &(&1["name"] == "beta"))

    assert alpha["workspaces"] == 1
    refute Map.has_key?(alpha, "dirty")
    assert beta["workspaces"] == 1
    refute Map.has_key?(beta, "dirty")
  end

  test "workspace and repo ls refresh cached counts with --refresh" do
    {created, 0} =
      cli(["workspace", "new", "refreshed", "--own", "a", "--json"])

    [member] = Jason.decode!(created)["data"]["members"]
    {_, 0} = cli(["ls", "--workspace", "a@refreshed", "--refresh"])
    Fixtures.write(member["path"], "README.md", "changed\n")

    old = DateTime.add(DateTime.utc_now(), -7200, :second)

    reset = fn ->
      Gitspace.Repo.update_all(Gitspace.Index.Checkout,
        set: [last_status_at: old, dirty: 0, untracked: 0]
      )
    end

    reset.()

    {workspaces, 0} = cli(["workspace", "ls", "--json"])

    workspace =
      Enum.find(Jason.decode!(workspaces)["data"]["workspaces"], &(&1["name"] == "a@refreshed"))

    assert workspace["stale"] == true
    assert workspace["dirty"] == 0

    {workspaces, 0} = cli(["workspace", "ls", "--refresh", "--json"])

    workspace =
      Enum.find(Jason.decode!(workspaces)["data"]["workspaces"], &(&1["name"] == "a@refreshed"))

    refute workspace["stale"]
    assert workspace["dirty"] == 1

    reset.()

    {repos, 0} = cli(["repo", "ls", "--json"])
    repo = Enum.find(Jason.decode!(repos)["data"]["repositories"], &(&1["slug"] == "a"))
    assert repo["stale"] == true
    assert repo["dirty"] == 0

    {repos, 0} = cli(["repo", "ls", "--refresh", "--json"])
    repo = Enum.find(Jason.decode!(repos)["data"]["repositories"], &(&1["slug"] == "a"))
    refute repo["stale"]
    assert repo["dirty"] == 1

    reset.()
    {text, 0} = cli(["workspace", "ls", "--refresh"])
    refute text =~ "refreshing"
    assert text =~ "a@refreshed"
  end

  test "show --refresh updates cached branch and head fields" do
    {created, 0} = cli(["workspace", "new", "shown", "--own", "a", "--json"])
    [member] = Jason.decode!(created)["data"]["members"]
    {_, 0} = cli(["ls", "--workspace", "a@shown", "--refresh"])

    {before, 0} = cli(["show", "a@shown", "--json"])

    old_head =
      before
      |> Jason.decode!()
      |> get_in(["data", "workspace", "members"])
      |> hd()
      |> Map.fetch!("head_sha")

    Fixtures.configure_user(member["path"])
    Fixtures.write(member["path"], "next.txt", "next\n")
    Fixtures.commit!(member["path"], "next")

    {cached, 0} = cli(["show", "a@shown", "--json"])

    assert cached
           |> Jason.decode!()
           |> get_in(["data", "workspace", "members"])
           |> hd()
           |> Map.fetch!("head_sha") == old_head

    {fresh, 0} = cli(["show", "a@shown", "--refresh", "--json"])

    new_head =
      fresh
      |> Jason.decode!()
      |> get_in(["data", "workspace", "members"])
      |> hd()
      |> Map.fetch!("head_sha")

    refute new_head == old_head
  end

  test "workspace show omits live counters from JSON" do
    {_, 0} = cli(["workspace", "new", "shown", "--own", "a", "--json"])
    {_, 0} = cli(["ls", "--workspace", "a@shown", "--refresh"])

    {json, 0} = cli(["show", "a@shown", "--json"])
    workspace = Jason.decode!(json)["data"]["workspace"]

    for key <-
          ~w(dirty ahead behind unpushed untracked branch_commits missing at_risk stats_hidden) do
      refute Map.has_key?(workspace, key), "workspace show leaked #{key}"
    end

    [member] = workspace["members"]

    for key <- ~w(dirty ahead behind unpushed untracked branch_commits stale stats_hidden) do
      refute Map.has_key?(member, key), "workspace show member leaked #{key}"
    end
  end

  test "help covers co and workspace" do
    {top, 0} = cli(["--help"])
    assert top =~ "checkout <project>[@<ref>]"
    assert top =~ "workspace new|add|env|label|manifest|setup|destroy|ls|edit|snooze|unsnooze|rm"
    assert top =~ "doctor check|fix|reindex|debug|keep"

    {co, 0} = cli(["co", "--help"])
    assert co =~ "gitspace checkout <project>[@<ref>]"
    assert co =~ "--as-is"
    assert co =~ "MT4711"

    {workspace, 0} = cli(["workspace", "--help"])
    assert workspace =~ "gitspace workspace new [<project>@]<topic>"
    assert workspace =~ "gitspace workspace add <workspace>"
    assert workspace =~ "gitspace workspace label add|rm|set <workspace>"
    assert workspace =~ "gitspace workspace label ls <workspace> [--verbose|-v|-vv]"
    assert workspace =~ "gitspace workspace env edit|ls|path"
    assert workspace =~ "BORROWED MEMBERS"

    {help_co, 0} = cli(["help", "co"])
    assert help_co == co

    {new_help, 0} = cli(["workspace", "new", "--help"])
    assert new_help =~ "create a workspace with explicit members"
    assert new_help =~ "gitspace workspace new [<project>@]<topic>"
    refute new_help =~ "BORROWED MEMBERS"

    {new_help_path, 0} = cli(["help", "workspace", "new"])
    assert new_help_path == new_help

    {label_help, 0} = cli(["workspace", "label", "add", "--help"])
    assert label_help =~ "add labels"

    {help_workspace, 0} = cli(["help", "workspace"])
    assert help_workspace == workspace

    {_unknown, 2} = cli(["help", "nope"])
  end

  defp cli(args) do
    {code, output} = ExUnit.CaptureIO.with_io(fn -> Gitspace.CLI.run(args) end)
    {output, code}
  end

  defp data_root do
    config = Gitspace.Config.load!()
    Path.dirname(config.data_dir)
  end
end
