defmodule Gitspace.ConfigTest do
  use ExUnit.Case, async: false

  alias Gitspace.{Config, Fixtures}

  setup do
    root = Fixtures.tmp_dir!("config")
    path = Path.join(root, "config.toml")
    previous = System.get_env("GITSPACE_CONFIG")
    System.put_env("GITSPACE_CONFIG", path)

    on_exit(fn ->
      if previous,
        do: System.put_env("GITSPACE_CONFIG", previous),
        else: System.delete_env("GITSPACE_CONFIG")
    end)

    {:ok, root: root, path: path}
  end

  test "ENV-5 saves and reloads TOML configuration", %{root: root, path: path} do
    config = %Config{
      path: path,
      data_dir: Path.join(root, "data"),
      projects_root: Path.join(root, "work")
    }

    assert :ok = Config.save(config)
    assert File.exists?(path)
    assert File.read!(path) =~ ~s([paths])

    assert {:ok, loaded} = Config.load()
    assert loaded.data_dir == config.data_dir
    assert loaded.projects_root == config.projects_root
    assert loaded.branch_template == "feature/{topic}"
    assert loaded.git_minimum == "2.42"
    refute loaded.direnv
  end

  test "status.initial_refresh_limit survives a save and reload", %{root: root, path: path} do
    config = %Config{
      path: path,
      data_dir: Path.join(root, "data"),
      projects_root: Path.join(root, "work"),
      initial_refresh_limit: 5
    }

    assert :ok = Config.save(config)
    assert File.read!(path) =~ "initial_refresh_limit = 5"
    assert {:ok, loaded} = Config.load()
    assert loaded.initial_refresh_limit == 5
  end

  test "direnv.enabled survives a save and reload", %{root: root, path: path} do
    config = %Config{
      path: path,
      data_dir: Path.join(root, "data"),
      projects_root: Path.join(root, "work"),
      direnv: true
    }

    assert :ok = Config.save(config)
    assert File.read!(path) =~ "[direnv]"
    assert File.read!(path) =~ "enabled = true"

    assert {:ok, loaded} = Config.load()
    assert loaded.direnv
  end

  test "env.inherit_process survives a save and reload", %{root: root, path: path} do
    config = %Config{
      path: path,
      data_dir: Path.join(root, "data"),
      projects_root: Path.join(root, "work"),
      env_inherit_process: false
    }

    assert :ok = Config.save(config)
    assert File.read!(path) =~ "[env]"
    assert File.read!(path) =~ "inherit_process = false"

    assert {:ok, loaded} = Config.load()
    refute loaded.env_inherit_process
  end

  test "ENV-1 environment overrides take precedence", %{root: root, path: path} do
    config = %Config{
      path: path,
      data_dir: Path.join(root, "data"),
      projects_root: Path.join(root, "work")
    }

    assert :ok = Config.save(config)
    System.put_env("GITSPACE_DATA", Path.join(root, "other-data"))
    System.put_env("GITSPACE_PROJECTS_ROOT", Path.join(root, "other-work"))

    on_exit(fn ->
      System.delete_env("GITSPACE_DATA")
      System.delete_env("GITSPACE_PROJECTS_ROOT")
    end)

    assert {:ok, loaded} = Config.load()
    assert loaded.data_dir == Path.join(root, "other-data")
    assert loaded.projects_root == Path.join(root, "other-work")
  end

  test "ENV-2 detects file-sync roots" do
    assert Config.sync_root?("/data/mjansen/nextcloud/shared/work")
    assert Config.sync_root?("/home/me/Dropbox/gitspace")
    refute Config.sync_root?("/data/work")
  end

  test "a missing checkout directory means not configured" do
    System.delete_env("GITSPACE_PROJECTS_ROOT")
    assert {:error, :not_configured} = Config.load()
  end
end
