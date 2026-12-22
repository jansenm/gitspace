defmodule Gitspace.CLI.Config do
  @moduledoc false

  alias Gitspace.EnvSource
  alias Gitspace.{Bundle, Config, Error, Layout}
  alias Gitspace.CLI.{Helpers, Output}

  @keys ~w(paths.data projects.root branch.template git.minimum_version status.max_age_seconds status.initial_refresh_limit log.max_commits fetch.prune env.inherit_process direnv.enabled hooks.auto hooks.ref hooks.trusted_refs hooks.destroy)

  @doc false
  def keys, do: @keys

  def run(global, args) do
    case args do
      [] -> list(global, [])
      ["list" | rest] -> list(global, rest)
      ["get" | rest] -> get(rest)
      ["set" | rest] -> set(rest)
      ["export" | rest] -> export_bundle(global, rest)
      ["import" | rest] -> import_bundle(global, rest)
      ["help"] -> {:ok, %{help: help()}, fn %{help: help} -> IO.puts(help) end}
      [other | _] -> {:error, Error.new(:usage, "unknown config command: #{other}")}
    end
  end

  defp list(global, args) do
    with {:ok, opts, rest} <-
           Helpers.parse(args, [verbose: :boolean] ++ Helpers.global_strict()),
         :ok <- Helpers.no_extra_args(rest),
         {:ok, config} <- load_any() do
      level = Helpers.verbosity_level(global, opts)

      {:ok,
       %{
         config_path: Config.config_path(),
         configured: not is_nil(config.projects_root),
         values: values(config),
         sources: sources(config)
       }, &render_list(&1, level)}
    end
  end

  defp get(args) do
    with {:ok, _opts, rest} <- Helpers.parse(args, Helpers.global_strict()),
         {:ok, key} <- one_arg(rest, "gitspace config get <key>"),
         {:ok, config} <- load_any(),
         {:ok, value} <- value_for(config, key) do
      {:ok, %{key: key, value: value}, &render_get/1}
    end
  end

  defp set(args) do
    with {:ok, opts, rest} <- Helpers.parse(args, strict_set()),
         {:ok, key, value} <- key_and_value(rest),
         {:ok, config} <- load_file_config(),
         {:ok, updated, note} <- apply_setting(config, key, value, opts),
         :ok <- Config.save(updated) do
      env_override = env_override?(key)

      note =
        cond do
          env_override -> "environment overrides this value at runtime"
          note -> note
          true -> nil
        end

      {:ok,
       %{
         key: key,
         value: value_for!(updated, key),
         config_path: Config.config_path(),
         env_override: env_override,
         note: note
       }, &render_set/1}
    end
  end

  defp strict_set, do: [force: :boolean] ++ Helpers.global_strict()

  defp export_bundle(global, args) do
    with {:ok, opts, rest} <- Helpers.parse(args, [output: :string] ++ Helpers.global_strict()),
         :ok <- Helpers.no_extra_args(rest),
         :ok <- reject_export_json(global),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, bundle} <- Bundle.export(config) do
      body = Jason.encode!(bundle, pretty: true) <> "\n"

      case opts[:output] do
        nil ->
          {:ok, %{bundle: bundle, body: body}, &render_export/1}

        path ->
          case File.write(path, body) do
            :ok ->
              {:ok,
               %{
                 path: path,
                 projects: length(bundle["projects"]),
                 repos: length(bundle["repos"]),
                 skipped: length(bundle["skipped"])
               }, &render_export_file/1}

            {:error, reason} ->
              {:error,
               Error.new(:error, "cannot write bundle: #{path}",
                 hint: :file.format_error(reason) |> to_string()
               )}
          end
      end
    end
  end

  defp reject_export_json(%{json: true}) do
    {:error,
     Error.new(:usage, "--json is not supported for config export",
       hint:
         "config export already writes a raw versioned bundle JSON; use --output FILE or redirect stdout"
     )}
  end

  defp reject_export_json(_global), do: :ok

  defp import_bundle(global, args) do
    with {:ok, opts, rest} <- Helpers.parse(args, import_strict()),
         {:ok, source} <- one_arg(rest, "gitspace config import <file|->"),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         :ok <- confirm_import(global, opts, source),
         {:ok, data} <- read_bundle(source) do
      case Bundle.import_bundle(config, data,
             dry_run: !!opts[:dry_run],
             no_fetch: !!opts[:no_fetch]
           ) do
        {:ok, summary} ->
          {:ok, summary, &render_import/1}

        {:partial, summary, warnings} ->
          {:partial, summary, &render_import/1,
           Error.new(:partial, "import was partial",
             hint: Enum.join(warnings, "; "),
             details: %{warnings: warnings}
           )}

        {:error, error} ->
          {:error, error}
      end
    end
  end

  defp import_strict, do: [dry_run: :boolean, no_fetch: :boolean] ++ Helpers.global_strict()

  defp confirm_import(global, opts, source) do
    if opts[:dry_run] do
      :ok
    else
      Helpers.require_confirmation(
        global,
        opts,
        "import projects and repositories from #{source}?"
      )
    end
  end

  defp read_bundle("-") do
    case IO.read(:stdio, :all) do
      {:error, reason} -> {:error, Error.new(:error, "cannot read stdin: #{inspect(reason)}")}
      body -> decode_bundle(body)
    end
  end

  defp read_bundle(path) do
    case File.read(path) do
      {:ok, body} ->
        decode_bundle(body)

      {:error, reason} ->
        {:error,
         Error.new(:not_found, "cannot read bundle: #{path}",
           hint: :file.format_error(reason) |> to_string()
         )}
    end
  end

  defp decode_bundle(body) do
    case Jason.decode(body) do
      {:ok, data} ->
        {:ok, data}

      {:error, error} ->
        {:error, Error.new(:invalid_config, "invalid bundle JSON: #{Exception.message(error)}")}
    end
  end

  defp load_any do
    case Config.load_optional() do
      {:ok, config} ->
        {:ok, config}

      {:error, reason} ->
        {:error,
         Error.new(:invalid_config, "cannot read configuration: #{Helpers.format_reason(reason)}",
           hint: "fix #{Config.config_path()} or run `gitspace setup`"
         )}
    end
  end

  defp load_file_config do
    case Config.load_file() do
      {:ok, %Config{projects_root: nil}} ->
        {:error,
         Error.new(:not_configured, "gitspace is not configured", hint: "run `gitspace setup`")}

      {:ok, config} ->
        {:ok, config}

      {:error, :not_configured} ->
        {:error,
         Error.new(:not_configured, "gitspace is not configured", hint: "run `gitspace setup`")}

      {:error, reason} ->
        {:error,
         Error.new(:invalid_config, "cannot read configuration: #{Helpers.format_reason(reason)}")}
    end
  end

  defp apply_setting(%Config{} = config, "paths.data", value, opts) do
    path = Path.expand(value)

    with :ok <- check_sync_root(path, opts) do
      {:ok, %Config{config | data_dir: path},
       "the index and mirrors are not moved; they will be created under the new data path"}
    end
  end

  defp apply_setting(%Config{} = config, "projects.root", value, opts) do
    path = Path.expand(value)

    with :ok <- check_sync_root(path, opts) do
      {:ok, %Config{config | projects_root: path},
       "existing projects keep their stored paths; only new projects use this root"}
    end
  end

  defp apply_setting(%Config{} = config, "branch.template", value, _opts) do
    case Layout.branch_for("work", value) do
      {:ok, _branch} -> {:ok, %Config{config | branch_template: value}, nil}
      {:error, reason} -> {:error, Error.new(:usage, "invalid branch template: #{reason}")}
    end
  end

  defp apply_setting(%Config{} = config, "git.minimum_version", value, _opts) do
    if match?({:ok, _}, Version.parse(normalize_version(value))) do
      {:ok, %Config{config | git_minimum: value}, nil}
    else
      {:error,
       Error.new(:usage, "invalid version: #{value}", hint: "use a version such as 2.40.0")}
    end
  end

  defp apply_setting(%Config{} = config, "status.max_age_seconds", value, _opts) do
    case Integer.parse(value) do
      {seconds, ""} when seconds > 0 ->
        {:ok, %Config{config | status_max_age: seconds}, nil}

      _ ->
        {:error, Error.new(:usage, "status.max_age_seconds must be a positive integer")}
    end
  end

  defp apply_setting(%Config{} = config, "status.initial_refresh_limit", value, _opts) do
    case Integer.parse(value) do
      {limit, ""} when limit > 0 ->
        {:ok, %Config{config | initial_refresh_limit: limit}, nil}

      _ ->
        {:error, Error.new(:usage, "status.initial_refresh_limit must be a positive integer")}
    end
  end

  defp apply_setting(%Config{} = config, "log.max_commits", value, _opts) do
    case Integer.parse(value) do
      {count, ""} when count > 0 ->
        {:ok, %Config{config | log_max_commits: count}, nil}

      _ ->
        {:error, Error.new(:usage, "log.max_commits must be a positive integer")}
    end
  end

  defp apply_setting(%Config{} = config, "fetch.prune", value, _opts) do
    case String.downcase(String.trim(value)) do
      "true" -> {:ok, %Config{config | fetch_prune: true}, nil}
      "false" -> {:ok, %Config{config | fetch_prune: false}, nil}
      _ -> {:error, Error.new(:usage, "fetch.prune must be true or false")}
    end
  end

  defp apply_setting(%Config{} = config, "env.inherit_process", value, _opts) do
    case String.downcase(String.trim(value)) do
      "true" ->
        {:ok, %Config{config | env_inherit_process: true}, nil}

      "false" ->
        {:ok, %Config{config | env_inherit_process: false}, nil}

      _ ->
        {:error, Error.new(:usage, "env.inherit_process must be true or false")}
    end
  end

  defp apply_setting(%Config{} = config, "direnv.enabled", value, _opts) do
    case String.downcase(String.trim(value)) do
      "true" -> {:ok, %Config{config | direnv: true}, nil}
      "false" -> {:ok, %Config{config | direnv: false}, nil}
      _ -> {:error, Error.new(:usage, "direnv.enabled must be true or false")}
    end
  end

  defp apply_setting(%Config{} = config, "hooks.auto", value, _opts) do
    setting(config, :hooks_auto, value, ~w(manual trusted-refs always), "hooks.auto")
  end

  defp apply_setting(%Config{} = config, "hooks.ref", value, _opts) do
    setting(config, :hooks_ref, value, ~w(head base), "hooks.ref")
  end

  defp apply_setting(%Config{} = config, "hooks.trusted_refs", value, _opts) do
    {:ok, %Config{config | hooks_trusted_refs: String.trim(value)}, nil}
  end

  defp apply_setting(%Config{} = config, "hooks.destroy", value, _opts) do
    setting(config, :hooks_destroy, value, ~w(manual trusted-refs always), "hooks.destroy")
  end

  defp apply_setting(_config, key, _value, _opts) do
    {:error,
     Error.new(:usage, "unknown configuration key: #{key}",
       hint: "keys: #{Enum.join(@keys, ", ")}"
     )}
  end

  defp setting(config, field, value, allowed, label) do
    value = String.trim(value)

    if value in allowed do
      {:ok, Map.put(config, field, value), nil}
    else
      {:error, Error.new(:usage, "#{label} must be one of: #{Enum.join(allowed, ", ")}")}
    end
  end

  defp check_sync_root(path, opts) do
    if Config.sync_root?(path) and !opts[:force] do
      {:error,
       Error.new(:refused, "#{path} is inside a file-sync root",
         hint: "sync tools corrupt git worktrees; choose another path or pass --force"
       )}
    else
      :ok
    end
  end

  defp values(config) do
    %{
      "paths.data" => config.data_dir,
      "projects.root" => config.projects_root,
      "branch.template" => config.branch_template,
      "git.minimum_version" => config.git_minimum,
      "status.max_age_seconds" => config.status_max_age,
      "status.initial_refresh_limit" => config.initial_refresh_limit,
      "log.max_commits" => config.log_max_commits,
      "fetch.prune" => config.fetch_prune,
      "env.inherit_process" => config.env_inherit_process,
      "direnv.enabled" => config.direnv,
      "hooks.auto" => config.hooks_auto,
      "hooks.ref" => config.hooks_ref,
      "hooks.trusted_refs" => config.hooks_trusted_refs,
      "hooks.destroy" => config.hooks_destroy
    }
  end

  defp sources(config) do
    file? = File.exists?(Config.config_path())

    values(config)
    |> Map.new(fn {key, value} ->
      source =
        cond do
          env_override?(key) -> "env"
          is_nil(value) -> "unset"
          file? -> "file"
          true -> "default"
        end

      {key, source}
    end)
  end

  defp value_for(config, key) do
    case Map.fetch(values(config), key) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, unknown_key(key)}
    end
  end

  defp value_for!(config, key) do
    {:ok, value} = value_for(config, key)
    value
  end

  defp unknown_key(key) do
    Error.new(:usage, "unknown configuration key: #{key}",
      hint: "keys: #{Enum.join(@keys, ", ")}"
    )
  end

  defp key_and_value([key, value]), do: {:ok, key, value}

  defp key_and_value(_rest) do
    {:error, Error.new(:usage, "usage: gitspace config set <key> <value>")}
  end

  defp one_arg([arg], _usage), do: {:ok, arg}
  defp one_arg(_rest, usage), do: {:error, Error.new(:usage, "usage: #{usage}")}

  defp env_override?("paths.data"), do: env_set?("GITSPACE_DATA")

  defp env_override?("projects.root"),
    do: env_set?("GITSPACE_PROJECTS_ROOT") or env_set?("GITSPACE_CHECKOUTS")

  defp env_override?(_key), do: false

  defp env_set?(variable) do
    case EnvSource.get(variable) do
      nil -> false
      "" -> false
      _ -> true
    end
  end

  defp normalize_version(version) do
    case String.split(version, ".") do
      [major, minor] -> "#{major}.#{minor}.0"
      _ -> version
    end
  end

  defp render_list(data, level) do
    records =
      Enum.map(@keys, fn key ->
        %{
          key: key,
          value: Map.get(data.values, key),
          source: Map.get(data.sources, key)
        }
      end)

    case level do
      2 ->
        IO.puts(config_header(data))
        IO.puts("")

        records
        |> Enum.map(&config_block(&1, data.config_path))
        |> Output.print_blocks()

      1 ->
        IO.puts(config_header(data))
        IO.puts("")

        Output.table(
          ["KEY", "VALUE", "SOURCE"],
          Enum.map(records, fn record ->
            [record.key, Output.format_value(record.value), record.source || "-"]
          end)
        )

      _ ->
        Output.table(
          ["KEY", "VALUE"],
          Enum.map(records, fn record -> [record.key, Output.format_value(record.value)] end)
        )
    end
  end

  defp config_header(data) do
    Output.block("config", [
      {"path", data.config_path},
      {"configured", if(data.configured, do: "yes", else: "no")}
    ])
  end

  defp config_block(record, config_path) do
    Output.block(record.key, [
      {"key", record.key},
      {"value", Output.format_value(record.value)},
      {"source", record.source || "-"},
      {"config path", config_path}
    ])
  end

  defp render_get(%{key: key, value: value}) do
    IO.puts("#{key} = #{Output.format_value(value)}")
  end

  defp render_set(data) do
    IO.puts("#{data.key} = #{Output.format_value(data.value)}")

    if data.note do
      IO.puts("note: #{data.note}")
    end
  end

  defp render_export(%{body: body}), do: IO.write(body)

  defp render_export_file(data) do
    IO.puts(
      "exported #{data.projects} project(s) and #{data.repos} repositor#{if data.repos == 1, do: "y", else: "ies"}"
    )

    if data.skipped > 0, do: IO.puts("  skipped: #{data.skipped}")
    IO.puts("  file:    #{data.path}")
  end

  defp render_import(data) do
    prefix = if data.dry_run, do: "would ", else: ""

    IO.puts(if data.dry_run, do: "import plan", else: "imported")
    IO.puts("")

    if data.repos != [] do
      Output.table(
        ["REPO", "ACTION"],
        Enum.map(data.repos, fn repo -> [repo.alias, prefix <> Atom.to_string(repo.action)] end)
      )
    end

    if data.projects != [] do
      IO.puts("")

      Output.table(
        ["PROJECT", "ACTION", "MEMBERS"],
        Enum.map(data.projects, fn project ->
          [
            project.name,
            prefix <> Atom.to_string(project.action),
            Enum.join(project.members, ", ")
          ]
        end)
      )
    end

    Enum.each(Map.get(data, :env_files, []), fn file ->
      IO.puts("env: #{file.project} -> #{file.path}")
    end)

    Enum.each(Map.get(data, :secret_examples, []), fn file ->
      IO.puts("secrets example: #{file.project} -> #{file.path}")
    end)

    if data.warnings != [] do
      IO.puts("")

      Enum.each(data.warnings, fn warning ->
        IO.puts(:stderr, "warning: #{warning}")
      end)
    end
  end

  defp help do
    """
    USAGE
      gitspace config                 show effective configuration
      gitspace config list [--verbose|-v|-vv]
      gitspace config get <key>
      gitspace config set <key> <value> [--force]
      gitspace config export [--output FILE]
      gitspace config import <FILE|-> [--dry-run] [--no-fetch] [--yes]

    LISTING
      `config` and `config list` print the effective settings as a KEY/VALUE
      table. -v/--verbose adds the config path, configured state and SOURCE
      column; -vv prints one complete key/value/source/config-path record per
      setting. JSON always contains the complete values and sources maps.

    EXPORT AND IMPORT
      A bundle contains projects and their remote-backed repositories only.
      Workspaces, checkouts, labels, absolute paths and credentials are not
      included. Local repositories are skipped. Import creates only missing
      repositories and projects; existing entries are left untouched. A project
      whose member was skipped is created without that member and reported as
      partial.

    KEYS
      paths.data
      projects.root
      branch.template
      git.minimum_version
      status.max_age_seconds
      status.initial_refresh_limit
      log.max_commits
      fetch.prune
      env.inherit_process
      direnv.enabled
      hooks.auto
      hooks.ref
      hooks.trusted_refs
      hooks.destroy
    """
  end
end
