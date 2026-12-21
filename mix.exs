defmodule SonioxOpenaiBridge.MixProject do
  use Mix.Project

  def cli do
    [preferred_envs: [precommit: :test]]
  end

  def project do
    [
      app: :soniox_openai_bridge,
      version: "0.1.0",
      elixir: "~> 1.19",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases()
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {SonioxOpenaiBridge.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:bandit, "~> 1.16"},
      {:plug, "~> 1.19"},
      {:finch, "~> 0.25"},
      {:req, "~> 0.7"},
      {:websock_adapter, "~> 0.7"},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false}
    ]
  end

  defp aliases do
    [
      precommit: [
        "compile --warnings-as-errors",
        "deps.unlock --unused",
        "format --check-formatted",
        "credo --strict",
        "xref graph --format cycles --fail-above 0",
        "test"
      ]
    ]
  end
end
