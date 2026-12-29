defmodule Sigma.Web.Endpoint do
  use Phoenix.Endpoint, otp_app: :sigma_web

  @session_options [
    store: :cookie,
    key: "_sigma_web_key",
    signing_salt: "v8Lh+K6p",
    same_site: "Lax"
  ]

  socket "/live", Phoenix.LiveView.Socket,
    websocket: [connect_info: [session: @session_options], max_frame_size: 16 * 1024 * 1024],
    longpoll: [connect_info: [session: @session_options]]

  socket "/agent", Sigma.Web.AgentSocket,
    websocket: [max_frame_size: 1024 * 1024],
    longpoll: false

  plug Sigma.Web.SamgitaHost.EndpointPlug

  plug Plug.Static,
    at: "/",
    from: :sigma_web,
    gzip: false,
    only: Sigma.Web.static_paths(),
    only_matching: ["favicon-"]

  if code_reloading? do
    socket "/phoenix/live_reload/socket", Phoenix.LiveReloader.Socket
    plug Phoenix.LiveReloader
    plug Phoenix.CodeReloader
    plug DuskmoonBundler.DevServer
  end

  plug Plug.RequestId
  plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint]

  plug Plug.Parsers,
    parsers: [:urlencoded, :multipart, :json],
    pass: ["*/*"],
    json_decoder: Phoenix.json_library()

  plug Plug.MethodOverride
  plug Plug.Head
  plug Plug.Session, @session_options
  plug Sigma.Web.Router
end
