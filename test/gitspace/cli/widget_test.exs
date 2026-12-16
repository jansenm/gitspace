defmodule Gitspace.CLI.WidgetTest do
  use ExUnit.Case, async: true

  alias Gitspace.CLI.Widget

  test "is disabled for JSON output and non-terminal stdout" do
    assert Widget.for_cli(%{json: true}, "fetching", tty?: fn -> true end) == nil
    assert Widget.for_cli(%{json: false}, "fetching", tty?: fn -> false end) == nil
    assert Widget.callback(nil) == nil
    assert Widget.notify(nil, {:ok, 1, 1, "demo"}) == :ok
  end

  test "renders one line per item for a terminal" do
    parent = self()
    write = fn text -> send(parent, {:written, text}) end

    widget =
      Widget.for_cli(%{json: false}, "fetching",
        tty?: fn -> true end,
        write: write
      )

    callback = Widget.callback(widget)
    assert is_function(callback, 1)

    assert :ok = callback.({:start, 1, 2, "demo"})
    assert :ok = callback.({:ok, 1, 2, "demo"})
    assert :ok = callback.({:start, 2, 2, "web"})
    assert :ok = callback.({:error, 2, 2, "web", "offline"})
    assert :ok = Widget.notify(widget, {:start, 1, 1, "skip"})
    assert :ok = Widget.notify(widget, {:skip, 1, 1, "skip", "no mirror"})

    assert_receive {:written, "fetching 1/2 demo ... "}
    assert_receive {:written, "ok\n"}
    assert_receive {:written, "fetching 2/2 web ... "}
    assert_receive {:written, "failed: offline\n"}
    assert_receive {:written, "fetching 1/1 skip ... "}
    assert_receive {:written, "skipped (no mirror)\n"}
  end

  test "notify forwards events to plain callbacks" do
    callback = fn event -> send(self(), {:event, event}) end
    assert Widget.notify(callback, {:ok, 1, 1, "demo"}) == :ok
    assert_receive {:event, {:ok, 1, 1, "demo"}}
  end
end
