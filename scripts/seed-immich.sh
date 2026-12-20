#!/bin/bash
# Seeds a fresh, throwaway Immich server for the integration tests.
#
# Usage: scripts/seed-immich.sh <baseURL> <fixturesDir> <seedJson>
#   e.g. scripts/seed-immich.sh http://127.0.0.1:2284 build/it-fixtures build/it-fixtures/seed-v3.json
#
# Creates the admin, an API key with the saver's permissions and a limited key (album.read only), uploads the
# fixtures from scripts/make-fixtures.swift, waits for their previews, then builds the library:
#   album "Trip" (lisbon, berlin, honolulu), album "Empty", berlin favourited,
#   plain-a archived, locked in the locked folder, trashed in the trash.
# Writes <seedJson> and prints "URL KEY" and the hidden asset ids.
#
# Never point this at a real server: it signs up an admin with the dummy credentials from docker/.env.example.
set -euo pipefail

if [ $# -ne 3 ]; then
    echo "usage: $0 <baseURL> <fixturesDir> <seedJson>" >&2
    exit 2
fi
BASE="${1%/}"
FIXTURES="$2"
SEED_JSON="$3"
ADMIN_EMAIL="${IMMICH_IT_ADMIN_EMAIL:-admin@example.test}"
ADMIN_PASSWORD="${IMMICH_IT_ADMIN_PASSWORD:-dummy-password}"
PIN_CODE="${IMMICH_IT_PIN_CODE:-123456}"
PREVIEW_TIMEOUT="${IMMICH_IT_PREVIEW_TIMEOUT:-180}"

TOKEN=""
BODY_FILE="$(mktemp)"
trap 'rm -f "$BODY_FILE"' EXIT

log() { echo "seed[$BASE]: $*" >&2; }
die() { log "error: $*"; exit 1; }

# api METHOD PATH [JSON]: calls the API with the admin session; prints the response body, fails on non-2xx.
api() {
    local method="$1" path="$2" data="${3:-}" status
    local args=(-sS -o "$BODY_FILE" -w '%{http_code}' -X "$method" -H 'Accept: application/json')
    [ -n "$TOKEN" ] && args+=(-H "Authorization: Bearer $TOKEN")
    [ -n "$data" ] && args+=(-H 'Content-Type: application/json' --data "$data")
    status="$(curl "${args[@]}" "$BASE/api$path")" || die "$method $path: connection failed"
    case "$status" in
        2??) cat "$BODY_FILE" ;;
        *) die "$method $path -> HTTP $status: $(cat "$BODY_FILE")" ;;
    esac
}

# ---- server version (differences between majors are handled below) ----
MAJOR="$(api GET /server/version | jq -r .major)"
log "server major version $MAJOR"
case "$MAJOR" in
    3 | 4) ;;
    *) die "unexpected server major version $MAJOR" ;;
esac

# ---- admin, session, keys ----
api POST /auth/admin-sign-up \
    "$(jq -nc --arg e "$ADMIN_EMAIL" --arg p "$ADMIN_PASSWORD" '{email: $e, password: $p, name: "IT Admin"}')" >/dev/null
TOKEN="$(api POST /auth/login \
    "$(jq -nc --arg e "$ADMIN_EMAIL" --arg p "$ADMIN_PASSWORD" '{email: $e, password: $p}')" | jq -r .accessToken)"
[ -n "$TOKEN" ] && [ "$TOKEN" != null ] || die "login returned no access token"

KEY="$(api POST /api-keys \
    '{"name":"saver","permissions":["asset.read","asset.view","asset.download","album.read","face.read"]}' \
    | jq -r .secret)"
LIMITED_KEY="$(api POST /api-keys '{"name":"limited","permissions":["album.read"]}' | jq -r .secret)"
[ -n "$KEY" ] && [ "$KEY" != null ] && [ -n "$LIMITED_KEY" ] && [ "$LIMITED_KEY" != null ] \
    || die "API key creation returned no secret"

# ---- upload ----
upload() {
    local file="$FIXTURES/$1" status response
    [ -f "$file" ] || die "missing fixture $file (run scripts/make-fixtures.swift first)"
    status="$(curl -sS -o "$BODY_FILE" -w '%{http_code}' -X POST \
        -H "Authorization: Bearer $TOKEN" -H 'Accept: application/json' \
        -F "assetData=@$file" \
        --form-string "fileCreatedAt=2024-01-01T00:00:00.000Z" \
        --form-string "fileModifiedAt=2024-01-01T00:00:00.000Z" \
        "$BASE/api/assets")" || die "upload $1: connection failed"
    response="$(cat "$BODY_FILE")"
    case "$status" in 2??) ;; *) die "upload $1 -> HTTP $status: $response" ;; esac
    [ "$(jq -r .status <<<"$response")" = created ] || die "upload $1 was not created: $response"
    jq -r .id <<<"$response"
}

