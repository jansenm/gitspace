defmodule Gitspace.CLI.HookOutput do
  @moduledoc false

  @doc "Renders a setup summary after workspace creation."
  def render(workspace, setup, error) do
    render_setup(workspace, setup)

    if error do
      IO.puts(:stderr, "warning: setup: #{error}")
    end
  end

  @doc "Renders an explicit `workspace setup` or `workspace destroy` summary."
  def render_explicit(summary) do
    Enum.each(summary.ran, fn hook ->
      IO.puts(:stderr, "#{summary.kind}: #{hook.repo} ok")
    end)

    Enum.each(summary.skipped, fn hook ->
      IO.puts(:stderr, "#{summary.kind} skipped: #{hook.repo}: #{hook.reason}")
    end)

    case summary.status do
      :none -> IO.puts(:stderr, "no #{summary.kind} hooks")
      _ -> :ok
    end
  end

  defp render_setup(_workspace, nil), do: :ok

  defp render_setup(_workspace, %{status: :none}), do: :ok

  defp render_setup(_workspace, %{status: :ok, ran: ran}) do
    Enum.each(ran, fn hook ->
      IO.puts("  setup:    #{hook.repo} ok")
    end)
  end

  defp render_setup(workspace, %{status: :skipped} = setup) do
    if setup.reason not in [nil, "workspace unchanged", "--no-setup"] do
      IO.puts("  setup:    skipped (#{setup.reason})")
    end

    Enum.each(setup.skipped, fn hook ->
      IO.puts("  setup:    #{hook.repo}: #{hook.reason}")
    end)

    if setup.skipped != [] and workspace do
      if Enum.any?(setup.skipped, &String.contains?(&1.reason || "", "not trusted")) do
        IO.puts("            allow: gitspace hooks allow #{workspace}")
      end

      IO.puts("            retry: gitspace workspace setup #{workspace}")
    end
  end

  defp render_setup(_workspace, _setup), do: :ok
end
