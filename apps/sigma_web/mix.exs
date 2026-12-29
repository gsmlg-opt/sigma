defmodule Sigma.Web.MixProject do
  use Mix.Project

  def project do
    [
      app: :sigma_web,
      version: "0.1.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      listeners: [Phoenix.CodeReloader]
    ]
  end

  def application do
    [
      mod: {Sigma.Web.Application, []},
      extra_applications: [:logger, :runtime_tools]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:phoenix, "~> 1.8"},
      {:phoenix_live_view, "~> 1.2"},
      {:phoenix_html, "~> 4.4"},
      {:phoenix_live_reload, "~> 1.7", only: :dev},
      {:formata, "~> 0.4"},
      {:http_fetch, "~> 1.0", only: :test},
      {:http_web_socket, "~> 1.0", only: :test},
      {:gaoxy_http, "~> 0.16"},
      {:websock_adapter, "~> 0.16", hex: :gaoxy_websock_adapter, override: true},
      {:secrethub_sdk, "~> 1.0.0-rc.43"},
      {:samgita_protocol, "~> 0.6"},
      {:samgita_protocol_websocket, "~> 0.6"},
      {:gettext, "~> 1.1"},
      {:duskmoon_bundler, "~> 10.1"},
      {:duskmoon_phoenix, "~> 2.9"},
      {:mdex_native, "~> 0.5"},
      {:sigma_agent, in_umbrella: true},
      {:sigma_session, in_umbrella: true},
      {:sigma_logs, in_umbrella: true},
      {:floki, "~> 0.38"},
      {:lazy_html, "~> 0.1"}
    ]
  end
end
