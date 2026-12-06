#!/usr/bin/env bash
# GeoKing — Play Developer API + synchronisation empreintes Firebase.
set -euo pipefail

[[ -n "${GK_PLAY_API_LOADED:-}" ]] && return 0
GK_PLAY_API_LOADED=1

PLAY_API_SCOPE="https://www.googleapis.com/auth/androidpublisher"
PLAY_API_BASE="https://androidpublisher.googleapis.com/androidpublisher/v3/applications"

gk_b64url() { openssl base64 -e -A | tr '+/' '-_' | tr -d '='; }

gk_sha_strip() {
  printf '%s' "${1//:/}" | tr '[:upper:]' '[:lower:]'
}

gk_sha_format_colons() {
  local h; h="$(gk_sha_strip "$1")"
  local out="" i
  for ((i = 0; i < ${#h}; i += 2)); do
    [ -n "$out" ] && out+=:
    out+="${h:i:2}"
  done
  printf '%s' "$(printf '%s' "$out" | tr '[:lower:]' '[:upper:]')"
}

gk_play_sa_json_path() {
  if [ -n "${PLAY_SERVICE_ACCOUNT_JSON:-}" ] && [ -f "$PLAY_SERVICE_ACCOUNT_JSON" ]; then
    printf '%s' "$PLAY_SERVICE_ACCOUNT_JSON"
    return 0
  fi
  local c
  for c in \
    "$SCRIPTS/.play-service-account.json" \
    "$ROOT/secrets/"*play*.json \
    "$ROOT/secrets/"*service*.json; do
    [ -f "$c" ] || continue
    printf '%s' "$c"
    return 0
  done
  return 1
}

gk_google_sa_access_token() {
  local sa_file="$1"
  local scope="${2:-$PLAY_API_SCOPE}"
  need jq openssl curl

  local client_email private_key pem now exp header payload unsigned sig jwt token
  client_email="$(jq -r '.client_email' "$sa_file")"
  private_key="$(jq -r '.private_key' "$sa_file")"
  [ -n "$client_email" ] && [ "$client_email" != null ] || return 1
  [ -n "$private_key" ] && [ "$private_key" != null ] || return 1

  now="$(date +%s)"
  exp=$((now + 3500))
  pem="$(mktemp)"
  # shellcheck disable=SC2064
  trap "rm -f '$pem'" RETURN
  printf '%s\n' "$private_key" > "$pem"

  header='{"alg":"RS256","typ":"JWT"}'
  payload="$(jq -nc \
    --arg iss "$client_email" \
    --arg scope "$scope" \
    --argjson iat "$now" \
    --argjson exp "$exp" \
    '{iss:$iss,scope:$scope,aud:"https://oauth2.googleapis.com/token",iat:$iat,exp:$exp}')"

  unsigned="$(printf '%s' "$header" | gk_b64url).$(printf '%s' "$payload" | gk_b64url)"
  sig="$(printf '%s' "$unsigned" | openssl dgst -sha256 -sign "$pem" | gk_b64url)"
  jwt="${unsigned}.${sig}"

  token="$(curl -fsS -X POST https://oauth2.googleapis.com/token \
    -d "grant_type=urn:ietf:params:oauth:grant-type:jwt-bearer&assertion=${jwt}" \
    | jq -r '.access_token // empty')"
  [ -n "$token" ] || return 1
  printf '%s' "$token"
}

gk_play_api() {
  local method="$1" path="$2" token="$3"
  shift 3
  curl -fsS -X "$method" "${PLAY_API_BASE}/${path}" \
    -H "Authorization: Bearer ${token}" \
    -H "Content-Type: application/json" \
    "$@"
}

# Wear / TV tracks use colons (e.g. wear:internal). Path segments must be percent-encoded.
gk_play_track_path() {
  local app_id="$1" edit="$2" track="$3"
  local enc
  enc="$(gk_urlencode "$track")"
  printf '%s/edits/%s/tracks/%s' "$app_id" "$edit" "$enc"
}

# Verify the service account can call the Play Developer API for this package.
# Prints a clear invite hint on 403 (common when using Firebase Admin SA before Play invite).
gk_play_check_access() {
  local token="$1"
  local sa_file="${2:-}"
  local tmp code email=""
  need curl jq
  tmp="$(mktemp)"
  code="$(curl -sS -o "$tmp" -w '%{http_code}' \
    -X POST "${PLAY_API_BASE}/${APP_ID}/edits" \
    -H "Authorization: Bearer ${token}" \
    -H "Content-Type: application/json" \
    -d '{}')"
  if [ "$code" = "200" ]; then
    local edit
    edit="$(jq -r '.id // empty' "$tmp")"
    rm -f "$tmp"
    [ -n "$edit" ] || return 1
    gk_play_edit_delete "$token" "$edit"
    return 0
  fi
  if [ -n "$sa_file" ] && [ -f "$sa_file" ]; then
    email="$(jq -r '.client_email // empty' "$sa_file")"
  fi
  echo "Play API HTTP ${code} pour ${APP_ID}:" >&2
  cat "$tmp" >&2
  echo >&2
  rm -f "$tmp"
  if [ "$code" = "403" ] || [ "$code" = "401" ]; then
    echo "Le compte de service n'a pas le droit Play Developer API sur cette app." >&2
    [ -n "$email" ] && echo "  client_email : ${email}" >&2
    echo "  1. Play Console → Utilisateurs et permissions → Inviter ${email:-le client_email du JSON}" >&2
    echo "  2. Rôle : Gestionnaire de releases (accès à l'app ${APP_ID})" >&2
    [ -n "${PLAY_USERS_AND_PERMISSIONS:-}" ] && echo "  3. ${PLAY_USERS_AND_PERMISSIONS}" >&2
    echo "  Puis attendre ~15–60 min avant de relancer." >&2
  fi
  return 1
}

gk_play_edit_insert() {
  local token="$1"
  gk_play_api POST "${APP_ID}/edits" "$token" | jq -r '.id // empty'
}

gk_play_edit_delete() {
  local token="$1" edit="$2"
  gk_play_api DELETE "${APP_ID}/edits/${edit}" "$token" >/dev/null 2>&1 || true
}

gk_play_latest_version_code() {
  local token="$1"
  need jq
  local edit track json codes
  edit="$(gk_play_edit_insert "$token")"
  [ -n "$edit" ] || return 1
  codes=""
  # Bundles already uploaded (even if not on a track) still consume versionCodes.
  json="$(gk_play_api GET "${APP_ID}/edits/${edit}/bundles" "$token" 2>/dev/null || true)"
  if [ -n "$json" ]; then
    while IFS= read -r vc; do
      [ -n "$vc" ] || continue
      codes="${codes}${vc}"$'\n'
    done < <(printf '%s' "$json" | jq -r '.bundles[]?.versionCode // empty' 2>/dev/null)
  fi
  json="$(gk_play_api GET "${APP_ID}/edits/${edit}/tracks" "$token" 2>/dev/null || true)"
  if [ -n "$json" ]; then
    while IFS= read -r vc; do
      [ -n "$vc" ] || continue
      codes="${codes}${vc}"$'\n'
    done < <(printf '%s' "$json" | jq -r '.tracks[]?.releases[]?.versionCodes[]? // empty' 2>/dev/null)
  else
    for track in internal alpha beta production wear:internal wear:qa wear:beta wear:production; do
      json="$(gk_play_api GET "$(gk_play_track_path "$APP_ID" "$edit" "$track")" "$token" 2>/dev/null || true)"
      [ -n "$json" ] || continue
      while IFS= read -r vc; do
        [ -n "$vc" ] || continue
        codes="${codes}${vc}"$'\n'
      done < <(printf '%s' "$json" | jq -r '.releases[]?.versionCodes[]? // empty' 2>/dev/null)
    done
  fi
  gk_play_edit_delete "$token" "$edit"
  [ -n "$codes" ] || return 1
  printf '%s' "$codes" | awk 'NF { if ($1+0 > max+0) max = $1 } END { if (max != "") print max }'
}

# Next versionCode for a local release: max(Play tracks, playstore/version.properties) + 1.
# Falls back to version.properties (or 1) when Play has no releases yet.
gk_play_next_version_code() {
  local token="$1"
  local props_vc play_vc next=1
  if [ -f "$ROOT/playstore/version.properties" ]; then
    props_vc="$(grep '^versionCode=' "$ROOT/playstore/version.properties" | cut -d= -f2- || true)"
    if [[ "${props_vc:-}" =~ ^[0-9]+$ ]]; then
      next=$((props_vc + 1))
    fi
  fi
  if play_vc="$(gk_play_latest_version_code "$token" 2>/dev/null)"; then
    if [[ "$play_vc" =~ ^[0-9]+$ ]] && [ $((play_vc + 1)) -gt "$next" ]; then
      next=$((play_vc + 1))
    fi
  fi
  printf '%s' "$next"
}

# Build releaseNotes JSON array from playstore/whatsnew/whatsnew-<locale> files.
gk_play_release_notes_json() {
  local dir="${1:-$ROOT/playstore/whatsnew}"
  need jq
  local f lang text arr='[]'
  [ -d "$dir" ] || { printf '%s' "$arr"; return 0; }
  for f in "$dir"/whatsnew-*; do
    [ -f "$f" ] || continue
    lang="${f##*/whatsnew-}"
    [ -n "$lang" ] || continue
    text="$(cat "$f")"
    arr="$(jq -nc --argjson a "$arr" --arg lang "$lang" --arg text "$text" \
      '$a + [{language:$lang, text:$text}]')"
  done
  printf '%s' "$arr"
}

# Upload AAB into an existing edit. Prints Bundle JSON (includes versionCode).
gk_play_upload_bundle() {
  local token="$1" edit="$2" aab="$3"
  [ -f "$aab" ] || return 1
  local tmp code
  tmp="$(mktemp)"
  code="$(curl -sS -o "$tmp" -w '%{http_code}' \
    -X POST \
    -H "Authorization: Bearer ${token}" \
    -H "Content-Type: application/octet-stream" \
    --data-binary @"${aab}" \
    "https://androidpublisher.googleapis.com/upload/androidpublisher/v3/applications/${APP_ID}/edits/${edit}/bundles?uploadType=media")"
  if [ "$code" != "200" ]; then
    echo "Play bundles.upload HTTP ${code}:" >&2
    cat "$tmp" >&2
    echo >&2
    rm -f "$tmp"
    return 1
  fi
  cat "$tmp"
  rm -f "$tmp"
}

# PUT edits.tracks/{track} with HTTP status (for track-alias fallback on 404).
_gk_play_track_put() {
  local token="$1" edit="$2" track_name="$3" body="$4"
  local tmp code path
  path="$(gk_play_track_path "$APP_ID" "$edit" "$track_name")"
  tmp="$(mktemp)"
  code="$(curl -sS -o "$tmp" -w '%{http_code}' -X PUT "${PLAY_API_BASE}/${path}" \
    -H "Authorization: Bearer ${token}" \
    -H "Content-Type: application/json" \
    -d "$body")"
  if [ "$code" = "200" ]; then
    cat "$tmp"
    rm -f "$tmp"
    return 0
  fi
  echo "Play tracks.update HTTP ${code} (track=${track_name}):" >&2
  cat "$tmp" >&2
  echo >&2
  rm -f "$tmp"
  return 1
}

gk_play_log_available_tracks() {
  local token="$1" edit="$2"
  local json names
  json="$(gk_play_api GET "${APP_ID}/edits/${edit}/tracks" "$token" 2>/dev/null || true)"
  [ -n "$json" ] || return 0
  names="$(printf '%s' "$json" | jq -r '.tracks[]?.track // empty' 2>/dev/null | paste -sd, -)"
  [ -n "$names" ] || return 0
  echo "Play tracks visible in this edit: ${names}" >&2
}

# Assign uploaded versionCode(s) to a track (status completed by default).
gk_play_track_assign() {
  local token="$1" edit="$2" track="$3" version_code="$4"
  local status="${5:-completed}"
  local notes_json="${6:-[]}"
  need jq
  local body try_track path tmp code
  local -a candidates=()
  case "$track" in
    wear:internal) candidates=("wear:internal" "wear:qa") ;;
    wear:qa) candidates=("wear:qa" "wear:internal") ;;
    *) candidates=("$track") ;;
  esac
  for try_track in "${candidates[@]}"; do
    body="$(jq -nc \
      --arg track "$try_track" \
      --arg status "$status" \
      --argjson vc "$version_code" \
      --argjson notes "$notes_json" \
      '{track:$track, releases:[{versionCodes:[$vc|tostring], status:$status, releaseNotes:$notes}]}')"
    if _gk_play_track_put "$token" "$edit" "$try_track" "$body" >/dev/null; then
      [ "$try_track" != "$track" ] && \
        echo "Play track: using ${try_track} (requested ${track})" >&2
      return 0
    fi
  done
  gk_play_log_available_tracks "$token" "$edit"
  case "$track" in
    wear:*)
      echo "::error::Wear track '${track}' missing for ${APP_ID}. In Play Console open …/advanced-distribution?tab=releaseTypes → Ajouter un facteur de forme → Wear OS (creates wear:internal), then re-run." >&2
      ;;
  esac
  return 1
}

