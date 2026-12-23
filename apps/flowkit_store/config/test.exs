import Config

url =
  System.get_env("FLOWKIT_TEST_POSTGRES_URL") ||
    raise("FLOWKIT_TEST_POSTGRES_URL must point at a disposable PostgreSQL 16 server")

# Data pool for run/task/claim traffic.
config :flowkit_store, FlowkitStore.Repo,
  url: url,
  pool_size: 12,
  queue_target: 2_000,
  queue_interval: 10_000,
  # Explicit transport policy (E17): the disposable loopback endpoint runs
  # plaintext. TLS profiles are applied at repo start through
  # FlowkitStore.Transport (policy/2 + connection_opts/2).
  ssl: false,
  log: false

# Bounded control pool (E17): renewals, recovery, cleanup and schema
# maintenance keep progressing while the data pool is saturated. Hosts that
# drop this config keep the single-pool behavior.
config :flowkit_store, FlowkitStore.ControlRepo,
  url: url,
  pool_size: 2,
  queue_target: 2_000,
  queue_interval: 10_000,
  ssl: false,
  log: false

config :flowkit_store, :transport, policy: :plaintext
