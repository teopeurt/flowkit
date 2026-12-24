#!/usr/bin/env bash
# One-command local demo of the FlowKit Inspector standalone host.
#
# Usage (from apps/flowkit_live):
#   bash scripts/demo.sh
#
# Starts a disposable loopback PostgreSQL 16, seeds the real executor fixture,
# starts the standalone host with generated credentials, prints the local URL
# (from the standalone host) and the generated demo token once, and removes
# only the container it created and its anonymous volumes on exit.
set -euo pipefail

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
APP_ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)
REPO_ROOT=$(CDPATH= cd -- "$APP_ROOT/../.." && pwd)
EXEC_ROOT="$REPO_ROOT/apps/flowkit_exec"
FIXTURE="$APP_ROOT/test/support/executor_fixture.exs"

IMAGE="postgres:16"
IMAGE_ID=$(docker image inspect --format '{{.Id}}' "$IMAGE")
echo "demo image: $IMAGE $IMAGE_ID" >&2

rand_hex() {
  od -An -N24 -tx1 /dev/urandom | tr -d ' \n'
}

free_port() {
  python3 - <<'PY'
import socket
sock = socket.socket()
sock.bind(("127.0.0.1", 0))
print(sock.getsockname()[1])
sock.close()
PY
}

SETUP_PASSWORD=$(rand_hex)
READER_PASSWORD=$(rand_hex)
if [ "${#SETUP_PASSWORD}" -lt 32 ] || [ "${#READER_PASSWORD}" -lt 32 ]; then
  echo "demo: credential generation failed" >&2
  exit 1
fi

CONTAINER_ID=""
STANDALONE_PID=""

cleanup() {
  local exit_status=$?
  local cleanup_status=0
  local inspect_output=""
  local volume_names=""
  local volume
  local ps_output=""
  local volume_output=""
  trap - EXIT INT TERM

  if [ -n "${STANDALONE_PID:-}" ]; then
    if kill -0 "$STANDALONE_PID" >/dev/null 2>&1; then
      kill -TERM "$STANDALONE_PID" >/dev/null 2>&1 || true
      wait "$STANDALONE_PID" >/dev/null 2>&1 || true
    fi
  fi

  if [ -n "${CONTAINER_ID:-}" ]; then
    if inspect_output=$(docker inspect --format '{{range .Mounts}}{{if eq .Type "volume"}}{{.Name}} {{end}}{{end}}' "$CONTAINER_ID" 2>/dev/null); then
      volume_names="$inspect_output"
    else
      echo "demo cleanup error: unable to inspect container $CONTAINER_ID" >&2
      cleanup_status=1
    fi

    if docker rm --force --volumes "$CONTAINER_ID" >/dev/null 2>&1; then
      :
    else
      echo "demo cleanup error: failed to remove container $CONTAINER_ID" >&2
      cleanup_status=1
    fi

    if ps_output=$(docker ps -a --no-trunc --format '{{.ID}}' 2>/dev/null); then
      if printf '%s\n' "$ps_output" | grep -Fx "$CONTAINER_ID" >/dev/null 2>&1; then
        echo "demo cleanup error: container still present: $CONTAINER_ID" >&2
        cleanup_status=1
      fi
    else
      echo "demo cleanup error: unable to verify container removal for $CONTAINER_ID" >&2
      cleanup_status=1
    fi

    if volume_output=$(docker volume ls --format '{{.Name}}' 2>/dev/null); then
      for volume in $volume_names; do
        if printf '%s\n' "$volume_output" | grep -Fx "$volume" >/dev/null 2>&1; then
          echo "demo cleanup error: anonymous volume still present: $volume" >&2
          cleanup_status=1
        fi
      done
    else
      echo "demo cleanup error: unable to verify anonymous volume removal for $CONTAINER_ID" >&2
      cleanup_status=1
    fi

    if [ "$cleanup_status" -eq 0 ]; then
      echo "demo cleanup ok: verified removal of container $CONTAINER_ID and its anonymous volumes (image $IMAGE_ID)" >&2
    else
      echo "demo cleanup failed: container=$CONTAINER_ID" >&2
    fi
  fi

  if [ "$cleanup_status" -ne 0 ] && [ "$exit_status" -eq 0 ]; then
    exit_status=1
  fi
  exit "$exit_status"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

CONTAINER_ID=$(
  POSTGRES_PASSWORD="$SETUP_PASSWORD" docker create \
    --publish 127.0.0.1::5432 \
    --env POSTGRES_USER=postgres \
    --env POSTGRES_PASSWORD \
    --env POSTGRES_DB=flowkit_inspector \
    "$IMAGE"
)

docker start "$CONTAINER_ID" >/dev/null

PORT_MAPPING=$(docker port "$CONTAINER_ID" 5432/tcp)
case "$PORT_MAPPING" in
  127.0.0.1:*)
    HOST="127.0.0.1"
    PORT="${PORT_MAPPING##*:}"
    ;;
  *)
    echo "demo: unexpected published address" >&2
    exit 1
    ;;
esac
case "$PORT" in
  ''|*[!0-9]*)
    echo "demo: invalid published port" >&2
    exit 1
    ;;
esac

READY=0
for _ in $(seq 1 240); do
  if docker exec "$CONTAINER_ID" pg_isready -h 127.0.0.1 -p 5432 -U postgres -d flowkit_inspector >/dev/null 2>&1; then
    READY=1
    break
  fi
  sleep 0.25
done

if [ "$READY" -ne 1 ]; then
  echo "demo: readiness timed out" >&2
  exit 1
fi

if ! (
  cd "$EXEC_ROOT"
  export MIX_ENV=test
  export FLOWKIT_TEST_POSTGRES_URL="postgres://postgres:$SETUP_PASSWORD@127.0.0.1:${PORT}/flowkit_inspector"
  export INSPECTOR_READER_PASSWORD="$READER_PASSWORD"
  unset INSPECTOR_READER_HOST INSPECTOR_READER_PORT INSPECTOR_READER_USERNAME INSPECTOR_READER_DATABASE
  mix run "$FIXTURE"
); then
  echo "demo: executor fixture failed" >&2
  exit 1
fi

FLOWKIT_INSPECTOR_TOKEN=$(rand_hex)
if [ "${#FLOWKIT_INSPECTOR_TOKEN}" -lt 32 ]; then
  echo "demo: token generation failed" >&2
  exit 1
fi

FLOWKIT_INSPECTOR_PORT=$(free_port)
while [ "$FLOWKIT_INSPECTOR_PORT" = "$PORT" ]; do
  FLOWKIT_INSPECTOR_PORT=$(free_port)
done

export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8
export FLOWKIT_INSPECTOR_READER_HOST="$HOST"
export FLOWKIT_INSPECTOR_READER_PORT="$PORT"
export FLOWKIT_INSPECTOR_READER_USERNAME="inspector_reader"
export FLOWKIT_INSPECTOR_READER_PASSWORD="$READER_PASSWORD"
export FLOWKIT_INSPECTOR_READER_DATABASE="flowkit_inspector"
export FLOWKIT_INSPECTOR_BIND="127.0.0.1"
export FLOWKIT_INSPECTOR_PORT
export FLOWKIT_INSPECTOR_NAMESPACE="alpha"
export FLOWKIT_INSPECTOR_FOLLOW="1"
export FLOWKIT_INSPECTOR_TOKEN

echo "FlowKit Inspector demo token (local demo credential): $FLOWKIT_INSPECTOR_TOKEN"

cd "$APP_ROOT"
MIX_ENV=prod mix run --no-halt scripts/standalone.exs &
STANDALONE_PID=$!
wait "$STANDALONE_PID"