# Commit a Play edit. On HTTP 400 about changesNotSentForReview, retries once with
# the opposite query-param (Play Console managed-publishing policy flips either way).
gk_play_edit_commit() {
  local token="$1" edit="$2"
  local skip_review="${3:-false}"
  local base_url="${PLAY_API_BASE}/${APP_ID}/edits/${edit}:commit"
  local prefer_skip=false
  if [ "$skip_review" = true ] || [ "$skip_review" = "true" ]; then
    prefer_skip=true
  fi

  _gk_play_commit_url() {
    local skip="$1"
    if [ "$skip" = true ]; then
      printf '%s?changesNotSentForReview=true' "$base_url"
    else
      printf '%s' "$base_url"
    fi
  }

  local attempt=1 max=4 tmp code body skip_try flipped=false
  skip_try="$prefer_skip"
  while true; do
    tmp="$(mktemp)"
    code="$(curl -sS -o "$tmp" -w '%{http_code}' -X POST "$(_gk_play_commit_url "$skip_try")" \
      -H "Authorization: Bearer ${token}" \
      -H "Content-Type: application/json")"
    if [ "$code" = "200" ]; then
      cat "$tmp"
      rm -f "$tmp"
      return 0
    fi
    body="$(cat "$tmp")"
    echo "Play edits.commit HTTP ${code} (attempt ${attempt}/${max}):" >&2
    printf '%s\n' "$body" >&2
    echo >&2
    rm -f "$tmp"

    if [ "$code" = "400" ] && [ "$flipped" = false ] && \
      printf '%s' "$body" | grep -q 'changesNotSentForReview'; then
      if [ "$skip_try" = true ]; then
        skip_try=false
      else
        skip_try=true
      fi
      flipped=true
      echo "Play edits.commit: retrying once with opposite changesNotSentForReview (skip=${skip_try})…" >&2
      continue
    fi

    if [ "$attempt" -lt "$max" ] && [[ "$code" =~ ^(429|5[0-9][0-9])$ ]]; then
      sleep $((attempt * 20))
      attempt=$((attempt + 1))
      continue
    fi
    return 1
  done
}

