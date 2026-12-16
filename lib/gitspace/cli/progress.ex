defmodule Gitspace.CLI.Progress do
  @moduledoc """
  Compatibility facade for terminal progress callbacks.

  Rendering lives in `Gitspace.CLI.Widget`. Callers still receive a plain
  `(event() -> :ok)` callback or nil for domain functions.
  """

  alias Gitspace.CLI.Widget

  @type event :: Widget.event()

  @spec callback(map(), String.t()) :: (event() -> :ok) | nil
  def callback(global, label) do
    global
    |> Widget.for_cli(label)
    |> Widget.callback()
  end

  @spec notify((event() -> :ok) | Widget.t() | nil, event()) :: :ok
  def notify(callback, event), do: Widget.notify(callback, event)
end
