defmodule SonioxOpenaiBridge.MixProject do
  use Mix.Project

  def cli do
    [preferred_envs: [precommit: :test]]
  end

  def project do
    [
      app: :soniox_openai_bridge,
      version: "0.1.2",
      elixir: "~> 1.19",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      # LOW advisory: Plug.Upload temp files are readable by local users.
      # The bridge never uses Plug.Upload, and 1.20.6 is the latest cached version.
      hex: [ignore_advisories: ["EEF-CVE-2026-155471"]]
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
      {:mint_web_socket, "~> 1.0"},
      {:telemetry_metrics, "~> 1.1"},
      {:telemetry_metrics_prometheus_core, "~> 1.2"},
      {:telemetry_poller, "~> 1.1"},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false}
    ]
  end

  defp aliases do
    [
      "test.setup": &setup_test_env/1,
      test: ["test.setup", "test"],
      precommit: [
        "hex.audit",
        "deps.audit",
        "compile --warnings-as-errors",
        "deps.unlock --unused",
        "format --check-formatted",
        "credo --strict",
        "xref graph --format cycles --fail-above 0",
        "test"
      ]
    ]
  end

  # config/runtime.exs runs on app boot; SONIOX_API_KEY is the one required
  # variable with no default, so `mix test` supplies it when absent.
  defp setup_test_env(_args) do
    if System.get_env("SONIOX_API_KEY") == nil do
      System.put_env("SONIOX_API_KEY", "test")
    end
  end
end
