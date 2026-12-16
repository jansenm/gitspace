defmodule Gitspace.LockTest do
  use ExUnit.Case, async: true

  alias Gitspace.{Fixtures, Lock}

  test "acquires, blocks a second holder and releases" do
    dir = Fixtures.tmp_dir!("lock")
    path = Path.join(dir, "mutation.lock")

    assert {:ok, lock} = Lock.acquire(path, timeout: 100)
    assert Lock.held?(path)

    assert {:error, error} = Lock.acquire(path, timeout: 100)
    assert error.code == :refused

    assert :ok = Lock.release(lock)
    refute Lock.held?(path)

    assert {:ok, lock} = Lock.acquire(path, timeout: 100)
    assert :ok = Lock.release(lock)
  end

  test "removes stale locks whose owner process is gone" do
    dir = Fixtures.tmp_dir!("lock-stale")
    path = Path.join(dir, "mutation.lock")
    File.mkdir_p!(path)

    File.write!(
      Path.join(path, "owner"),
      Jason.encode!(%{"pid" => "999999999", "token" => "old"})
    )

    assert {:ok, lock} = Lock.acquire(path, timeout: 100)
    assert :ok = Lock.release(lock)
    refute Lock.held?(path)
  end

  test "does not release a lock owned by a different token" do
    dir = Fixtures.tmp_dir!("lock-token")
    path = Path.join(dir, "mutation.lock")
    assert {:ok, lock} = Lock.acquire(path, timeout: 100)
    assert :ok = Lock.release(%{lock | token: "wrong-token"})
    assert Lock.held?(path)
    assert :ok = Lock.release(lock)
    refute Lock.held?(path)
  end
end
