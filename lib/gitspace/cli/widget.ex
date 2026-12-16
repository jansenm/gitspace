defmodule Gitspace.CLI.Widget do
  @moduledoc """
  Terminal progress widget for inline status output.

  A widget is enabled only for text output on a terminal. JSON output and
  redirected stdout stay free of progress lines. The current renderer writes
  one line per item (`label i/N name ... ok`); keeping rendering behind the
  widget callback allows later renderers to rewrite lines, clear them at the
  end or draw a spinner without changing callers.

  Domain functions receive a plain `(event() -> :ok)` callback and never depend
  on this module.
  """

  alias Gitspace.CLI.Output

  @type event ::
          {:start, pos_integer(), non_neg_integer(), String.t()}
          | {:ok, pos_integer(), non_neg_integer(), String.t()}
          | {:skip, pos_integer(), non_neg_integer(), String.t(), String.t()}
          | {:error, pos_integer(), non_neg_integer(), String.t(), String.t()}

  @type t :: %__MODULE__{
          label: String.t(),
          mode: :line,
          write: (String.t() -> any())
        }

  defstruct label: "", mode: :line, write: &IO.write/1

  @doc """
  Returns a widget for this CLI invocation, or nil when progress is disabled.

  Options: `:tty?` overrides terminal detection and `:write` overrides output.
  """
  @spec for_cli(map(), String.t(), keyword()) :: t() | nil
  def for_cli(global, label, opts \\ []) do
    tty? = Keyword.get(opts, :tty?, fn -> Output.stdout_tty?() end)

    if Map.get(global, :json, false) or not tty?.() do
      nil
    else
      new(label, opts)
    end
  end

  @spec new(String.t(), keyword()) :: t()
  def new(label, opts \\ []) do
    %__MODULE__{
      label: label,
      write: Keyword.get(opts, :write, &IO.write/1)
    }
  end

  @spec callback(t() | nil) :: (event() -> :ok) | nil
  def callback(nil), do: nil
  def callback(%__MODULE__{} = widget), do: fn event -> notify(widget, event) end

  @spec notify(t() | (event() -> :ok) | nil, event()) :: :ok
  def notify(nil, _event), do: :ok
  def notify(%__MODULE__{} = widget, event), do: render(widget, event)

  def notify(callback, event) when is_function(callback, 1) do
    _ = callback.(event)
    :ok
  end

  defp render(%__MODULE__{label: label, write: write}, {:start, index, total, name}) do
    write.("#{label} #{index}/#{total} #{name} ... ")
    :ok
  end

  defp render(%__MODULE__{write: write}, {:ok, _index, _total, _name}) do
    write.("ok\n")
    :ok
  end

  defp render(%__MODULE__{write: write}, {:skip, _index, _total, _name, reason}) do
    write.("skipped (#{reason})\n")
    :ok
  end

  defp render(%__MODULE__{write: write}, {:error, _index, _total, _name, reason}) do
    write.("failed: #{reason}\n")
    :ok
  end
end
