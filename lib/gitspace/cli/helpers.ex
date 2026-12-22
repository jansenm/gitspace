defmodule Gitspace.CLI.Helpers do
  @moduledoc false

  alias Gitspace.{Config, Error, Index}
  alias Gitspace.CLI.Output

  @global_strict [
    json: :boolean,
    no_color: :boolean,
    verbose: :boolean,
    trace: :boolean,
    trace_git: :boolean,
    yes: :boolean,
    include_snoozed: :boolean,
    help: :boolean
  ]

  def global_strict, do: @global_strict

  @spec load_config() :: {:ok, Config.t()} | {:error, Error.t()}
  def load_config do
    case Config.load() do
      {:ok, config} ->
        {:ok, config}

      {:error, :not_configured} ->
        {:error,
         Error.new(:not_configured, "gitspace is not configured", hint: "run `gitspace setup`")}

      {:error, reason} ->
        {:error,
         Error.new(:invalid_config, "cannot load configuration: #{format_reason(reason)}",
           hint: "fix #{Config.config_path()} or run `gitspace setup`"
         )}
    end
  end

  @spec start_index(Config.t()) :: :ok | {:error, Error.t()}
  def start_index(%Config{} = config) do
    Index.ensure_started(config)
    :ok
  rescue
    error ->
      message = Exception.message(error)
      lower = String.downcase(message)

      hint =
        if String.contains?(lower, "busy") or String.contains?(lower, "locked") do
          "another gitspace process is using the index; wait a moment and retry"
        else
          "run `gitspace doctor reindex`"
        end

      {:error, Error.new(:error, "cannot open the index: #{message}", hint: hint)}
  end

  @spec parse([String.t()], keyword(), keyword()) ::
          {:ok, keyword(), [String.t()]} | {:error, Error.t()}
  def parse(args, strict, aliases \\ []) do
    aliases = verbose_alias(strict, aliases)
    {opts, rest, invalid} = OptionParser.parse(args, strict: strict, aliases: aliases)

    case invalid do
      [] ->
        {:ok, opts, rest}

      [{flag, _value} | _] ->
        {:error, Error.new(:usage, "unknown option: #{flag}", hint: "run `gitspace help`")}
    end
  end

  @doc "Resolved verbosity level (0, 1, or 2) from global and local verbose flags."
  @spec verbosity_level(map(), keyword()) :: 0 | 1 | 2
  def verbosity_level(global, opts \\ []) do
    global_level =
      cond do
        is_integer(Map.get(global, :verbose_level)) -> Map.get(global, :verbose_level)
        Map.get(global, :verbose) -> 1
        true -> 0
      end

    local_level = if opts[:verbose], do: 1, else: 0
    min(max(global_level, local_level), 2)
  end

  defp verbose_alias(strict, aliases) do
    if Keyword.has_key?(strict, :verbose) and not Keyword.has_key?(aliases, :v) do
      Keyword.put(aliases, :v, :verbose)
    else
      aliases
    end
  end

  @doc "Parses an optional single target, defaulting to the current directory."
  @spec single_target([String.t()], String.t()) :: {:ok, String.t()} | {:error, Error.t()}
  def single_target([], _usage), do: {:ok, "."}
  def single_target([target], _usage), do: {:ok, target}

  def single_target(_rest, usage) do
    {:error, Error.new(:usage, "usage: #{usage}")}
  end

  @spec no_extra_args([String.t()]) :: :ok | {:error, Error.t()}
  def no_extra_args([]), do: :ok

  def no_extra_args(rest) do
    {:error, Error.new(:usage, "unexpected argument: #{Enum.join(rest, " ")}")}
  end

  @spec require_confirmation(map(), keyword(), String.t()) :: :ok | {:error, Error.t()}
  def require_confirmation(global, opts, question) do
    cond do
      opts[:yes] || global.yes ->
        :ok

      global.json ->
        {:error,
         Error.new(:confirmation_required, "confirmation required", hint: "re-run with --yes")}

      Output.tty?() ->
        if Output.confirm?(question) do
          :ok
        else
          {:error, Error.new(:refused, "cancelled")}
        end

      true ->
        {:error,
         Error.new(:confirmation_required, "confirmation required without a terminal",
           hint: "re-run with --yes"
         )}
    end
  end

  def format_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  def format_reason(reason) when is_binary(reason), do: reason
  def format_reason(reason), do: inspect(reason)
end
