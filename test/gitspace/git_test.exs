defmodule Gitspace.GitTest do
  use ExUnit.Case, async: false

  alias Gitspace.{Fixtures, Git}

  test "runs git in a directory and captures stdout" do
    dir = Fixtures.source_repo!()
    assert Git.run!(["rev-parse", "--is-inside-work-tree"], cd: dir) |> String.trim() == "true"
  end

  test "keeps stdout and stderr separate" do
    dir = Fixtures.source_repo!()

    assert {:error, result} = Git.run(["rev-parse", "--verify", "does-not-exist"], cd: dir)
    assert result.exit != 0
    assert result.stdout == ""
    assert result.stderr =~ "Needed a single revision"
  end

  test "run! raises with the command and stderr" do
    dir = Fixtures.source_repo!()

    assert_raise Git.Error, ~r/rev-parse/, fn ->
      Git.run!(["rev-parse", "--verify", "does-not-exist"], cd: dir)
    end
  end

  test "scrubs GIT_DIR so an inherited value cannot redirect the command" do
    dir = Fixtures.source_repo!()
    System.put_env("GIT_DIR", "/nonexistent")

    try do
      assert Git.run!(["rev-parse", "--show-toplevel"], cd: dir)
             |> String.trim() == Path.expand(dir)
    after
      System.delete_env("GIT_DIR")
    end
  end

  test "scrubs GIT_CONFIG and GIT_CONFIG_PARAMETERS so config cannot be injected" do
    dir = Fixtures.source_repo!()
    config_file = Path.join(Fixtures.tmp_dir!("git-config"), "injected.config")
    File.write!(config_file, "[test]\n\tinjected = yes\n")
    System.put_env("GIT_CONFIG", config_file)
    System.put_env("GIT_CONFIG_PARAMETERS", "'test.parameter=yes'")

    try do
      assert {:error, _result} = Git.run(["config", "--get", "test.injected"], cd: dir)
      assert {:error, _result} = Git.run(["config", "--get", "test.parameter"], cd: dir)
    after
      System.delete_env("GIT_CONFIG")
      System.delete_env("GIT_CONFIG_PARAMETERS")
    end
  end

  test "scrubs git worktree, index and split config environment variables" do
    dir = Fixtures.source_repo!()
    evil_index = Path.join(Fixtures.tmp_dir!("git-index"), "index")

    vars = %{
      "GIT_WORK_TREE" => "/nonexistent",
      "GIT_INDEX_FILE" => evil_index,
      "GIT_OBJECT_DIRECTORY" => "/nonexistent/objects",
      "GIT_ALTERNATE_OBJECT_DIRECTORIES" => "/nonexistent/alt",
      "GIT_COMMON_DIR" => "/nonexistent/common",
      "GIT_NAMESPACE" => "evil",
      "GIT_CONFIG_COUNT" => "1",
      "GIT_CONFIG_KEY_0" => "test.injected",
      "GIT_CONFIG_VALUE_0" => "yes"
    }

    for {key, value} <- vars, do: System.put_env(key, value)

    try do
      assert Git.run!(["rev-parse", "--show-toplevel"], cd: dir)
             |> String.trim() == Path.expand(dir)

      assert {:error, _} = Git.run(["config", "--get", "test.injected"], cd: dir)
    after
      for {key, _} <- vars, do: System.delete_env(key)
    end
  end

  test "passes extra environment to the child" do
    dir = Fixtures.source_repo!()
    out = Git.run!(["var", "GIT_AUTHOR_IDENT"], cd: dir, env: [{"GIT_AUTHOR_NAME", "Agent"}])
    assert out =~ "Agent"
  end
end