LISBON="$(upload lisbon.jpg)"
BERLIN="$(upload berlin.jpg)"
HONOLULU="$(upload honolulu.jpg)"
PLAIN_A="$(upload plain-a.jpg)"
PLAIN_B="$(upload plain-b.jpg)"
PORTRAIT="$(upload portrait.jpg)"
LOCKED="$(upload locked.jpg)"
TRASHED="$(upload trashed.jpg)"
VIDEO="$(upload video.mp4)"
ALL=("$LISBON" "$BERLIN" "$HONOLULU" "$PLAIN_A" "$PLAIN_B" "$PORTRAIT" "$LOCKED" "$TRASHED" "$VIDEO")
log "uploaded ${#ALL[@]} assets"

# ---- wait for previews (metadata extraction runs first, so EXIF is in place too) ----
deadline=$((SECONDS + PREVIEW_TIMEOUT))
pending=("${ALL[@]}")
while [ ${#pending[@]} -gt 0 ]; do
    still=()
    for id in "${pending[@]}"; do
        code="$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $TOKEN" \
            "$BASE/api/assets/$id/thumbnail?size=preview")" || code=000
        [ "$code" = 200 ] || still+=("$id")
    done
    pending=("${still[@]+"${still[@]}"}")
    [ ${#pending[@]} -eq 0 ] && break
    [ $SECONDS -lt $deadline ] || die "previews not ready after ${PREVIEW_TIMEOUT}s: ${pending[*]}"
    sleep 1
done
log "all previews ready"

# ---- library ----
ids() { jq -nc '$ARGS.positional' --args "$@"; }

TRIP_ALBUM="$(api POST /albums "$(jq -nc --argjson a "$(ids "$LISBON" "$BERLIN" "$HONOLULU")" \
    '{albumName: "Trip", assetIds: $a}')" | jq -r .id)"
EMPTY_ALBUM="$(api POST /albums '{"albumName":"Empty"}' | jq -r .id)"

# Bulk update: v3 accepts PUT and PATCH, v4 makes PATCH the default (PUT is deprecated, dropped in v5).
# PATCH works on both.
update() { api PATCH /assets "$1" >/dev/null; }
update "$(jq -nc --argjson i "$(ids "$BERLIN")" '{ids: $i, isFavorite: true}')"
update "$(jq -nc --argjson i "$(ids "$PLAIN_A")" '{ids: $i, visibility: "archive"}')"

# Locked folder: set a PIN, unlock this session, then move the photo.
api POST /auth/pin-code "$(jq -nc --arg p "$PIN_CODE" '{pinCode: $p}')" >/dev/null
api POST /auth/session/unlock "$(jq -nc --arg p "$PIN_CODE" '{pinCode: $p}')" >/dev/null
update "$(jq -nc --argjson i "$(ids "$LOCKED")" '{ids: $i, visibility: "locked"}')"

# Trash (not a permanent delete).
api DELETE /assets "$(jq -nc --argjson i "$(ids "$TRASHED")" '{ids: $i, force: false}')" >/dev/null

# ---- check the server took it all ----
check() {
    local id="$1" filter="$2" what="$3"
    api GET "/assets/$id" | jq -e "$filter" >/dev/null || die "$what did not stick for $id"
}
check "$BERLIN" '.isFavorite == true' "favourite"
check "$PLAIN_A" '.visibility == "archive"' "archive"
check "$LOCKED" '.visibility == "locked"' "locked"
check "$TRASHED" '.isTrashed == true' "trash"

# ---- seed output ----
mkdir -p "$(dirname "$SEED_JSON")"
jq -n \
    --arg url "$BASE" --arg key "$KEY" --arg limitedKey "$LIMITED_KEY" --argjson major "$MAJOR" \
    --arg archived "$PLAIN_A" --arg locked "$LOCKED" --arg trashed "$TRASHED" --arg video "$VIDEO" \
    --arg trip "$TRIP_ALBUM" --arg empty "$EMPTY_ALBUM" --arg berlin "$BERLIN" \
    --argjson tripAssets "$(ids "$LISBON" "$BERLIN" "$HONOLULU")" \
    --argjson visibleImages "$(ids "$LISBON" "$BERLIN" "$HONOLULU" "$PLAIN_B" "$PORTRAIT")" \
    '{url: $url, key: $key, limitedKey: $limitedKey, major: $major,
      hidden: {archived: $archived, locked: $locked, trashed: $trashed},
      videoId: $video,
      albums: {trip: $trip, empty: $empty},
      berlinId: $berlin,
      tripAssetIds: $tripAssets,
      visibleImageIds: $visibleImages}' >"$SEED_JSON"
log "wrote $SEED_JSON"

echo "$BASE $KEY"
echo "archived=$PLAIN_A locked=$LOCKED trashed=$TRASHED video=$VIDEO"
