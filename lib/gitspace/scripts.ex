defmodule Gitspace.Scripts do
  @moduledoc """
  Runs repository-owned scripts and shell commands with a workspace environment.

  Output is streamed so long builds stay visible. A non-zero exit status is
  returned to the caller and is not an error by itself; the command decides
  whether that fails the operation.
  """

  alias Gitspace.{Config, Env, EnvSource, Error}

  @type result ::
          {:ok, non_neg_integer()}
          | {:ok, non_neg_integer(), String.t()}
          | {:error, Error.t()}

  @doc """
  Builds the child environment for a workspace or member target.

  By default the process environment is the lowest layer. With
  `env.inherit_process = false` only resolved dotenv layers, `GITSPACE_*`
  context and caller-supplied `extra` values are passed; unoverridden process
  variables are omitted.
  """
  @spec env(Config.t(), String.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def env(%Config{} = config, target, extra \\ %{}) do
    with {:ok, resolved} <- Env.resolve(config, target) do
      entries =
        if config.env_inherit_process do
          resolved.entries
        else
          Enum.reject(resolved.entries, &(&1.source == "process"))
        end

      base =
        if config.env_inherit_process do
          all = EnvSource.all()
          cleaned = Env.process_env()
          removed = Map.new(Map.keys(all) -- Map.keys(cleaned), fn key -> {key, nil} end)
          Map.merge(removed, cleaned)
        else
          # System.cmd/Port merge the provided env over the inherited one;
          # explicit nil values unset all parent variables.
          Map.new(EnvSource.all(), fn {key, _value} -> {key, nil} end)
        end

      env =
        base
        |> Map.merge(Map.new(entries, fn entry -> {entry.key, entry.value} end))
        |> Map.merge(extra)

      {:ok, env}
    end
  end

  @doc "Runs an executable script with the given arguments."
  @spec run_script(Path.t(), [String.t()], keyword()) :: result()
  def run_script(path, args, opts) do
    run(path, args, opts)
  end

  @doc "Runs a shell command, appending quoted arguments."
  @spec run_command(String.t(), [String.t()], keyword()) :: result()
  def run_command(command, args, opts) do
    shell = System.find_executable("sh") || "/bin/sh"
    run(shell, ["-c", command_line(command, args)], opts)
  end

  defp run(executable, args, opts) do
    cmd_opts = [
      cd: opts[:cd],
      env: opts[:env] || %{},
      stderr_to_stdout: true
    ]

    case opts[:output] do
      :capture ->
        case System.cmd(executable, args, cmd_opts) do
          {output, status} -> {:ok, status, output}
        end

      _stream ->
        case System.cmd(executable, args, cmd_opts ++ [into: IO.stream(:stdio, :line)]) do
          {_output, status} -> {:ok, status}
        end
    end
  rescue
    error ->
      {:error,
       Error.new(:error, "cannot run #{executable}",
         hint: Exception.message(error),
         details: %{path: opts[:cd]}
       )}
  end

  defp command_line(command, []), do: command

  defp command_line(command, args) do
    command <> " " <> Enum.map_join(args, " ", &shell_quote/1)
  end

  defp shell_quote(value) do
    "'" <> String.replace(to_string(value), "'", "'\\''") <> "'"
  end
end
