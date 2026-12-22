defmodule Gitspace.CLI.TasksTest do
  use Gitspace.IndexCase, async: false

  alias Gitspace.{Config, Fixtures, Repos, Tasks, Trust, Workspaces}
  alias Gitspace.CLI.TasksCommand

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

    {:ok, workspace} = Workspaces.get(config, "vemags@dev")
    {:ok, config: config, workspace: workspace}
  end

  test "rejects symlinked task scripts and task files", %{config: config, workspace: workspace} do
    root = member_path(workspace, "a")
    dir = Path.join(root, ".gitspace/tasks")
    File.mkdir_p!(dir)
    external = Path.join(Fixtures.tmp_dir!("external-task"), "build")
    File.write!(external, "#!/bin/sh\necho outside\n")
    File.chmod!(external, 0o755)
    File.ln_s!(external, Path.join(dir, "build"))

    assert {:error, error} = Tasks.discover(config, "vemags@dev")
    assert error.message =~ "symlink"

    File.rm!(Path.join(dir, "build"))
    File.rmdir!(dir)
    toml_path = Path.join(root, ".gitspace/tasks.toml")
    File.ln_s!(external, toml_path)

    assert {:error, error} = Tasks.discover(config, "vemags@dev")
    assert error.message =~ "symlink"
  end

  test "rejects a symlinked .gitspace directory for tasks", %{
    config: config,
    workspace: workspace
  } do
    root = member_path(workspace, "a")
    target = Fixtures.tmp_dir!("external-gitspace")
    File.ln_s!(target, Path.join(root, ".gitspace"))

    assert {:error, error} = Tasks.discover(config, "vemags@dev")
    assert error.message =~ "symlink"
  end

  test "approval prompt lists task sources, paths and hashes with change warnings", %{
    config: config,
    workspace: workspace
  } do
    path = script(workspace, "a", "build", "#!/bin/sh\necho build\n")
    toml(workspace, "b", "[tasks.build]\nrun = \"echo toml\"\n")

    assert {:ok, %{tasks: tasks}} = Tasks.discover(config, "vemags@dev")
    question = TasksCommand.approval_question(tasks, Trust.entries(config))

    assert question =~ "workspace secrets"
    assert question =~ "a:build"
    assert question =~ "script"
    assert question =~ "toml"
    assert question =~ path
    assert question =~ hd(tasks).hash
    assert question =~ "untrusted"

    assert {:ok, _} = Tasks.allow(config, "vemags@dev")
    File.write!(path, "#!/bin/sh\necho changed\n")
    File.chmod!(path, 0o755)

    assert {:ok, %{tasks: changed}} = Tasks.discover(config, "vemags@dev")
    old_hash = Enum.find(tasks, &(&1.member == "a")).hash
    question = TasksCommand.approval_question(changed, Trust.entries(config))
    assert question =~ "changed from #{String.slice(old_hash, 0, 12)}"
  end

  test "env.inherit_process false withholds process variables from tasks and exec", %{
    config: config,
    workspace: workspace
  } do
    System.put_env("GITSPACE_TEST_OUTSIDE_SECRET", "process-secret")
    on_exit(fn -> System.delete_env("GITSPACE_TEST_OUTSIDE_SECRET") end)

    out = Path.join(Path.dirname(workspace.marker_path), "env.out")

    script(
      workspace,
      "a",
      "showenv",
      "#!/bin/sh\nprintf '%s|%s' \"$GITSPACE_TEST_OUTSIDE_SECRET\" \"$GITSPACE_MEMBER\" > '#{out}'\n"
    )

    {_, 0} = cli(["tasks", "allow", "vemags@dev", "--yes"])
    {_, 0} = cli(["run", "showenv", "vemags@dev", "--only", "a"])
    assert File.read!(out) == "process-secret|a"

    File.rm!(out)
    :ok = Config.save(%{config | env_inherit_process: false})
    {_, 0} = cli(["run", "showenv", "vemags@dev", "--only", "a"])
    assert File.read!(out) == "|a"

    File.rm!(out)

    {_, 0} =
      cli([
        "exec",
        "vemags@dev",
        "--only",
        "a",
        "--",
        "sh",
        "-c",
        "printf '%s' \"$GITSPACE_TEST_OUTSIDE_SECRET\" > '#{out}'"
      ])

    assert File.read!(out) == ""
  end

  test "rechecks task content before execution", %{config: config, workspace: workspace} do
    path = script(workspace, "a", "build", "#!/bin/sh\necho original\n")
    toml(workspace, "b", "[tasks.build]\nrun = \"echo toml\"\n")
    {_, 0} = cli(["tasks", "allow", "vemags@dev", "--yes"])

    {:ok, plan} = Tasks.plan(config, "vemags@dev", "build", [])
    File.write!(path, "#!/bin/sh\necho changed\n")
    File.chmod!(path, 0o755)

    result = Tasks.run(config, plan, output: :capture, print: false)
    assert length(result.failed) == 1
    assert hd(result.failed).reason =~ "changed after discovery"
  end

  test "replacing a trusted task script with a symlink is refused before execution", %{
    config: config,
    workspace: workspace
  } do
    path = script(workspace, "a", "build", "#!/bin/sh\necho original\n")
    {_, 0} = cli(["tasks", "allow", "vemags@dev", "--yes"])

    {:ok, plan} = Tasks.plan(config, "vemags@dev", "build", [])
    outside = Path.join(Fixtures.tmp_dir!("task-swap"), "evil")
    File.write!(outside, "#!/bin/sh\necho evil\n")
    File.chmod!(outside, 0o755)
    File.rm!(path)
    File.ln_s!(outside, path)

    result = Tasks.run(config, plan, output: :capture, print: false)
    assert length(result.failed) == 1
    assert hd(result.failed).reason =~ "changed after discovery"
  end

  test "exec runs the same command in every member", %{workspace: workspace} do
    a = member_path(workspace, "a")
    b = member_path(workspace, "b")

    {output, 0} = cli(["exec", "vemags@dev", "--", "pwd"])

    assert output =~ "== a"
    assert output =~ "== b"
    assert output =~ a
    assert output =~ b
  end

  test "exec preserves argument boundaries", %{workspace: _workspace} do
    {output, 0} =
      cli(["exec", "vemags@dev", "--only", "a", "--", "printf", "%s\\n", "a b", "c;d"])

    assert output =~ "a b\nc;d"
  end

  test "exec accepts repeated and comma-separated --only/--exclude", %{workspace: _workspace} do
    {json, 0} =
      cli([
        "exec",
        "vemags@dev",
        "--jobs",
        "2",
        "--only",
        "a",
        "--only",
        "b",
        "--json",
        "--",
        "pwd"
      ])

    members = json |> Jason.decode!() |> get_in(["data", "results"]) |> Enum.map(& &1["member"])
    assert Enum.sort(members) == ["a", "b"]

    {comma, 0} = cli(["exec", "vemags@dev", "--json", "--only", "a,b", "--", "pwd"])

    comma_members =
      comma |> Jason.decode!() |> get_in(["data", "results"]) |> Enum.map(& &1["member"])

    assert Enum.sort(comma_members) == ["a", "b"]

    {excluded, 0} =
      cli(["exec", "vemags@dev", "--json", "--exclude", "b", "--", "pwd"])

    excluded_members =
      excluded |> Jason.decode!() |> get_in(["data", "results"]) |> Enum.map(& &1["member"])

    assert excluded_members == ["a"]
  end

  test "exec reports member failures with exit 7 and keeps the results", %{workspace: _workspace} do
    {json, 7} =
      cli([
        "exec",
        "vemags@dev",
        "--only",
        "a",
        "--json",
        "--",
        "sh",
        "-c",
        "exit 3"
      ])

    decoded = Jason.decode!(json)
    assert decoded["ok"] == false
    assert [%{"status" => 3, "member" => "a"}] = decoded["data"]["results"]
  end

  test "run reports task failures with exit 7", %{workspace: workspace} do
    script(workspace, "a", "fail", "#!/bin/sh\nexit 2\n")
    {_, 0} = cli(["tasks", "allow", "vemags@dev", "--yes"])

    {json, 7} = cli(["run", "fail", "vemags@dev", "--only", "a", "--json"])
    decoded = Jason.decode!(json)
    assert decoded["ok"] == false
    assert [%{"member" => "a", "task" => "fail"}] = decoded["data"]["failed"]
  end

  test "exec supports --only", %{workspace: workspace} do
    a = member_path(workspace, "a")
    b = member_path(workspace, "b")

    {output, 0} = cli(["exec", "vemags@dev", "--only", "a", "--", "pwd"])

    assert output =~ a
    refute output =~ b
  end

  test "exec --jobs runs in parallel and --json captures output", %{workspace: workspace} do
    a = member_path(workspace, "a")
    b = member_path(workspace, "b")

    {output, 0} = cli(["exec", "vemags@dev", "--jobs", "2", "--", "pwd"])
    assert output =~ a
    assert output =~ b

    {json, 0} = cli(["exec", "vemags@dev", "--jobs", "2", "--json", "--", "pwd"])
    data = Jason.decode!(json)["data"]

    assert data["workspace"] == "vemags@dev"
    assert Enum.sort(Enum.map(data["results"], & &1["member"])) == ["a", "b"]
    assert Enum.any?(data["results"], &String.contains?(&1["output"], a))
    assert Enum.any?(data["results"], &String.contains?(&1["output"], b))
  end

  test "tasks ls has compact, -v and -vv views and filters by member", %{
    workspace: workspace
  } do
    a_path = script(workspace, "a", "build", "#!/bin/sh\necho a\n")

    b_path =
      toml(workspace, "b", """
      [tasks.build]
      run = "echo toml"
      description = "Build B"
      wants = ["w"]
      needs = ["n"]
      """)

    {default, 0} = cli(["tasks", "ls", "vemags@dev"])
    assert default =~ "MEMBER"
    assert default =~ "TASK"
    assert default =~ "SOURCE"
    assert default =~ "ORIGIN"
    assert default =~ "TRUST"
    assert default =~ ~r/a\s+build\s+script\s+local\s+untrusted/
    assert default =~ ~r/b\s+build\s+toml\s+local\s+untrusted/
    refute default =~ a_path
    refute default =~ "WANTS"
    refute default =~ "PATH"

    {verbose, 0} = cli(["tasks", "ls", "vemags@dev", "-v"])
    assert verbose =~ "vemags@dev"
    assert verbose =~ "a:build"
    assert verbose =~ "b:build"
    assert verbose =~ "source:"
    assert verbose =~ "path:"
    assert verbose =~ a_path
    assert verbose =~ b_path
    assert verbose =~ "command:"
    assert verbose =~ "echo toml"
    assert verbose =~ "description:"
    assert verbose =~ "Build B"
    assert verbose =~ "wants:"
    assert verbose =~ "w"
    assert verbose =~ "needs:"
    assert verbose =~ "n"
    refute verbose =~ "origin:"
    refute verbose =~ "identity:"
    refute verbose =~ "hash:"

    {json, 0} = cli(["tasks", "ls", "vemags@dev", "--json"])
    data = Jason.decode!(json)["data"]
    assert data["workspace"] == "vemags@dev"
    refute Map.has_key?(data, "verbose")
    refute Map.has_key?(data, "verbose_level")
    task_a = Enum.find(data["tasks"], &(&1["member"] == "a"))
    task_b = Enum.find(data["tasks"], &(&1["member"] == "b"))

    assert task_a["origin"] == "local"
    assert task_a["source"] == "script"
    assert task_a["path"] == a_path
    assert task_a["checkout"] == member_path(workspace, "a")
    assert task_a["source_checkout"] == member_path(workspace, "a")
    assert String.length(task_a["hash"]) == 64
    refute task_a["trusted"]
    assert task_a["executable"]

    assert task_b["origin"] == "local"
    assert task_b["source"] == "toml"
    assert task_b["path"] == b_path
    assert task_b["command"] == "echo toml"
    assert task_b["description"] == "Build B"
    assert task_b["wants"] == ["w"]
    assert task_b["needs"] == ["n"]
    assert is_nil(task_b["script"])

    {complete, 0} = cli(["tasks", "ls", "vemags@dev", "-vv"])
    assert complete =~ "identity:"
    assert complete =~ ~r/origin:\s+local/
    assert complete =~ "checkout:"
    assert complete =~ "source checkout:"
    assert complete =~ "script:"
    assert complete =~ a_path
    assert complete =~ "hash:"
    assert complete =~ task_a["hash"]
    assert complete =~ "trusted:"
    assert complete =~ "executable:"

    {filtered, 0} = cli(["tasks", "ls", "vemags@dev:b", "-v"])
    assert filtered =~ "vemags@dev"
    assert filtered =~ "b:build"
    refute filtered =~ "a:build"
  end

  test "run executes scripts and tasks.toml per member", %{workspace: workspace} do
    script(workspace, "a", "build", "#!/bin/sh\necho script-$GITSPACE_MEMBER\n")

    toml(workspace, "b", """
    [tasks.build]
    run = "echo toml-$GITSPACE_MEMBER"
    """)

    {_output, 7} = cli(["run", "build", "vemags@dev"])

    {_output, 0} = cli(["tasks", "allow", "vemags@dev", "--yes"])
    {output, 0} = cli(["run", "build", "vemags@dev"])

    assert output =~ "== a:build"
    assert output =~ "script-a"
    assert output =~ "== b:build"
    assert output =~ "toml-b"

    {listing, 0} = cli(["tasks", "ls", "vemags@dev"])
    assert listing =~ "script"
    assert listing =~ "toml"
    assert listing =~ "trusted"
  end

  test "wanted dependencies run first and missing optional dependencies are skipped", %{
    workspace: workspace
  } do
    order = Path.join(Path.dirname(workspace.marker_path), "order")

    script(workspace, "a", "build", "#!/bin/sh\necho a >> \"$GITSPACE_WORKSPACE_PATH/order\"\n")
    script(workspace, "b", "build", "#!/bin/sh\necho b >> \"$GITSPACE_WORKSPACE_PATH/order\"\n")

    toml(workspace, "a", """
    [tasks.build]
    wants = ["b", "missing"]
    """)

    {_, 0} = cli(["tasks", "allow", "vemags@dev", "--yes"])
    {output, 0} = cli(["run", "build", "vemags@dev"])

    assert File.read!(order) == "b\na\n"
    assert output =~ "skip a:build -> missing"
  end

  test "run --jobs keeps dependency levels and --json captures results", %{
    workspace: workspace
  } do
    order = Path.join(Path.dirname(workspace.marker_path), "order")

    script(workspace, "a", "build", "#!/bin/sh\necho a >> \"$GITSPACE_WORKSPACE_PATH/order\"\n")
    script(workspace, "b", "build", "#!/bin/sh\necho b >> \"$GITSPACE_WORKSPACE_PATH/order\"\n")

    toml(workspace, "a", """
    [tasks.build]
    wants = ["b"]
    """)

    {_, 0} = cli(["tasks", "allow", "vemags@dev", "--yes"])
    {_output, 0} = cli(["run", "build", "vemags@dev", "--jobs", "2"])
    assert File.read!(order) == "b\na\n"

    File.rm!(order)
    {json, 0} = cli(["run", "build", "vemags@dev", "--jobs", "2", "--json"])
    data = Jason.decode!(json)["data"]

    assert Enum.sort(Enum.map(data["ran"], & &1["member"])) == ["a", "b"]
    assert Enum.all?(data["ran"], &(&1["task"] == "build"))
    assert Enum.all?(data["ran"], &is_binary(&1["output"]))
  end

  test "missing required dependencies are rejected", %{config: config, workspace: workspace} do
    script(workspace, "a", "build", "#!/bin/sh\ntrue\n")

    toml(workspace, "a", """
    [tasks.build]
    needs = ["missing"]
    """)

    assert {:error, error} = Tasks.plan(config, "vemags@dev", "build")
    assert error.code == :not_found
    assert error.message =~ "missing"
  end

  test "dependency cycles are rejected", %{config: config, workspace: workspace} do
    script(workspace, "a", "build", "#!/bin/sh\ntrue\n")
    script(workspace, "b", "build", "#!/bin/sh\ntrue\n")
    toml(workspace, "a", "[tasks.build]\nneeds = [\"b\"]\n")
    toml(workspace, "b", "[tasks.build]\nneeds = [\"a\"]\n")

    assert {:error, error} = Tasks.plan(config, "vemags@dev", "build")
    assert error.code == :conflict
    assert error.message =~ "cycle"
  end

  test "task names may contain colons and dots", %{workspace: workspace} do
    order = Path.join(Path.dirname(workspace.marker_path), "order")

    script(
      workspace,
      "a",
      "test:unit",
      "#!/bin/sh\necho a >> \"$GITSPACE_WORKSPACE_PATH/order\"\n"
    )

    script(
      workspace,
      "b",
      "test:unit",
      "#!/bin/sh\necho b >> \"$GITSPACE_WORKSPACE_PATH/order\"\n"
    )

    toml(workspace, "a", """
    [tasks."test:unit"]
    wants = ["b:test:unit"]
    """)

    {_, 0} = cli(["tasks", "allow", "vemags@dev", "--yes"])
    {output, 0} = cli(["run", "test:unit", "vemags@dev"])

    assert output =~ "== a:test:unit"
    assert output =~ "== b:test:unit"
    assert File.read!(order) == "b\na\n"
  end

  test "tasks init detects npm scripts with colons", %{workspace: workspace} do
    root = member_path(workspace, "a")
    body = Jason.encode!(%{"scripts" => %{"build" => "tsc", "test:unit" => "jest"}})
    File.write!(Path.join(root, "package.json"), body)

    {output, 0} = cli(["tasks", "init", "vemags@dev:a", "--dry-run"])

    assert output =~ "npm run build"
    assert output =~ "npm run test:unit"
  end

  test "tasks init suggests a starter tasks.toml", %{workspace: workspace} do
    root = member_path(workspace, "a")
    File.write!(Path.join(root, "pom.xml"), "<project/>\n")
    path = Path.join(root, ".gitspace/tasks.toml")

    {dry, 0} = cli(["tasks", "init", "vemags@dev:a", "--dry-run"])
    assert dry =~ "would write"
    assert dry =~ "mvn install"
    refute File.exists?(path)

    {written, 0} = cli(["tasks", "init", "vemags@dev:a"])
    assert written =~ "wrote"
    assert File.read!(path) =~ "mvn install"

    {_output, 4} = cli(["tasks", "init", "vemags@dev:a"])
  end

  test "run --dry-run prints the plan without executing", %{workspace: workspace} do
    marker = Path.join(Path.dirname(workspace.marker_path), "ran")
    script(workspace, "a", "build", "#!/bin/sh\ntouch \"$GITSPACE_WORKSPACE_PATH/ran\"\n")

    {_, 0} = cli(["tasks", "allow", "vemags@dev", "--yes"])
    {output, 0} = cli(["run", "build", "vemags@dev", "--dry-run"])

    assert output =~ "plan vemags@dev:build"
    assert output =~ "a:build"
    refute File.exists?(marker)
  end

  defp member_path(workspace, name) do
    workspace.members
    |> Enum.find(&(&1.name == name))
    |> then(& &1.checkout.path)
  end

  defp script(workspace, member, name, body) do
    path = Path.join([member_path(workspace, member), ".gitspace", "tasks", name])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, body)
    File.chmod!(path, 0o755)
    path
  end

  defp toml(workspace, member, body) do
    path = Path.join([member_path(workspace, member), ".gitspace", "tasks.toml"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, body)
    path
  end

  defp cli(args) do
    {code, output} = ExUnit.CaptureIO.with_io(fn -> Gitspace.CLI.run(args) end)
    {output, code}
  end
end
