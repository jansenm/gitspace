defmodule Gitspace.CLI.ManifestTest do
  use Gitspace.IndexCase, async: false

  alias Gitspace.{Config, Fixtures, Repos}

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

    source_a = Fixtures.source_repo!()
    source_b = Fixtures.source_repo!()

    {:ok, repo_a} = Repos.add(config, Fixtures.repo_url(source_a), name: "a")
    {:ok, _repo_b} = Repos.add(config, Fixtures.repo_url(source_b), name: "b")

    {:ok, config: config, repo_a: repo_a}
  end

  test "manifest is built from the index read model with paths, git dirs and shape", %{
    config: config,
    repo_a: repo_a
  } do
    {_, 0} =
      cli([
        "workspace",
        "new",
        "demo",
        "--own",
        "a@main",
        "--own",
        "b@main",
        "--label",
        "zeta",
        "--label",
        "alpha",
        "--json"
      ])

    {output, 0} = cli(["workspace", "manifest", "a@demo", "--json"])
    data = Jason.decode!(output)["data"]

    assert data["workspace"] == "a@demo"
    assert data["project"] == "a"
    assert data["topic"] == "demo"
    assert data["labels"] == ["alpha", "zeta"]
    assert File.regular?(data["marker_path"])
    assert data["path"] == Path.dirname(data["marker_path"])

    assert [member_a, member_b] = data["members"]
    assert Enum.map(data["members"], & &1["name"]) == ["a", "b"]

    assert member_a["repo"] == "a"
    assert member_a["remote_key"] == repo_a.remote_key
    assert member_a["ownership"] == "owned"
    assert member_a["role"] == nil
    assert member_a["rel_path"] == "a"
    assert member_a["path"] == Path.join(data["path"], "a")
    assert member_a["branch"] == "feature/demo"
    assert member_a["ref"] == "main"
    assert member_a["base"] == "origin/main"
    assert is_binary(member_a["head_sha"])
    assert File.dir?(member_a["git_dir"])
    assert File.dir?(member_a["git_common_dir"])
    assert member_a["git_common_dir"] == Path.expand(repo_a.bare_path)

    assert member_b["ownership"] == "owned"
    assert member_b["rel_path"] == "b"

    assert data["shape"] == [
             %{
               "name" => "a",
               "repo_identity" => repo_a.remote_key,
               "ownership" => "owned",
               "role" => nil,
               "location" => "a"
             },
             %{
               "name" => "b",
               "repo_identity" => Repos.get!(config, "b").remote_key,
               "ownership" => "owned",
               "role" => nil,
               "location" => "b"
             }
           ]
  end

  test "borrowed members report absolute paths and null rel_path", %{config: config} do
    {_, 0} = cli(["co", "a@main", "--json"])
    {_, 0} = cli(["workspace", "new", "borrow", "--borrow", "a@main", "--json"])

    {output, 0} = cli(["workspace", "manifest", "a@borrow", "--json"])
    data = Jason.decode!(output)["data"]
    [member] = data["members"]

    assert member["ownership"] == "borrowed"
    assert member["rel_path"] == nil
    assert Path.type(member["path"]) == :absolute

    assert member["path"] ==
             Path.join([Path.dirname(config.data_dir), "work", "a", "main", "a"])

    assert member["branch"] == "main"
    assert member["ref"] == "main"
    assert File.dir?(member["git_dir"])
    assert File.dir?(member["git_common_dir"])

    assert data["shape"] == [
             %{
               "name" => "a",
               "repo_identity" => Repos.get!(config, "a").remote_key,
               "ownership" => "borrowed",
               "role" => nil,
               "location" => Path.expand(member["path"])
             }
           ]
  end

  test "missing or invalid marker falls back to indexed branch metadata", %{} do
    {_, 0} = cli(["workspace", "new", "marker", "--own", "a@main", "--json"])
    {output, 0} = cli(["workspace", "manifest", "a@marker", "--json"])
    data = Jason.decode!(output)["data"]
    root = data["path"]
    [member] = data["members"]

    assert member["ref"] == "main"
    assert member["base"] == "origin/main"

    marker = Path.join(root, ".gitspace.json")
    File.write!(marker, "not json\n")

    {invalid, 0} = cli(["workspace", "manifest", "a@marker", "--json"])
    invalid_member = hd(Jason.decode!(invalid)["data"]["members"])
    assert invalid_member["ref"] == invalid_member["branch"]
    assert invalid_member["base"] == "origin/main"

    File.rm!(marker)

    {missing, 0} = cli(["workspace", "manifest", "a@marker", "--json"])
    missing_member = hd(Jason.decode!(missing)["data"]["members"])
    assert missing_member["ref"] == missing_member["branch"]
    assert missing_member["base"] == "origin/main"
  end

  test "broken .git metadata and missing checkouts report not_found" do
    {_, 0} = cli(["workspace", "new", "broken", "--own", "a@main", "--json"])
    {output, 0} = cli(["workspace", "manifest", "a@broken", "--json"])
    root = Jason.decode!(output)["data"]["path"]
    member = Path.join(root, "a")

    File.write!(Path.join(member, ".git"), "not a gitfile\n")

    {broken, 3} = cli(["workspace", "manifest", "a@broken", "--json"])
    error = Jason.decode!(broken)["error"]
    assert error["code"] == "not_found"
    assert error["hint"] =~ "gitspace doctor reindex"

    File.rm_rf!(member)

    {missing, 3} = cli(["workspace", "manifest", "a@broken", "--json"])
    error = Jason.decode!(missing)["error"]
    assert error["code"] == "not_found"
    assert error["hint"] =~ "gitspace doctor reindex"
  end

  test "target resolution matches show and status, including omitted target" do
    {_, 0} = cli(["workspace", "new", "demo", "--own", "a", "--json"])
    {output, 0} = cli(["workspace", "manifest", "a@demo", "--json"])
    root = Jason.decode!(output)["data"]["path"]

    File.cd!(root, fn ->
      {cwd_output, 0} = cli(["workspace", "manifest", "--json"])
      assert Jason.decode!(cwd_output)["data"]["path"] == root
    end)

    File.cd!(Path.join(root, "a"), fn ->
      {member_output, 0} = cli(["workspace", "manifest", ".", "--json"])
      assert Jason.decode!(member_output)["data"]["path"] == root

      {explicit_member, 2} = cli(["workspace", "manifest", "a@demo:a", "--json"])
      assert Jason.decode!(explicit_member)["error"]["message"] =~ "workspace target required"
    end)

    {project_output, 2} = cli(["workspace", "manifest", "a", "--json"])
    assert Jason.decode!(project_output)["error"]["code"] == "usage"
  end

  test "ambiguous topics use the shared target error", %{} do
    {_, 0} = cli(["workspace", "new", "a@dup", "--own", "a", "--json"])
    {_, 0} = cli(["project", "new", "p2", "--repo", "b", "--json"])
    {_, 0} = cli(["workspace", "new", "p2@dup", "--own", "b", "--json"])

    {output, 3} = cli(["workspace", "manifest", "dup", "--json"])
    error = Jason.decode!(output)["error"]

    assert error["code"] == "ambiguous"
    assert error["hint"] =~ "a@dup"
    assert error["hint"] =~ "p2@dup"
  end

  test "missing or empty index points to doctor reindex", %{config: config} do
    {output, 3} = cli(["workspace", "manifest", "a@missing", "--json"])
    assert Jason.decode!(output)["error"]["hint"] =~ "gitspace doctor reindex"

    Gitspace.Index.stop()
    File.rm!(Config.db_path(config))

    {missing_output, 3} = cli(["workspace", "manifest", "a@missing", "--json"])
    error = Jason.decode!(missing_output)["error"]
    assert error["code"] == "not_found"
    assert error["hint"] =~ "gitspace doctor reindex"
  end

  test "manifest -v stays a view flag while --trace still traces git" do
    {_, 0} = cli(["workspace", "new", "demo", "--own", "a", "--json"])

    for flag <- ["-v", "--verbose"] do
      {{code, stderr}, _stdout} =
        ExUnit.CaptureIO.with_io(fn ->
          ExUnit.CaptureIO.with_io(:stderr, fn ->
            Gitspace.CLI.run(["workspace", "manifest", "a@demo", flag, "--json"])
          end)
        end)

      assert code == 0
      refute stderr =~ "$ ("
      refute stderr =~ "git"
    end

    {{code, stderr}, _stdout} =
      ExUnit.CaptureIO.with_io(fn ->
        ExUnit.CaptureIO.with_io(:stderr, fn ->
          Gitspace.CLI.run(["workspace", "manifest", "a@demo", "--trace-git", "--json"])
        end)
      end)

    assert code == 0
    assert stderr =~ "$ ("
    assert stderr =~ "git"
  end

  defp cli(args) do
    {code, output} = ExUnit.CaptureIO.with_io(fn -> Gitspace.CLI.run(args) end)
    {output, code}
  end
end
