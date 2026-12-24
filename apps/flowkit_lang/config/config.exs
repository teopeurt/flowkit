import Config

if config_env() == :test do
  config :flowkit_lang, fixture_dir: Path.expand("../../../test/conformance/fixtures", __DIR__)
end
