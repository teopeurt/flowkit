defmodule FlowkitExec.MixProject do
  use Mix.Project

  def project do
    [
      app: :flowkit_exec,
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
    [extra_applications: [:logger, :grpc_server]]
  end

  defp deps do
    [
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:grpc_server, "1.1.0"},
      {:grpc, "1.1.0"},
      {:flowkit_store, path: "../flowkit_store"},
      {:flowkit_lang, path: "../flowkit_lang"},
      {:jason, "~> 1.4"}
    ]
  end

  defp package do
    [
      description:
        "Elixir FlowKit-Executor runtime: claims, leases, worker pools, supervision, durable branches and the full FlowDefinition interpreter.",
      licenses: ["Apache-2.0"],
      links: %{"FlowKit" => "https://github.com/teopeurt/flowkit"},
      files: ~w(lib config mix.exs README.md)
    ]
  end
end
