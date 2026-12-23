defmodule FlowkitLang.Fixtures do
  @moduledoc "Loads the shared cross-language conformance fixtures."

  @default_dir Path.expand("../../test/conformance/fixtures", File.cwd!())

  def dir, do: Application.get_env(:flowkit_lang, :fixture_dir, @default_dir)

  @spec load!(String.t()) :: term()
  def load!(name) do
    path = Path.join(dir(), name)

    path
    |> File.read!()
    |> Jason.decode!()
  end
end
