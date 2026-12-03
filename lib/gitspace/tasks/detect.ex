defmodule Gitspace.Tasks.Detect do
  @moduledoc """
  Suggests task definitions from the build files in a checkout.

  Detection is deliberately conservative: it writes a starter `tasks.toml`
  that the user reviews and trusts, and it never runs anything by itself.
  """

  @task_name ~r/^[A-Za-z0-9._-][A-Za-z0-9._:-]*$/
  @make_targets ~w(build clean test check install)

  @spec detect(Path.t()) :: %{String.t() => String.t()}
  def detect(root) do
    %{}
    |> merge(package_json(root))
    |> merge(pom(root))
    |> merge(gradle(root))
    |> merge(mix_project(root))
    |> merge(cargo(root))
    |> merge(go(root))
    |> merge(makefile(root))
  end

  @spec to_toml(%{String.t() => String.t()}) :: {:ok, String.t()} | {:error, term()}
  def to_toml(tasks) do
    TomlElixir.encode(%{
      "tasks" => Map.new(tasks, fn {name, command} -> {name, %{"run" => command}} end)
    })
  end

  defp merge(acc, detected) do
    Map.merge(detected, acc)
  end

  defp package_json(root) do
    path = Path.join(root, "package.json")

    with true <- File.regular?(path),
         {:ok, body} <- File.read(path),
         {:ok, %{"scripts" => scripts}} when is_map(scripts) <- Jason.decode(body) do
      manager = node_manager(root)

      scripts
      |> Enum.filter(fn {name, command} ->
        is_binary(name) and is_binary(command) and Regex.match?(@task_name, name)
      end)
      |> Map.new(fn {name, _command} -> {name, "#{manager} run #{name}"} end)
    else
      _ -> %{}
    end
  end

  defp node_manager(root) do
    cond do
      File.exists?(Path.join(root, "bun.lockb")) -> "bun"
      File.exists?(Path.join(root, "pnpm-lock.yaml")) -> "pnpm"
      File.exists?(Path.join(root, "yarn.lock")) -> "yarn"
      true -> "npm"
    end
  end

  defp pom(root) do
    if File.regular?(Path.join(root, "pom.xml")) do
      %{"build" => "mvn install", "clean" => "mvn clean", "test" => "mvn test"}
    else
      %{}
    end
  end

  defp gradle(root) do
    cond do
      File.regular?(Path.join(root, "build.gradle")) or
          File.regular?(Path.join(root, "build.gradle.kts")) ->
        command = if File.regular?(Path.join(root, "gradlew")), do: "./gradlew", else: "gradle"

        %{
          "build" => "#{command} build",
          "clean" => "#{command} clean",
          "test" => "#{command} test"
        }

      true ->
        %{}
    end
  end

  defp mix_project(root) do
    if File.regular?(Path.join(root, "mix.exs")) do
      %{"build" => "mix compile", "clean" => "mix clean", "test" => "mix test"}
    else
      %{}
    end
  end

  defp cargo(root) do
    if File.regular?(Path.join(root, "Cargo.toml")) do
      %{"build" => "cargo build", "clean" => "cargo clean", "test" => "cargo test"}
    else
      %{}
    end
  end

  defp go(root) do
    if File.regular?(Path.join(root, "go.mod")) do
      %{"build" => "go build ./...", "clean" => "go clean", "test" => "go test ./..."}
    else
      %{}
    end
  end

  defp makefile(root) do
    path =
      ["GNUmakefile", "Makefile", "makefile"]
      |> Enum.map(&Path.join(root, &1))
      |> Enum.find(&File.regular?/1)

    if path do
      targets =
        path
        |> File.read!()
        |> String.split("\n")
        |> Enum.flat_map(fn line ->
          case Regex.run(~r/^([A-Za-z0-9._-]+)\s*:/, line) do
            [_, target] -> [target]
            _ -> []
          end
        end)
        |> Enum.filter(&(&1 in @make_targets))
        |> Enum.uniq()

      Map.new(targets, fn target -> {target, "make #{target}"} end)
    else
      %{}
    end
  end
end
