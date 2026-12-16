defmodule Gitspace.EnvSource do
  @moduledoc """
  Process-scoped access to environment variables and the current directory.

  The default reads the OS process environment and `File.cwd!/0`. Tests and
  embedded callers can override both for one process with `with/2` without
  mutating global VM state or changing the working directory of other
  processes.
  """

  @key {__MODULE__, :context}

  @type context :: %{
          optional(:env) => %{String.t() => String.t() | nil},
          optional(:cwd) => Path.t()
        }

  @doc "Runs `fun` with the given process-local environment and/or cwd override."
  @spec with(context() | keyword(), (-> result)) :: result when result: var
  def with(context, fun) when is_function(fun, 0) do
    context = Map.new(context)
    previous = Process.get(@key)

    merged =
      case previous do
        %{} -> Map.merge(previous, context)
        nil -> context
      end

    Process.put(@key, merged)

    try do
      fun.()
    after
      if previous, do: Process.put(@key, previous), else: Process.delete(@key)
    end
  end

  @doc "Reads one environment variable from the process-scoped source."
  @spec get(String.t()) :: String.t() | nil
  def get(name) do
    case current_env() do
      nil -> System.get_env(name)
      env -> Map.get(env, name)
    end
  end

  @doc "Returns the whole environment map from the process-scoped source."
  @spec all() :: %{String.t() => String.t()}
  def all do
    current_env() || System.get_env()
  end

  @doc "Returns the current directory from the process-scoped source."
  @spec cwd!() :: Path.t()
  def cwd! do
    case Process.get(@key) do
      %{cwd: cwd} when is_binary(cwd) -> cwd
      _ -> File.cwd!()
    end
  end

  defp current_env do
    case Process.get(@key) do
      %{env: env} when is_map(env) -> env
      _ -> nil
    end
  end
end
