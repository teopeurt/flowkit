defmodule FlowkitStore.MixProject do
  use Mix.Project

  def project do
    [
      app: :flowkit_store,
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
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:ecto_sql, "~> 3.15"},
      {:postgrex, "~> 0.23.1"},
      {:db_connection, "~> 2.10"},
      {:jason, "~> 1.4"}
    ]
  end

  defp package do
    [
      description:
        "PostgreSQL durable store for the Elixir FlowKit-Executor, wire-compatible with the Rust native engine.",
      licenses: ["Apache-2.0"],
      links: %{"FlowKit" => "https://github.com/teopeurt/flowkit"},
      files: ~w(lib config mix.exs README.md)
    ]
  end
end
