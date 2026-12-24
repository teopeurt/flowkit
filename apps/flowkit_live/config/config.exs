import Config

config :logger, level: :warning

if config_env() == :test do
  config :flowkit_live, FlowkitLive.TestEndpoint,
    server: false,
    adapter: Bandit.PhoenixAdapter,
    http: [ip: {127, 0, 0, 1}, port: 0],
    url: [host: "localhost", port: 4002],
    secret_key_base: Base.encode64(:crypto.strong_rand_bytes(64)),
    pubsub_server: FlowkitLive.TestPubSub,
    check_origin: true,
    live_view: [signing_salt: Base.encode64(:crypto.strong_rand_bytes(32))],
    render_errors: [formats: [html: FlowkitLive.TestErrorHTML], layout: false]
end
