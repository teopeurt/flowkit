{:ok, _} = FlowkitStore.Repo.start_link([])
FlowkitStore.Repo.query!("SELECT 1")

# The mixed-fleet interop proof (test/interop_test.exs) runs only when the
# built Rust harness is provided via FLOWKIT_INTEROP_RUST_BIN; CI runs the
# standard gates and the harness stays a local, receipt-evidenced step.
case System.get_env("FLOWKIT_INTEROP_RUST_BIN") do
  nil ->
    ExUnit.configure(exclude: [:interop])

  _bin ->
    ExUnit.configure(include: [:interop], exclude: [])
end

ExUnit.start()
