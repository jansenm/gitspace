defmodule Gitspace.EnvSourceTest do
  use ExUnit.Case, async: true

  alias Gitspace.{Config, EnvSource, Fixtures, Git}

  test "process-scoped environment overrides do not leak to other processes or the VM" do
    variable = "GITSPACE_TEST_SCOPED_ENV"
    System.delete_env(variable)
    on_exit(fn -> System.delete_env(variable) end)

    parent = self()

    task =
      Task.async(fn ->
        EnvSource.with([env: Map.put(System.get_env(), variable, "inside")], fn ->
          send(parent, {:inside, EnvSource.get(variable)})
          send(parent, {:all, EnvSource.all()[variable]})
        end)
      end)

    Task.await(task)
    assert_receive {:inside, "inside"}
    assert_receive {:all, "inside"}
    assert EnvSource.get(variable) == nil
    assert System.get_env(variable) == nil

    EnvSource.with(%{env: %{variable => "outer"}}, fn ->
      assert EnvSource.get(variable) == "outer"

      EnvSource.with(%{env: %{variable => "inner"}}, fn ->
        assert EnvSource.get(variable) == "inner"
      end)

      assert EnvSource.get(variable) == "outer"
    end)

    assert EnvSource.get(variable) == nil
  end

  test "cwd override affects only the current process and restores cleanly" do
    dir = Fixtures.tmp_dir!("env-source-cwd")
    original = File.cwd!()
    assert EnvSource.cwd!() == original

    EnvSource.with([cwd: dir], fn ->
      assert EnvSource.cwd!() == dir
      assert File.cwd!() == original
    end)

    assert EnvSource.cwd!() == original
  end

  test "Config reads the process-scoped environment" do
    config_path = "/tmp/gitspace-scoped-config.toml"
    previous = System.get_env("GITSPACE_CONFIG")
    System.delete_env("GITSPACE_CONFIG")

    try do
      assert Config.config_path() != config_path

      EnvSource.with([env: Map.put(System.get_env(), "GITSPACE_CONFIG", config_path)], fn ->
        assert Config.config_path() == config_path
      end)

      assert Config.config_path() != config_path
    after
      if previous, do: System.put_env("GITSPACE_CONFIG", previous)
    end
  end

  test "git verbose tracing is process-scoped" do
    assert Git.verbose?() == false
    refute Application.get_env(:gitspace, :verbose, false)

    parent = self()

    task =
      Task.async(fn ->
        Git.with_verbose(true, fn ->
          send(parent, {:inner, Git.verbose?()})
        end)
      end)

    Task.await(task)
    assert_receive {:inner, true}
    assert Git.verbose?() == false
    refute Application.get_env(:gitspace, :verbose, false)
  end
end
