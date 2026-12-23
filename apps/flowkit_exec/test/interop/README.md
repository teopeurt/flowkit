# Mixed-fleet interop harness

The Rust side of the E10 mixed-fleet proof. The harness source is a standalone
binary crate; it is never built inside this repository or inside the Rust
reference worktree. `build_harness.sh` copies the three flowkit crates
(`flowkit-core`, `flowkit-runtime`, `flowkit-postgres`) from the reference
worktree into a scratch directory, rewrites their workspace-inherited
`Cargo.toml` values, generates a lockfile there and builds with `--locked` and
`CARGO_TARGET_DIR` inside the scratch directory — the reference worktree stays
untouched.

```sh
# disposable PostgreSQL 16 on loopback
docker run --rm -d -p 127.0.0.1::5432 -e POSTGRES_HOST_AUTH_METHOD=trust \
  --tmpfs /var/lib/postgresql/data postgres:16

export FLOWKIT_TEST_POSTGRES_URL=postgresql://postgres@127.0.0.1:<port>/postgres
export FLOWKIT_INTEROP_RUST_BIN="$(bash apps/flowkit_exec/test/interop/build_harness.sh)"

(cd apps/flowkit_exec && mix test test/interop_test.exs)
```

The harness speaks the exact wire protocol of the reference runtime
(`prepare` parks a run on the approval wait, `resume` reloads, signals, ticks
and completes one; `branch-attempt` is the E15 boundary probe: the legacy v1
peer attempts to claim/execute a branch task on the branch queue and to
recover branch executions of an Elixir-opened plan, and both surfaces must
refuse typed — the phase reports the diagnostics as JSON and exits 0 either
way). The ExUnit test creates the shared schema through the Elixir migration,
runs each harness phase as a separate OS process, and asserts the
cross-engine reads, waits, publications, terminal outputs — and, for E15, the
exact typed refusals plus that the refused run stays recoverable (exactly one
join, no duplicated effects).
