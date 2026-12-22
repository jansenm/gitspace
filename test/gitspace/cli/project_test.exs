defmodule Gitspace.CLI.ProjectTest do
  use Gitspace.IndexCase, async: false

  alias Gitspace.{Config, Fixtures, Projects, Repos}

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

    for name <- ["a", "b", "c", "vemags"] do
      source = Fixtures.source_repo!()
      {:ok, _} = Repos.add(config, Fixtures.repo_url(source), name: name)
    end

    {:ok, config: config}
  end

  test "project new, ls and show define a named set of repositories", %{config: config} do
    {created, 0} =
      cli([
        "project",
        "new",
        "vemags-project",
        "--repo",
        "a",
        "--repo",
        "b",
        "--description",
        "VEMAGS services",
        "--json"
      ])

    project = Jason.decode!(created)["data"]
    assert project["name"] == "vemags-project"
    assert project["path"] == Path.join([config.projects_root, "vemags-project"])
    assert Enum.map(project["members"], & &1["slug"]) == ["a", "b"]
    assert File.dir?(project["path"])
    assert File.exists?(Path.join(project["path"], ".gitspace-project.json"))

    {listed, 0} = cli(["project", "ls", "--json"])
    assert [project] = Jason.decode!(listed)["data"]["projects"]
    assert Enum.map(project["repos"], & &1["slug"]) == ["a", "b"]
    refute Map.has_key?(project, "members")
    assert project["workspace_names"] == []

    {shown, 0} = cli(["project", "show", "vemags-project", "--json"])
    assert Jason.decode!(shown)["data"]["description"] == "VEMAGS services"

    {_removed, 0} = cli(["project", "remove", "vemags-project", "b", "--json"])
    {shown, 0} = cli(["project", "show", "vemags-project", "--json"])
    assert Enum.map(Jason.decode!(shown)["data"]["members"], & &1["slug"]) == ["a"]

    {_added, 0} = cli(["project", "add", "vemags-project", "b", "--json"])
    {shown, 0} = cli(["project", "show", "vemags-project", "--json"])
    assert length(Jason.decode!(shown)["data"]["members"]) == 2
  end

  test "show project and project show share data and verbosity views", %{config: config} do
    {_created, 0} =
      cli([
        "project",
        "new",
        "shown-project",
        "--repo",
        "a",
        "--repo",
        "b",
        "--description",
        "shown description",
        "--config-repo",
        "c",
        "--json"
      ])

    {_workspace, 0} =
      cli(["workspace", "new", "shown-project@dev", "--own", "a", "--json"])

    {show_text, 0} = cli(["show", "project:shown-project"])
    {alias_text, 0} = cli(["project", "show", "shown-project"])
    assert show_text == alias_text
    assert show_text =~ ~r/^shown-project$/m
    assert show_text =~ ~r/^  path:\s+/m
    assert show_text =~ ~r/^  description:\s+shown description$/m
    assert show_text =~ ~r/^  config repo:\s+c$/m
    refute show_text =~ "MEMBER"
    refute show_text =~ "workspaces:"

    {verbose, 0} = cli(["show", "project:shown-project", "-v"])
    assert verbose =~ "MEMBER"
    assert verbose =~ "URL"
    assert verbose =~ "STATE"
    assert verbose =~ "workspaces:"
    assert verbose =~ "shown-project@dev"
    assert {alias_verbose, 0} = cli(["project", "show", "shown-project", "-v"])
    assert alias_verbose == verbose

    {complete, 0} = cli(["show", "project:shown-project", "-vv"])
    assert complete =~ ~r/^  source:\s+explicit$/m
    assert complete =~ "REMOTE KEY"
    assert complete =~ "MARKER"
    assert complete =~ "shown-project@dev"
    assert complete =~ config.projects_root

    {show_json, 0} = cli(["show", "project:shown-project", "--json"])
    {alias_json, 0} = cli(["project", "show", "shown-project", "--json"])
    {verbose_json, 0} = cli(["show", "project:shown-project", "-vv", "--json"])
    data = Jason.decode!(show_json)["data"]
    assert data["name"] == "shown-project"
    assert data == Jason.decode!(alias_json)["data"]
    assert data == Jason.decode!(verbose_json)["data"]
    assert Jason.decode!(alias_json)["data"]["members"] |> Enum.map(& &1["slug"]) == ["a", "b"]
  end

  test "project ls prints a table and -v a compact wrapped overview", %{config: config} do
    {_created, 0} =
      cli([
        "project",
        "new",
        "verbose-project",
        "--repo",
        "a",
        "--repo",
        "b",
        "--repo",
        "vemags",
        "--config-repo",
        "c",
        "--description",
        "VEMAGS services",
        "--branch-template",
        "feature/{topic}",
        "--default-ref",
        "origin/main",
        "--json"
      ])

    {_workspace, 0} =
      cli(["workspace", "new", "verbose-project@dev", "--own", "a", "--own", "b", "--json"])

    {_minimal, 0} = cli(["project", "new", "minimal-project", "--repo", "a", "--json"])

    {plain, 0} = cli(["project", "ls"])
    assert plain =~ "NAME"
    assert plain =~ "WORKSPACES"
    assert plain =~ "PATH"
    refute plain =~ "MEMBERS"
    refute plain =~ "DIRTY"
    assert plain =~ "verbose-project"
    assert plain =~ "minimal-project"

    previous_columns = System.get_env("COLUMNS")
    System.put_env("COLUMNS", "30")

    on_exit(fn ->
      if previous_columns do
        System.put_env("COLUMNS", previous_columns)
      else
        System.delete_env("COLUMNS")
      end
    end)

    {overview, 0} = cli(["project", "ls", "-v"])
    {leading, 0} = cli(["-v", "project", "ls"])
    assert leading =~ "verbose-project\n"
    assert leading =~ "repos:"
    assert overview =~ "verbose-project\n"
    assert overview =~ "  path:"
    assert overview =~ "  description:     VEMAGS services"
    assert overview =~ "  repos:           a, b,"
    assert overview =~ "  config repo:     c"
    assert overview =~ "  branch template: feature/{topic}"
    assert overview =~ "  default ref:     origin/main"
    assert overview =~ "  workspaces:      1"
    assert overview =~ String.duplicate(" ", 19) <> "vemags"
    refute overview =~ "source:"
    refute overview =~ "verbose-project@dev"

    [minimal | _] =
      overview |> String.split("\n\n") |> Enum.filter(&String.starts_with?(&1, "minimal-project"))

    assert minimal =~ ~r/  repos:\s+a/
    refute minimal =~ "description:"
    refute minimal =~ "config repo:"
    refute minimal =~ "branch template:"
    refute minimal =~ "default ref:"
    refute minimal =~ "source:"
    assert minimal =~ ~r/  workspaces:\s+0/

    {:ok, repo_a} = Repos.get(config, "a")
    {:ok, repo_b} = Repos.get(config, "b")
    {:ok, repo_c} = Repos.get(config, "c")

    {complete, 0} = cli(["project", "ls", "-vv"])
    assert complete =~ "source:"
    assert complete =~ "explicit"
    assert complete =~ "config repo:"
    assert complete =~ "    c  #{repo_c.remote_url}"
    assert complete =~ "repos:"

    assert Enum.any?(
             String.split(complete, "\n"),
             &(String.contains?(&1, repo_a.remote_url) and String.trim_leading(&1) =~ ~r/^a\s/)
           )

    assert Enum.any?(
             String.split(complete, "\n"),
             &(String.contains?(&1, repo_b.remote_url) and String.trim_leading(&1) =~ ~r/^b\s/)
           )

    assert complete =~ "branch template: feature/{topic}"
    assert complete =~ "default ref:     origin/main"
    assert complete =~ "workspaces:"
    assert complete =~ "    verbose-project@dev"
    refute complete =~ "workspaces:      1"

    [minimal_complete | _] =
      complete |> String.split("\n\n") |> Enum.filter(&String.starts_with?(&1, "minimal-project"))

    assert minimal_complete =~ ~r/description:\s+-/
    assert minimal_complete =~ ~r/config repo:\s+-/
    assert minimal_complete =~ ~r/branch template:\s+-/
    assert minimal_complete =~ ~r/default ref:\s+-/
    assert minimal_complete =~ ~r/workspaces:\s+-/

    {json, 0} = cli(["project", "ls", "--json"])
    data = Jason.decode!(json)["data"]
    refute Map.has_key?(data, "verbose")
    refute Map.has_key?(data, "verbose_level")
    project = Enum.find(data["projects"], &(&1["name"] == "verbose-project"))
    assert Enum.map(project["repos"], & &1["slug"]) == ["a", "b", "vemags"]
    assert project["config_repo"]["slug"] == "c"
    assert project["config_repo"]["remote_url"] == repo_c.remote_url
    assert project["branch_template"] == "feature/{topic}"
    assert project["default_ref"] == "origin/main"
    assert project["workspace_names"] == ["verbose-project@dev"]
    assert project["workspaces"] == 1
    refute Map.has_key?(project, "members")
    refute Map.has_key?(project, "dirty")
    refute Map.has_key?(project, "stale")

    {json_verbose, 0} = cli(["project", "ls", "-vv", "--json"])
    verbose_data = Jason.decode!(json_verbose)["data"]
    assert verbose_data == data
    verbose_project = Enum.find(verbose_data["projects"], &(&1["name"] == "verbose-project"))
    assert verbose_project["repo_count"] == nil
    assert Enum.map(verbose_project["repos"], & &1["slug"]) == ["a", "b", "vemags"]
  end

  test "co checks out a project topic and --only narrows it", %{config: config} do
    {_project, 0} =
      cli(["project", "new", "vemags", "--repo", "a", "--repo", "b", "--json"])

    {created, 0} =
      cli(["co", "vemags", "--topic", "MT4711", "--json"])

    data = Jason.decode!(created)["data"]
    assert data["workspace"] == "vemags@MT4711"
    assert data["path"] == Path.join([config.projects_root, "vemags", "MT4711"])
    assert Enum.map(data["members"], & &1["repo"]) |> Enum.sort() == ["a", "b"]
    assert Enum.all?(data["members"], &(&1["branch"] == "feature/MT4711"))
    assert Enum.all?(data["members"], &File.dir?(&1["path"]))

    {path_output, 0} = cli(["path", "vemags@MT4711", "--json"])
    assert Jason.decode!(path_output)["data"]["path"] == data["path"]

    {again, 0} =
      cli(["co", "vemags", "--topic", "MT4711", "--only", "a", "--json"])

    again_data = Jason.decode!(again)["data"]
    actions = Map.new(again_data["members"], &{&1["repo"], &1["action"]})
    assert actions["a"] == "kept"
    assert actions["b"] == "kept"
  end

  test "adding a project member does not disturb existing checkouts" do
    {_project, 0} =
      cli(["project", "new", "vemags", "--repo", "a", "--json"])

    {_first, 0} =
      cli(["co", "vemags", "--topic", "MT4711", "--json"])

    {_added, 0} = cli(["project", "add", "vemags", "b", "--json"])

    {output, 0} =
      cli(["co", "vemags", "--topic", "MT4711", "--json"])

    actions = Map.new(Jason.decode!(output)["data"]["members"], &{&1["repo"], &1["action"]})
    assert actions["a"] == "kept"
    assert actions["b"] == "created"

    {_added, 0} = cli(["project", "add", "vemags", "c", "--json"])

    # Existing members are ignored even when the requested branch mode differs.
    {output, 0} = cli(["co", "vemags", "--topic", "MT4711", "--json"])
    members = Jason.decode!(output)["data"]["members"]
    actions = Map.new(members, &{&1["repo"], &1["action"]})
    assert actions["a"] == "kept"
    assert actions["b"] == "kept"
    assert actions["c"] == "created"

    c = Enum.find(members, &(&1["repo"] == "c"))
    assert c["branch"] == "feature/MT4711"
  end

  test "co supports --exclude and rejects --only with --exclude" do
    {_project, 0} =
      cli(["project", "new", "vemags", "--repo", "a", "--repo", "b", "--json"])

    {created, 0} =
      cli(["co", "vemags", "--topic", "partial", "--exclude", "b", "--json"])

    assert [member] = Jason.decode!(created)["data"]["members"]
    assert member["repo"] == "a"

    {output, 2} =
      cli([
        "co",
        "vemags",
        "--topic",
        "nope",
        "--only",
        "a",
        "--exclude",
        "b",
        "--json"
      ])

    assert Jason.decode!(output)["error"]["code"] == "usage"
  end

  test "a project and a repository may share a name" do
    {output, 0} =
      cli(["project", "new", "vemags", "--repo", "vemags", "--json"])

    project = Jason.decode!(output)["data"]
    assert project["name"] == "vemags"
    assert [member] = project["members"]
    assert member["slug"] == "vemags"

    {co, 0} = cli(["co", "vemags@main", "--topic", "dev", "--json"])
    data = Jason.decode!(co)["data"]
    assert data["workspace"] == "vemags@dev"
    assert [member] = data["members"]
    assert member["repo"] == "vemags"
  end

  test "project new --at uses the exact project directory" do
    parent = Fixtures.tmp_dir!("customer")
    path = Path.join(parent, "acme")

    {created, 0} =
      cli(["project", "new", "acme", "--at", path, "--json"])

    assert Jason.decode!(created)["data"]["path"] == path
    assert File.exists?(Path.join(path, ".gitspace-project.json"))

    {bad, 2} = cli(["project", "new", "other", "--at", parent, "--json"])
    assert Jason.decode!(bad)["error"]["code"] == "usage"

    {list, 0} = cli(["project", "ls"])
    assert list =~ path
  end

  test "project new rejects symlinked parents and sync-root paths", %{config: _config} do
    real = Fixtures.tmp_dir!("physical-project-parent")
    links = Fixtures.tmp_dir!("project-links")
    link = Path.join(links, "linked")
    File.ln_s!(real, link)

    {output, 5} =
      cli(["project", "new", "acme", "--at", Path.join(link, "acme"), "--json"])

    error = Jason.decode!(output)["error"]
    assert error["code"] == "refused"
    assert error["message"] =~ "symlink"
    refute File.exists?(Path.join(real, "acme"))

    sync_parent = Path.join(Fixtures.tmp_dir!("sync-parent"), "Dropbox")
    File.mkdir_p!(sync_parent)

    {output, 5} =
      cli(["project", "new", "synced", "--at", Path.join(sync_parent, "synced"), "--json"])

    error = Jason.decode!(output)["error"]
    assert error["code"] == "refused"
    assert error["message"] =~ "file-sync"
    refute File.exists?(Path.join(sync_parent, "synced"))
  end

  test "repo add --project links the repository" do
    source = Fixtures.source_repo!()

    {output, 0} =
      cli([
        "repo",
        "add",
        Fixtures.repo_url(source),
        "--name",
        "new-repo",
        "--project",
        "grouped",
        "--no-fetch",
        "--json"
      ])

    assert Jason.decode!(output)["data"]["project"] == "grouped"

    {shown, 0} = cli(["project", "show", "grouped", "--json"])
    assert Enum.map(Jason.decode!(shown)["data"]["members"], & &1["slug"]) == ["new-repo"]

    {list, 0} = cli(["repo", "ls"])
    assert list =~ "PROJECT"
    assert list =~ "grouped"

    {remove, 5} = cli(["repo", "rm", "new-repo", "--force", "--yes", "--json"])
    assert Jason.decode!(remove)["error"]["code"] == "refused"
  end

  test "project edit changes and clears the description", %{config: config} do
    {_, 0} = cli(["project", "new", "vemags", "--description", "initial", "--json"])

    {output, 0} = cli(["project", "edit", "vemags", "--description", "changed", "--json"])
    data = Jason.decode!(output)["data"]
    assert data["description"] == "changed"

    {shown, 0} = cli(["project", "show", "vemags", "--json"])
    assert Jason.decode!(shown)["data"]["description"] == "changed"

    {output, 0} = cli(["project", "edit", "vemags", "--clear-description", "--json"])
    assert Jason.decode!(output)["data"]["description"] == nil

    assert {:ok, project} = Projects.get(config, "vemags")
    assert is_nil(project.description)

    {output, 2} =
      cli(["project", "edit", "vemags", "--description", "x", "--clear-description", "--json"])

    assert Jason.decode!(output)["error"]["code"] == "usage"
  end

  test "project rm refuses while workspaces exist" do
    {_project, 0} =
      cli(["project", "new", "vemags", "--repo", "a", "--json"])

    {_co, 0} = cli(["co", "vemags@main", "--topic", "dev", "--json"])

    {output, 5} = cli(["project", "rm", "vemags", "--json"])
    error = Jason.decode!(output)["error"]
    assert error["code"] == "refused"
    assert error["hint"] =~ "vemags@dev"

    {forced, 0} = cli(["project", "rm", "vemags", "--force", "--json"])
    assert Jason.decode!(forced)["data"]["workspaces_kept"] == 1
    assert File.dir?(Path.join([Config.load!().projects_root, "vemags", "dev", "a"]))
  end

  test "project rm removes an otherwise empty project directory", %{config: config} do
    {created, 0} = cli(["project", "new", "empty-project", "--repo", "a", "--json"])
    path = Jason.decode!(created)["data"]["path"]

    {output, 0} = cli(["project", "rm", "empty-project", "--json"])
    data = Jason.decode!(output)["data"]

    assert data["directory_removed"]
    refute File.exists?(path)
    assert {:error, _} = Projects.get(config, "empty-project")
  end

  test "project rm --keep-directory leaves the project directory" do
    {created, 0} = cli(["project", "new", "kept-project", "--repo", "a", "--json"])
    path = Jason.decode!(created)["data"]["path"]

    {output, 0} = cli(["project", "rm", "kept-project", "--keep-directory", "--json"])
    data = Jason.decode!(output)["data"]

    refute data["directory_removed"]
    assert File.dir?(path)
    assert File.exists?(Path.join(path, Projects.marker_filename()))
  end

  test "project rm keeps a directory with other content" do
    {created, 0} = cli(["project", "new", "busy-project", "--repo", "a", "--json"])
    path = Jason.decode!(created)["data"]["path"]
    notes = Path.join(path, "notes.txt")
    File.write!(notes, "keep me\n")

    {output, 0} = cli(["project", "rm", "busy-project", "--json"])
    data = Jason.decode!(output)["data"]

    refute data["directory_removed"]
    assert File.read!(notes) == "keep me\n"
  end

  defp cli(args) do
    {code, output} = ExUnit.CaptureIO.with_io(fn -> Gitspace.CLI.run(args) end)
    {output, code}
  end
end