# High-level: create edit → upload AAB → assign track → commit.
# Prints committed edit JSON on success. Cleans up the edit on failure.
gk_play_release_aab() {
  local token="$1" aab="$2" track="${3:-internal}"
  local skip_review="${4:-false}"
  local status="${5:-completed}"
  local notes_dir="${6:-$ROOT/playstore/whatsnew}"

  need jq
  local edit bundle_json version_code notes_json commit_json
  edit="$(gk_play_edit_insert "$token")"
  [ -n "$edit" ] || return 1

  # shellcheck disable=SC2064
  trap "gk_play_edit_delete '$token' '$edit'" RETURN

  echo "  → upload AAB ($(du -h "$aab" | awk '{print $1}'))…" >&2
  bundle_json="$(gk_play_upload_bundle "$token" "$edit" "$aab")" || return 1
  version_code="$(printf '%s' "$bundle_json" | jq -r '.versionCode // empty')"
  [ -n "$version_code" ] || {
    echo "Play upload: versionCode manquant dans la réponse bundle" >&2
    printf '%s\n' "$bundle_json" >&2
    return 1
  }
  echo "  → bundle versionCode=${version_code}" >&2

  notes_json="$(gk_play_release_notes_json "$notes_dir")"
  echo "  → piste ${track} (status=${status})…" >&2
  gk_play_track_assign "$token" "$edit" "$track" "$version_code" "$status" "$notes_json" >/dev/null || return 1

  echo "  → commit edit…" >&2
  commit_json="$(gk_play_edit_commit "$token" "$edit" "$skip_review")" || return 1
  trap - RETURN
  printf '%s' "$commit_json"
}

