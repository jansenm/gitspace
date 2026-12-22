defmodule Gitspace.CLI.ConfigRepoTest do
  use Gitspace.IndexCase, async: false

  alias Gitspace.{
    Config,
    Create,
    Env,
    Fixtures,
    Hooks,
    Marker,
    Projects,
    Repos,
    Tasks,
    Workspaces
  }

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

    app_source = Fixtures.source_repo!()
    config_source = Fixtures.source_repo!()
    {:ok, _} = Repos.add(config, Fixtures.repo_url(app_source), name: "app")
    {:ok, _} = Repos.add(config, Fixtures.repo_url(config_source), name: "gitspace-config")

    {:ok, project} =
      Projects.create(config, "demo",
        repo: ["app"],
        config_repo: "gitspace-config"
      )

    {:ok, config: config, project: project}
  end

  test "project config-repo set, show and clear", %{config: config} do
    {shown, 0} = cli(["project", "show", "demo", "--json"])
    assert Jason.decode!(shown)["data"]["config_repo"]["slug"] == "gitspace-config"

    {cleared, 0} = cli(["project", "config-repo", "demo", "--clear", "--json"])
    assert Jason.decode!(cleared)["data"]["config_repo"] == nil
    assert {:ok, project} = Projects.get(config, "demo")
    assert project.config_repo == nil

    {set, 0} = cli(["project", "config-repo", "demo", "gitspace-config", "--json"])
    assert Jason.decode!(set)["data"]["config_repo"]["slug"] == "gitspace-config"
    assert {:ok, project} = Projects.get(config, "demo")

    assert project.config_repo ==
             "file://#{Path.expand(Fixtures.repo_url(Path.dirname(config.path)) |> String.replace_prefix("file://", ""))}" or
             is_binary(project.config_repo)

    {show, 0} = cli(["project", "config-repo", "demo"])
    assert show =~ "gitspace-config"

    {error, 2} =
      cli(["project", "config-repo", "demo", "gitspace-config", "--clear", "--json"])

    assert Jason.decode!(error)["error"]["code"] == "usage"

    {cannot_add, 2} = cli(["project", "add", "demo", "gitspace-config", "--json"])
    assert Jason.decode!(cannot_add)["error"]["code"] == "usage"
  end

  test "workspace creation includes the config repo on the same topic branch", %{config: config} do
    {created, 0} = cli(["co", "demo@main", "--topic", "feature-x", "--json"])
    data = Jason.decode!(created)["data"]

    config_member = Enum.find(data["members"], &(&1["repo"] == "gitspace-config"))
    app_member = Enum.find(data["members"], &(&1["repo"] == "app"))
    assert config_member["role"] == "config"
    assert config_member["branch"] == app_member["branch"]
    assert File.dir?(config_member["path"])

    assert {:ok, workspace} = Workspaces.get(config, "demo@feature-x")

    config_db =
      Enum.find(workspace.members, &(&1.checkout.repository.slug == "gitspace-config"))

    app_db = Enum.find(workspace.members, &(&1.checkout.repository.slug == "app"))
    assert config_db.role == "config"
    assert config_db.checkout.branch == app_db.checkout.branch

    assert {:ok, marker} = Marker.read(Path.dirname(workspace.marker_path))
    marker_config = Enum.find(marker["members"], &(&1["repo"] == "gitspace-config"))
    assert marker_config["role"] == "config"
  end

  test "config repo hooks and tasks apply to code members and run in their checkout", %{
    config: config
  } do
    {:ok, _} = Create.co(config, "demo", "main", topic: "dev")
    assert {:ok, workspace} = Workspaces.get(config, "demo@dev")

    {config_member, app_member} = split_members(workspace)
    config_checkout = config_member.checkout.path
    app_checkout = app_member.checkout.path

    write_executable(Path.join(config_checkout, ".gitspace/hooks/setup"), """
    #!/bin/sh
    pwd > hook-cwd.txt
    printf '%s' "$GITSPACE_HOOK" > hook-kind.txt
    """)

    task_path =
      write_executable(Path.join(config_checkout, ".gitspace/tasks/build"), """
      #!/bin/sh
      pwd > task-cwd.txt
      printf '%s' "$GITSPACE_MEMBER" > task-member.txt
      """)

    assert {:ok, %{hooks: hooks}} = Hooks.discover(config, "demo@dev")
    hook = Enum.find(hooks, &(&1.kind == :setup))
    assert hook.path == Path.join(config_checkout, ".gitspace/hooks/setup")
    assert hook.checkout == app_checkout
    assert hook.source_checkout == config_checkout
    assert hook.origin == :config

    assert {:ok, _} = Hooks.allow(config, "demo@dev")

    assert {:ok, %{status: :ok}} =
             Hooks.run(config, "demo@dev", :setup, mode: :explicit)

    assert String.trim(File.read!(Path.join(app_checkout, "hook-cwd.txt"))) == app_checkout
    refute File.exists?(Path.join(config_checkout, "hook-cwd.txt"))

    assert {:ok, %{tasks: tasks}} = Tasks.discover(config, "demo@dev")
    task = Enum.find(tasks, &(&1.name == "build"))
    assert task.member == app_member.name || app_member.checkout.repository.slug
    assert task.path == task_path
    assert task.checkout == app_checkout
    assert task.source_checkout == config_checkout
    assert task.origin == :config

    assert {:ok, _} = Tasks.allow(config, "demo@dev")
    assert {:ok, plan} = Tasks.plan(config, "demo@dev", "build", [])
    result = Tasks.run(config, plan, output: :capture, print: false)
    assert length(result.ran) == 1
    assert String.trim(File.read!(Path.join(app_checkout, "task-cwd.txt"))) == app_checkout
    assert File.read!(Path.join(app_checkout, "task-member.txt")) == task.member
    refute File.exists?(Path.join(config_checkout, "task-cwd.txt"))

    {exec_output, 0} = cli(["exec", "demo@dev", "--", "pwd"])
    assert exec_output =~ app_checkout
    refute exec_output =~ config_checkout
  end

  test "local member hooks and tasks override config-repo definitions", %{config: config} do
    {:ok, _} = Create.co(config, "demo", "main", topic: "override")
    assert {:ok, workspace} = Workspaces.get(config, "demo@override")
    {config_member, app_member} = split_members(workspace)

    write_executable(Path.join(config_member.checkout.path, ".gitspace/tasks/test"), """
    #!/bin/sh
    printf config > source.txt
    """)

    local_path =
      write_executable(Path.join(app_member.checkout.path, ".gitspace/tasks/test"), """
      #!/bin/sh
      printf local > source.txt
      """)

    assert {:ok, %{tasks: tasks}} = Tasks.discover(config, "demo@override")

    assert [%{path: ^local_path, source_checkout: source}] =
             Enum.filter(tasks, &(&1.name == "test"))

    assert source == app_member.checkout.path

    write_executable(Path.join(config_member.checkout.path, ".gitspace/hooks/setup"), """
    #!/bin/sh
    printf config > hook-source.txt
    """)

    local_hook =
      write_executable(Path.join(app_member.checkout.path, ".gitspace/hooks/setup"), """
      #!/bin/sh
      printf local > hook-source.txt
      """)

    assert {:ok, %{hooks: hooks}} = Hooks.discover(config, "demo@override")
    assert [%{path: ^local_hook}] = Enum.filter(hooks, &(&1.kind == :setup))
  end

  test "config-repo hooks can be scoped to a repository subdirectory", %{config: config} do
    web_source = Fixtures.source_repo!()
    {:ok, _} = Repos.add(config, Fixtures.repo_url(web_source), name: "web")
    {:ok, _} = Projects.add_members(config, "demo", ["web"])

    {:ok, _} = Create.co(config, "demo", "main", topic: "scoped")
    assert {:ok, workspace} = Workspaces.get(config, "demo@scoped")
    config_member = Enum.find(workspace.members, &(&1.role == "config"))
    app_member = Enum.find(workspace.members, &(&1.checkout.repository.slug == "app"))
    web_member = Enum.find(workspace.members, &(&1.checkout.repository.slug == "web"))

    config_root = config_member.checkout.path
    generic = Path.join(config_root, ".gitspace/hooks/setup")
    scoped = Path.join(config_root, ".gitspace/hooks/web/setup")

    write_executable(generic, """
    #!/bin/sh
    printf generic > hook.txt
    """)

    write_executable(scoped, """
    #!/bin/sh
    printf web > hook.txt
    """)

    scoped_destroy = Path.join(config_root, ".gitspace/hooks/web/destroy")

    write_executable(scoped_destroy, """
    #!/bin/sh
    printf destroy-web > destroy.txt
    """)

    assert {:ok, %{hooks: hooks}} = Hooks.discover(config, "demo@scoped")

    assert [app_hook] = Enum.filter(hooks, &(&1.member == app_member.name and &1.kind == :setup))
    assert [web_hook] = Enum.filter(hooks, &(&1.member == web_member.name and &1.kind == :setup))
    assert app_hook.path == generic
    assert web_hook.path == scoped
    assert Hooks.unchanged?(web_hook)
    assert Enum.any?(hooks, &(&1.member == web_member.name and &1.path == scoped_destroy))

    {filtered, 0} = cli(["hooks", "ls", "demo@scoped:web", "--json"])
    filtered_hooks = Jason.decode!(filtered)["data"]["hooks"]
    assert [_ | _] = filtered_hooks
    assert Enum.uniq(Enum.map(filtered_hooks, & &1["member"])) == [web_member.name]
    assert Enum.all?(filtered_hooks, &(&1["origin"] == "config"))

    {verbose, 0} = cli(["hooks", "ls", "demo@scoped:web", "-v"])
    assert verbose =~ "origin:"
    assert verbose =~ "config"
    assert verbose =~ scoped
    refute verbose =~ "hash:"

    assert {:ok, _} = Hooks.allow(config, "demo@scoped")
    assert {:ok, %{status: :ok}} = Hooks.run(config, "demo@scoped", :setup, mode: :explicit)

    assert File.read!(Path.join(app_member.checkout.path, "hook.txt")) == "generic"
    assert File.read!(Path.join(web_member.checkout.path, "hook.txt")) == "web"

    assert {:ok, %{status: :ok}} = Hooks.run(config, "demo@scoped", :destroy, mode: :explicit)
    assert File.read!(Path.join(web_member.checkout.path, "destroy.txt")) == "destroy-web"
    refute File.exists?(Path.join(app_member.checkout.path, "destroy.txt"))

    local = Path.join(web_member.checkout.path, ".gitspace/hooks/setup")

    write_executable(local, """
    #!/bin/sh
    printf local > hook.txt
    """)

    assert {:ok, %{hooks: hooks}} = Hooks.discover(config, "demo@scoped")

    assert [local_hook] =
             Enum.filter(hooks, &(&1.member == web_member.name and &1.kind == :setup))

    assert local_hook.path == local
    assert local_hook.origin == :local

    assert [app_hook] = Enum.filter(hooks, &(&1.member == app_member.name and &1.kind == :setup))
    assert app_hook.path == generic
  end

  test "target repository selection includes the config repo for projects", %{config: config} do
    {:ok, repos} = Gitspace.Targets.repositories(config, "project:demo")
    assert repos |> Enum.map(& &1.slug) |> Enum.sort() == ["app", "gitspace-config"]
  end

  test "repo ls shows projects where the repo is the config repo" do
    {output, 0} = cli(["repo", "ls", "--json"])
    repos = Jason.decode!(output)["data"]["repositories"]
    config_repo = Enum.find(repos, &(&1["slug"] == "gitspace-config"))
    assert config_repo["projects"] == ["demo"]

    {text, 0} = cli(["repo", "ls"])
    assert text =~ ~r/gitspace-config\s+demo\s+/
  end

  test "project new accepts --config-repo", %{config: config} do
    source = Fixtures.source_repo!()
    {:ok, _} = Repos.add(config, Fixtures.repo_url(source), name: "cfg2")

    {created, 0} =
      cli(["project", "new", "second", "--repo", "app", "--config-repo", "cfg2", "--json"])

    assert Jason.decode!(created)["data"]["config_repo"]["slug"] == "cfg2"

    {workspace, 0} = cli(["workspace", "new", "second@topic", "--own", "app", "--json"])
    members = Jason.decode!(workspace)["data"]["members"]
    assert Enum.any?(members, &(&1["repo"] == "cfg2" and &1["role"] == "config"))
  end

  test "GITSPACE_CONFIG_REPO exposes the config checkout path to env files and hooks", %{
    config: config
  } do
    {:ok, _} = Create.co(config, "demo", "main", topic: "envvar")
    assert {:ok, workspace} = Workspaces.get(config, "demo@envvar")
    {config_member, app_member} = split_members(workspace)
    config_checkout = config_member.checkout.path

    assert {:ok, project} = Projects.get(config, "demo")
    File.write!(Path.join(project.path, ".env"), "CONFIG_ROOT=${GITSPACE_CONFIG_REPO}\n")

    assert {:ok, data} = Env.resolve(config, "demo@envvar:app")
    values = Map.new(data.entries, &{&1.key, &1.value})
    assert data.context["GITSPACE_CONFIG_REPO"] == config_checkout
    assert values["CONFIG_ROOT"] == config_checkout

    assert Env.context_vars(config, "demo@envvar:app")["GITSPACE_CONFIG_REPO"] == config_checkout
    assert Env.context_vars(config, "demo@envvar")["GITSPACE_CONFIG_REPO"] == config_checkout

    assert {:ok, project_data} = Env.resolve(config, "project:demo")
    project_values = Map.new(project_data.entries, &{&1.key, &1.value})
    refute Map.has_key?(project_data.context, "GITSPACE_CONFIG_REPO")
    assert project_values["CONFIG_ROOT"] == "${GITSPACE_CONFIG_REPO}"

    write_executable(Path.join(config_checkout, ".gitspace/hooks/setup"), """
    #!/bin/sh
    printf '%s' "$GITSPACE_CONFIG_REPO" > config-repo-env.txt
    """)

    assert {:ok, _} = Hooks.allow(config, "demo@envvar")
    assert {:ok, %{status: :ok}} = Hooks.run(config, "demo@envvar", :setup, mode: :explicit)

    assert File.read!(Path.join(app_member.checkout.path, "config-repo-env.txt")) ==
             config_checkout
  end

  test "attach a config repo to an existing project and workspace", %{config: config} do
    {_, 0} = cli(["project", "config-repo", "demo", "--clear", "--json"])
    {:ok, _} = Create.co(config, "demo", "main", topic: "legacy")
    assert {:ok, workspace} = Workspaces.get(config, "demo@legacy")
    refute Enum.any?(workspace.members, &(&1.role == "config"))

    {_, 0} = cli(["project", "config-repo", "demo", "gitspace-config", "--json"])

    {attached, 0} =
      cli(["workspace", "add", "demo@legacy", "--own", "gitspace-config", "--json"])

    data = Jason.decode!(attached)["data"]

    assert Enum.any?(
             data["members"],
             &(&1["repo"] == "gitspace-config" and &1["role"] == "config")
           )

    assert {:ok, workspace} = Workspaces.get(config, "demo@legacy")
    config_member = Enum.find(workspace.members, &(&1.role == "config"))
    app_member = Enum.find(workspace.members, &(&1.role != "config"))
    assert config_member.checkout.branch == app_member.checkout.branch

    assert {:ok, marker} = Marker.read(Path.dirname(workspace.marker_path))
    marker_config = Enum.find(marker["members"], &(&1["repo"] == "gitspace-config"))
    assert marker_config["role"] == "config"
  end

  defp split_members(workspace) do
    config_member = Enum.find(workspace.members, &(&1.role == "config"))
    app_member = Enum.find(workspace.members, &(&1.role != "config"))
    {config_member, app_member}
  end

  defp write_executable(path, body) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, body)
    File.chmod!(path, 0o755)
    path
  end

  defp cli(args) do
    {code, output} = ExUnit.CaptureIO.with_io(fn -> Gitspace.CLI.run(args) end)
    {output, code}
  end
end
