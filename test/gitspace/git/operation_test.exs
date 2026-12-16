defmodule Gitspace.Git.OperationTest do
  use ExUnit.Case, async: true

  alias Gitspace.Fixtures
  alias Gitspace.Git.Operation

  setup do
    source = Fixtures.source_repo!()
    bare = Fixtures.mirror!(source)
    path = Fixtures.worktree!(bare, "origin/main")
    %{path: path}
  end

  test "a clean checkout has no operation", %{path: path} do
    assert Operation.read(path) == nil
  end

  test "reads rebase progress from a worktree git dir", %{path: path} do
    git_dir = git_dir(path)
    state = Path.join(git_dir, "rebase-merge")
    File.mkdir_p!(state)
    File.write!(Path.join(state, "head-name"), "refs/heads/feature/x\n")
    File.write!(Path.join(state, "onto"), "0123456789abcdef0123456789abcdef01234567\n")
    File.write!(Path.join(state, "msgnum"), "2\n")
    File.write!(Path.join(state, "end"), "5\n")

    assert %{kind: :rebase} = operation = Operation.read(path)
    assert operation.branch == "feature/x"
    assert operation.step == 2
    assert operation.total == 5
    assert Operation.describe(operation) =~ "rebase in progress (2/5)"
    assert Operation.rebase?(operation)
  end

  test "detects a merge marker", %{path: path} do
    File.write!(Path.join(git_dir(path), "MERGE_HEAD"), "0123456789abcdef\n")

    assert %{kind: :merge} = operation = Operation.read(path)
    assert Operation.describe(operation) == "merge in progress"
  end

  test "detects git am via rebase-apply/applying and reads progress", %{path: path} do
    state = Path.join(git_dir(path), "rebase-apply")
    File.mkdir_p!(state)
    File.write!(Path.join(state, "applying"), "")
    File.write!(Path.join(state, "next"), "1\n")
    File.write!(Path.join(state, "last"), "2\n")

    assert %{kind: :am} = operation = Operation.read(path)
    assert operation.step == 1
    assert operation.total == 2
    assert Operation.describe(operation) == "git am in progress (1/2)"
    refute Operation.rebase?(operation)
    assert Operation.recovery(operation) =~ "git am --abort"
  end

  test "detects sequencer states and distinguishes cherry-pick from revert", %{path: path} do
    sequencer = Path.join(git_dir(path), "sequencer")
    File.mkdir_p!(sequencer)
    File.write!(Path.join(sequencer, "todo"), "pick 0123456789abcdef message\n")
    File.write!(Path.join(sequencer, "head"), "0123456789abcdef\n")

    assert %{kind: :sequencer, action: "cherry-pick"} = operation = Operation.read(path)
    assert Operation.describe(operation) == "cherry-pick sequence in progress"
    assert Operation.recovery(operation) =~ "git cherry-pick --continue"
    refute Operation.rebase?(operation)

    File.write!(Path.join(sequencer, "todo"), "revert 0123456789abcdef message\n")
    assert %{kind: :sequencer, action: "revert"} = operation = Operation.read(path)
    assert Operation.describe(operation) == "revert sequence in progress"
    assert Operation.recovery(operation) =~ "git revert --abort"
  end

  test "detects bisect from BISECT_LOG", %{path: path} do
    File.write!(Path.join(git_dir(path), "BISECT_LOG"), "git bisect start\n")
    File.write!(Path.join(git_dir(path), "BISECT_START"), "main\n")

    assert %{kind: :bisect} = operation = Operation.read(path)
    assert Operation.describe(operation) == "bisect in progress"
    assert Operation.recovery(operation) =~ "git bisect reset"
    refute Operation.rebase?(operation)
  end

  defp git_dir(path) do
    dot_git = Path.join(path, ".git")

    if File.dir?(dot_git) do
      dot_git
    else
      [_, dir] = Regex.run(~r/^gitdir:\s*(.+)$/m, File.read!(dot_git))
      dir |> String.trim() |> Path.expand(path)
    end
  end
end
