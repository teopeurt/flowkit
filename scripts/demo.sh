#!/usr/bin/env bash
# End-to-end demo of the Elixir FlowKit-Executor against a real PostgreSQL 16.
#
# Usage:  bash scripts/demo.sh
#
# What it does:
#   1. starts a disposable loopback PostgreSQL 16 container (auto-removed);
#   2. starts the durable run `approval-demo` from the portable approval
#      definition (pinned by canonical hash);
#   3. runs `prepare.v1`, parks on the `approval.received` wait;
#   4. accepts the approval signal, fires the sleep timer, runs `publish.v1`;
#   5. prints the terminal output and asserts exactly one publication.
#
# Requires: docker, Elixir 1.18+/OTP 27, and `mix deps.get` already run in
# apps/flowkit_store and apps/flowkit_exec (deps are vendored in deps/).
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8

cleanup() {
  if [ -n "${pg_container:-}" ]; then
    docker exec "${pg_container}" su postgres -c "pg_ctl -D /var/lib/postgresql/data -m fast stop" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

echo "== starting disposable PostgreSQL 16"
pg_container=$(docker run --rm -d -p 127.0.0.1::5432 \
  -e POSTGRES_HOST_AUTH_METHOD=trust \
  --tmpfs /var/lib/postgresql/data postgres:16)
pg_port=$(docker port "${pg_container}" 5432/tcp | cut -d: -f2)
for _ in $(seq 1 30); do
  docker exec "${pg_container}" pg_isready -h 127.0.0.1 -U postgres >/dev/null 2>&1 && break
  sleep 1
done
echo "   postgres ready on 127.0.0.1:${pg_port}"

export FLOWKIT_TEST_POSTGRES_URL="postgresql://postgres@127.0.0.1:${pg_port}/postgres"

echo "== running the approval demo"
cd "${repo_root}/apps/flowkit_exec"
mix run test/demo/approval_demo.exs

echo "== demo complete"
