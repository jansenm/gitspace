defmodule Gitspace.EnvTest do
  use Gitspace.IndexCase, async: false

  alias Gitspace.{Config, Create, Env, Fixtures, Projects, Repos, Workspaces}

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

    source = Fixtures.source_repo!()
    {:ok, _} = Repos.add(config, Fixtures.repo_url(source), name: "a")
    {:ok, _} = Projects.create(config, "demo", repo: ["a"])
    {:ok, _} = Create.co(config, "demo", "main", topic: "dev")

    project_path = Path.join(config.projects_root, "demo")
    workspace_path = Path.join([config.projects_root, "demo", "dev"])
    checkout_path = Path.join([config.projects_root, "demo", "dev", "a"])

    File.write!(
      Path.join(project_path, ".env"),
      "FOO=project\nDB=${GITSPACE_PROJECT}_${GITSPACE_TOPIC}\n"
    )

    File.write!(Path.join(project_path, ".env.secrets"), "FOO=secret\nTOKEN=shh\n")

    File.write!(Path.join(checkout_path, ".env"), "FOO=repo\nBAR=repo\n")
    File.write!(Path.join(checkout_path, ".env.local"), "FOO=local\n")

    {:ok,
     config: config,
     project_path: project_path,
     workspace_path: workspace_path,
     checkout_path: checkout_path}
  end

  test "resolves project, repo, secret and local layers", %{config: config} do
    assert {:ok, data} = Env.resolve(config, "demo@dev:a")

    values = Map.new(data.entries, &{&1.key, &1.value})
    sources = Map.new(data.entries, &{&1.key, &1.source})

    assert values["FOO"] == "local"
    assert sources["FOO"] == "repo .env.local"

    assert values["DB"] == "demo_dev"
    assert sources["DB"] == "project .env"

    assert values["BAR"] == "repo"
    assert values["TOKEN"] == "shh"
    assert values["GITSPACE_PROJECT"] == "demo"
    assert values["GITSPACE_TOPIC"] == "dev"
    assert values["GITSPACE_WORKSPACE"] == "demo@dev"
    assert values["GITSPACE_MEMBER"] == "a"
    assert values["GITSPACE_REPO"] == "a"
    assert values["GITSPACE_PATH"] == data.path
    assert values["GITSPACE_PROJECT_PATH"] == Path.join(config.projects_root, "demo")
    assert values["GITSPACE_WORKSPACE_PATH"] == Path.join([config.projects_root, "demo", "dev"])
    refute Map.has_key?(values, "GITSPACE_CONFIG_REPO")
    assert sources["GITSPACE_MEMBER"] == "gitspace"

    assert data.path == Path.join([config.projects_root, "demo", "dev", "a"])
  end

  test "workspace labels and role are exported deterministically in GITSPACE_LABELS/ROLE", %{
    config: config
  } do
    assert {:ok, _} =
             Workspaces.label(config, "demo@dev", :set, [
               "zeta",
               "role:research",
               "role:implementation",
               "alpha"
             ])

    context = Env.context_vars(config, "demo@dev:a")

    assert context["GITSPACE_LABELS"] ==
             ~s(["alpha","role:implementation","role:research","zeta"])

    assert context["GITSPACE_ROLE"] == "implementation"

    assert {:ok, data} = Env.resolve(config, "demo@dev:a")
    values = Map.new(data.entries, &{&1.key, &1.value})
    assert values["GITSPACE_LABELS"] == context["GITSPACE_LABELS"]
    assert values["GITSPACE_ROLE"] == "implementation"

    assert {:ok, _} = Workspaces.label(config, "demo@dev", :set, [])
    context = Env.context_vars(config, "demo@dev")
    assert context["GITSPACE_LABELS"] == "[]"
    refute Map.has_key?(context, "GITSPACE_ROLE")

    project_context = Env.context_vars(config, "project:demo")
    refute Map.has_key?(project_context, "GITSPACE_LABELS")
    refute Map.has_key?(project_context, "GITSPACE_ROLE")
  end

  test "role labels interpolate in dotenv values", %{
    config: config,
    workspace_path: workspace_path
  } do
    assert {:ok, _} =
             Workspaces.label(config, "demo@dev", :set, ["zeta", "role:implementation", "alpha"])

    File.write!(
      Path.join(workspace_path, ".env"),
      "LABELS=${GITSPACE_LABELS}\nROLE=${GITSPACE_ROLE}\n"
    )

    assert {:ok, data} = Env.resolve(config, "demo@dev:a")
    values = Map.new(data.entries, &{&1.key, &1.value})
    assert values["LABELS"] == ~s(["alpha","role:implementation","zeta"])
    assert values["ROLE"] == "implementation"
  end

  test "file layers win over the process environment, and --no-env keeps GITSPACE_* only", %{
    config: config
  } do
    System.put_env("FOO", "process")
    on_exit(fn -> System.delete_env("FOO") end)

    assert {:ok, data} = Env.resolve(config, "demo@dev:a")
    assert Map.new(data.entries, &{&1.key, &1.value})["FOO"] == "local"
    assert Map.new(data.entries, &{&1.key, &1.source})["FOO"] == "repo .env.local"

    assert {:ok, bare} = Env.resolve(config, "demo@dev:a", no_env: true)
    keys = Enum.map(bare.entries, & &1.key)
    assert "GITSPACE_PROJECT" in keys
    assert "GITSPACE_MEMBER" in keys
    refute "FOO" in keys
    refute "TOKEN" in keys
  end

  test "process_env removes burrito runtime variables and PATH entries" do
    env = %{
      "PATH" => "/usr/bin:/home/u/.local/share/.burrito/app_erts-1/bin:/bin",
      "__BURRITO" => "1",
      "__BURRITO_BIN_PATH" => "/tmp/gitspace",
      "RELEASE_ROOT" => "/home/u/.local/share/.burrito/app_erts-1",
      "RELEASE_SYS_CONFIG" => "/home/u/.local/share/.burrito/app_erts-1/sys",
      "ROOTDIR" => "/home/u/.local/share/.burrito/app_erts-1",
      "BINDIR" => "/home/u/.local/share/.burrito/app_erts-1/bin",
      "KEEP_ME" => "kept"
    }

    Gitspace.EnvSource.with([env: env], fn ->
      cleaned = Env.process_env()
      assert cleaned["PATH"] == "/usr/bin:/bin"
      assert cleaned["KEEP_ME"] == "kept"
      refute Map.has_key?(cleaned, "__BURRITO")
      refute Map.has_key?(cleaned, "__BURRITO_BIN_PATH")
      refute Map.has_key?(cleaned, "RELEASE_ROOT")
      refute Map.has_key?(cleaned, "RELEASE_SYS_CONFIG")
      refute Map.has_key?(cleaned, "ROOTDIR")
      refute Map.has_key?(cleaned, "BINDIR")
    end)
  end

  test "process_env preserves normal Erlang/Elixir release variables outside Burrito" do
    env = %{
      "PATH" => "/usr/bin:/bin",
      "RELEASE_ROOT" => "/opt/my_app",
      "RELEASE_COOKIE" => "cookie",
      "ROOTDIR" => "/opt/my_app",
      "BINDIR" => "/opt/my_app/erts/bin",
      "KEEP_ME" => "kept"
    }

    Gitspace.EnvSource.with([env: env], fn ->
      assert Env.process_env() == env
      assert Env.child_process_env()["RELEASE_ROOT"] == "/opt/my_app"
      assert Env.child_process_env()["ROOTDIR"] == "/opt/my_app"
      assert Env.child_process_env()["BINDIR"] == "/opt/my_app/erts/bin"
    end)
  end

  test "shell -c does not inherit burrito release variables", %{config: config} do
    env = %{
      "PATH" => "/usr/bin:/home/u/.local/share/.burrito/app_erts-1/bin:/bin",
      "__BURRITO" => "1",
      "RELEASE_ROOT" => "/home/u/.local/share/.burrito/app_erts-1",
      "RELEASE_SYS_CONFIG" => "/home/u/.local/share/.burrito/app_erts-1/sys",
      "ROOTDIR" => "/home/u/.local/share/.burrito/app_erts-1",
      "BINDIR" => "/home/u/.local/share/.burrito/app_erts-1/bin",
      "KEEP_ME" => "kept"
    }

    Gitspace.EnvSource.with([env: Map.merge(System.get_env(), env)], fn ->
      out = Path.join(config.data_dir, "shell-burrito-env")

      command =
        "printf '%s|%s|%s|%s|%s|%s|%s' " <>
          "\"${ROOTDIR-unset}\" \"${__BURRITO-unset}\" \"${RELEASE_ROOT-unset}\" " <>
          "\"${RELEASE_SYS_CONFIG-unset}\" \"${BINDIR-unset}\" \"$KEEP_ME\" \"$PATH\" > '#{out}'"

      assert 0 == Gitspace.CLI.run(["shell", "demo@dev:a", "-c", command])
      output = File.read!(out)
      assert output =~ "unset|unset|unset|unset|unset|kept|"
      refute output =~ "/.burrito/"

      :ok = Config.save(%{config | env_inherit_process: false})
      File.rm!(out)
      assert 0 == Gitspace.CLI.run(["shell", "demo@dev:a", "-c", command])
      output = File.read!(out)
      assert output =~ "unset|unset|unset|unset|unset||"
      refute output =~ "/.burrito/"
    end)
  end

  test "shell -c preserves normal release variables outside Burrito", %{config: config} do
    env = %{
      "PATH" => "/usr/bin:/bin",
      "RELEASE_ROOT" => "/opt/my_app",
      "ROOTDIR" => "/opt/my_app",
      "BINDIR" => "/opt/my_app/erts/bin",
      "KEEP_ME" => "kept"
    }

    Gitspace.EnvSource.with([env: Map.merge(System.get_env(), env)], fn ->
      out = Path.join(config.data_dir, "shell-normal-release-env")

      command =
        "printf '%s|%s|%s' \"$RELEASE_ROOT\" \"$ROOTDIR\" \"$BINDIR\" > '#{out}'"

      assert 0 == Gitspace.CLI.run(["shell", "demo@dev:a", "-c", command])
      assert File.read!(out) == "/opt/my_app|/opt/my_app|/opt/my_app/erts/bin"
    end)
  end

  test "task/child env does not inherit burrito release variables", %{config: config} do
    env = %{
      "PATH" => "/usr/bin:/home/u/.local/share/.burrito/app_erts-1/bin:/bin",
      "__BURRITO" => "1",
      "RELEASE_ROOT" => "/home/u/.local/share/.burrito/app_erts-1",
      "ROOTDIR" => "/home/u/.local/share/.burrito/app_erts-1",
      "BINDIR" => "/home/u/.local/share/.burrito/app_erts-1/bin",
      "KEEP_ME" => "kept"
    }

    Gitspace.EnvSource.with([env: env], fn ->
      assert {:ok, child_env} = Gitspace.Scripts.env(config, "demo@dev:a")

      assert child_env["KEEP_ME"] == "kept"
      assert child_env["__BURRITO"] == nil
      assert child_env["RELEASE_ROOT"] == nil
      assert child_env["ROOTDIR"] == nil
      assert child_env["BINDIR"] == nil
      refute String.contains?(child_env["PATH"], "/.burrito/")

      script = "printf '%s|%s|%s' \"${ROOTDIR-unset}\" \"${__BURRITO-unset}\" \"$KEEP_ME\""

      assert {:ok, 0, output} =
               Gitspace.Scripts.run_command(script, [],
                 cd: File.cwd!(),
                 env: child_env,
                 output: :capture
               )

      assert String.trim(output) == "unset|unset|kept"
    end)
  end

  test "file entries resolve GITSPACE and shell variables when given context", %{
    config: config,
    project_path: project_path,
    workspace_path: workspace_path
  } do
    File.write!(
      Path.join(workspace_path, ".env"),
      "PATHS=${GITSPACE_PROJECT_PATH}|${GITSPACE_WORKSPACE_PATH}\nWITH_PATH=${PATH}\n"
    )

    context = Env.context_vars(config, "demo@dev")

    assert {:ok, entries} = Env.file_entries(Path.join(workspace_path, ".env"), context)
    values = Map.new(entries, &{&1.key, &1.value})

    assert values["PATHS"] == "#{project_path}|#{workspace_path}"
    assert values["WITH_PATH"] == Env.process_env()["PATH"]

    assert {:ok, raw} = Env.file_entries(Path.join(workspace_path, ".env"))

    assert Map.new(raw, &{&1.key, &1.value})["PATHS"] ==
             "${GITSPACE_PROJECT_PATH}|${GITSPACE_WORKSPACE_PATH}"
  end

  test "dotenv interpolation only reads allowlisted process variables", %{
    config: config,
    project_path: project_path,
    workspace_path: workspace_path
  } do
    System.put_env("OUTSIDE_SECRET", "top-secret")
    on_exit(fn -> System.delete_env("OUTSIDE_SECRET") end)

    env_path = Path.join(project_path, ".env")
    File.write!(env_path, "LEAK=${OUTSIDE_SECRET}\n")

    assert {:error, error} = Env.resolve(config, "demo@dev:a")
    assert error.code == :invalid_config
    assert error.message =~ "OUTSIDE_SECRET"
    refute inspect(error) =~ "top-secret"

    assert {:error, error} = Env.file_entries(env_path)
    assert error.code == :invalid_config
    refute inspect(error) =~ "top-secret"

    File.write!(env_path, "ALLOWED=${PATH}\n")
    File.rm(Path.join(workspace_path, ".env"))
    File.rm(Path.join(workspace_path, ".env.local"))

    assert {:ok, data} = Env.resolve(config, "demo@dev:a")
    values = Map.new(data.entries, &{&1.key, &1.value})
    assert values["ALLOWED"] == Env.process_env()["PATH"]
  end

  test "env --values rejects interpolation of arbitrary process secrets", %{
    project_path: project_path
  } do
    System.put_env("AWS_SECRET_ACCESS_KEY", "aws-secret-value")
    on_exit(fn -> System.delete_env("AWS_SECRET_ACCESS_KEY") end)

    File.write!(Path.join(project_path, ".env"), "LEAK=${AWS_SECRET_ACCESS_KEY}\n")

    {output, 7} = cli(["env", "demo@dev:a", "--values", "--json"])
    decoded = Jason.decode!(output)
    assert decoded["error"]["code"] == "invalid_config"
    assert decoded["error"]["message"] =~ "AWS_SECRET_ACCESS_KEY"
    refute output =~ "aws-secret-value"
  end

  test "workspace env ls resolves the workspace context", %{
    project_path: project_path,
    workspace_path: workspace_path
  } do
    File.write!(
      Path.join(workspace_path, ".env"),
      "PATHS=${GITSPACE_PROJECT_PATH}|${GITSPACE_WORKSPACE_PATH}\n"
    )

    {output, 0} = cli(["workspace", "env", "ls", "demo@dev", "--json"])
    entries = Jason.decode!(output)["data"]["entries"]

    assert Enum.any?(
             entries,
             &(&1["key"] == "PATHS" and
                 &1["value"] == "#{project_path}|#{workspace_path}")
           )
  end

  test "file PATH wins over the process environment", %{
    config: config,
    workspace_path: workspace_path
  } do
    File.write!(
      Path.join(workspace_path, ".env"),
      "PATH=\"#{workspace_path}/bin:${PATH}\"\n"
    )

    assert {:ok, data} = Env.resolve(config, "demo@dev:a")
    entry = Enum.find(data.entries, &(&1.key == "PATH"))

    assert entry.source == "workspace .env"
    assert String.starts_with?(entry.value, "#{workspace_path}/bin:")
    assert String.ends_with?(entry.value, Env.process_env()["PATH"])
  end

  test "project targets keep unresolved GITSPACE placeholders", %{config: config} do
    assert {:ok, data} = Env.resolve(config, "project:demo")
    values = Map.new(data.entries, &{&1.key, &1.value})

    assert values["FOO"] == "secret"
    assert values["DB"] == "demo_${GITSPACE_TOPIC}"
    assert values["GITSPACE_PROJECT"] == "demo"
    assert values["GITSPACE_PROJECT_PATH"] == Path.join(config.projects_root, "demo")
    refute Map.has_key?(values, "GITSPACE_TOPIC")
    refute Map.has_key?(values, "GITSPACE_WORKSPACE_PATH")
  end

  test "workspace env layer and context variables", %{
    config: config,
    project_path: project_path,
    workspace_path: workspace_path,
    checkout_path: checkout_path
  } do
    File.write!(Path.join(checkout_path, ".env"), "FOO=repo\nBAR=repo\nLAYER=repo\n")

    File.write!(
      Path.join(workspace_path, ".env"),
      "LAYER=workspace\nWS_ONLY=yes\nPATHS=${GITSPACE_PROJECT_PATH}|${GITSPACE_WORKSPACE_PATH}\n"
    )

    File.write!(Path.join(workspace_path, ".env.local"), "WS_LOCAL=yes\n")

    assert {:ok, data} = Env.resolve(config, "demo@dev:a")
    values = Map.new(data.entries, &{&1.key, &1.value})

    assert values["LAYER"] == "workspace"
    assert values["WS_ONLY"] == "yes"
    assert values["WS_LOCAL"] == "yes"
    assert values["PATHS"] == "#{project_path}|#{workspace_path}"
    assert values["GITSPACE_BASE"] == "main"
    assert String.length(values["GITSPACE_ID"]) == 10
    assert values["GITSPACE_PROJECT_PATH"] == project_path
    assert values["GITSPACE_WORKSPACE_PATH"] == workspace_path

    assert Path.join(workspace_path, ".env") in data.watch
    assert Path.join(workspace_path, ".env.local") in data.watch
  end

  test "file listing keeps GITSPACE placeholders", %{project_path: project_path} do
    assert {:ok, entries} = Env.file_entries(Path.join(project_path, ".env"))
    values = Map.new(entries, &{&1.key, &1.value})

    assert values["DB"] == "${GITSPACE_PROJECT}_${GITSPACE_TOPIC}"
    assert values["FOO"] == "project"

    assert {:ok, secrets} = Env.file_entries(Path.join(project_path, ".env.secrets"))
    assert Enum.sort(Enum.map(secrets, & &1.key)) == ["FOO", "TOKEN"]
  end

  test "reserved variables and command substitution are rejected", %{
    config: config,
    project_path: project_path
  } do
    File.write!(Path.join(project_path, ".env"), "GITSPACE_PROJECT=bad\n")

    assert {:error, error} = Env.resolve(config, "demo@dev:a")
    assert error.code == :invalid_config
    assert error.message =~ "reserved"

    File.write!(Path.join(project_path, ".env"), "FOO=$(echo bad)\n")

    assert {:error, error} = Env.resolve(config, "demo@dev:a")
    assert error.code == :invalid_config
    assert error.hint =~ "command substitution"
  end

  test "security-sensitive loader and shell variables are rejected in dotenv files", %{
    config: config,
    project_path: project_path,
    workspace_path: workspace_path
  } do
    for key <- ~w(LD_PRELOAD LD_LIBRARY_PATH BASH_ENV ENV SHELLOPTS PROMPT_COMMAND) do
      File.write!(Path.join(project_path, ".env"), "#{key}=/tmp/evil\n")

      assert {:error, error} = Env.resolve(config, "demo@dev:a")
      assert error.code == :invalid_config
      assert error.message =~ key
      assert error.hint =~ "blocked" or error.hint =~ "remove"

      assert {:error, error} = Env.file_entries(Path.join(project_path, ".env"))
      assert error.code == :invalid_config
      assert error.message =~ key
    end

    File.write!(Path.join(workspace_path, ".env"), "PROMPT_COMMAND=evil\n")
    assert {:error, error} = Env.resolve(config, "demo@dev:a")
    assert error.code == :invalid_config

    File.rm!(Path.join(workspace_path, ".env"))
    File.write!(Path.join(project_path, ".env"), "PATH=/custom/bin\n")
    assert {:ok, _data} = Env.resolve(config, "demo@dev:a")
  end

  test "shell -c runs in the target with env and GITSPACE context", %{config: config} do
    out = Path.join(config.data_dir, "shell-out")

    command =
      "printf '%s|%s|%s' \"$FOO\" \"$GITSPACE_MEMBER\" \"$PWD\" > '#{out}'"

    assert 0 == Gitspace.CLI.run(["shell", "demo@dev:a", "-c", command])
    assert File.read!(out) == "local|a|#{Path.join([config.projects_root, "demo", "dev", "a"])}"

    bare = Path.join(config.data_dir, "shell-bare")

    command =
      "printf '%s|%s' \"${FOO-unset}\" \"$GITSPACE_MEMBER\" > '#{bare}'"

    assert 0 == Gitspace.CLI.run(["shell", "demo@dev:a", "--no-env", "-c", command])
    assert File.read!(bare) == "unset|a"

    System.put_env("GITSPACE_TEST_SHELL_SECRET", "shell-secret")
    on_exit(fn -> System.delete_env("GITSPACE_TEST_SHELL_SECRET") end)
    :ok = Config.save(%{config | env_inherit_process: false})
    filtered = Path.join(config.data_dir, "shell-filtered")

    command =
      "printf '%s|%s' \"${GITSPACE_TEST_SHELL_SECRET-unset}\" \"$FOO\" > '#{filtered}'"

    assert 0 == Gitspace.CLI.run(["shell", "demo@dev:a", "-c", command])
    assert File.read!(filtered) == "unset|local"
  end

  test "env and secret lists have compact, -v and -vv views", %{
    project_path: project_path,
    workspace_path: workspace_path
  } do
    env_path = Path.join(project_path, ".env")
    secret_path = Path.join(project_path, ".env.secrets")
    File.write!(Path.join(workspace_path, ".env"), "WS=yes\nEMPTY=\n")

    {plain, 0} = cli(["project", "env", "ls", "demo"])
    assert plain =~ ~r/^KEY\s+VALUE\s*$/m
    assert plain =~ ~r/^FOO\s+project\s*$/m
    refute plain =~ env_path

    {overview, 0} = cli(["project", "env", "ls", "demo", "-v"])
    assert overview =~ "env #{env_path}"
    assert overview =~ ~r/^FOO\n  value:\s+project$/m
    refute overview =~ "kind:"
    refute overview =~ "path:"

    {complete, 0} = cli(["project", "env", "ls", "demo", "-vv"])
    assert complete =~ "key:"
    assert complete =~ "value:"
    assert complete =~ ~r/kind:\s+env/
    assert complete =~ ~r/path:\s+#{Regex.escape(env_path)}/

    {secret_keys, 0} = cli(["project", "secret", "ls", "demo"])
    assert secret_keys =~ ~r/^KEY\s*$/m
    assert secret_keys =~ "TOKEN"
    refute secret_keys =~ "VALUE"
    refute secret_keys =~ "shh"
    refute secret_keys =~ secret_path

    {secret_verbose, 0} = cli(["project", "secret", "ls", "demo", "-v"])
    assert secret_verbose =~ "secret #{secret_path}"
    assert secret_verbose =~ ~r/^TOKEN\n  value:\s+<hidden>$/m
    refute secret_verbose =~ "shh"
    refute secret_verbose =~ "value: secret"

    {secret_complete, 0} = cli(["project", "secret", "ls", "demo", "-vv"])
    assert secret_complete =~ ~r/kind:\s+secret/
    assert secret_complete =~ ~r/path:\s+#{Regex.escape(secret_path)}/
    assert secret_complete =~ ~r/value:\s+<hidden>/
    refute secret_complete =~ "shh"

    {secret_values, 0} = cli(["project", "secret", "ls", "demo", "--values", "-v"])
    assert secret_values =~ ~r/^TOKEN\n  value:\s+shh$/m

    {workspace_plain, 0} = cli(["workspace", "env", "ls", "demo@dev"])
    assert workspace_plain =~ ~r/^KEY\s+VALUE\s*$/m
    assert workspace_plain =~ ~r/^WS\s+yes\s*$/m
    refute workspace_plain =~ Path.join(workspace_path, ".env")

    {workspace_verbose, 0} = cli(["workspace", "env", "ls", "demo@dev", "-v"])
    assert workspace_verbose =~ "env #{Path.join(workspace_path, ".env")}"
    assert workspace_verbose =~ ~r/^WS\n  value:\s+yes$/m
    assert workspace_verbose =~ ~r/^EMPTY$/m
    refute workspace_verbose =~ ~r/^EMPTY\n  value:/

    {workspace_complete, 0} = cli(["workspace", "env", "ls", "demo@dev", "-vv"])
    assert workspace_complete =~ ~r/^EMPTY\n  key:\s+EMPTY/m
    assert workspace_complete =~ ~r/value:\s+-/
    assert workspace_complete =~ ~r/path:\s+#{Regex.escape(Path.join(workspace_path, ".env"))}/
  end

  test "project env and secret commands list values and require a TTY for edit", %{
    project_path: project_path
  } do
    {output, 0} = cli(["project", "env", "path", "demo"])
    assert String.trim(output) == Path.join(project_path, ".env")

    assert {env_json, 0} = cli(["project", "env", "path", "demo", "--json"])

    assert Jason.decode!(env_json)["data"] == %{
             "kind" => "env",
             "path" => Path.join(project_path, ".env")
           }

    assert {secret_json, 0} = cli(["project", "secret", "path", "demo", "--json"])

    assert Jason.decode!(secret_json)["data"] == %{
             "kind" => "secret",
             "path" => Path.join(project_path, ".env.secrets")
           }

    {output, 0} = cli(["project", "env", "ls", "demo", "--json"])
    entries = Jason.decode!(output)["data"]["entries"]
    assert Enum.any?(entries, &(&1["key"] == "FOO" and &1["value"] == "project"))

    {output, 0} = cli(["project", "secret", "ls", "demo", "--json"])
    entries = Jason.decode!(output)["data"]["entries"]
    assert Enum.all?(entries, &Map.has_key?(&1, "key"))
    refute Enum.any?(entries, &Map.has_key?(&1, "value"))

    {output, 0} = cli(["project", "secret", "ls", "demo", "--values", "--json"])
    entries = Jason.decode!(output)["data"]["entries"]
    assert Enum.any?(entries, &(&1["key"] == "TOKEN" and &1["value"] == "shh"))

    {5, error} =
      ExUnit.CaptureIO.with_io(:stderr, fn ->
        Gitspace.CLI.run(["project", "env", "edit", "demo"])
      end)

    assert error =~ "cannot open an editor without a terminal"
  end

  test "project env and secret commands infer the project from the current directory", %{
    project_path: project_path,
    workspace_path: workspace_path,
    checkout_path: checkout_path
  } do
    env_path = Path.join(project_path, ".env")
    secret_path = Path.join(project_path, ".env.secrets")
    subdir = Path.join(workspace_path, "nested/dir")
    File.mkdir_p!(subdir)

    for dir <- [project_path, workspace_path, checkout_path, subdir] do
      assert {output, 0} = File.cd!(dir, fn -> cli(["project", "env", "path"]) end)
      assert String.trim(output) == env_path

      assert {output, 0} = File.cd!(dir, fn -> cli(["project", "secret", "path"]) end)
      assert String.trim(output) == secret_path
    end

    assert {output, 0} =
             File.cd!(workspace_path, fn -> cli(["project", "env", "ls", "--json"]) end)

    entries = Jason.decode!(output)["data"]["entries"]
    assert Enum.any?(entries, &(&1["key"] == "FOO" and &1["value"] == "project"))

    outside = Fixtures.tmp_dir!("outside-project")
    assert {output, 3} = File.cd!(outside, fn -> cli(["project", "env", "path", "--json"]) end)
    assert Jason.decode!(output)["error"]["code"] == "not_found"
  end

  test "env resolves the containing project and shows absolute paths", %{
    project_path: project_path
  } do
    assert {output, 0} =
             File.cd!(project_path, fn -> cli(["env", "--values", "--json"]) end)

    data = Jason.decode!(output)["data"]

    assert data["path"] == project_path
    assert data["context"]["GITSPACE_PATH"] == project_path
    assert data["context"]["GITSPACE_PROJECT_PATH"] == project_path
    assert Path.type(data["context"]["GITSPACE_PATH"]) == :absolute
    refute Map.has_key?(data["context"], "GITSPACE_WORKSPACE_PATH")
  end

  test "env --values puts source second and can omit it", %{workspace_path: workspace_path} do
    assert {output, 0} = File.cd!(workspace_path, fn -> cli(["env", "--values"]) end)
    assert output =~ ~r/^KEY\s+SOURCE\s+VALUE\s*$/m

    assert {output, 0} =
             File.cd!(workspace_path, fn -> cli(["env", "--values", "--no-source"]) end)

    assert output =~ ~r/^KEY\s+VALUE\s*$/m
    refute output =~ ~r/^KEY\s+SOURCE/m

    assert {output, 2} =
             File.cd!(workspace_path, fn -> cli(["env", "--no-source", "--json"]) end)

    assert Jason.decode!(output)["error"]["code"] == "usage"
  end

  test "JSON env and secret commands document plaintext value exposure", %{
    project_path: project_path,
    workspace_path: workspace_path
  } do
    File.write!(Path.join(project_path, ".env"), "PROJECT_PLAIN=visible\n")
    File.write!(Path.join(project_path, ".env.secrets"), "PROJECT_SECRET=topsecret\n")
    File.write!(Path.join(workspace_path, ".env.local"), "WS_SECRET=local-secret\n")

    {env_json, 0} = cli(["project", "env", "ls", "demo", "--json"])
    env_entries = Jason.decode!(env_json)["data"]["entries"]
    assert Enum.any?(env_entries, &(&1["key"] == "PROJECT_PLAIN" and &1["value"] == "visible"))

    {secret_keys, 0} = cli(["project", "secret", "ls", "demo", "--json"])
    secret_data = Jason.decode!(secret_keys)["data"]
    refute secret_data["values"]

    assert Enum.any?(
             secret_data["entries"],
             &(&1["key"] == "PROJECT_SECRET" and !Map.has_key?(&1, "value"))
           )

    {secret_values, 0} = cli(["project", "secret", "ls", "demo", "--values", "--json"])
    secret_data = Jason.decode!(secret_values)["data"]
    assert secret_data["values"]

    assert Enum.any?(
             secret_data["entries"],
             &(&1["key"] == "PROJECT_SECRET" and &1["value"] == "topsecret")
           )

    {workspace_json, 0} =
      cli(["workspace", "env", "ls", "demo@dev", "--local", "--json"])

    workspace_entries = Jason.decode!(workspace_json)["data"]["entries"]

    assert Enum.any?(
             workspace_entries,
             &(&1["key"] == "WS_SECRET" and &1["value"] == "local-secret")
           )

    {plain_env, 0} = cli(["env", "demo@dev:a", "--json"])
    plain_entries = Jason.decode!(plain_env)["data"]["entries"]
    refute Enum.any?(plain_entries, &Map.has_key?(&1, "value"))

    {value_env, 0} = cli(["env", "demo@dev:a", "--values", "--json"])
    value_entries = Jason.decode!(value_env)["data"]["entries"]
    assert Enum.any?(value_entries, &(&1["key"] == "FOO" and &1["value"] == "local"))
  end

  test "workspace env commands resolve the current workspace and --local", %{
    workspace_path: workspace_path,
    checkout_path: checkout_path
  } do
    env_path = Path.join(workspace_path, ".env")
    local_path = Path.join(workspace_path, ".env.local")
    File.write!(env_path, "WS_ENV=yes\n")
    File.write!(local_path, "WS_LOCAL=secret\n")

    assert {output, 0} = cli(["workspace", "env", "path", "demo@dev"])
    assert String.trim(output) == env_path

    assert {output, 0} = cli(["workspace", "env", "path", "demo@dev", "--local"])
    assert String.trim(output) == local_path

    assert {env_json, 0} = cli(["workspace", "env", "path", "demo@dev", "--json"])
    assert Jason.decode!(env_json)["data"] == %{"kind" => "env", "path" => env_path}

    assert {local_json, 0} =
             cli(["workspace", "env", "path", "demo@dev", "--local", "--json"])

    assert Jason.decode!(local_json)["data"] == %{"kind" => "local", "path" => local_path}

    assert {output, 0} = cli(["workspace", "env", "ls", "demo@dev", "--json"])
    entries = Jason.decode!(output)["data"]["entries"]
    assert Enum.any?(entries, &(&1["key"] == "WS_ENV" and &1["value"] == "yes"))

    assert {output, 0} =
             cli(["workspace", "env", "ls", "demo@dev", "--local", "--json"])

    entries = Jason.decode!(output)["data"]["entries"]
    assert Enum.any?(entries, &(&1["key"] == "WS_LOCAL" and &1["value"] == "secret"))

    nested = Path.join(workspace_path, "nested/dir")
    File.mkdir_p!(nested)

    for dir <- [workspace_path, checkout_path, nested] do
      assert {output, 0} = File.cd!(dir, fn -> cli(["workspace", "env", "path"]) end)
      assert String.trim(output) == env_path
    end

    assert {output, 0} =
             File.cd!(workspace_path, fn -> cli(["workspace", "env", "path", "--local"]) end)

    assert String.trim(output) == local_path

    outside = Fixtures.tmp_dir!("outside-workspace")
    assert {output, 3} = File.cd!(outside, fn -> cli(["workspace", "env", "path", "--json"]) end)
    assert Jason.decode!(output)["error"]["code"] == "not_found"

    {5, error} =
      ExUnit.CaptureIO.with_io(:stderr, fn ->
        Gitspace.CLI.run(["workspace", "env", "edit", "demo@dev", "--local"])
      end)

    assert error =~ "cannot open an editor without a terminal"
  end

  test "editor context includes file layers and hides secrets", %{
    config: config,
    workspace_path: workspace_path
  } do
    File.write!(Path.join(workspace_path, ".env"), "WORKSPACE_ONLY=yes\n")
    File.write!(Path.join(workspace_path, ".env.local"), "LOCAL_TOKEN=secret\n")

    project_entries = Env.edit_context(config, "project:demo")
    project_by_key = Map.new(project_entries, &{&1.key, &1})

    assert project_by_key["DB"].source == "project .env"
    assert project_by_key["FOO"].source == "project .env.secrets"
    assert project_by_key["FOO"].value == "<hidden>"
    refute Enum.any?(project_entries, &(&1.source == "process"))

    assert Enum.any?(
             project_entries,
             &(&1.source == "gitspace" and &1.key == "GITSPACE_PROJECT_PATH")
           )

    workspace_entries = Env.edit_context(config, "demo@dev")
    workspace_by_key = Map.new(workspace_entries, &{&1.key, &1})

    assert workspace_by_key["WORKSPACE_ONLY"].source == "workspace .env"
    assert workspace_by_key["WORKSPACE_ONLY"].value == "yes"
    assert workspace_by_key["LOCAL_TOKEN"].source == "workspace .env.local"
    assert workspace_by_key["LOCAL_TOKEN"].value == "<hidden>"
    assert workspace_by_key["GITSPACE_WORKSPACE_PATH"].value == workspace_path
  end

  test "editor context block is marked and replaces an existing block" do
    entries = [
      %{key: "FOO", value: "project", source: "project .env"},
      %{key: "TOKEN", value: "<hidden>", source: "project .env.secrets"},
      %{key: "MULTI", value: "a\nb", source: "workspace .env"}
    ]

    block = Gitspace.CLI.EnvFile.context_block(entries)

    assert block =~ "# >>> gitspace env context >>>"
    assert block =~ "# [project .env] FOO=project"
    assert block =~ "# [project .env.secrets] TOKEN=<hidden>"
    assert block =~ "# [workspace .env] MULTI=a\\nb"
    assert block =~ "# <<< gitspace env context <<<"

    body = block <> "FOO=edited\n"
    assert Gitspace.CLI.EnvFile.strip_context(body) == "FOO=edited\n"
    assert Gitspace.CLI.EnvFile.strip_context("FOO=edited\n") == "FOO=edited\n"
    assert block <> Gitspace.CLI.EnvFile.strip_context(body) == body
    assert Gitspace.CLI.EnvFile.context_block([]) == nil
  end

  test "editor preparation replaces an existing context block" do
    path = Path.join(Fixtures.tmp_dir!("env-file"), ".env")
    File.write!(path, "FOO=old\n")
    entries = [%{key: "BAR", value: "new", source: "workspace .env"}]

    assert :ok = Gitspace.CLI.EnvFile.prepare_context(path, entries)
    body = File.read!(path)

    assert body =~ "# [workspace .env] BAR=new"
    assert body =~ "FOO=old"
    assert body =~ "# >>> gitspace env context >>>"

    assert :ok = Gitspace.CLI.EnvFile.prepare_context(path, entries)
    assert File.read!(path) == body

    assert :ok = Gitspace.CLI.EnvFile.prepare_context(path, [])
    assert File.read!(path) == "FOO=old\n"
  end

  test "ls and workspace ls can print paths", %{config: config} do
    {output, 0} = cli(["ls", "--paths"])
    assert output =~ Path.join([config.projects_root, "demo", "dev", "a"])

    {output, 0} = cli(["workspace", "ls", "--paths"])
    assert output =~ Path.join([config.projects_root, "demo", "dev"])
  end

  defp cli(args) do
    {code, output} = ExUnit.CaptureIO.with_io(fn -> Gitspace.CLI.run(args) end)
    {output, code}
  end
end
