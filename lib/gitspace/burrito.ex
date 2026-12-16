defmodule Gitspace.Burrito do
  @moduledoc false

  @doc "Normalizes command-line arguments from the Burrito launcher."
  @spec arguments(Enumerable.t()) :: [String.t()]
  def arguments(args), do: Enum.map(args, &to_string/1)

  @doc "Release entrypoint used when the application starts under Burrito."
  @spec main() :: no_return()
  def main do
    args =
      :init.get_plain_arguments()
      |> arguments()

    Gitspace.CLI.main(args)
  end
end
