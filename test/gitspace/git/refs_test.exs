defmodule Gitspace.Git.RefsTest do
  use ExUnit.Case, async: true

  alias Gitspace.Fixtures
  alias Gitspace.Git
  alias Gitspace.Git.{Refs, Status}

  setup do
    source = Fixtures.source_repo!()
    bare = Fixtures.mirror!(source)
    %{bare: bare}
  end

  test "a local branch named origin/foo wins over the remote alias", %{bare: bare} do
    sha = Git.run!(["rev-parse", "refs/remotes/origin/main"], cd: bare) |> String.trim()
    Git.run!(["update-ref", "refs/remotes/origin/foo", sha], cd: bare)
    Git.run!(["branch", "origin/foo", sha], cd: bare)

    assert {:ok, info} = Refs.resolve(bare, "origin/foo")
    assert info.kind == :local_branch
    assert info.name == "origin/foo"
    assert info.branch == "origin/foo"
    assert info.start == "refs/heads/origin/foo"
  end

  test "clean detached HEAD has nothing unpushed", %{bare: bare} do
    path = Fixtures.worktree!(bare, "origin/main")
    status = Status.read!(path)

    assert Refs.unpushed(path, status) == 0
  end

  test "a detached commit exists nowhere else", %{bare: bare} do
    path = Fixtures.worktree!(bare, "origin/main")
    Fixtures.write(path, "agent.txt", "agent\n")
    Fixtures.commit!(path, "agent work")

    status = Status.read!(path)

    assert status.detached
    assert Refs.unpushed(path, status) == 1
  end

  test "a configured but missing same-name upstream does not hide unpushed commits", %{
    bare: bare
  } do
    path = Fixtures.worktree!(bare, "origin/main", detach: false, branch: "main")
    Git.run!(["checkout", "-b", "topic"], cd: path)
    Git.run!(["config", "branch.topic.remote", "origin"], cd: path)
    Git.run!(["config", "branch.topic.merge", "refs/heads/topic"], cd: path)
    Fixtures.write(path, "topic.txt", "topic\n")
    Fixtures.commit!(path, "topic work")

    status = Status.read!(path)

    assert status.upstream == "origin/topic"
    assert Refs.upstream_ref(path, status) == nil
    assert Refs.unpushed(path, status) == 1
  end

  test "upstream_ref relies on the pre-read status without spawning git" do
    status = %Status{upstream: "origin/main", ahead: 1, behind: 0}
    assert Refs.upstream_ref("/nonexistent", status) == "origin/main"

    missing = %Status{upstream: "origin/topic", ahead: nil, behind: nil}
    assert Refs.upstream_ref("/nonexistent", missing) == nil

    detached = %Status{detached: true, upstream: "origin/main", ahead: 0, behind: 0}
    assert Refs.upstream_ref("/nonexistent", detached) == nil

    assert Refs.upstream_ref("/nonexistent", %Status{}) == nil
  end

  test "a branch ahead of its upstream has unpushed commits", %{bare: bare} do
    path = Fixtures.worktree!(bare, "origin/main", detach: false, branch: "main")
    Fixtures.write(path, "local.txt", "local\n")
    Fixtures.commit!(path, "local work")

    status = Status.read!(path)

    assert status.upstream == "origin/main"
    assert Refs.unpushed(path, status) == 1
  end
end
