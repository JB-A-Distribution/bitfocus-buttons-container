#!/bin/bash
# Entrypoint for the Bitfocus Buttons container.
#
# Runs as root only long enough to fix ownership of the (possibly freshly
# mounted) config volume, then drops to the unprivileged `buttons` user via
# gosu and execs watchdog-cli as PID 1 so signals (SIGINT on stop) reach it.
set -euo pipefail

CONFIG_DIR="${HOME}/.config/bitfocus-buttons"
PORT="${PORT:-4440}"
ADDR="${LISTEN_ADDRESS:-0.0.0.0}"

mkdir -p "$CONFIG_DIR"
# A named volume mounts in root-owned and empty on first run; make it ours.
chown -R buttons:buttons "${HOME}/.config"

# The app requires a stable machine ID. Debian slim ships none, so generate one
# and persist it in the config volume — stable across restarts/upgrades, unique
# per deployment (Buttons may tie identity/licensing to it).
MID_FILE="${CONFIG_DIR}/machine-id"
if [ ! -s "$MID_FILE" ]; then
    tr -d '-' < /proc/sys/kernel/random/uuid > "$MID_FILE"
    chown buttons:buttons "$MID_FILE"
fi
cp "$MID_FILE" /etc/machine-id
mkdir -p /var/lib/dbus
cp "$MID_FILE" /var/lib/dbus/machine-id

# Remove stale PostgreSQL socket + lock files. PostgreSQL keeps its Unix socket
# and lock inside the (persistent) data directory; after an ungraceful stop
# (docker kill / crash / host reboot) the lock's recorded PID can collide with an
# unrelated live PID when the container's PID namespace resets on restart, making
# PostgreSQL refuse to start ("lock file already exists"). Nothing is running yet
# at entrypoint time, so clearing these is safe.
rm -f "${CONFIG_DIR}/database/.s.PGSQL."* 2>/dev/null || true

ARGS=()

# Migration choice.
#
# From 1.7.x on, Buttons keeps a separate master database per version. The first
# time a new version starts against an existing volume it refuses to boot and
# asks which earlier configuration to import, printing a numbered list:
#
#   Configurations you can import (use --migrate <number> with the number shown):
#    * 1: database-1_6_7 (v1.6.7+5637-stable-cab608da)
#
# Set MIGRATE to that number for that one boot (or 0 to start the new version
# with an empty configuration), then unset it again. The flag is only consulted
# when a choice is pending, but leaving a stale number set means the *next*
# upgrade would silently auto-import whatever happens to be #1 in its list.
#
# Alternatively (1.10+), set MIGRATE_FROM to the exact database name from that
# list (e.g. database-1_8_6). That can't pick the wrong entry if the list order
# changes, so prefer it. MIGRATE and MIGRATE_FROM can't be combined.
if [ -n "${MIGRATE:-}" ] && [ -n "${MIGRATE_FROM:-}" ]; then
    echo "[entrypoint] Set MIGRATE or MIGRATE_FROM, not both." >&2
    exit 1
fi
if [ -n "${MIGRATE_FROM:-}" ]; then
    if ! [[ "$MIGRATE_FROM" =~ ^[A-Za-z0-9_.-]+$ ]]; then
        echo "[entrypoint] MIGRATE_FROM must be a database name like database-1_8_6, got: '${MIGRATE_FROM}'" >&2
        exit 1
    fi
    echo "[entrypoint] MIGRATE_FROM=${MIGRATE_FROM} — passing '--migrate-from ${MIGRATE_FROM}' to watchdog-cli."
    echo "[entrypoint] Remove MIGRATE_FROM from the container's environment once the import has completed."
    ARGS+=(--migrate-from "$MIGRATE_FROM")
    gosu buttons touch "${CONFIG_DIR}/.docker-initialized"
elif [ -n "${MIGRATE:-}" ]; then
    if ! [[ "$MIGRATE" =~ ^[0-9]+$ ]]; then
        echo "[entrypoint] MIGRATE must be a number (the one shown in the importable list), got: '${MIGRATE}'" >&2
        exit 1
    fi
    echo "[entrypoint] MIGRATE=${MIGRATE} — passing '--migrate ${MIGRATE}' to watchdog-cli."
    echo "[entrypoint] Remove MIGRATE from the container's environment once the import has completed."
    ARGS+=(--migrate "$MIGRATE")
    gosu buttons touch "${CONFIG_DIR}/.docker-initialized"
# First-run detection. On a brand-new config, watchdog-cli requires an explicit
# migration choice; --migrate 0 means "start with an empty config". We only pass
# it the very first time so we never wipe an existing database.
elif [ ! -e "${CONFIG_DIR}/.docker-initialized" ]; then
    echo "[entrypoint] First run detected — initializing an empty configuration."
    ARGS+=(--migrate 0)
    gosu buttons touch "${CONFIG_DIR}/.docker-initialized"
fi

# Allow extra watchdog-cli flags via CMD (e.g. --publicHostname buttons.example.com)
if [ "$#" -gt 0 ]; then
    ARGS+=("$@")
fi

echo "[entrypoint] Starting Bitfocus Buttons on ${ADDR}:${PORT} (HTTPS ${ADDR}:$((PORT + 3)))"
# Don't leak PORT/LISTEN_ADDRESS into the app's environment: watchdog-cli gets
# them as arguments and hands them to app-www itself, but every child inherits
# the env, and since 1.8 the NMOS registry (app-registry) listens on $PORT when
# set — stealing 4440 from app-www (EADDRINUSE crash loop).
export -n PORT LISTEN_ADDRESS
exec gosu buttons ./watchdog-cli "${ARGS[@]}" "$ADDR" "$PORT"