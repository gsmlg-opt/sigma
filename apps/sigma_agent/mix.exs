defmodule Sigma.Agent.MixProject do
  use Mix.Project

  def project do
    [
      app: :sigma_agent,
      version: "0.1.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  defp diagnostics_deps do
    case System.get_env("BACKPLANE_DIAGNOSTICS_CLIENT_PATH") do
      nil -> []
      path -> [{:backplane_diagnostics_client, path: Path.expand(path), optional: true}]
    end
  end

  def application do
    [
      mod: {Sigma.Agent.Application, []},
      extra_applications: [:logger]
    ]
  end

  defp deps do
    [
      {:backplane_agent_runtime, "~> 1.10 and >= 1.10.112"},
      {:sigma_protocol, in_umbrella: true},
      {:sigma_ai, in_umbrella: true},
      {:sigma_coding, in_umbrella: true},
      {:formata, "~> 0.4"}
    ] ++ diagnostics_deps()
  end
end
