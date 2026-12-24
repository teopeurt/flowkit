defmodule FlowkitLang.MixProject do
  use Mix.Project

  def project do
    [
      app: :flowkit_lang,
      version: "1.3.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      package: package(),
      dialyzer: [plt_add_apps: [:ex_unit, :mix]],
      deps: deps()
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end

  defp deps do
    [
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:jason, "~> 1.4"}
    ]
  end

  defp package do
    [
      description:
        "FlowKit language oracle: canonical JSON, SHA-256 pinning and shared conformance fixtures for the Elixir executor.",
      licenses: ["Apache-2.0"],
      links: %{"FlowKit" => "https://github.com/teopeurt/flowkit"},
      files: ~w(lib mix.exs README.md)
    ]
  end
end
