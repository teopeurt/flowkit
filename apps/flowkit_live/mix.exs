defmodule FlowkitLive.MixProject do
  use Mix.Project

  def project do
    [
      app: :flowkit_live,
      version: "1.3.0",
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      package: package(),
      dialyzer: [plt_add_apps: [:ex_unit, :mix]],
      deps: deps()
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  def application do
    [extra_applications: [:logger]]
  end

  defp deps do
    [
      {:phoenix, "~> 1.8.0"},
      {:phoenix_live_view, "~> 1.1.0"},
      {:phoenix_html, "~> 4.1"},
      {:jason, "~> 1.4"},
      {:postgrex, "~> 0.21"},
      {:bandit, "~> 1.5", only: :test},
      {:lazy_html, "~> 0.1", only: :test},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false}
    ]
  end

  defp package do
    [
      description:
        "Optional FlowKit Inspector Phoenix LiveView mount and host integration helpers.",
      licenses: ["Apache-2.0"],
      links: %{"FlowKit" => "https://github.com/teopeurt/flowkit"},
      files: ~w(lib config mix.exs README.md)
    ]
  end
end