gk_play_generated_apks_json() {
  local token="$1" version_code="$2"
  # GET .../applications/{package}/generatedApks/{versionCode}
  gk_play_api GET "${APP_ID}/generatedApks/${version_code}" "$token"
}

gk_play_universal_apk_download_id() {
  local json="$1"
  jq -r '
    .generatedApks[]?
    | select(.generatedUniversalApk.downloadId != null)
    | .generatedUniversalApk.downloadId
    | select(. != "")
    ' <<<"$json" | head -1
}

gk_urlencode() {
  # GK_PYTHON set by project-env / gk_python_ensure; fall back to PATH after ensure.
  "${GK_PYTHON:-python3}" -c "import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1], safe=''))" "$1"
}

gk_play_download_universal_apk() {
  local token="$1" version_code="$2" download_id="$3" dest="$4"
  local enc
  enc="$(gk_urlencode "$download_id")"
  # GET .../generatedApks/{versionCode}/downloads/{downloadId}:download?alt=media
  curl -fsSL \
    "${PLAY_API_BASE}/${APP_ID}/generatedApks/${version_code}/downloads/${enc}:download?alt=media" \
    -H "Authorization: Bearer ${token}" \
    -o "$dest"
}

gk_apksigner() {
  local d sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
  ls -d "$sdk"/build-tools/*/apksigner 2>/dev/null | sort -V | tail -1
}

# Play App Signing APKs are often v2/v3-only — keytool -jarfile (v1 JAR) fails.
gk_sha_from_apk() {
  local apk="$1" kind="$2" # SHA1 | SHA256
  local out as
  need keytool
  if [ "$kind" = SHA256 ]; then
    out="$(keytool -printcert -jarfile "$apk" 2>/dev/null \
      | awk -F'SHA256: ' '/SHA256:/{gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}')"
  else
    out="$(keytool -printcert -jarfile "$apk" 2>/dev/null \
      | awk -F'SHA1: ' '/SHA1:/{gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}')"
  fi
  if [ -n "$out" ]; then
    printf '%s' "$out"
    return 0
  fi
  as="$(gk_apksigner)"
  [ -n "$as" ] || return 1
  if [ "$kind" = SHA256 ]; then
    "$as" verify --print-certs "$apk" 2>/dev/null \
      | awk -F': ' '/Signer #1 certificate SHA-256 digest:/{print $2; exit}'
  else
    "$as" verify --print-certs "$apk" 2>/dev/null \
      | awk -F': ' '/Signer #1 certificate SHA-1 digest:/{print $2; exit}'
  fi
}

gk_sha1_from_apk() { gk_sha_from_apk "$1" SHA1; }

gk_sha256_from_apk() { gk_sha_from_apk "$1" SHA256; }

gk_play_app_signing_sha1() {
  local token="${1:-}"
  local version_code="${2:-}"
  local sa_file apk_json download_id tmp_apk sha1

  if [ -z "$token" ]; then
    sa_file="$(gk_play_sa_json_path)" || return 1
    token="$(gk_google_sa_access_token "$sa_file")" || return 1
  fi

  if [ -z "$version_code" ]; then
    version_code="$(gk_play_latest_version_code "$token")" || return 1
  fi

  apk_json="$(gk_play_generated_apks_json "$token" "$version_code")" || return 1
  download_id="$(gk_play_universal_apk_download_id "$apk_json")"
  [ -n "$download_id" ] || return 1

  tmp_apk="$(mktemp "${TMPDIR:-/tmp}/geoking-play-XXXXXX.apk")"
  # shellcheck disable=SC2064
  trap "rm -f '$tmp_apk'" RETURN
  gk_play_download_universal_apk "$token" "$version_code" "$download_id" "$tmp_apk"
  sha1="$(gk_sha1_from_apk "$tmp_apk")"
  [ -n "$sha1" ] || return 1
  gk_sha_format_colons "$sha1"
}

# Download the Play App Signing universal APK once and print both fingerprints,
# colon-formatted, on a single line: "<SHA-1> <SHA-256>". Empty on failure.
gk_play_app_signing_fps() {
  local token="${1:-}" version_code="${2:-}"
  local sa_file apk_json download_id tmp_apk sha1 sha256

  if [ -z "$token" ]; then
    sa_file="$(gk_play_sa_json_path)" || return 1
    token="$(gk_google_sa_access_token "$sa_file")" || return 1
  fi
  if [ -z "$version_code" ]; then
    version_code="$(gk_play_latest_version_code "$token")" || return 1
  fi
  apk_json="$(gk_play_generated_apks_json "$token" "$version_code")" || return 1
  download_id="$(gk_play_universal_apk_download_id "$apk_json")"
  [ -n "$download_id" ] || return 1

  tmp_apk="$(mktemp "${TMPDIR:-/tmp}/geoking-play-XXXXXX.apk")"
  # shellcheck disable=SC2064
  trap "rm -f '$tmp_apk'" RETURN
  gk_play_download_universal_apk "$token" "$version_code" "$download_id" "$tmp_apk"
  sha1="$(gk_sha1_from_apk "$tmp_apk")"
  sha256="$(gk_sha256_from_apk "$tmp_apk")"
  [ -n "$sha1" ] || return 1
  printf '%s %s' "$(gk_sha_format_colons "$sha1")" "$(gk_sha_format_colons "$sha256")"
}

gk_play_app_signing_sha256() {
  local fps; fps="$(gk_play_app_signing_fps "$@")" || return 1
  printf '%s' "${fps#* }"
}

gk_firebase_android_app_id() {
  if [ -n "${FIREBASE_ANDROID_APP_ID:-}" ] && [ "$FIREBASE_ANDROID_APP_ID" != null ]; then
    printf '%s' "$FIREBASE_ANDROID_APP_ID"
    return 0
  fi
  if [ -f "$GS" ] && command -v jq >/dev/null 2>&1; then
    jq -r '.client[0].client_info.mobilesdk_app_id // empty' "$GS"
    return 0
  fi
  return 1
}

# Android Firebase app ID: manifest → existing google-services.json → live `apps:list`.
gk_firebase_android_app_id_resolve() {
  local id
  id="$(gk_firebase_android_app_id 2>/dev/null || true)"
  if [ -n "$id" ] && [ "$id" != null ]; then printf '%s' "$id"; return 0; fi
  gk_firebase_cli_ready || return 1
  firebase apps:list ANDROID --project "$PROJECT_ID" 2>/dev/null \
    | grep -oiE '1:[0-9]+:android:[0-9a-f]+' | head -1
}

# Web OAuth client (client_type 3) from a google-services.json (defaults to $GS).
gk_web_client_id_from_gs() {
  local f="${1:-$GS}"
  [ -f "$f" ] && command -v jq >/dev/null 2>&1 || return 1
  jq -r '.client[0].oauth_client[]? | select(.client_type == 3) | .client_id' "$f" \
    | grep -m1 '.'
}

gk_firebase_cli_ready() {
  local list
  command -v firebase >/dev/null 2>&1 || return 1
  list="$(firebase login:list 2>/dev/null)" || return 1
  printf '%s' "$list" | grep -q 'No logged in users' && return 1
  printf '%s' "$list" | grep -q '@'
}

gk_firebase_sha_list_raw() {
  local app_id="$1"
  firebase apps:android:sha:list "$app_id" --project "$PROJECT_ID" 2>/dev/null
}

gk_firebase_sha_known() {
  local needle; needle="$(gk_sha_strip "$1")"
  local app_id out h
  app_id="$(gk_firebase_android_app_id)" || return 1
  gk_firebase_cli_ready || return 1
  out="$(gk_firebase_sha_list_raw "$app_id")" || return 1
  while IFS= read -r h; do
    [ "$(gk_sha_strip "$h")" = "$needle" ] && return 0
  done < <(printf '%s' "$out" | grep -oiE '[0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){19}|[0-9A-Fa-f]{40}')
  return 1
}

gk_firebase_sha_create() {
  local sha1="$1"
  local app_id hash
  app_id="$(gk_firebase_android_app_id)" || return 1
  gk_firebase_cli_ready || return 1
  hash="$(gk_sha_strip "$sha1")"
  firebase apps:android:sha:create "$app_id" "$hash" --project "$PROJECT_ID" >/dev/null
}

gk_firebase_sha_ensure() {
  local sha1="$2"
  local label="$1"
  [ -n "$sha1" ] || return 1
  sha1="$(gk_sha_format_colons "$sha1")"
  if gk_firebase_sha_known "$sha1"; then
    ok "Firebase · $label déjà enregistré — ${c_bold}${sha1}${c_off}"
    return 0
  fi
  if gk_firebase_sha_create "$sha1"; then
    ok "Firebase · $label ajouté — ${c_bold}${sha1}${c_off}"
    return 0
  fi
  return 1
}

gk_sync_local_sha_to_firebase() {
  local label="$1" sha1="$2"
  [ -n "$sha1" ] || return 1
  if ! gk_firebase_cli_ready; then
    hint "Firebase CLI : ${c_bold}firebase login${c_off} pour enregistrer $label automatiquement"
    hint "SHA-1 $label : ${c_bold}$(gk_sha_format_colons "$sha1")${c_off}"
    return 1
  fi
  gk_firebase_sha_ensure "$label" "$sha1"
}

# Affiché quand l'API Play ne peut pas fournir le SHA-1 App Signing (②).
gk_hint_play_sha_manual_fallback() {
  local reason="${1:-}"
  [ -n "$reason" ] && hint "$reason"
  hint "Repli manuel :"
  hint "  1. Play Console → Intégrité → Play app signing"
  hint "  2. Section « App signing key certificate » → copier le SHA-1"
  hint "  3. Firebase → Paramètres → ton app Android → Ajouter une empreinte"
  show_link "Ouvrir Play · App signing" "$PLAY_APP_INTEGRITY"
}

gk_sync_play_app_signing_sha() {
  local sha1 sa_file interactive="${GK_SHA_SYNC_INTERACTIVE:-true}"

  subhead "② Play App Signing — SHA-1 via API Play Developer"
  if ! sa_file="$(gk_play_sa_json_path)"; then
    warn "Compte de service Play absent — lecture API impossible"
    hint "Auto : ./scripts/setup-release.sh play"
    hint "      → enregistre scripts/.play-service-account.json (gitignored)"
    gk_hint_play_sha_manual_fallback
    return 1
  fi

  if ! sha1="$(gk_play_app_signing_sha1)"; then
    warn "API Play : échec de lecture du SHA-1 App Signing"
    hint "Vérifie : release déjà publiée sur Play (AAB signé par Google)"
    hint "         compte de service invité avec droit « Gestionnaire de releases »"
    gk_hint_play_sha_manual_fallback
    return 1
  fi

  ok "SHA-1 App Signing (②) : ${c_bold}${sha1}${c_off}"
  gk_sync_local_sha_to_firebase "Play App Signing ②" "$sha1" || true

  if [ "$interactive" = true ] && gk_firebase_cli_ready \
     && confirm "Télécharger google-services.json mis à jour ?"; then
    local app_id
    app_id="$(gk_firebase_android_app_id)" || die "firebaseAndroidAppId manquant dans project.manifest.json"
    need firebase
    firebase apps:sdkconfig ANDROID "$app_id" --project "$PROJECT_ID" > "$GS"
    ok "google-services.json mis à jour → $GOOGLE_SERVICES_REL"
    if command -v gh >/dev/null 2>&1 && confirm "Pousser GOOGLE_SERVICES_JSON sur GitHub ?"; then
      gk_push_google_services_secret
    fi
  fi
  return 0
}

gk_sync_all_sha_fingerprints() {
  local d u
  subhead "Synchronisation empreintes → Firebase"
  if ! gk_firebase_cli_ready; then
    warn "firebase login requis pour la synchro automatique"
    show_url "https://firebase.google.com/docs/cli#install-cli"
  fi

  d="$(gk_sha1_debug)"
  [ -n "$d" ] && gk_sync_local_sha_to_firebase "Debug ①" "$d" || true

  u="$(gk_sha1_upload)"
  [ -n "$u" ] && gk_sync_local_sha_to_firebase "Upload ③" "$u" || true

  gk_sync_play_app_signing_sha || true
}
