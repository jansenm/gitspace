defmodule Gitspace.CLITest do
  use Gitspace.IndexCase, async: false

  alias Gitspace.{Config, Fixtures, Git, Index, Marker, Projects, Repos, Workspaces}
  alias Gitspace.Git.Worktree
  alias Gitspace.Index.Repository

  setup %{config: config} do
    :ok = Config.save(config)
    System.delete_env("GITSPACE_DATA")
    System.delete_env("GITSPACE_PROJECTS_ROOT")
    previous = System.get_env("GITSPACE_CONFIG")
    System.put_env("GITSPACE_CONFIG", config.path)

    on_exit(fn ->
      if previous do
        System.put_env("GITSPACE_CONFIG", previous)
      else
        System.delete_env("GITSPACE_CONFIG")
      end
    end)

    source = Fixtures.source_repo!()
    {:ok, repo} = Repos.add(config, Fixtures.repo_url(source), name: "demo")

    {:ok, _project} = Projects.create(config, "demo", repo: ["demo"])
    path = Path.join([config.projects_root, "demo", "JENKINS-123", "demo"])
    File.mkdir_p!(Path.dirname(path))
    {:ok, _} = Worktree.add(repo.bare_path, path, "origin/main", branch: "feature_JENKINS-123")

    Marker.write!(Path.dirname(path), %{
      "schema_version" => 1,
      "workspace" => "demo@JENKINS-123",
      "project" => "demo",
      "topic" => "JENKINS-123",
      "description" => "move the deploy job",
      "labels" => ["jira-123"],
      "members" => [
        %{
          "repo" => "demo",
          "ownership" => "owned",
          "rel_path" => "demo",
          "branch" => "feature_JENKINS-123"
        }
      ]
    })

    {:ok, _summary} = Index.reindex(config)

    {:ok, repo: repo, path: path, source: source}
  end

  test "INV-8/MACH-1 workspace status is a JSON envelope", %{path: path} do
    {output, 0} = cli(["status", "JENKINS-123", "--json"])
    data = Jason.decode!(output)

    assert data["ok"] == true
    assert data["schema_version"] == 1
    assert data["data"]["workspace"]["name"] == "demo@JENKINS-123"
    assert data["data"]["workspace"]["labels"] == ["jira-123"]
    assert [member] = data["data"]["workspace"]["members"]
    assert member["path"] == path
    assert member["ownership"] == "owned"
  end

  test "INV-4/MACH-1 ls filters and path resolve", %{path: path, repo: repo} do
    {output, 0} = cli(["ls", "--repo", "demo", "--json"])
    data = Jason.decode!(output)
    assert [checkout] = data["data"]["checkouts"]
    assert checkout["repo"] == "demo"
    assert checkout["workspace"] == "demo@JENKINS-123"
    assert checkout["mirror"] == repo.bare_path
    assert checkout["hash"] == Path.basename(repo.bare_path, ".git")

    {path_output, 0} = cli(["path", "demo@JENKINS-123:demo", "--json"])
    assert Jason.decode!(path_output)["data"]["path"] == path
  end

  test "status resolves project/topic/member paths before repository aliases", %{
    config: config,
    path: path
  } do
    relative = Path.relative_to(path, config.projects_root)
    assert relative == "demo/JENKINS-123/demo"

    {output, 0} = cli(["status", relative, "--json"])
    data = Jason.decode!(output)["data"]

    assert data["checkout"]["path"] == path
    assert data["checkout"]["workspace"] == "demo@JENKINS-123"
    refute Map.has_key?(data, "repo")
  end

  test "show resolves the current directory and prints project, workspace and repo", %{
    path: path
  } do
    {text, 0} = File.cd!(path, fn -> cli(["show", "."]) end)
    assert text =~ "project:   demo"
    assert text =~ "workspace: demo@JENKINS-123"
    assert text =~ "repo:      demo"
    refute text =~ "dirty:"
    refute text =~ "ahead:"

    sub = Path.join(path, "sub/dir")
    File.mkdir_p!(sub)

    {sub_text, 0} = File.cd!(sub, fn -> cli(["show", "."]) end)
    assert sub_text =~ "workspace: demo@JENKINS-123"

    {json, 0} = File.cd!(path, fn -> cli(["show", ".", "--json"]) end)
    checkout = Jason.decode!(json)["data"]["checkout"]
    assert checkout["project"] == "demo"
    assert checkout["workspace"] == "demo@JENKINS-123"
    assert checkout["repo"] == "demo"
    refute Map.has_key?(checkout, "dirty")
    refute Map.has_key?(checkout, "branch_commits")
    refute Map.has_key?(checkout, "stats_hidden")
  end

  test "show has compact, -v and -vv views for workspaces and repos", %{
    path: path
  } do
    {plain, 0} = cli(["show", "demo@JENKINS-123"])
    assert plain =~ ~r/^demo@JENKINS-123$/m
    assert plain =~ ~r/^  project:\s+demo$/m
    assert plain =~ ~r/^  topic:\s+JENKINS-123$/m
    assert plain =~ ~r/^  path:\s+#{Regex.escape(Path.dirname(path))}$/m
    assert plain =~ ~r/^  description:\s+move the deploy job$/m
    assert plain =~ ~r/^  labels:\s+jira-123$/m
    refute plain =~ "MEMBER"
    refute plain =~ "marker:"

    {verbose, 0} = cli(["show", "demo@JENKINS-123", "-v"])
    assert verbose =~ ~r/^  project:\s+demo$/m
    assert verbose =~ "MEMBER"
    assert verbose =~ "OWN"
    assert verbose =~ "REPO"
    assert verbose =~ "BRANCH"
    assert verbose =~ "PATH"
    assert verbose =~ path
    refute verbose =~ "marker:"
    refute verbose =~ "hash:"

    {complete, 0} = cli(["show", "demo@JENKINS-123", "-vv"])
    assert complete =~ ~r/^  marker:\s+/m
    assert complete =~ ~r/^  created:\s+/m
    assert complete =~ ~r/^  updated:\s+/m
    assert complete =~ ~r/^  id:\s+/m
    assert complete =~ ~r/^  hash:\s+/m
    assert complete =~ ~r/^  mirror:\s+/m
    assert complete =~ ~r/^  remote:\s+/m

    {repo_plain, 0} = cli(["show", "repo:demo"])
    assert repo_plain =~ ~r/^demo · /m
    assert repo_plain =~ ~r/^  remote:\s+/m
    assert repo_plain =~ ~r/^  state:\s+managed$/m
    assert repo_plain =~ ~r/^  default branch:\s+main$/m
    refute repo_plain =~ "PATH"
    refute repo_plain =~ "remote key:"

    {repo_verbose, 0} = cli(["show", "repo:demo", "-v"])
    assert repo_verbose =~ "PATH"
    assert repo_verbose =~ "BRANCH"
    assert repo_verbose =~ "WORKSPACE"
    assert repo_verbose =~ "OWN"
    refute repo_verbose =~ "remote key:"

    {repo_complete, 0} = cli(["show", "repo:demo", "-vv"])
    assert repo_complete =~ ~r/^  id:\s+/m
    assert repo_complete =~ ~r/^  remote key:\s+/m
    assert repo_complete =~ ~r/^  alias source:\s+/m
    assert repo_complete =~ ~r/^  mirror:\s+/m
    assert repo_complete =~ ~r/^  hash:\s+/m
    assert repo_complete =~ ~r/^  branch:\s+feature_JENKINS-123$/m
    assert repo_complete =~ ~r/^  head:\s+[0-9a-f]{40}$/m
  end

  test "show checkout renders detached refs and has compact, -v and -vv views", %{
    path: path
  } do
    Git.run!(["checkout", "--detach"], cd: path)
    head = Git.run!(["rev-parse", "HEAD"], cd: path) |> String.trim()
    short = String.slice(head, 0, 7)

    {plain, 0} = File.cd!(path, fn -> cli(["show", ".", "--refresh"]) end)
    assert plain =~ ~r/^  project:\s+demo$/m
    assert plain =~ ~r/^  workspace:\s+demo@JENKINS-123$/m
    assert plain =~ ~r/^  repo:\s+demo$/m
    assert plain =~ ~r/^  branch:\s+\(detached #{short}\)$/m
    assert plain =~ ~r/^  head:\s+#{short}$/m
    refute plain =~ "source:"
    refute plain =~ "id:"

    {verbose, 0} = File.cd!(path, fn -> cli(["show", ".", "-v", "--refresh"]) end)
    assert verbose =~ ~r/^  ownership:\s+owned$/m
    assert verbose =~ ~r/^  source:\s+managed \(worktree\)$/m
    assert verbose =~ ~r/^  workspaces:\s+demo@JENKINS-123 \(owned\)$/m
    refute verbose =~ "created by:"
    refute verbose =~ "id:"

    {complete, 0} = File.cd!(path, fn -> cli(["show", ".", "-vv", "--refresh"]) end)
    assert complete =~ ~r/^  id:\s+/m
    assert complete =~ ~r/^  path:\s+#{Regex.escape(path)}$/m
    assert complete =~ ~r/^  head:\s+#{head}$/m
    assert complete =~ ~r/^  mirror:\s+/m
    assert complete =~ ~r/^  remote:\s+/m
    assert complete =~ ~r/^  created by:\s+-$/m
    assert complete =~ ~r/^  created:\s+/m
    assert complete =~ ~r/^  updated:\s+/m
    assert complete =~ ~r/^  workspaces:\s+demo@JENKINS-123 \(owned\)$/m
  end

  test "status resolves project/topic/member from the index when the topic directory is slugged",
       %{
         config: config
       } do
    # topic `feature/x` is stored in the slugged directory `feature-x`, so the
    # literal path `demo/feature/x/demo` does not exist.
    {_output, 0} = cli(["co", "demo@main", "--topic", "feature/x"])

    path = Path.join([config.projects_root, "demo", "feature-x", "demo"])
    assert File.dir?(path)
    refute File.exists?(Path.join(config.projects_root, "demo/feature/x/demo"))

    {output, 0} = cli(["status", "demo/feature/x/demo", "--json"])
    data = Jason.decode!(output)["data"]

    assert data["checkout"]["path"] == path
    assert data["checkout"]["workspace"] == "demo@feature/x"
    refute Map.has_key?(data, "repo")
  end

  test "status project/topic/typo reports the missing member instead of a repo listing" do
    {output, 3} = cli(["status", "demo/JENKINS-123/nope", "--json"])
    error = Jason.decode!(output)["error"]

    assert error["code"] == "not_found"
    assert error["message"] =~ "member not found"
  end

  test "a layout-shaped target never falls back to a repository listing", %{} do
    # The last segment is the repository slug, but `demo/nope/demo` is not a
    # workspace path; it must not silently become `status repo:demo`.
    {output, 3} = cli(["status", "demo/nope/demo", "--json"])
    error = Jason.decode!(output)["error"]

    assert error["code"] == "not_found"
    assert error["message"] =~ "no workspace or member"
    assert error["hint"] =~ "repo:"
  end

  test "status still reports every checkout for an explicit repository target", %{
    path: path
  } do
    {output, 0} = cli(["status", "repo:demo", "--json"])
    data = Jason.decode!(output)["data"]

    assert data["repo"] == "demo"
    assert [checkout] = data["checkouts"]
    assert checkout["path"] == path
  end

  test "ls filters project and topic through the indexed workspace membership" do
    {by_project, 0} = cli(["ls", "--project", "demo", "--json"])

    assert [%{"workspace" => "demo@JENKINS-123"}] =
             Jason.decode!(by_project)["data"]["checkouts"]

    {by_topic, 0} = cli(["ls", "--topic", "JENKINS-123", "--json"])

    assert [%{"workspace" => "demo@JENKINS-123"}] =
             Jason.decode!(by_topic)["data"]["checkouts"]

    {missing, 3} = cli(["ls", "--project", "nope", "--json"])
    error = Jason.decode!(missing)["error"]
    assert error["code"] == "not_found"
    assert error["message"] =~ "project not found"

    {topic_miss, 0} = cli(["ls", "--topic", "nope", "--json"])
    assert Jason.decode!(topic_miss)["data"]["checkouts"] == []
  end

  test "ls --refresh recomputes cached status without fetching", %{path: path} do
    Gitspace.Repo.update_all(Gitspace.Index.Checkout, set: [last_status_at: nil])
    File.write!(Path.join(path, "dirty.txt"), "x\n")

    {stale, 0} = cli(["ls", "--repo", "demo", "--json"])
    assert [before] = Jason.decode!(stale)["data"]["checkouts"]
    assert before["stale"]

    {fresh, 0} = cli(["ls", "--repo", "demo", "--refresh", "--json"])
    assert [refreshed] = Jason.decode!(fresh)["data"]["checkouts"]
    refute refreshed["stale"]
    assert refreshed["untracked"] == 1
  end

  test "ls keeps the members of a workspace together", %{config: config} do
    for name <- ["aa", "bb", "cc"] do
      source = Fixtures.source_repo!()
      {:ok, _} = Repos.add(config, Fixtures.repo_url(source), name: name)
    end

    {_, 0} = cli(["project", "new", "multi", "--repo", "aa", "--repo", "cc", "--json"])
    {_, 0} = cli(["co", "multi@main", "--topic", "one", "--json"])

    {:ok, orphan_repo} = Repos.get(config, "bb")
    orphan_path = Path.join([config.projects_root, "multi", "one", "bb"])

    {:ok, _} =
      Gitspace.Checkouts.ensure_missing(orphan_repo, orphan_path, %{
        state: "missing",
        last_status_at: DateTime.utc_now()
      })

    {output, 0} = cli(["ls", "--json"])
    rows = Jason.decode!(output)["data"]["checkouts"]

    rows =
      Enum.filter(rows, fn row ->
        row["project"] == "multi" or row["repo"] == "bb"
      end)

    assert Enum.map(rows, &(&1["member"] || &1["repo"])) == ["aa", "cc", "bb"]
  end

  test "gitspace --refresh recomputes every indexed checkout", %{config: config} do
    Gitspace.Repo.update_all(Gitspace.Index.Checkout, set: [last_status_at: nil])

    {output, 0} = cli(["--refresh", "--json"])
    assert Jason.decode!(output)["ok"]

    assert Enum.all?(Gitspace.Checkouts.list(config), & &1.last_status_at)
  end

  test "non-terminal output omits inline progress", %{config: _} do
    Gitspace.Repo.update_all(Gitspace.Index.Checkout, set: [last_status_at: nil])

    {refresh, 0} = cli(["--refresh"])
    refute refresh =~ "refreshing"

    {ls, 0} = cli(["ls", "--repo", "demo", "--refresh"])
    refute ls =~ "refreshing"

    {fix, 0} = cli(["doctor", "fix"])
    refute fix =~ "fixing"
  end

  test "ls is compact by default and -v/-vv show checkout details", %{
    repo: repo,
    path: path
  } do
    Fixtures.write(path, "README.md", "changed\n")
    Fixtures.write(path, "new.txt", "new\n")

    {plain, 0} = cli(["ls", "--refresh"])
    assert plain =~ "PROJECT"
    assert plain =~ "TOPIC"
    assert plain =~ "MEMBER"
    assert plain =~ "DIRTY"
    assert plain =~ "BEHIND"
    assert plain =~ "UNPUSHED"
    assert plain =~ "UNMERGED"
    assert plain =~ "AGE"
    refute plain =~ "AHEAD"
    refute plain =~ "SNOOZED"
    refute plain =~ "PATH"
    refute plain =~ "MIRROR"
    refute plain =~ "HASH"
    # Keep the compact table within 120 characters.
    assert plain |> String.split("\n", trim: true) |> Enum.all?(&(String.length(&1) <= 120))
    refute plain =~ "BRANCH"
    refute plain =~ "feature_JENKINS-123"
    assert plain =~ ~r/JENKINS-123\s+demo\s+2\s+/

    {verbose, 0} = cli(["ls", "--verbose"])
    assert verbose =~ "demo@JENKINS-123:demo"
    assert verbose =~ ~r/  path:\s+/
    assert verbose =~ ~r/  branch:\s+feature_JENKINS-123/
    assert verbose =~ ~r/  changes:\s+dirty 1 · untracked 1/
    assert verbose =~ ~r/  age:\s+/
    refute verbose =~ "HASH"
    refute verbose =~ "hash:"
    refute verbose =~ repo.bare_path
    refute verbose =~ "remote:"

    {short, 0} = cli(["ls", "-v"])
    assert short =~ "demo@JENKINS-123:demo"
    assert short =~ "changes:"

    {leading, 0} = cli(["-v", "ls"])
    assert leading =~ "demo@JENKINS-123:demo"
    assert leading =~ "changes:"

    {complete, 0} = cli(["ls", "-vv"])
    assert complete =~ "id:"
    assert complete =~ "project:"
    assert complete =~ "topic:"
    assert complete =~ "workspace:"
    assert complete =~ "member:"
    assert complete =~ "repo:"
    assert complete =~ "ownership:"
    assert complete =~ "head:"
    assert complete =~ "detached:"
    assert complete =~ "state:"
    assert complete =~ "source:"
    assert complete =~ "kind:"
    assert complete =~ "dirty:"
    assert complete =~ "untracked:"
    assert complete =~ "ahead:"
    assert complete =~ "behind:"
    assert complete =~ "unpushed:"
    assert complete =~ "unmerged:"
    assert complete =~ "snoozed:"
    assert complete =~ "operation:"
    assert complete =~ "risk:"
    assert complete =~ "remote:"
    assert complete =~ "hash:"
    assert complete =~ repo.bare_path
    assert complete =~ repo.remote_url
    assert complete =~ "last seen:"
    assert complete =~ "last status:"
  end

  test "MACH-2 unknown target is exit 3 with a stable code" do
    {output, 3} = cli(["status", "does-not-exist", "--json"])
    error = Jason.decode!(output)["error"]
    assert error["code"] == "not_found"
  end

  test "MACH-3 --json never prompts for confirmation" do
    {output, 6} = cli(["repo", "rm", "demo", "--json"])
    error = Jason.decode!(output)["error"]
    assert error["code"] == "confirmation_required"
  end

  test "ENV-2 setup refuses a sync-root checkout directory" do
    {output, 5} =
      cli([
        "setup",
        "--checkouts",
        "/data/mjansen/nextcloud/shared/work",
        "--json"
      ])

    error = Jason.decode!(output)["error"]
    assert error["code"] == "refused"
    assert error["message"] =~ "file-sync"
  end

  test "REC-1 reindex recovers a workspace after the index is deleted", %{config: config} do
    Repo.delete_all(Repository)
    assert [] = Repos.list(config)

    {output, 0} = cli(["doctor", "reindex", "--json"])
    data = Jason.decode!(output)["data"]["reindex"]
    assert data["discovered_repositories"] == 1
    assert data["workspaces"] == 1

    {status_output, 0} = cli(["status", "JENKINS-123", "--json"])
    workspace = Jason.decode!(status_output)["data"]["workspace"]
    assert workspace["name"] == "demo@JENKINS-123"
    assert workspace["labels"] == ["jira-123"]
  end

  test "scan has compact, -v and -vv views and complete JSON", %{path: path} do
    scan_root = Path.dirname(path)

    {plain, 0} = cli(["scan", scan_root])
    assert plain =~ "KIND"
    assert plain =~ "REPO"
    assert plain =~ "BRANCH"
    assert plain =~ "INDEXED"
    assert plain =~ "PATH"
    assert plain =~ ~r/worktree\s+\S+\s+feature_JENKINS-123\s+yes/m
    refute plain =~ "remote URL"

    {verbose, 0} = cli(["scan", scan_root, "-v"])
    assert verbose =~ ~r/^#{Regex.escape(path)}$/m
    assert verbose =~ ~r/^  kind:\s+worktree$/m
    assert verbose =~ ~r/^  repo:\s+\S+$/m
    assert verbose =~ ~r/^  branch:\s+feature_JENKINS-123$/m
    assert verbose =~ ~r/^  head:\s+[0-9a-f]+$/m
    assert verbose =~ ~r/^  indexed:\s+yes$/m
    refute verbose =~ "repo key:"
    refute verbose =~ "detached:"

    {complete, 0} = cli(["scan", scan_root, "-vv"])
    assert complete =~ ~r/^  path:\s+#{Regex.escape(path)}$/m
    assert complete =~ ~r/^  detached:\s+no$/m
    assert complete =~ ~r/^  remote URL:/m
    assert complete =~ ~r/^  repo key:\s+/m
    assert complete =~ ~r/^  repo slug:\s+\S+$/m
    assert complete =~ ~r/^  indexed repo:/m

    {json, 0} = cli(["scan", scan_root, "--json"])
    {verbose_json, 0} = cli(["scan", scan_root, "-v", "--json"])
    {complete_json, 0} = cli(["scan", scan_root, "-vv", "--json"])
    data = Jason.decode!(json)["data"]

    assert Enum.any?(
             data["entries"],
             &(&1["path"] == path and &1["branch"] == "feature_JENKINS-123")
           )

    assert data == Jason.decode!(verbose_json)["data"]
    assert data == Jason.decode!(complete_json)["data"]
    refute Map.has_key?(data, "verbose")

    {{code, stderr}, stdout} =
      ExUnit.CaptureIO.with_io(fn ->
        ExUnit.CaptureIO.with_io(:stderr, fn ->
          Gitspace.CLI.run(["scan", scan_root, "-v"])
        end)
      end)

    assert code == 0
    refute stderr =~ "git"
    refute stderr =~ "$ ("
    assert stdout =~ "kind:"
  end

  test "doctor check renders a CHECK/STATUS/DETAIL table with details" do
    {output, 0} = cli(["doctor", "check"])
    assert output =~ ~r/^CHECK\s+STATUS\s+DETAIL\s*$/m
    assert output =~ ~r/^git\s+ok\s+/m
    assert output =~ ~r/^index\s+ok\s+/m
    assert output =~ "ok"
    assert output =~ "warn"
    assert output =~ "fail"
  end

  test "doctor reports a clean environment as JSON" do
    {output, 0} = cli(["doctor", "--json"])
    data = Jason.decode!(output)["data"]

    assert data["summary"]["fail"] == 0
    assert Enum.any?(data["checks"], &(&1["name"] == "git" and &1["status"] == "ok"))
    assert Enum.any?(data["checks"], &(&1["name"] == "index" and &1["status"] == "ok"))
  end

  test "doctor does not fail for an unused project without a directory", %{config: config} do
    {_, 0} = cli(["project", "new", "idle", "--repo", "demo", "--json"])
    {:ok, project} = Projects.get(config, "idle")
    File.rm_rf!(project.path)

    {output, 0} = cli(["doctor", "--json"])
    data = Jason.decode!(output)["data"]

    assert check(data, "paths")["status"] == "ok"
    assert check(data, "workspaces")["status"] == "ok"
    assert data["summary"]["fail"] == 0
  end

  test "doctor warns when an active project directory is missing", %{config: config} do
    File.rm_rf!(Path.join(config.projects_root, "demo"))

    {output, 0} = cli(["doctor", "--json"])
    data = Jason.decode!(output)["data"]

    workspaces = check(data, "workspaces")
    assert workspaces["status"] == "warn"
    assert workspaces["detail"] =~ "missing project path"
    assert data["summary"]["fail"] == 0
  end

  defp check(data, name), do: Enum.find(data["checks"], &(&1["name"] == name))

  test "log reports outgoing and incoming commits", %{
    config: config,
    path: path,
    repo: repo,
    source: source
  } do
    Fixtures.configure_user(path)
    Fixtures.write(path, "outgoing.txt", "out\n")
    Fixtures.commit!(path, "outgoing work")

    {output, 0} = cli(["log", "demo@JENKINS-123:demo", "--json"])
    data = Jason.decode!(output)["data"]

    assert data["limit"] == 10
    assert data["directions"] == ["outgoing", "incoming"]
    assert [entry] = data["entries"]
    assert entry["handle"] == "demo@JENKINS-123:demo"
    assert entry["upstream"] == "origin/main"
    assert entry["outgoing"]["total"] == 1
    assert [commit] = entry["outgoing"]["commits"]
    assert commit["subject"] == "outgoing work"
    assert entry["incoming"]["total"] == 0

    {branch, 0} = cli(["log", "demo@JENKINS-123:demo", "--branch-commits", "--json"])
    branch_data = Jason.decode!(branch)["data"]
    assert branch_data["directions"] == ["branch_commits"]
    [branch_entry] = branch_data["entries"]
    assert branch_entry["branch_commits"]["base"] == "origin/main"
    assert branch_entry["branch_commits"]["total"] == 1
    assert [%{"subject" => "outgoing work"}] = branch_entry["branch_commits"]["commits"]

    {alias_output, 0} = cli(["log", "demo@JENKINS-123:demo", "--branch", "--json"])
    assert Jason.decode!(alias_output)["data"]["directions"] == ["branch_commits"]

    {both, 0} = cli(["log", "demo@JENKINS-123:demo", "--branch-commits", "--both", "--json"])
    assert Jason.decode!(both)["data"]["directions"] == ["branch_commits", "outgoing", "incoming"]

    {both_only, 0} = cli(["log", "demo@JENKINS-123:demo", "--both", "--json"])
    assert Jason.decode!(both_only)["data"]["directions"] == ["outgoing", "incoming"]

    {branch_text, 0} = cli(["log", "demo@JENKINS-123:demo", "--branch"])
    assert branch_text =~ "branch commits 1"
    assert branch_text =~ "outgoing work"
    refute branch_text =~ "incoming"

    Fixtures.write(source, "upstream.txt", "up\n")
    Fixtures.commit!(source, "upstream work")
    Gitspace.Git.Mirror.fetch!(repo.bare_path)

    {incoming, 0} = cli(["log", "demo@JENKINS-123:demo", "--json"])
    entry = Jason.decode!(incoming)["data"]["entries"] |> hd()

    assert entry["incoming"]["total"] == 1
    assert [%{"subject" => "upstream work"}] = entry["incoming"]["commits"]
    assert entry["outgoing"]["total"] == 1

    :ok = Config.save(%{config | log_max_commits: 1})
    {limited, 0} = cli(["log", "demo@JENKINS-123:demo", "--json"])
    limited_data = Jason.decode!(limited)["data"]

    assert limited_data["limit"] == 1
    assert hd(limited_data["entries"])["incoming"]["truncated"] == false

    {all, 0} = cli(["log", "demo@JENKINS-123:demo", "--all", "--json"])
    assert Jason.decode!(all)["data"]["limit"] == nil

    {fetched, 0} = cli(["log", "demo@JENKINS-123:demo", "--fetch", "--json"])
    assert Jason.decode!(fetched)["ok"]

    {conflict, 2} = cli(["log", "demo@JENKINS-123:demo", "--limit", "1", "--all", "--json"])
    assert Jason.decode!(conflict)["error"]["code"] == "usage"

    {text, 0} = cli(["log", "demo@JENKINS-123:demo"])
    assert text =~ "outgoing work"
    assert text =~ "upstream work"
  end

  test "log can target a repository and rejects projects", %{} do
    {output, 0} = cli(["log", "repo:demo", "--json"])
    assert [entry] = Jason.decode!(output)["data"]["entries"]
    assert entry["repo"] == "demo"

    {output, 2} = cli(["log", "demo", "--json"])
    assert Jason.decode!(output)["error"]["code"] == "usage"

    {output, 2} = cli(["log", "repo:demo", "--limit", "0", "--json"])
    assert Jason.decode!(output)["error"]["code"] == "usage"
  end

  test "status --long lists files and --diff shows the capped patch", %{path: path} do
    File.write!(Path.join(path, "README.md"), "# changed\n")
    File.write!(Path.join(path, "untracked.txt"), "new\n")

    {output, 0} = cli(["status", "demo@JENKINS-123:demo", "--long", "--json"])
    changes = Jason.decode!(output)["data"]["changes"]

    assert Enum.any?(changes, &(&1["path"] == "README.md" and &1["status"] == ".M"))
    assert Enum.any?(changes, &(&1["path"] == "untracked.txt" and &1["status"] == "??"))

    {diff, 0} = cli(["status", "demo@JENKINS-123:demo", "-v", "--json"])
    patch = Jason.decode!(diff)["data"]["diff"]

    assert patch["unstaged"] =~ "README.md"
    assert patch["unstaged"] =~ "+# changed"
    assert patch["truncated"] == false

    {truncated, 0} =
      cli(["status", "demo@JENKINS-123:demo", "-v", "--diff-lines", "1", "--json"])

    capped = Jason.decode!(truncated)["data"]["diff"]
    assert capped["truncated"] == true
    assert capped["unstaged"] =~ "truncated"

    {text, 0} = cli(["status", "demo@JENKINS-123:demo", "-l"])
    assert text =~ "files:"
    assert text =~ "README.md"
    assert text =~ "untracked.txt"
  end

  test "ls and status show the commit of a detached checkout", %{path: path} do
    Git.run!(["checkout", "--detach"], cd: path)
    head = Git.run!(["rev-parse", "HEAD"], cd: path) |> String.trim()
    short = String.slice(head, 0, 7)

    {output, 0} = cli(["ls", "--workspace", "demo@JENKINS-123", "--all", "--refresh", "--json"])
    [row] = Jason.decode!(output)["data"]["checkouts"]
    assert row["detached"]
    assert row["head_sha"] == head

    {text, 0} = cli(["ls", "--workspace", "demo@JENKINS-123", "-v"])
    assert text =~ "branch:"
    assert text =~ "(detached #{short})"

    {status, 0} = cli(["status", "demo@JENKINS-123", "--refresh"])
    assert status =~ "(detached #{short})"
  end

  test "status uses a shared live checkout table across workspace, project and repo targets", %{
    path: path
  } do
    File.write!(Path.join(path, "README.md"), "# changed\n")
    File.write!(Path.join(path, "untracked.txt"), "new\n")

    for target <- ["demo@JENKINS-123", "project:demo", "repo:demo"] do
      {text, 0} = cli(["status", target, "--refresh"])
      assert text =~ "CHECKOUT"
      assert text =~ "OWN"
      assert text =~ "REF"
      assert text =~ "DIRTY"
      assert text =~ "AHEAD"
      assert text =~ "BEHIND"
      assert text =~ "UNPUSHED"
      assert text =~ "UNMERGED"
      assert text =~ "SNOOZED"
      assert text =~ "STATE"
    end

    {workspace, 0} = cli(["status", "demo@JENKINS-123", "--refresh"])
    assert workspace =~ ~r/^demo@JENKINS-123$/m
    assert workspace =~ ~r/^  project:\s+demo$/m
    assert workspace =~ ~r/^  topic:\s+JENKINS-123$/m
    assert workspace =~ ~r/^  members:\s+1 \(1 owned, 0 borrowed\)$/m
    assert workspace =~ ~r/^  description:\s+move the deploy job$/m
    assert workspace =~ ~r/^  labels:\s+jira-123$/m
    assert workspace =~ ~r/^  totals:.*dirty/m
    assert workspace =~ ~r/^demo@JENKINS-123:demo\s+owned\s+feature_JENKINS-123\s+2\s+-/m

    {checkout, 0} = cli(["status", "demo@JENKINS-123:demo", "--refresh"])
    assert checkout =~ ~r/^demo · /m
    assert checkout =~ ~r/^  project:\s+demo$/m
    assert checkout =~ ~r/^  workspace:\s+demo@JENKINS-123$/m
    assert checkout =~ ~r/^  repo:\s+demo$/m
    assert checkout =~ ~r/^  branch:\s+feature_JENKINS-123$/m
    assert checkout =~ ~r/^  state:\s+/m
    assert checkout =~ ~r/^  source:\s+managed \(worktree\)$/m
    assert checkout =~ ~r/^  dirty:\s+1$/m
    assert checkout =~ ~r/^  untracked:\s+1$/m
    assert checkout =~ ~r/^  ahead:\s+-$/m
    assert checkout =~ ~r/^  unpushed:\s+-$/m
    assert checkout =~ ~r/^  age:\s+/m
  end

  test "ls reports unmerged branch commits and a workspace summary", %{path: path} do
    Fixtures.configure_user(path)
    Fixtures.write(path, "unmerged.txt", "local\n")
    Fixtures.commit!(path, "unmerged work")

    {ls, 0} = cli(["ls", "--workspace", "demo@JENKINS-123", "--refresh", "--json"])
    [row] = Jason.decode!(ls)["data"]["checkouts"]
    assert row["branch_commits"] == 1

    {summary, 0} = cli(["ls", "--summary", "--refresh", "--json"])
    [workspace] = Jason.decode!(summary)["data"]["workspaces"]
    assert workspace["workspace"] == "demo@JENKINS-123"
    assert workspace["members"] == 1
    assert workspace["branch_commits"] == 1

    {status, 0} = cli(["status", "demo@JENKINS-123", "--refresh", "--json"])
    workspace = Jason.decode!(status)["data"]["workspace"]
    assert workspace["branch_commits"] == 1
  end

  test "status --long covers every checkout of a workspace, project or repo", %{path: path} do
    File.write!(Path.join(path, "README.md"), "# changed\n")
    File.write!(Path.join(path, "untracked.txt"), "new\n")

    {workspace, 0} = cli(["status", "demo@JENKINS-123", "--long", "--json"])
    [member] = Jason.decode!(workspace)["data"]["workspace"]["members"]
    assert Enum.any?(member["changes"], &(&1["path"] == "README.md"))
    assert Enum.any?(member["changes"], &(&1["path"] == "untracked.txt"))

    {project, 0} = cli(["status", "project:demo", "--long", "--json"])
    [checkout] = Jason.decode!(project)["data"]["checkouts"]
    assert Enum.any?(checkout["changes"], &(&1["path"] == "README.md"))

    {repo, 0} = cli(["status", "repo:demo", "--long", "--json"])
    [checkout] = Jason.decode!(repo)["data"]["checkouts"]
    assert Enum.any?(checkout["changes"], &(&1["path"] == "untracked.txt"))

    {text, 0} = cli(["status", "demo@JENKINS-123", "-l"])
    assert text =~ "demo@JENKINS-123:demo"
    assert text =~ "README.md"
    assert text =~ "untracked.txt"

    {output, 2} = cli(["status", "--long", "--json"])
    assert Jason.decode!(output)["error"]["code"] == "usage"
  end

  test "a snoozed workspace leaves the inbox and can be included", %{
    config: config,
    path: path
  } do
    Fixtures.write(path, "dirty.txt", "x\n")
    {_, 0} = cli(["status", "demo@JENKINS-123", "--refresh", "--json"])

    {before, 0} = cli(["--json"])
    assert Enum.any?(Jason.decode!(before)["data"]["needs"], &(&1["name"] == "demo@JENKINS-123"))

    {snoozed, 0} =
      cli([
        "workspace",
        "snooze",
        "demo@JENKINS-123",
        "--for",
        "1h",
        "--reason",
        "waiting",
        "--json"
      ])

    data = Jason.decode!(snoozed)["data"]
    assert data["workspace"] == "demo@JENKINS-123"
    assert is_binary(data["snoozed_until"])

    {after_snooze, 0} = cli(["--json"])
    inbox = Jason.decode!(after_snooze)["data"]
    refute Enum.any?(inbox["needs"], &(&1["name"] == "demo@JENKINS-123"))
    assert inbox["counts"]["snoozed"] == 1

    {included, 0} = cli(["--include-snoozed"])
    assert included =~ "SNOOZED"
    assert included =~ "waiting"

    {default_list, 0} = cli(["workspace", "ls", "--json"])
    assert Jason.decode!(default_list)["data"]["workspaces"] == []

    {all_list, 0} = cli(["workspace", "ls", "--all", "--json"])
    assert [%{"name" => "demo@JENKINS-123"}] = Jason.decode!(all_list)["data"]["workspaces"]

    {snoozed_list, 0} = cli(["workspace", "ls", "--snoozed", "--json"])
    assert [%{"name" => "demo@JENKINS-123"}] = Jason.decode!(snoozed_list)["data"]["workspaces"]

    {default_ls, 0} = cli(["ls", "--json"])
    assert Jason.decode!(default_ls)["data"]["checkouts"] == []

    {all_ls, 0} = cli(["ls", "--all", "--json"])
    [checkout] = Jason.decode!(all_ls)["data"]["checkouts"]
    assert checkout["snoozed"]

    {snoozed_ls, 0} = cli(["ls", "--snoozed", "--json"])
    [checkout] = Jason.decode!(snoozed_ls)["data"]["checkouts"]
    assert checkout["snoozed"]

    {:ok, _} = Index.reindex(config)
    {:ok, workspace} = Workspaces.get(config, "demo@JENKINS-123")
    assert workspace.snoozed_until

    {_, 0} = cli(["workspace", "unsnooze", "demo@JENKINS-123", "--json"])
    {after_unsnooze, 0} = cli(["--json"])

    assert Enum.any?(
             Jason.decode!(after_unsnooze)["data"]["needs"],
             &(&1["name"] == "demo@JENKINS-123")
           )
  end

  test "workspace snooze accepts --until and rejects a past date", %{config: config} do
    {_, 0} =
      cli([
        "workspace",
        "snooze",
        "demo@JENKINS-123",
        "--until",
        "2999-01-01",
        "--reason",
        "later",
        "--json"
      ])

    {:ok, workspace} = Workspaces.get(config, "demo@JENKINS-123")
    assert workspace.snoozed_until

    {output, 2} =
      cli([
        "workspace",
        "snooze",
        "demo@JENKINS-123",
        "--until",
        "2000-01-01",
        "--json"
      ])

    assert Jason.decode!(output)["error"]["code"] == "usage"
  end

  test "snoozed statistics stay hidden until refreshed", %{config: config, path: path} do
    Fixtures.write(path, "dirty.txt", "x\n")
    {_, 0} = cli(["workspace", "snooze", "demo@JENKINS-123", "--for", "1h", "--json"])

    checkout = Gitspace.Checkouts.list(config) |> hd()
    old = DateTime.add(DateTime.utc_now(), -7_200, :second)
    Gitspace.Repo.update!(Ecto.Changeset.change(checkout, last_status_at: old))

    {hidden, 0} = cli(["ls", "--workspace", "demo@JENKINS-123", "--all", "--json"])
    row = hidden |> Jason.decode!() |> get_in(["data", "checkouts"]) |> hd()

    assert row["snoozed"]
    assert row["stats_hidden"]
    assert is_nil(row["dirty"])
    assert is_nil(row["untracked"])

    {refreshed, 0} =
      cli(["ls", "--workspace", "demo@JENKINS-123", "--all", "--refresh", "--json"])

    row = refreshed |> Jason.decode!() |> get_in(["data", "checkouts"]) |> hd()

    assert row["snoozed"]
    refute row["stats_hidden"]
    assert row["untracked"] == 1
  end

  test "rebase skips snoozed workspaces unless included", %{path: path} do
    {_, 0} = cli(["workspace", "snooze", "demo@JENKINS-123", "--for", "1h", "--json"])

    {output, 3} = cli(["rebase", "--all", "--json"])
    assert Jason.decode!(output)["error"]["code"] == "not_found"

    {included, 0} = cli(["rebase", "--all", "--include-snoozed", "--json"])
    [entry] = Jason.decode!(included)["data"]["entries"]
    assert entry["path"] == path

    {leading, 0} = cli(["--include-snoozed", "rebase", "--all", "--json"])
    [leading_entry] = Jason.decode!(leading)["data"]["entries"]
    assert leading_entry["path"] == path

    {explicit, 0} = cli(["rebase", "demo@JENKINS-123:demo", "--json"])
    assert is_list(Jason.decode!(explicit)["data"]["entries"])
  end

  test "repo fetch exposes prune, tags and force options" do
    {default, 0} = cli(["repo", "fetch", "demo", "--json"])
    data = Jason.decode!(default)["data"]

    assert data["prune"] == true
    assert is_nil(data["tags"])
    refute data["force"]

    {overridden, 0} =
      cli(["repo", "fetch", "demo", "--no-prune", "--tags", "--force", "--json"])

    data = Jason.decode!(overridden)["data"]
    refute data["prune"]
    assert data["tags"]
    assert data["force"]

    {_, 0} = cli(["config", "set", "fetch.prune", "false", "--json"])
    {configured, 0} = cli(["repo", "fetch", "demo", "--json"])
    refute Jason.decode!(configured)["data"]["prune"]

    {no_tags, 0} = cli(["repo", "fetch", "demo", "--no-tags", "--json"])
    refute Jason.decode!(no_tags)["data"]["tags"]
  end

  test "push publishes the checked-out branch", %{path: path, source: source} do
    Fixtures.configure_user(path)
    Fixtures.write(path, "push.txt", "push\n")
    Fixtures.commit!(path, "push work")

    {output, 0} = cli(["push", "demo@JENKINS-123:demo", "--json"])
    data = Jason.decode!(output)["data"]

    assert data["dry_run"] == false
    assert [entry] = data["entries"]
    assert entry["status"] == "pushed"
    assert entry["remote"] == "origin"
    assert entry["upstream"] == "origin/feature_JENKINS-123"
    assert entry["commits"] == 1

    ref =
      Gitspace.Git.run!(["rev-parse", "--verify", "refs/heads/feature_JENKINS-123"], cd: source)

    assert String.trim(ref) != ""

    {again, 0} = cli(["push", "demo@JENKINS-123:demo", "--json"])
    assert hd(Jason.decode!(again)["data"]["entries"])["status"] == "up_to_date"

    {workspace, 0} = cli(["push", "demo@JENKINS-123", "--json"])
    assert [entry] = Jason.decode!(workspace)["data"]["entries"]
    assert entry["handle"] == "demo@JENKINS-123:demo"

    {by_repo, 0} = cli(["push", "repo:demo", "--json"])
    assert [entry] = Jason.decode!(by_repo)["data"]["entries"]
    assert entry["handle"] == "demo"
  end

  test "push accepts multiple targets and deduplicates checkouts", %{path: path} do
    {_, 0} = cli(["co", "demo@main", "--topic", "other", "--json"])

    {output, 0} =
      cli(["push", "demo@JENKINS-123:demo", "demo@other:demo", "--json"])

    data = Jason.decode!(output)["data"]

    assert data["targets"] == ["demo@JENKINS-123:demo", "demo@other:demo"]
    refute Map.has_key?(data, "target")
    assert length(data["entries"]) == 2
    assert Enum.all?(data["entries"], &(&1["status"] in ["pushed", "up_to_date"]))

    {deduplicated, 0} =
      cli(["push", "demo@JENKINS-123", "demo@JENKINS-123:demo", "--json"])

    data = Jason.decode!(deduplicated)["data"]
    assert length(data["entries"]) == 1
    assert data["entries"] |> hd() |> Map.get("path") == path
  end

  test "push expands project targets" do
    {_, 0} = cli(["project", "new", "webapp", "--repo", "demo", "--json"])
    {_, 0} = cli(["co", "webapp@main", "--topic", "dev", "--json"])

    {output, 0} = cli(["push", "project:webapp", "--json"])
    data = Jason.decode!(output)["data"]

    assert data["targets"] == ["project:webapp"]
    assert [entry] = data["entries"]
    assert entry["handle"] == "webapp@dev:demo"
    assert entry["status"] in ["pushed", "up_to_date"]
  end

  test "push requires at least one target" do
    {output, 2} = cli(["push", "--json"])
    assert Jason.decode!(output)["error"]["code"] == "usage"
  end

  test "push refreshes cached risk even when the branch is up to date", %{path: path} do
    Fixtures.configure_user(path)

    Fixtures.write(path, "cache.txt", "first\n")
    Fixtures.commit!(path, "first")
    {_, 0} = cli(["push", "demo@JENKINS-123:demo", "--json"])

    Fixtures.write(path, "cache.txt", "second\n")
    Fixtures.commit!(path, "second")
    {_, 0} = cli(["status", "demo@JENKINS-123:demo", "--refresh", "--json"])

    {before, 0} = cli(["--json"])
    assert Enum.any?(Jason.decode!(before)["data"]["needs"], &(&1["name"] == "demo@JENKINS-123"))

    Git.run!(["push"], cd: path)

    {up_to_date, 0} = cli(["push", "demo@JENKINS-123:demo", "--json"])
    assert hd(Jason.decode!(up_to_date)["data"]["entries"])["status"] == "up_to_date"

    {after_push, 0} = cli(["--json"])

    refute Enum.any?(
             Jason.decode!(after_push)["data"]["needs"],
             &(&1["name"] == "demo@JENKINS-123")
           )
  end

  test "push dry-run does not update the remote", %{path: path, source: source} do
    Fixtures.configure_user(path)
    Fixtures.write(path, "first.txt", "1\n")
    Fixtures.commit!(path, "first")
    {_, 0} = cli(["push", "demo@JENKINS-123:demo", "--json"])
    before = Gitspace.Git.run!(["rev-parse", "refs/heads/feature_JENKINS-123"], cd: source)

    Fixtures.write(path, "second.txt", "2\n")
    Fixtures.commit!(path, "second")

    {output, 0} = cli(["push", "demo@JENKINS-123:demo", "--dry-run", "--json"])
    entry = Jason.decode!(output)["data"]["entries"] |> hd()

    assert entry["status"] == "would_push"
    assert entry["commits"] == 1

    after_push = Gitspace.Git.run!(["rev-parse", "refs/heads/feature_JENKINS-123"], cd: source)
    assert String.trim(after_push) == String.trim(before)
  end

  test "push force flags are explicit and exclusive", %{path: path, source: source} do
    Fixtures.configure_user(path)
    Fixtures.write(path, "first.txt", "1\n")
    Fixtures.commit!(path, "first")

    {output, 2} =
      cli(["push", "demo@JENKINS-123:demo", "--force", "--force-with-lease", "--json"])

    assert Jason.decode!(output)["error"]["code"] == "usage"

    {output, 0} = cli(["push", "demo@JENKINS-123:demo", "--force-with-lease", "--json"])
    entry = Jason.decode!(output)["data"]["entries"] |> hd()
    assert entry["status"] == "pushed"
    assert entry["force"] == "force_with_lease"

    Gitspace.Git.run!(["commit", "--amend", "-m", "rewritten"], cd: path)

    {output, 0} = cli(["push", "demo@JENKINS-123:demo", "--force", "--json"])
    entry = Jason.decode!(output)["data"]["entries"] |> hd()
    assert entry["status"] == "pushed"
    assert entry["force"] == "force"

    remote =
      Gitspace.Git.run!(["rev-parse", "refs/heads/feature_JENKINS-123"], cd: source)
      |> String.trim()

    local = Gitspace.Git.run!(["rev-parse", "HEAD"], cd: path) |> String.trim()
    assert remote == local
  end

  test "push refuses detached checkouts", %{path: path} do
    Gitspace.Git.run!(["checkout", "--detach"], cd: path)

    {output, 5} = cli(["push", "demo@JENKINS-123:demo", "--json"])
    assert Jason.decode!(output)["error"]["code"] == "refused"
  end

  test "rebase rebases every worktree onto its upstream", %{
    path: path,
    repo: repo,
    source: source
  } do
    Fixtures.configure_user(path)

    Fixtures.write(source, "upstream.txt", "up\n")
    Fixtures.commit!(source, "upstream work")
    Gitspace.Git.Mirror.fetch!(repo.bare_path)

    Fixtures.write(path, "local.txt", "local\n")
    Fixtures.commit!(path, "local work")

    {output, 0} = cli(["rebase", "--json"])
    data = Jason.decode!(output)["data"]

    assert data["mode"] == "start"
    assert [entry] = data["entries"]
    assert entry["status"] == "rebased"
    assert entry["upstream"] == "origin/main"
    assert entry["commits"] == 1
    assert Gitspace.Git.Operation.read(path) == nil

    {again, 0} = cli(["rebase", "--json"])
    entry = Jason.decode!(again)["data"]["entries"] |> hd()
    assert entry["status"] == "up_to_date"
  end

  test "rebase supports --all, --project and a project target", %{config: config} do
    {_, 0} = cli(["co", "demo@main", "--topic", "other", "--json"])

    {:ok, first} = Workspaces.get(config, "demo@JENKINS-123")
    {:ok, second} = Workspaces.get(config, "demo@other")
    first_path = first.members |> hd() |> then(& &1.checkout.path)
    second_path = second.members |> hd() |> then(& &1.checkout.path)

    {all, 0} = cli(["rebase", "--all", "--json"])
    paths = all |> Jason.decode!() |> get_in(["data", "entries"]) |> Enum.map(& &1["path"])
    assert first_path in paths
    assert second_path in paths

    {project, 0} = cli(["rebase", "project:demo", "--json"])

    handles =
      project |> Jason.decode!() |> get_in(["data", "entries"]) |> Enum.map(& &1["handle"])

    assert "demo@JENKINS-123:demo" in handles
    assert "demo@other:demo" in handles

    {flag, 0} = cli(["rebase", "--project", "demo", "--json"])
    handles = flag |> Jason.decode!() |> get_in(["data", "entries"]) |> Enum.map(& &1["handle"])
    assert "demo@JENKINS-123:demo" in handles
    assert "demo@other:demo" in handles

    {project_form, 0} = cli(["rebase", "--project", "project:demo", "--json"])

    project_handles =
      project_form
      |> Jason.decode!()
      |> get_in(["data", "entries"])
      |> Enum.map(& &1["handle"])

    assert "demo@JENKINS-123:demo" in project_handles
    assert "demo@other:demo" in project_handles

    {project_path, 0} =
      cli(["rebase", "--project", Path.join(config.projects_root, "demo"), "--json"])

    assert project_path |> Jason.decode!() |> get_in(["data", "entries"]) |> length() == 2

    {conflict, 2} = cli(["rebase", "--all", "project:demo", "--json"])
    assert Jason.decode!(conflict)["error"]["code"] == "usage"

    {conflict, 2} = cli(["rebase", "--all", "--project", "demo", "--json"])
    assert Jason.decode!(conflict)["error"]["code"] == "usage"
  end

  test "rebase accepts multiple targets and repeated --project flags", %{config: config} do
    {_, 0} = cli(["project", "new", "webapp", "--repo", "demo", "--json"])
    {_, 0} = cli(["co", "webapp@main", "--topic", "dev", "--json"])

    {multiple, 0} =
      cli(["rebase", "project:demo", "project:webapp", "--json"])

    entries = Jason.decode!(multiple)["data"]["entries"]
    paths = Enum.map(entries, & &1["path"])
    assert length(paths) == 2
    assert Enum.all?(entries, &(&1["status"] in ["rebased", "up_to_date"]))

    {deduplicated, 0} =
      cli(["rebase", "demo@JENKINS-123", "demo@JENKINS-123:demo", "--json"])

    assert [entry] = Jason.decode!(deduplicated)["data"]["entries"]
    assert entry["path"] == Path.join([config.projects_root, "demo", "JENKINS-123", "demo"])

    {projects, 0} =
      cli(["rebase", "--project", "demo", "--project", "webapp", "--json"])

    project_entries = Jason.decode!(projects)["data"]["entries"]
    assert length(project_entries) == 2
  end

  test "rebase rejects git options with --continue and --abort" do
    {continued, 2} = cli(["rebase", "--continue", "--no-verify", "--json"])
    assert Jason.decode!(continued)["error"]["code"] == "usage"

    {aborted, 2} = cli(["rebase", "--abort", "--no-ff", "--json"])
    assert Jason.decode!(aborted)["error"]["code"] == "usage"

    {autostash, 2} = cli(["rebase", "--continue", "--autostash", "--json"])
    assert Jason.decode!(autostash)["error"]["code"] == "usage"

    {autosquash, 2} = cli(["rebase", "--abort", "--autosquash", "--json"])
    assert Jason.decode!(autosquash)["error"]["code"] == "usage"

    {upstream, 2} = cli(["rebase", "--continue", "--upstream", "--json"])
    assert Jason.decode!(upstream)["error"]["code"] == "usage"
  end

  test "a not-yet-pushed branch is reported up to date in text and JSON", %{
    path: path
  } do
    Git.run!(["config", "branch.feature_JENKINS-123.remote", "origin"], cd: path)

    Git.run!(
      ["config", "branch.feature_JENKINS-123.merge", "refs/heads/feature_JENKINS-123"],
      cd: path
    )

    {json, 0} = cli(["rebase", "demo@JENKINS-123:demo", "--json"])
    entry = Jason.decode!(json)["data"]["entries"] |> hd()
    assert entry["status"] == "up_to_date"
    assert entry["hint"] =~ "does not exist"

    {text, 0} = cli(["rebase", "demo@JENKINS-123:demo"])
    assert text =~ ~r/result:\s+up to date/
    assert text =~ "does not exist"
  end

  test "a stale recorded base refuses rebase unless --upstream is explicit", %{path: path} do
    branch = "feature_JENKINS-123"
    Git.run!(["config", "branch.#{branch}.remote", "origin"], cd: path)
    Git.run!(["config", "branch.#{branch}.merge", "refs/heads/#{branch}"], cd: path)
    Git.run!(["config", "branch.#{branch}.gitspace-base", "origin/gone"], cd: path)

    {refused, 7} = cli(["rebase", "demo@JENKINS-123:demo", "--json"])
    body = Jason.decode!(refused)
    assert body["error"]["code"] == "refused"
    assert body["error"]["message"] =~ "origin/gone"
    assert body["error"]["hint"] =~ "--upstream"

    {allowed, 0} = cli(["rebase", "demo@JENKINS-123:demo", "--upstream", "--json"])
    assert Jason.decode!(allowed)["data"]["entries"] |> hd() |> Map.get("status") == "up_to_date"
  end

  test "base shows, sets and clears the recorded rebase base", %{path: path} do
    {shown, 0} = cli(["base", "demo@JENKINS-123", "--json"])
    [entry] = Jason.decode!(shown)["data"]["entries"]
    assert entry["branch"] == "feature_JENKINS-123"
    assert entry["base"] == "origin/main"
    assert entry["source"] == "upstream"

    {set, 0} = cli(["base", "demo@JENKINS-123:demo", "origin/main", "--json"])
    [entry] = Jason.decode!(set)["data"]["entries"]
    assert entry["source"] == "recorded"

    assert Git.run!(["config", "--get", "branch.feature_JENKINS-123.gitspace-base"], cd: path)
           |> String.trim() == "origin/main"

    {text, 0} = cli(["base", "demo@JENKINS-123"])
    assert text =~ "feature_JENKINS-123"
    assert text =~ "origin/main"
    assert text =~ "recorded"

    {cleared, 0} = cli(["base", "demo@JENKINS-123", "--clear", "--json"])
    [entry] = Jason.decode!(cleared)["data"]["entries"]
    assert entry["source"] == "upstream"

    assert {:error, _} =
             Git.run(["config", "--get", "branch.feature_JENKINS-123.gitspace-base"], cd: path)
  end

  test "base reports a missing checkout without crashing", %{path: path} do
    File.rm_rf!(path)

    {output, 0} = cli(["base", "demo@JENKINS-123", "--json"])
    [entry] = Jason.decode!(output)["data"]["entries"]

    assert entry["source"] == "checkout missing"
    assert entry["base"] == nil
  end

  test "base refuses an unknown ref without writing", %{path: path} do
    {output, 3} = cli(["base", "demo@JENKINS-123", "origin/nope", "--json"])
    assert Jason.decode!(output)["error"]["code"] == "not_found"

    assert {:error, _} =
             Git.run(["config", "--get", "branch.feature_JENKINS-123.gitspace-base"], cd: path)
  end

  test "base applies to every checkout of a repo target", %{path: path} do
    {output, 0} = cli(["base", "repo:demo", "origin/main", "--json"])
    [entry] = Jason.decode!(output)["data"]["entries"]
    assert entry["handle"] == "demo"
    assert entry["source"] == "recorded"

    assert {:ok, _} =
             Git.run(["config", "--get", "branch.feature_JENKINS-123.gitspace-base"], cd: path)
  end

  test "a rebase conflict is visible in status, ls and the inbox", %{
    path: path,
    repo: repo,
    source: source
  } do
    Fixtures.configure_user(path)

    Fixtures.write(source, "README.md", "# remote\n")
    Fixtures.commit!(source, "remote change")
    Gitspace.Git.Mirror.fetch!(repo.bare_path)

    Fixtures.write(path, "README.md", "# local\n")
    Fixtures.commit!(path, "local change")

    {conflict, 7} = cli(["rebase", "--json"])
    decoded = Jason.decode!(conflict)
    error = decoded["error"]

    assert decoded["partial"] == true
    assert [%{"status" => "conflict"}] = decoded["data"]["entries"]
    assert error["code"] == "conflict"
    assert [entry] = error["details"]["entries"]
    assert entry["status"] == "conflict"
    assert entry["files"] == ["README.md"]

    {status, 0} = cli(["status", "demo@JENKINS-123:demo", "--json"])
    checkout = Jason.decode!(status)["data"]["checkout"]
    assert checkout["operation"]["kind"] == "rebase"
    assert Enum.any?(checkout["risk"]["reasons"], &String.starts_with?(&1, "rebase in progress"))

    {ls, 0} = cli(["ls", "--json"])
    row = Jason.decode!(ls)["data"]["checkouts"] |> hd()
    assert Enum.any?(row["risk"]["reasons"], &String.starts_with?(&1, "rebase in progress"))

    {inbox, 0} = cli(["--json"])
    assert Enum.any?(Jason.decode!(inbox)["data"]["needs"], &(&1["name"] == "demo@JENKINS-123"))

    File.write!(Path.join(path, "README.md"), "# resolved\n")
    Gitspace.Git.run!(["add", "README.md"], cd: path)

    {continued, 0} = cli(["rebase", "--continue", "demo@JENKINS-123:demo", "--json"])
    entry = Jason.decode!(continued)["data"]["entries"] |> hd()
    assert entry["status"] == "rebased"
    assert Gitspace.Git.Operation.read(path) == nil
  end

  test "batch abort needs confirmation", %{path: path, repo: repo, source: source} do
    Fixtures.configure_user(path)

    Fixtures.write(source, "README.md", "# remote\n")
    Fixtures.commit!(source, "remote change")
    Gitspace.Git.Mirror.fetch!(repo.bare_path)

    Fixtures.write(path, "README.md", "# local\n")
    Fixtures.commit!(path, "local change")

    {_, 7} = cli(["rebase", "--json"])

    {refused, 6} = cli(["rebase", "--abort", "--json"])
    assert Jason.decode!(refused)["error"]["code"] == "confirmation_required"

    {aborted, 0} = cli(["rebase", "--abort", "--yes", "--json"])
    entry = Jason.decode!(aborted)["data"]["entries"] |> hd()
    assert entry["status"] == "aborted"
    assert Gitspace.Git.Operation.read(path) == nil
  end

  test "batch abort rolls back completed rebases", %{path: path, repo: repo, source: source} do
    Fixtures.configure_user(path)

    Fixtures.write(source, "upstream.txt", "up\n")
    Fixtures.commit!(source, "upstream work")
    Gitspace.Git.Mirror.fetch!(repo.bare_path)

    Fixtures.write(path, "local.txt", "local\n")
    Fixtures.commit!(path, "local work")
    original = head(path)

    {_, 0} = cli(["rebase", "--json"])
    refute head(path) == original

    {output, 0} = cli(["rebase", "--abort", "--yes", "--json"])
    entry = Jason.decode!(output)["data"]["entries"] |> hd()

    assert entry["status"] == "rolled_back"
    assert entry["new_head"] == original
    assert head(path) == original

    assert Gitspace.Git.run!(["log", "-1", "--format=%s"], cd: path) |> String.trim() ==
             "local work"
  end

  test "rollback skips a worktree whose head moved", %{path: path, repo: repo, source: source} do
    Fixtures.configure_user(path)

    Fixtures.write(source, "upstream.txt", "up\n")
    Fixtures.commit!(source, "upstream work")
    Gitspace.Git.Mirror.fetch!(repo.bare_path)
    Fixtures.write(path, "local.txt", "local\n")
    Fixtures.commit!(path, "local work")

    {_, 0} = cli(["rebase", "--json"])

    Fixtures.write(path, "later.txt", "later\n")
    Fixtures.commit!(path, "later work")
    later = head(path)

    {output, 0} = cli(["rebase", "--abort", "--yes", "--json"])
    entry = Jason.decode!(output)["data"]["entries"] |> hd()

    assert entry["status"] == "skipped"
    assert entry["reason"] =~ "HEAD moved"
    assert head(path) == later
  end

  test "abort rolls back a rebase that was continued earlier", %{
    path: path,
    repo: repo,
    source: source
  } do
    Fixtures.configure_user(path)

    Fixtures.write(source, "README.md", "# remote\n")
    Fixtures.commit!(source, "remote change")
    Gitspace.Git.Mirror.fetch!(repo.bare_path)

    Fixtures.write(path, "README.md", "# local\n")
    Fixtures.commit!(path, "local change")
    original = head(path)

    {_, 7} = cli(["rebase", "--json"])

    File.write!(Path.join(path, "README.md"), "# resolved\n")
    Gitspace.Git.run!(["add", "README.md"], cd: path)
    {_, 0} = cli(["rebase", "--continue", "demo@JENKINS-123:demo", "--json"])
    refute head(path) == original

    {output, 0} = cli(["rebase", "--abort", "--yes", "--json"])
    entry = Jason.decode!(output)["data"]["entries"] |> hd()

    assert entry["status"] == "rolled_back"
    assert head(path) == original

    assert Gitspace.Git.run!(["log", "-1", "--format=%s"], cd: path) |> String.trim() ==
             "local change"
  end

  test "targeted abort rolls back without confirmation", %{path: path, repo: repo, source: source} do
    Fixtures.configure_user(path)

    Fixtures.write(source, "upstream.txt", "up\n")
    Fixtures.commit!(source, "upstream work")
    Gitspace.Git.Mirror.fetch!(repo.bare_path)
    Fixtures.write(path, "local.txt", "local\n")
    Fixtures.commit!(path, "local work")
    original = head(path)

    {_, 0} = cli(["rebase", "--json"])
    refute head(path) == original

    {output, 0} = cli(["rebase", "--abort", "demo@JENKINS-123:demo", "--json"])
    entry = Jason.decode!(output)["data"]["entries"] |> hd()

    assert entry["status"] == "rolled_back"
    assert head(path) == original
  end

  test "rebase refuses a dirty worktree unless autostash is enabled", %{path: path} do
    dirty = Path.join(path, "README.md")
    File.write!(dirty, "dirty\n")

    {output, 7} = cli(["rebase", "demo@JENKINS-123:demo", "--json"])
    error = Jason.decode!(output)["error"]

    assert error["code"] == "refused"
    assert [entry] = error["details"]["entries"]
    assert entry["status"] == "failed"
    assert entry["error"] =~ "not clean"

    {autostashed, 0} =
      cli(["rebase", "demo@JENKINS-123:demo", "--autostash", "--json"])

    entry = Jason.decode!(autostashed)["data"]["entries"] |> hd()
    assert entry["status"] in ["rebased", "up_to_date"]
    assert File.read!(dirty) == "dirty\n"
  end

  test "batch continue with nothing in progress is a no-op", %{} do
    {output, 0} = cli(["rebase", "--continue", "--json"])
    assert Jason.decode!(output)["data"]["entries"] == []
  end

  test "repo fetch --all keeps non-terminal output free of progress", %{} do
    {2, usage} =
      ExUnit.CaptureIO.with_io(:stderr, fn -> Gitspace.CLI.run(["repo", "fetch"]) end)

    assert usage =~ "usage: gitspace repo fetch"

    {2, all} =
      ExUnit.CaptureIO.with_io(:stderr, fn ->
        Gitspace.CLI.run(["repo", "fetch", "--all", "demo"])
      end)

    assert all =~ "--all does not take a target"

    {output, 0} = cli(["repo", "fetch", "--all"])
    refute output =~ "fetching"
    assert output =~ "fetched demo"

    {json, 0} = cli(["repo", "fetch", "--all", "--json"])
    refute json =~ "fetching"
    assert Jason.decode!(json)["data"]["fetched"] == ["demo"]
    assert Jason.decode!(json)["data"]["inline"] == false
  end

  test "repo fetch accepts a project", %{config: config} do
    {:ok, _project} = Projects.create(config, "extra", repo: ["demo"])

    {output, 0} = cli(["repo", "fetch", "extra"])
    refute output =~ "fetching"
    assert output =~ "fetched demo"

    {json, 0} = cli(["repo", "fetch", "extra", "--json"])
    assert Jason.decode!(json)["data"]["fetched"] == ["demo"]

    {explicit, 0} = cli(["repo", "fetch", "project:extra", "--json"])
    assert Jason.decode!(explicit)["data"]["fetched"] == ["demo"]
  end

  test "fetch resolves targets and deduplicates mirrors", %{} do
    {_, 0} = cli(["project", "new", "extra", "--repo", "demo", "--json"])

    {output, 0} = cli(["fetch", "project:extra", "repo:demo", "--json"])
    data = Jason.decode!(output)["data"]

    assert data["targets"] == ["project:extra", "repo:demo"]
    assert data["fetched"] == ["demo"]
    assert data["skipped"] == []
    assert data["prune"] == true

    {overridden, 0} =
      cli(["fetch", "repo:demo", "--no-prune", "--tags", "--force", "--json"])

    data = Jason.decode!(overridden)["data"]
    refute data["prune"]
    assert data["tags"]
    assert data["force"]
  end

  test "fetch defaults to the current workspace or project", %{config: config, path: path} do
    {from_checkout, 0} = File.cd!(path, fn -> cli(["fetch", "--json"]) end)
    data = Jason.decode!(from_checkout)["data"]
    assert data["fetched"] == ["demo"]
    assert data["targets"] == []

    project_path = Path.join(config.projects_root, "demo")
    {from_project, 0} = File.cd!(project_path, fn -> cli(["fetch", "--json"]) end)
    assert Jason.decode!(from_project)["data"]["fetched"] == ["demo"]

    outside = Fixtures.tmp_dir!("outside-fetch")

    {missing, 3} = File.cd!(outside, fn -> cli(["fetch", "--json"]) end)
    assert Jason.decode!(missing)["error"]["code"] == "not_found"
  end

  test "fetch --all fetches every mirror and takes no target", %{} do
    {output, 0} = cli(["fetch", "--all", "--json"])
    assert Jason.decode!(output)["data"]["fetched"] == ["demo"]

    {invalid, 2} = cli(["fetch", "--all", "demo", "--json"])
    assert Jason.decode!(invalid)["error"]["code"] == "usage"
  end

  test "repo shows help and repo ls has compact, -v and -vv views", %{
    source: source,
    repo: repo
  } do
    {help, 0} = cli(["repo"])
    assert help =~ "gitspace repo add"
    assert help =~ "gitspace repo rm"
    assert help =~ "gitspace repo ls [--verbose|-v|-vv]"

    {output, 0} = cli(["repo", "ls"])
    assert output =~ "SLUG"
    assert output =~ "PROJECTS"
    assert output =~ "REMOTE"
    assert output =~ "STATE"
    assert output =~ "DEFAULT"
    assert output =~ "CHECKOUTS"
    assert output =~ "DIRTY"
    assert output =~ "BEHIND"
    assert output =~ "UNPUSHED"
    assert output =~ "UNMERGED"
    refute output =~ "AHEAD"
    assert output =~ "demo"
    assert output =~ source
    refute output =~ "HASH"
    refute output =~ "hash:"
    refute output =~ "mirror:"
    refute output =~ repo.bare_path

    {verbose, 0} = cli(["repo", "ls", "-v"])
    assert verbose =~ "demo\n"
    assert verbose =~ ~r/  remote:\s+#{Regex.escape(repo.remote_url)}/
    assert verbose =~ ~r/  projects:\s+demo/
    assert verbose =~ ~r/  state:\s+managed/
    assert verbose =~ ~r/  checkouts:\s+1/
    assert verbose =~ "default branch:"
    refute verbose =~ "hash:"
    refute verbose =~ "mirror:"
    refute verbose =~ "remote key:"
    refute verbose =~ repo.bare_path

    {short, 0} = cli(["repo", "ls", "-v"])
    assert short =~ "demo\n"
    assert short =~ "remote:"

    {complete, 0} = cli(["repo", "ls", "-vv"])
    assert complete =~ "id:"
    assert complete =~ "remote key:"
    assert complete =~ "remote URL:"
    assert complete =~ "origin:"
    assert complete =~ "alias source:"
    assert complete =~ "stale:"
    assert complete =~ "dirty:"
    assert complete =~ "untracked:"
    assert complete =~ "ahead:"
    assert complete =~ "behind:"
    assert complete =~ "unpushed:"
    assert complete =~ "unmerged:"
    assert complete =~ "hash:"
    assert complete =~ "mirror:"
    assert complete =~ repo.bare_path
    assert complete =~ "last fetched:"
    assert complete =~ "last fetch error:"
    assert complete =~ "created:"
    assert complete =~ "updated:"
  end

  test "repo add reads remote URLs from an existing checkout", %{source: source} do
    clone = Path.join(Fixtures.tmp_dir!("cli-checkout"), "checkout")
    Git.run!(["clone", source, clone])
    Git.run!(["remote", "add", "upstream", "git@example.com:cli/config.git"], cd: clone)

    {output, 2} = cli(["repo", "add", clone, "--json"])
    error = Jason.decode!(output)["error"]
    assert error["code"] == "usage"
    assert error["hint"] =~ "--remote"
    assert Enum.any?(error["details"]["remotes"], &(&1["name"] == "upstream"))

    {created, 0} =
      cli([
        "repo",
        "add",
        clone,
        "--remote",
        "upstream",
        "--name",
        "upstream-cli",
        "--no-fetch",
        "--json"
      ])

    repo = Jason.decode!(created)["data"]["repo"]
    assert repo["slug"] == "upstream-cli"
    assert repo["remote_url"] == "git@example.com:cli/config.git"
    assert repo["remote_key"] == "example.com/cli/config"
  end

  test "repo alias changes the persistent alias", %{source: source} do
    {output, 0} = cli(["repo", "alias", "demo", "renamed"])
    assert output =~ "alias: renamed"

    {list, 0} = cli(["repo", "ls"])
    assert list =~ "REMOTE"
    assert list =~ source
    assert list =~ "renamed"
  end

  test "repo set-url updates the fetch URL and the index", %{
    config: config,
    repo: repo,
    source: source
  } do
    {output, 0} = cli(["--json", "repo", "set-url", "demo", source])
    data = Jason.decode!(output)["data"]

    assert data["target"] == "fetch"
    assert data["url"] == source
    assert data["previous"] == [repo.remote_url]

    assert {:ok, updated} = Repos.get(config, "demo")
    assert updated.remote_url == source

    assert Git.run!(["config", "--get", "remote.origin.url"], cd: updated.bare_path)
           |> String.trim() == source

    {list, 0} = cli(["repo", "ls"])
    assert list =~ source
  end

  test "repo set-url --push leaves the fetch URL alone", %{
    config: config,
    repo: repo,
    source: source
  } do
    {output, 0} = cli(["--json", "repo", "set-url", "demo", source, "--push"])
    data = Jason.decode!(output)["data"]

    assert data["target"] == "push"
    assert data["previous"] == []

    assert Git.run!(["config", "--get", "remote.origin.pushurl"], cd: repo.bare_path)
           |> String.trim() == source

    assert {:ok, unchanged} = Repos.get(config, "demo")
    assert unchanged.remote_url == repo.remote_url
  end

  test "repo set-url changes host and path while keeping the identity", %{
    config: config,
    repo: repo
  } do
    moved = "git@example.com:other/repo.git"

    {output, 0} = cli(["--json", "repo", "set-url", "demo", moved])
    data = Jason.decode!(output)["data"]

    assert data["target"] == "fetch"
    assert data["url"] == moved

    assert {:ok, updated} = Repos.get(config, "demo")
    assert updated.remote_url == moved
    assert updated.remote_key == repo.remote_key
    assert updated.bare_path == repo.bare_path

    assert Git.run!(["config", "--get", "remote.origin.url"], cd: repo.bare_path)
           |> String.trim() == moved
  end

  test "doctor --fix renders the keep fix without a repo key", %{config: _config} do
    {output, 0} = cli(["doctor", "fix"])
    assert output =~ "pruned keep refs"
  end

  test "repo branches lists refs, marks checkouts and filters", %{config: _config} do
    {output, 0} = cli(["repo", "branches", "demo"])
    assert output =~ "branches demo"
    assert output =~ "feature_JENKINS-123"
    assert output =~ "checked out:"
    assert output =~ "default"

    {glob, 0} = cli(["repo", "branches", "demo", "--match", "feature_*"])
    assert glob =~ "feature_JENKINS-123"
    refute glob =~ " main "

    {regex, 0} = cli(["repo", "branches", "demo", "--regex", "^feature_"])
    assert regex =~ "feature_JENKINS-123"

    {none, 0} = cli(["repo", "branches", "demo", "--match", "nope*"])
    assert none =~ "(none)"

    {2, error} =
      ExUnit.CaptureIO.with_io(:stderr, fn ->
        Gitspace.CLI.run(["repo", "branches", "demo", "--match", "*", "--regex", "."])
      end)

    assert error =~ "--match and --regex are mutually exclusive"
  end

  test "repo branches has compact, -v and -vv views and complete JSON", %{config: _config} do
    {plain, 0} = cli(["repo", "branches", "demo"])
    assert plain =~ "KIND"
    assert plain =~ "BRANCH"
    assert plain =~ "DATE"
    assert plain =~ "NOTE"
    refute plain =~ "COMMIT"
    refute plain =~ "refs/heads"
    assert plain =~ ~r/main\s+\d{4}-\d{2}-\d{2}\s+default/

    {verbose, 0} = cli(["repo", "branches", "demo", "-v"])
    assert verbose =~ ~r/^feature_JENKINS-123$/m
    assert verbose =~ ~r/^  kind:\s+local$/m
    assert verbose =~ ~r/^  commit:\s+[0-9a-f]+$/m
    assert verbose =~ ~r/^  date:\s+\d{4}-\d{2}-\d{2}$/m
    assert verbose =~ ~r/^  note:.*checked out:/m
    refute verbose =~ ~r/^  ref:/m

    {complete, 0} = cli(["repo", "branches", "demo", "-vv"])
    assert complete =~ ~r/^  ref:\s+refs\/heads\/feature_JENKINS-123$/m
    assert complete =~ ~r/^  default:\s+no$/m
    assert complete =~ ~r/^  checked out:\s+/m
    assert complete =~ ~r/^  subject:\s+/m

    {json, 0} = cli(["repo", "branches", "demo", "--json"])
    {verbose_json, 0} = cli(["repo", "branches", "demo", "-v", "--json"])
    {complete_json, 0} = cli(["repo", "branches", "demo", "-vv", "--json"])
    data = Jason.decode!(json)["data"]
    assert data["repo"] == "demo"

    assert Enum.any?(
             data["branches"],
             &(&1["name"] == "feature_JENKINS-123" and &1["kind"] == "local")
           )

    assert data == Jason.decode!(verbose_json)["data"]
    assert data == Jason.decode!(complete_json)["data"]
    refute Map.has_key?(data, "verbose")
    refute Map.has_key?(hd(data["branches"]), "verbose")

    {{code, stderr}, stdout} =
      ExUnit.CaptureIO.with_io(fn ->
        ExUnit.CaptureIO.with_io(:stderr, fn ->
          Gitspace.CLI.run(["repo", "branches", "demo", "-v"])
        end)
      end)

    assert code == 0
    refute stderr =~ "git"
    refute stderr =~ "$ ("
    assert stdout =~ "kind:"
  end

  test "doctor warns on mirror index drift and --fix reconciles it", %{config: config} do
    File.rm!(Gitspace.MirrorIndex.path(config))

    {output, 0} = cli(["doctor", "--json"])
    data = Jason.decode!(output)["data"]
    mirrors = Enum.find(data["checks"], &(&1["name"] == "mirrors"))
    assert mirrors["status"] == "warn"
    assert mirrors["detail"] =~ "missing_from_text"

    {fixed, 0} = cli(["doctor", "fix", "--json"])
    fixes = Jason.decode!(fixed)["data"]["fixes"]
    assert Enum.any?(fixes, &(&1["discovered"] == 1 and &1["issues"] == 0))
    assert File.exists?(Gitspace.MirrorIndex.path(config))

    {again, 0} = cli(["doctor", "--json"])
    again_data = Jason.decode!(again)["data"]
    assert Enum.find(again_data["checks"], &(&1["name"] == "mirrors"))["status"] == "ok"
  end

  defp head(path) do
    Gitspace.Git.run!(["rev-parse", "HEAD"], cd: path) |> String.trim()
  end

  defp cli(args) do
    {code, output} = ExUnit.CaptureIO.with_io(fn -> Gitspace.CLI.run(args) end)
    {output, code}
  end
end
