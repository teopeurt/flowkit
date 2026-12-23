import Config

config :logger, level: :warning

if config_env() == :test do
  import_config "test.exs"
end
