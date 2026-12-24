#!/usr/bin/env bash
# Builds the mixed-fleet interop harness OUTSIDE the reference worktree.
#
# The three flowkit crates are copied from the Rust reference worktree into a
# scratch directory, their workspace inheritance is rewritten to concrete
# values, and cargo builds with `--locked` and `CARGO_TARGET_DIR` inside the
# scratch directory — so nothing inside the reference worktree is written.
#
# Environment:
#   FLOWKIT_RUST_REFERENCE     reference worktree (default: ../flowkit-hardening)
#   FLOWKIT_INTEROP_BUILD_DIR  scratch build dir (default: a mktemp -d dir)
#   FLOWKIT_INTEROP_TARGET_DIR cargo target dir inside the scratch build dir
#
# Prints the built binary path on stdout.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
reference="${FLOWKIT_RUST_REFERENCE:-$(dirname "$repo_root")/flowkit-hardening}"
scratch="${FLOWKIT_INTEROP_BUILD_DIR:-$(mktemp -d)}"
target="${FLOWKIT_INTEROP_TARGET_DIR:-$scratch/target}"

rm -rf "$scratch"
mkdir -p "$scratch"

for crate in flowkit-core flowkit-runtime flowkit-postgres; do
  cp -R "$reference/crates/$crate" "$scratch/$crate"
  rm -rf "$scratch/$crate/tests"
done

mkdir -p "$scratch/rust_harness/src"
cp "$repo_root/apps/flowkit_exec/test/interop/rust_harness/src/main.rs" "$scratch/rust_harness/src/main.rs"

cat > "$scratch/flowkit-core/Cargo.toml" <<'TOML'
[package]
name = "flowkit-core"
version = "1.3.0"
edition = "2021"
license = "Apache-2.0"

[dependencies]
serde = { version = "1", features = ["derive"] }
serde_json = "1"
sha2 = "0.10"
ryu = "1"
TOML

cat > "$scratch/flowkit-runtime/Cargo.toml" <<'TOML'
[package]
name = "flowkit-runtime"
version = "1.3.0"
edition = "2021"
license = "Apache-2.0"

[dependencies]
flowkit-core = { path = "../flowkit-core" }
serde = { version = "1", features = ["derive"] }
serde_json = "1"
tokio = { version = "=1.55.0", default-features = false, features = [
    "rt-multi-thread",
    "sync",
    "time",
] }
TOML

cat > "$scratch/flowkit-postgres/Cargo.toml" <<'TOML'
[package]
name = "flowkit-postgres"
version = "1.3.0"
edition = "2021"
license = "Apache-2.0"

[dependencies]
flowkit-runtime = { path = "../flowkit-runtime" }
postgres = { version = "0.19.15", features = ["with-serde_json-1"] }
rustls = { version = "=0.23.49", default-features = false, features = ["ring", "std", "logging", "tls12"] }
rustls-pki-types = "=1.16.0"
serde = { version = "1", features = ["derive"] }
serde_json = "1"
tokio = { version = "=1.55.0", default-features = false }
tokio-rustls = { version = "=0.26.6", default-features = false, features = ["ring", "logging", "tls12"] }
TOML

cat > "$scratch/rust_harness/Cargo.toml" <<'TOML'
[package]
name = "flowkit-interop-harness"
version = "1.3.0"
edition = "2021"
license = "Apache-2.0"

[dependencies]
flowkit-postgres = { path = "../flowkit-postgres" }
flowkit-runtime = { path = "../flowkit-runtime" }
serde_json = "1"

[[bin]]
name = "flowkit-interop-harness"
path = "src/main.rs"
TOML

export CARGO_TARGET_DIR="$target"
(cd "$scratch/rust_harness" && cargo generate-lockfile --offline 2>/dev/null || cargo generate-lockfile)
(cd "$scratch/rust_harness" && cargo build --locked --release)

echo "$target/release/flowkit-interop-harness"
