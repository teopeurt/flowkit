import Config

config :logger, level: :warning

# Explicit transport policy default (E17): loopback plaintext. TLS profiles
# select :prefer/:require with explicit CA roots through FlowkitStore.Transport
# (policy/2 + connection_opts/2) and are applied at repo start.
config :flowkit_store, :transport, policy: :plaintext

if config_env() == :test do
  import_config "test.exs"
end
