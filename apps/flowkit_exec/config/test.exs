import Config

config :flowkit_store, FlowkitStore.Repo,
  url:
    System.get_env("FLOWKIT_TEST_POSTGRES_URL") ||
      raise("FLOWKIT_TEST_POSTGRES_URL must point at a disposable PostgreSQL 16 server"),
  pool_size: 12,
  queue_target: 2_000,
  queue_interval: 10_000,
  log: false
