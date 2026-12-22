defmodule Gitspace.CLI.Scan do
  @moduledoc false

  alias Gitspace.{Error, Scan}
  alias Gitspace.CLI.{Helpers, Output}
  alias Gitspace.CLI.Render.Common

  def scan(global, args) do
    with {:ok, opts, paths} <- Helpers.parse(args, strict_scan()),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, entries} <-
           Scan.scan(config, paths,
             max_depth: opts[:max_depth] || 6,
             exclude: List.wrap(opts[:exclude] || [])
           ) do
      level = Helpers.verbosity_level(global, opts)

      {:ok, %{entries: entries}, &render_scan(&1, level)}
    end
  end

  def link(_global, args) do
    with {:ok, opts, rest} <- Helpers.parse(args, strict_link()),
         {:ok, path} <- one_arg(rest, "gitspace link <path>"),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, result} <- Scan.link(config, path, repo: opts[:repo]) do
      {:ok,
       %{
         checkout: checkout_map(result.checkout),
         repository: result.repo.slug,
         reused: result.reused
       }, &render_link/1}
    end
  end

  def unlink(_global, args) do
    with {:ok, _opts, rest} <- Helpers.parse(args, Helpers.global_strict()),
         {:ok, path} <- one_arg(rest, "gitspace unlink <path>"),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, result} <- Scan.unlink(config, path) do
      {:ok, result, &render_unlink/1}
    end
  end

  defp strict_scan,
    do: [max_depth: :integer, exclude: :keep, verbose: :boolean] ++ Helpers.global_strict()

  defp strict_link, do: [repo: :string] ++ Helpers.global_strict()

  defp one_arg([arg], _usage), do: {:ok, arg}
  defp one_arg(_rest, usage), do: {:error, Error.new(:usage, "usage: #{usage}")}

  defp checkout_map(checkout) do
    %{
      id: checkout.id,
      path: checkout.path,
      kind: checkout.kind,
      source: checkout.source,
      state: checkout.state,
      branch: checkout.branch,
      head: checkout.head_sha
    }
  end

  defp render_scan(%{entries: entries}, level) do
    Output.render_list(level, entries,
      table: &render_scan_table/1,
      overview: &scan_block(&1, 1),
      complete: &scan_block(&1, 2)
    )
  end

  defp render_scan_table(entries) do
    Output.table(
      ["KIND", "REPO", "BRANCH", "INDEXED", "PATH"],
      Enum.map(entries, fn entry ->
        [
          entry.kind || "-",
          entry.indexed_repo || entry.repo_slug || "-",
          scan_branch(entry),
          if(entry.indexed, do: "yes", else: "no"),
          entry.path || "-"
        ]
      end)
    )
  end

  defp scan_block(entry, 1) do
    fields =
      [
        {"kind", entry.kind || "-"},
        {"repo", entry.indexed_repo || entry.repo_slug || "-"},
        {"branch", scan_branch(entry)},
        {"head", Common.short_hash(entry.head)},
        {"indexed", if(entry.indexed, do: "yes", else: "no")}
      ] ++
        Output.optional_field("remote", entry.remote_url)

    Output.block(entry.path || "-", fields)
  end

  defp scan_block(entry, 2) do
    fields = [
      {"path", entry.path || "-"},
      {"kind", entry.kind || "-"},
      {"branch", entry.branch || "-"},
      {"detached", if(entry.detached, do: "yes", else: "no")},
      {"head", entry.head || "-"},
      {"remote URL", entry.remote_url || "-"},
      {"repo key", entry.repo_key || "-"},
      {"repo slug", entry.repo_slug || "-"},
      {"indexed", if(entry.indexed, do: "yes", else: "no")},
      {"indexed repo", entry.indexed_repo || "-"}
    ]

    Output.block(entry.path || "-", fields)
  end

  defp scan_branch(%{branch: branch}) when is_binary(branch), do: branch

  defp scan_branch(%{head: head}) when is_binary(head),
    do: "(detached #{String.slice(head, 0, 7)})"

  defp scan_branch(_entry), do: "(detached)"

  defp render_link(data) do
    action = if data.reused, do: "already indexed", else: "linked"

    IO.puts(
      Output.block("#{action}: #{data.checkout.path}", [
        {"repository", data.repository},
        {"branch", data.checkout.branch || "(detached)"},
        {"source", data.checkout.source}
      ])
    )
  end

  defp render_unlink(data) do
    fields = Output.optional_field("repository", data.repository)
    IO.puts(Output.block("unlinked #{data.path}", fields))
  end
end
