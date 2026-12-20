#!/bin/sh
# Backend entrypoint for the release image (doc/plans/container-release.md §5.4).
#
# Renders the config file when absent, then — for the server command —
# runs the idempotent bootstrap chain (migrate → seed:core) and execs the
# server. Never db_reset: the bootstrap is safe on every boot and
# destructive on none, so an existing volume is only ever migrated and
# seeded, never dropped.
#
# Config resolution (the contract the smoke stack depends on), fail loud:
#   1. FACET_CONFIG_FILE — an explicit path, any mount point;
#   2. /app/config.{APP_ENV}.yml — the operator's mount, or the copy of
#      the shipped example written only when that file is absent;
#   3. nothing — the boot fails with the missing path in the message
#      (the entrypoint rejects an explicit missing path; Facet::Config
#      rejects a missing default path).

set -eu

cd /app

APP_ENV_VALUE="${APP_ENV:-production}"
CONFIG_PATH="/app/config.${APP_ENV_VALUE}.yml"

# Render the config template only when the target file is absent. Three
# overwrite paths sit above the render and are never touched:
#   - FACET_CONFIG_FILE set: the operator owns the path — no render;
#   - the target file exists: a mounted file wins — no render;
#   - otherwise: copy the shipped example (every `!env NAME` in it must be
#     supplied by the environment — a missing one fails the boot loud).
if [ -n "${FACET_CONFIG_FILE:-}" ]; then
  CONFIG_PATH="$FACET_CONFIG_FILE"
  if [ ! -f "$CONFIG_PATH" ]; then
    echo "backend: FACET_CONFIG_FILE is set but the file does not exist: ${CONFIG_PATH}" >&2
    exit 1
  fi
  echo "backend: FACET_CONFIG_FILE is set — skipping the config render (${FACET_CONFIG_FILE})"
elif [ -f "$CONFIG_PATH" ]; then
  echo "backend: ${CONFIG_PATH} exists — skipping the config render"
else
  echo "backend: rendering ${CONFIG_PATH} from the shipped example"
  cp /app/config.production.example.yml "$CONFIG_PATH"
fi

echo "backend: resolved config file ${CONFIG_PATH}"

# The artifact store root — pre-created in the image, re-asserted here so
# a bind mount with a foreign owner still has its directory.
mkdir -p /data/store

# ── Heap cap (one pod per tenant) ──────────────────────────────────────
# The Crystal (Boehm) GC reads `GC_MAXIMUM_HEAP_SIZE` once at process
# start; a value set from inside the process is too late. Derive it here
# from the config file's `memory.max_heap_mb` before `exec ./facet`, so a
# tenant pod caps its heap without a bespoke manifest. An explicit
# `GC_MAXIMUM_HEAP_SIZE` in the environment always wins (a k8s manifest
# may set it directly). `0` or an absent key leaves the GC unbounded.
if [ -n "${GC_MAXIMUM_HEAP_SIZE:-}" ]; then
  case "$GC_MAXIMUM_HEAP_SIZE" in
    0) echo "backend: effective heap cap unbounded (explicit GC_MAXIMUM_HEAP_SIZE=0)" ;;
    *) echo "backend: effective heap cap ${GC_MAXIMUM_HEAP_SIZE} bytes (explicit GC_MAXIMUM_HEAP_SIZE override)" ;;
  esac
else
  # The `memory:` block's `max_heap_mb` (MiB). `grep` keeps the last match
  # in the file; the entrypoint does not ship a YAML parser. The value is
  # a plain integer — a non-numeric line is ignored.
  heap_mb=$(grep -E '^[[:space:]]+max_heap_mb:[[:space:]]*[0-9]+' "$CONFIG_PATH" 2>/dev/null \
    | tail -n 1 | sed -E 's/.*max_heap_mb:[[:space:]]*([0-9]+).*/\1/' || true)
  if [ -n "${heap_mb:-}" ] && [ "$heap_mb" -gt 0 ] 2>/dev/null; then
    GC_MAXIMUM_HEAP_SIZE=$((heap_mb * 1024 * 1024))
    export GC_MAXIMUM_HEAP_SIZE
    echo "backend: effective heap cap ${GC_MAXIMUM_HEAP_SIZE} bytes (${heap_mb} MiB from memory.max_heap_mb in ${CONFIG_PATH})"
  else
    echo "backend: effective heap cap unbounded (no positive memory.max_heap_mb in ${CONFIG_PATH})"
  fi
fi

if [ "${1:-}" = "server" ]; then
  attempt=1
  while :; do
    if echo "facet migrate (attempt $attempt)" && ./facet migrate; then
      break
    fi
    if [ "$attempt" -ge 3 ]; then
      echo "backend: migrate failed after $attempt attempts" >&2
      exit 1
    fi
    sleep 3
    attempt=$((attempt + 1))
  done

  echo "facet seed:core"
  ./facet seed:core
fi

exec ./facet "$@"
