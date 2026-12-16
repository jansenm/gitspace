defmodule Gitspace.Git.RebaseTest do
  use ExUnit.Case, async: true

  alias Gitspace.Fixtures
  alias Gitspace.Git
  alias Gitspace.Git.{Operation, Rebase}

  setup do
    bare = remote_repo!()
    path = clone!(bare)
    %{bare: bare, path: path}
  end

  test "rebases onto the upstream and reports up to date afterwards", %{bare: bare, path: path} do
    commit!(path, "base.txt", "base\n", "base")
    push!(path)

    other = clone!(bare)
    commit!(other, "remote.txt", "remote\n", "remote change")
    push!(other)

    commit!(path, "local.txt", "local\n", "local change")
    Git.run!(["fetch", "origin"], cd: path)

    assert {:ok, result} = Rebase.start(path)

    assert result.status == :rebased
    assert result.upstream == "origin/main"
    assert result.commits == 1
    assert result.old_head != result.new_head
    assert Operation.read(path) == nil

    subjects = Git.run!(["log", "--format=%s", "-2"], cd: path)
    assert subjects =~ "local change"
    assert subjects =~ "remote change"

    assert {:ok, again} = Rebase.start(path)
    assert again.status == :up_to_date
  end

  test "a conflict is left in progress and can be aborted", %{bare: bare, path: path} do
    commit!(path, "shared.txt", "base\n", "base")
    push!(path)

    other = clone!(bare)
    commit!(other, "shared.txt", "remote\n", "remote change")
    push!(other)

    commit!(path, "shared.txt", "local\n", "local change")
    Git.run!(["fetch", "origin"], cd: path)

    assert {:ok, result} = Rebase.start(path)
    assert result.status == :conflict
    assert result.files == ["shared.txt"]
    assert is_integer(result.step)
    assert is_integer(result.total)
    assert %{kind: :rebase} = Operation.read(path)

    assert {:ok, aborted} = Rebase.abort(path)
    assert aborted.status == :aborted
    assert Operation.read(path) == nil
    assert File.read!(Path.join(path, "shared.txt")) == "local\n"
  end

  test "continue finishes a resolved conflict", %{bare: bare, path: path} do
    commit!(path, "shared.txt", "base\n", "base")
    push!(path)

    other = clone!(bare)
    commit!(other, "shared.txt", "remote\n", "remote change")
    push!(other)

    commit!(path, "shared.txt", "local\n", "local change")
    Git.run!(["fetch", "origin"], cd: path)

    assert {:ok, %{status: :conflict}} = Rebase.start(path)

    File.write!(Path.join(path, "shared.txt"), "resolved\n")
    Git.run!(["add", "shared.txt"], cd: path)

    assert {:ok, result} = Rebase.continue(path)
    assert result.status == :rebased
    assert Operation.read(path) == nil
  end

  test "rebases a derived branch onto its recorded base, not its push target", %{
    bare: bare,
    path: path
  } do
    commit!(path, "base.txt", "base\n", "base")
    push!(path)

    Git.run!(["checkout", "-b", "feature"], cd: path)
    Git.run!(["config", "branch.feature.remote", "origin"], cd: path)
    Git.run!(["config", "branch.feature.merge", "refs/heads/feature"], cd: path)
    Git.run!(["config", "branch.feature.gitspace-base", "origin/main"], cd: path)

    other = clone!(bare)
    commit!(other, "remote.txt", "remote\n", "remote change")
    push!(other)

    commit!(path, "local.txt", "local\n", "local change")
    Git.run!(["fetch", "origin"], cd: path)

    assert {:ok, result} = Rebase.start(path)

    assert result.status == :rebased
    assert result.upstream == "origin/main"
    assert result.commits == 1
    assert Git.run!(["log", "--format=%s"], cd: path) =~ "remote change"
  end

  test "treats a configured push target that does not exist yet as up to date", %{path: path} do
    commit!(path, "base.txt", "base\n", "base")
    push!(path)

    Git.run!(["checkout", "-b", "feature"], cd: path)
    commit!(path, "local.txt", "local\n", "local change")
    Git.run!(["config", "branch.feature.remote", "origin"], cd: path)
    Git.run!(["config", "branch.feature.merge", "refs/heads/feature"], cd: path)

    assert {:ok, result} = Rebase.start(path)

    assert result.status == :up_to_date
    assert result.upstream == "origin/feature"
    assert result.hint =~ "does not exist"
    assert Operation.read(path) == nil
  end

  test "refuses a recorded base that no longer resolves unless --upstream is explicit", %{
    path: path
  } do
    commit!(path, "base.txt", "base\n", "base")
    push!(path)

    Git.run!(["checkout", "-b", "feature"], cd: path)
    Git.run!(["config", "branch.feature.remote", "origin"], cd: path)
    Git.run!(["config", "branch.feature.merge", "refs/heads/feature"], cd: path)
    Git.run!(["config", "branch.feature.gitspace-base", "origin/gone"], cd: path)

    assert {:error, failure} = Rebase.start(path)
    assert failure.kind == :refused
    assert failure.message =~ "origin/gone"
    assert failure.hint =~ "gitspace base"
    assert failure.hint =~ "--upstream"

    assert {:ok, result} = Rebase.start(path, upstream: true)
    assert result.status == :up_to_date
    assert result.upstream == "origin/feature"
  end

  test "--no-verify bypasses the pre-rebase hook", %{bare: bare, path: path} do
    commit!(path, "base.txt", "base\n", "base")
    push!(path)

    other = clone!(bare)
    commit!(other, "remote.txt", "remote\n", "remote change")
    push!(other)

    commit!(path, "local.txt", "local\n", "local change")
    Git.run!(["fetch", "origin"], cd: path)

    hooks = Path.join([path, ".git", "hooks"])
    File.mkdir_p!(hooks)
    hook = Path.join(hooks, "pre-rebase")
    File.write!(hook, "#!/bin/sh\nexit 1\n")
    File.chmod!(hook, 0o755)

    assert {:error, failure} = Rebase.start(path)
    assert failure.message =~ "pre-rebase hook refused"

    assert {:ok, result} = Rebase.start(path, verify: false)
    assert result.status == :rebased
  end

  test "--ff and --no-ff are passed through to git rebase", %{path: path} do
    commit!(path, "base.txt", "base\n", "base")
    push!(path)

    assert {:ok, result} = Rebase.start(path)
    refute result.output =~ "rebase forced"

    assert {:ok, forced} = Rebase.start(path, ff: false)
    assert forced.output =~ "rebase forced"
  end

  test "refuses a dirty tree", %{path: path} do
    commit!(path, "base.txt", "base\n", "base")
    push!(path)
    File.write!(Path.join(path, "base.txt"), "dirty\n")

    assert {:error, failure} = Rebase.start(path)
    assert failure.kind == :refused
    assert failure.message =~ "not clean"
  end

  test "--autostash stashes and restores a dirty tree", %{bare: bare, path: path} do
    commit!(path, "base.txt", "base\n", "base")
    push!(path)

    other = clone!(bare)
    commit!(other, "remote.txt", "remote\n", "remote change")
    push!(other)

    Git.run!(["fetch", "origin"], cd: path)
    dirty = Path.join(path, "base.txt")
    File.write!(dirty, "dirty\n")

    assert {:error, failure} = Rebase.start(path)
    assert failure.message =~ "not clean"

    assert {:ok, result} = Rebase.start(path, autostash: true)
    assert result.status == :rebased
    assert File.read!(dirty) == "dirty\n"
    assert Git.run!(["stash", "list"], cd: path) == ""
  end

  test "honours rebase.autoStash for a dirty tree", %{bare: bare, path: path} do
    commit!(path, "base.txt", "base\n", "base")
    push!(path)

    other = clone!(bare)
    commit!(other, "remote.txt", "remote\n", "remote change")
    push!(other)

    Git.run!(["fetch", "origin"], cd: path)
    Git.run!(["config", "rebase.autoStash", "true"], cd: path)
    File.write!(Path.join(path, "base.txt"), "dirty\n")

    assert {:ok, result} = Rebase.start(path)
    assert result.status == :rebased
    assert File.read!(Path.join(path, "base.txt")) == "dirty\n"
  end

  test "--autosquash applies fixup commits through git's todo machinery", %{path: path} do
    commit!(path, "base.txt", "base\n", "base")
    push!(path)

    commit!(path, "first.txt", "first\n", "add first")
    commit!(path, "fixup.txt", "fixup\n", "fixup! add first")

    assert {:ok, result} = Rebase.start(path, autosquash: true)
    assert result.status == :rebased
    assert Git.run!(["log", "--format=%s"], cd: path) =~ "add first"
    refute Git.run!(["log", "--format=%s"], cd: path) =~ "fixup!"
    assert File.read!(Path.join(path, "fixup.txt")) == "fixup\n"
  end

  test "refuses a detached HEAD", %{path: path} do
    commit!(path, "base.txt", "base\n", "base")
    push!(path)
    Git.run!(["checkout", "--detach"], cd: path)

    assert {:error, failure} = Rebase.start(path)
    assert failure.kind == :refused
    assert failure.message =~ "detached"
  end

  test "refuses when there is no upstream" do
    path = Fixtures.source_repo!()
    commit!(path, "base.txt", "base\n", "base")

    assert {:error, failure} = Rebase.start(path)
    assert failure.kind == :refused
    assert failure.message =~ "no upstream"
    assert is_binary(failure.hint)
  end

  test "continue and abort require a rebase in progress", %{path: path} do
    assert {:error, failure} = Rebase.continue(path)
    assert failure.message =~ "no rebase in progress"

    assert {:error, failure} = Rebase.abort(path)
    assert failure.message =~ "no rebase in progress"
  end

  defp remote_repo! do
    dir = Fixtures.tmp_dir!("rebase-remote")
    bare = Path.join(dir, "remote.git")
    Git.run!(["init", "--bare", "--initial-branch=main", bare])
    bare
  end

  defp clone!(bare) do
    dir = Fixtures.tmp_dir!("rebase-clone")
    path = Path.join(dir, "work")
    Git.run!(["clone", bare, path])
    Fixtures.configure_user(path)
    path
  end

  defp commit!(path, file, content, message) do
    Fixtures.write(path, file, content)
    Fixtures.commit!(path, message)
  end

  defp push!(path) do
    Git.run!(["push", "--set-upstream", "origin", "HEAD"], cd: path)
  end
end
