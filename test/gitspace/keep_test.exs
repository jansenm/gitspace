defmodule Gitspace.KeepTest do
  use Gitspace.IndexCase, async: false

  alias Gitspace.{Create, Fixtures, Keep, Projects, Repos, Safety}
  alias Gitspace.Git

  setup %{config: config} do
    :ok = Gitspace.Config.save(config)
    System.put_env("GITSPACE_CONFIG", config.path)
    System.delete_env("GITSPACE_DATA")
    System.delete_env("GITSPACE_PROJECTS_ROOT")

    on_exit(fn ->
      System.delete_env("GITSPACE_CONFIG")
      System.delete_env("GITSPACE_DATA")
      System.delete_env("GITSPACE_PROJECTS_ROOT")
    end)

    source = Fixtures.source_repo!()
    {:ok, repo} = Repos.add(config, Fixtures.repo_url(source), name: "demo")
    path = Fixtures.worktree!(repo.bare_path, "origin/main", detach: false, branch: "main")

    %{config: config, repo: repo, path: path}
  end

  test "doctor keep without a subcommand prints help" do
    {output, 0} = cli(["doctor", "keep"])
    assert output =~ "gitspace doctor keep ls"
    assert output =~ "gitspace doctor keep prune"

    {explicit, 0} = cli(["doctor", "keep", "help"])
    assert explicit =~ "gitspace doctor keep ls"
  end

  test "classifies redundant and orphaned anchors", %{config: config, repo: repo, path: path} do
    now = System.system_time(:second)
    old = now - 10 * 86_400
    reachable = ref!(repo, "origin/main")

    assert :ok =
             Safety.anchor!(
               repo.bare_path,
               "refs/gitspace/keep/doctor/abcdef12-#{now}",
               reachable
             )

    orphan = orphan_commit!(path)
    assert :ok = Safety.anchor!(repo.bare_path, "refs/gitspace/keep/demo-main/#{old}", orphan)

    entries = Keep.list(config)

    assert length(entries) == 2

    redundant = Enum.find(entries, & &1.redundant)
    kept = Enum.find(entries, &(not &1.redundant))

    assert redundant.kind == "doctor"
    assert redundant.sha == reachable
    assert kept.kind == "demo-main"
    assert kept.sha == orphan
    assert kept.age_days == 10

    summary = Keep.summary(config)
    assert summary.total == 2
    assert summary.redundant == 1
    assert summary.orphaned == 1
    assert summary.oldest_days == 10
  end

  test "prune removes redundant anchors and ages out orphans on request", %{
    config: config,
    repo: repo,
    path: path
  } do
    now = System.system_time(:second)
    old = now - 10 * 86_400
    reachable = ref!(repo, "origin/main")
    orphan = orphan_commit!(path)

    assert :ok =
             Safety.anchor!(
               repo.bare_path,
               "refs/gitspace/keep/doctor/abcdef12-#{now}",
               reachable
             )

    assert :ok = Safety.anchor!(repo.bare_path, "refs/gitspace/keep/demo-main/#{old}", orphan)

    result = Keep.prune(config)
    assert length(result.pruned) == 1
    assert hd(result.pruned).redundant
    assert length(result.kept) == 1
    assert ref_names(repo) == ["refs/gitspace/keep/demo-main/#{old}"]

    assert Keep.prune(config, older_than: 20).pruned == []
    assert length(ref_names(repo)) == 1

    dry = Keep.prune(config, older_than: 5, dry_run: true)
    assert length(dry.pruned) == 1
    assert length(ref_names(repo)) == 1

    result = Keep.prune(config, older_than: 5)
    assert length(result.pruned) == 1
    assert ref_names(repo) == []
  end

  test "keep ls and prune work through the CLI", %{repo: repo, path: path} do
    now = System.system_time(:second)
    old = now - 10 * 86_400
    reachable = ref!(repo, "origin/main")
    orphan = orphan_commit!(path)

    assert :ok =
             Safety.anchor!(
               repo.bare_path,
               "refs/gitspace/keep/doctor/abcdef12-#{now}",
               reachable
             )

    assert :ok = Safety.anchor!(repo.bare_path, "refs/gitspace/keep/demo-main/#{old}", orphan)

    {list, 0} = cli(["doctor", "keep", "ls", "--json"])
    entries = Jason.decode!(list)["data"]["entries"]
    assert length(entries) == 2

    {refused, 6} = cli(["doctor", "keep", "prune", "--older-than", "5", "--json"])
    assert Jason.decode!(refused)["error"]["code"] == "confirmation_required"

    {pruned, 0} = cli(["doctor", "keep", "prune", "--older-than", "5", "--yes", "--json"])
    assert length(Jason.decode!(pruned)["data"]["pruned"]) == 2
    assert ref_names(repo) == []
  end

  test "keep ls has compact, -v and -vv views and filters by target", %{
    config: config,
    repo: repo,
    path: path
  } do
    other_source = Fixtures.source_repo!()
    {:ok, other} = Repos.add(config, Fixtures.repo_url(other_source), name: "other")
    {:ok, _} = Projects.create(config, "demo", repo: ["demo"])
    {:ok, _} = Create.co(config, "demo", "main", topic: "dev")

    now = System.system_time(:second)
    old = now - 10 * 86_400
    reachable = ref!(repo, "origin/main")
    orphan = orphan_commit!(path)

    assert :ok =
             Safety.anchor!(
               repo.bare_path,
               "refs/gitspace/keep/doctor/abcdef12-#{now}",
               reachable
             )

    assert :ok = Safety.anchor!(repo.bare_path, "refs/gitspace/keep/demo-main/#{old}", orphan)

    other_reachable = ref!(other, "origin/main")

    assert :ok =
             Safety.anchor!(
               other.bare_path,
               "refs/gitspace/keep/doctor/other-#{now}",
               other_reachable
             )

    {default, 0} = cli(["doctor", "keep", "ls"])
    assert default =~ "REPO"
    assert default =~ "KIND"
    assert default =~ "AGE"
    assert default =~ "STATE"
    assert default =~ ~r/demo\s+demo-main\s+10d\s+kept/
    assert default =~ ~r/demo\s+doctor\s+0d\s+redundant/
    assert default =~ ~r/other\s+doctor\s+0d\s+redundant/
    refute default =~ "COMMIT"
    refute default =~ "refs/gitspace/keep"
    refute default =~ orphan

    {json, 0} = cli(["doctor", "keep", "ls", "--json"])
    data = Jason.decode!(json)["data"]
    refute Map.has_key?(data, "verbose")
    refute Map.has_key?(data, "verbose_level")
    entries = data["entries"]
    assert length(entries) == 3

    orphan_entry = Enum.find(entries, &(&1["repo"] == "demo" and &1["kind"] == "demo-main"))
    assert orphan_entry["mirror"] == repo.bare_path
    assert orphan_entry["sha"] == orphan
    assert orphan_entry["age_days"] == 10
    assert is_binary(orphan_entry["created_at"])
    refute orphan_entry["redundant"]

    {verbose, 0} = cli(["doctor", "keep", "ls", "-v"])
    assert verbose =~ "refs/gitspace/keep/demo-main/#{old}"
    assert verbose =~ "repo:"
    assert verbose =~ "kind:"
    assert verbose =~ "age:"
    assert verbose =~ "10d"
    assert verbose =~ "state:"
    assert verbose =~ "kept"
    refute verbose =~ "mirror:"
    refute verbose =~ "sha:"
    refute verbose =~ "created:"
    refute verbose =~ repo.bare_path
    refute verbose =~ orphan

    {complete, 0} = cli(["doctor", "keep", "ls", "repo:demo", "-vv"])
    assert complete =~ "refs/gitspace/keep/demo-main/#{old}"
    assert complete =~ "mirror:"
    assert complete =~ repo.bare_path
    assert complete =~ "sha:"
    assert complete =~ orphan
    assert complete =~ "created:"
    assert complete =~ "redundant:"
    assert complete =~ "no"
    refute complete =~ other.bare_path

    for args <- [
          ["demo@dev"],
          ["demo@dev:demo"],
          ["project:demo"],
          ["repo:demo"]
        ] do
      {filtered, 0} = cli(["doctor", "keep", "ls" | args] ++ ["--json"])
      filtered_entries = Jason.decode!(filtered)["data"]["entries"]
      assert length(filtered_entries) == 2, "#{inspect(args)} should select demo entries"
      assert Enum.all?(filtered_entries, &(&1["repo"] == "demo"))
    end

    {by_alias, 0} = cli(["doctor", "keep", "ls", "other", "--json"])
    alias_entries = Jason.decode!(by_alias)["data"]["entries"]
    assert [%{"repo" => "other"}] = alias_entries

    {combined, 0} = cli(["doctor", "keep", "ls", "demo@dev", "repo:other", "--json"])
    assert length(Jason.decode!(combined)["data"]["entries"]) == 3

    {unknown, 3} = cli(["doctor", "keep", "ls", "missing", "--json"])
    assert Jason.decode!(unknown)["error"]["code"] == "not_found"
  end

  test "doctor reports and --fix prunes redundant anchors", %{repo: repo} do
    reachable = ref!(repo, "origin/main")
    ref = "refs/gitspace/keep/doctor/abcdef12-#{System.system_time(:second)}"
    assert :ok = Safety.anchor!(repo.bare_path, ref, reachable)

    {output, 0} = cli(["doctor", "--json"])
    check = Enum.find(Jason.decode!(output)["data"]["checks"], &(&1["name"] == "keep"))
    assert check["status"] == "warn"

    {fixed, 0} = cli(["doctor", "fix", "--json"])
    keep_fix = Enum.find(Jason.decode!(fixed)["data"]["fixes"], &(&1["kind"] == "keep"))
    assert keep_fix["pruned"] == 1
    assert ref_names(repo) == []
  end

  defp orphan_commit!(path) do
    Fixtures.write(path, "orphan.txt", "orphan\n")
    Fixtures.commit!(path, "orphan")
    sha = Git.run!(["rev-parse", "HEAD"], cd: path) |> String.trim()
    Git.run!(["reset", "--hard", "HEAD~1"], cd: path)
    sha
  end

  defp ref!(repo, ref) do
    Git.run!(["rev-parse", ref], cd: repo.bare_path) |> String.trim()
  end

  defp ref_names(repo) do
    Git.run!(["for-each-ref", "--format=%(refname)", "refs/gitspace/keep/"], cd: repo.bare_path)
    |> String.split("\n", trim: true)
  end

  defp cli(args) do
    {code, output} = ExUnit.CaptureIO.with_io(fn -> Gitspace.CLI.run(args) end)
    {output, code}
  end
end
