#!/bin/bash
# Runs the integration tests against throwaway Immich v3.4.3 and v4.0.0 stacks in Docker.
#
# Usage: scripts/integration.sh          (or: make integration)
#        KEEP=1 scripts/integration.sh   leave both stacks running afterwards, for debugging
#
# Starts the compose projects immich-it-v3 and immich-it-v4 (docker/compose.yml), seeds them
# (scripts/seed-immich.sh), runs `swift test --filter IntegrationTests` and removes both projects with their
# volumes on exit. It touches nothing else: no prune, no other containers.
#
# Settings: docker/.env if present, then docker/.env.example; variables already set in the environment win,
# e.g. IMMICH_IT_V4_PORT=2285 make integration
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$(pwd)"
FIXTURES="$ROOT/build/it-fixtures"
VERSIONS=(v3 v4)
READY_TIMEOUT="${IMMICH_IT_READY_TIMEOUT:-180}"

log() { echo "integration: $*" >&2; }
die() { log "error: $*"; exit 1; }

# Reads KEY=value lines, setting only variables that are not set yet.
load_env() {
    local key value
    while IFS='=' read -r key value || [ -n "$key" ]; do
        [[ "$key" =~ ^[A-Z_][A-Z0-9_]*$ ]] || continue
        [ -n "${!key+set}" ] || export "$key=$value"
    done <"$1"
}
[ -f docker/.env ] && load_env docker/.env
load_env docker/.env.example

for tool in docker curl jq nc swift; do
    command -v "$tool" >/dev/null || die "$tool is required"
done
docker info >/dev/null 2>&1 || die "Docker is not running"

project() { echo "immich-it-$1"; }
compose() {
    local version="$1"
    shift
    docker compose -f docker/compose.yml -p "$(project "$version")" --profile "$version" "$@"
}
port_of() {
    case "$1" in
        v3) echo "$IMMICH_IT_V3_PORT" ;;
        v4) echo "$IMMICH_IT_V4_PORT" ;;
    esac
}

teardown() {
    local status=$?
    trap - EXIT INT TERM
    if [ "${KEEP:-0}" = 1 ]; then
        log "KEEP=1: leaving the stacks running"
        for version in "${VERSIONS[@]}"; do
            log "  $version: http://127.0.0.1:$(port_of "$version")  seed: $FIXTURES/seed-$version.json"
            log "  remove with: docker compose -p $(project "$version") down -v"
        done
    else
        log "removing the test stacks"
        for version in "${VERSIONS[@]}"; do
            compose "$version" down -v --remove-orphans >/dev/null 2>&1 \
                || log "warning: could not remove $(project "$version")"
        done
    fi
    exit "$status"
}

# Start from scratch: remove leftovers of our own two projects (e.g. from KEEP=1), nothing else.
for version in "${VERSIONS[@]}"; do
    compose "$version" down -v --remove-orphans >/dev/null 2>&1 || true
done

# The host ports must be free; whatever holds them is left alone.
[ "$IMMICH_IT_V3_PORT" != "$IMMICH_IT_V4_PORT" ] || die "IMMICH_IT_V3_PORT and IMMICH_IT_V4_PORT are both $IMMICH_IT_V3_PORT"
for version in "${VERSIONS[@]}"; do
    port="$(port_of "$version")"
    if nc -z -G 2 127.0.0.1 "$port" >/dev/null 2>&1; then
        die "port $port (for $version) is already in use by another process. Stop it, or pick another port," \
            "e.g. IMMICH_IT_$(echo "$version" | tr a-z A-Z)_PORT=2285 make integration"
    fi
done

trap teardown EXIT
trap 'exit 130' INT TERM

log "generating fixtures in $FIXTURES"
swift scripts/make-fixtures.swift "$FIXTURES" >/dev/null

for version in "${VERSIONS[@]}"; do
    log "starting $(project "$version") on 127.0.0.1:$(port_of "$version")"
    compose "$version" up -d --quiet-pull >/dev/null 2>&1 || {
        compose "$version" up -d 2>&1 | tail -20 >&2 || true
        die "could not start $(project "$version")"
    }
done

for version in "${VERSIONS[@]}"; do
    url="http://127.0.0.1:$(port_of "$version")"
    deadline=$((SECONDS + READY_TIMEOUT))
    until curl -fsS -m 2 "$url/api/server/ping" 2>/dev/null | grep -q pong; do
        if [ $SECONDS -ge $deadline ]; then
            compose "$version" logs --tail 40 "server-$version" >&2 || true
            die "$version did not answer $url/api/server/ping within ${READY_TIMEOUT}s"
        fi
        sleep 2
    done
    log "$version is up: $(curl -fsS "$url/api/server/version" | jq -c '{major, minor, patch}')"
done

for version in "${VERSIONS[@]}"; do
    scripts/seed-immich.sh "http://127.0.0.1:$(port_of "$version")" "$FIXTURES" "$FIXTURES/seed-$version.json" \
        >/dev/null
    log "$version seeded"
done

log "running swift test --filter IntegrationTests"
IMMICH_IT_V3_SEED="$FIXTURES/seed-v3.json" IMMICH_IT_V4_SEED="$FIXTURES/seed-v4.json" \
    swift test --filter IntegrationTests
