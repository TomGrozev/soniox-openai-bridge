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

  defp deps do
    [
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
