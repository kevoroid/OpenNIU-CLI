#!/usr/bin/env bash
# openniu_cli.sh - interactive terminal client for the (unofficial) NIU cloud API.
#
# Made by kevoroid - https://kevoroid.github.io/
# Copyright (c) 2026 kevoroid. All rights reserved.
# Not affiliated with or endorsed by NIU Technologies.
#
# Usage:
#   ./openniu_cli.sh              # interactive menu
#   ./openniu_cli.sh status       # run one command and exit
#   commands: list, details, status, battery, health, stats, daily, trips,
#             notifications, raw, server, verbose, login, logout, about
#
# Servers (pick with menu option "s", or NIU_REGION=eu|us):
#   eu  -> account-fk.niu.com / app-api-fk.niu.com   (Europe, Frankfurt)
#   us  -> account.niu.com    / app-api.niu.com      (US / global)
#   Override hosts with NIU_ACCOUNT_BASE / NIU_API_BASE if NIU changes them.
#
# Requires: bash 3.2+, curl, jq (1.6+), column
#
# Other environment variables (optional):
#   NIU_EMAIL / NIU_PASSWORD   credentials (otherwise prompted; password is hidden)
#   NIU_CACHE                  session file (default ~/.config/niu/session.json, chmod 600)
#   NO_COLOR                   disable colours
#   NIU_DEBUG=1                print raw HTTP responses (for troubleshooting)
#   NIU_APP_UA                 app-like User-Agent used for retries
#
# Endpoints based on community reverse engineering, incl. github.com/bonnee/niu-app-api.

set -uo pipefail

APP_ID="niu_ktdrr960"
VERSION="1.6"
# App-like User-Agent used as a retry for endpoints that reject unknown clients (override: NIU_APP_UA)
APP_UA="${NIU_APP_UA:-manager/4.10.4 (android; Pixel 7 14);lang=en-US;clientIdentifier=Overseas;timezone=Europe/Berlin;model=Pixel 7;deviceName=Pixel 7;ostype=android}"
AUTHOR="kevoroid"
AUTHOR_URL="https://kevoroid.github.io/"
CACHE="${NIU_CACHE:-$HOME/.config/niu/session.json}"
VERBOSE=0

for dep in curl jq column; do
  command -v "$dep" >/dev/null 2>&1 || { echo "Missing dependency: $dep" >&2; exit 1; }
done

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  B=$'\033[1m'; D=$'\033[2m'; G=$'\033[32m'; R=$'\033[31m'; C=$'\033[36m'; Y=$'\033[33m'; N=$'\033[0m'
else
  B=; D=; G=; R=; C=; Y=; N=
fi

ok()   { echo "${G}$*${N}"; }
warn() { echo "${Y}$*${N}"; }
err()  { [ "${QUIET:-0}" = 1 ] || echo "${R}Error: $*${N}" >&2; }
header() { echo; echo "${B}${C}$1${N}"; echo "${D}────────────────────────────────────────${N}"; }

# jq helpers shared by all views
JQH='
def yn: if . == null then null elif (. == 1 or . == true or . == "1" or . == "true") then "yes"
        elif (. == 0 or . == false or . == "0" or . == "false") then "no" else tostring end;
def ts: if . == null or . == 0 or . == "" or . == "0" then null
        else (tonumber | if . > 100000000000 then . / 1000 else . end | floor
              | strflocaltime("%Y-%m-%d %H:%M:%S")) end;
def u(s): if . == null or . == "" then null else "\(.) \(s)" end;
def d: if . == null or . == "" then "-" else tostring end;
def rows: .[] | select(.[1] != null and .[1] != "") | map(tostring) | @tsv;
def flat: paths(scalars) as $p | [($p | map(tostring) | join(".")), (getpath($p) | tostring)] | @tsv;
def items: if type == "array" then . elif type == "object" then (.items // .list // []) else [] end;
def num0: (. // 0) | tostring | (tonumber? // 0);
def slotstate: if type != "object" then "absent"
  else (.isConnected == true or .isConnected == 1 or .isConnected == "1" or .isConnected == "true") as $c
  | (((.bmsId // "") | tostring | length) > 0 or $c or ((.batteryCharging | num0) > 0)
     or (((.gradeBattery // "") | tostring | length) > 0)) as $i
  | (.isConnected == false or .isConnected == 0 or .isConnected == "0" or .isConnected == "false") as $off
  | if ($i | not) then "nodata" elif $off then "disconnected" else "ok" end end;
# blank fields only mean "empty" for the 2nd slot; the 1st may just not be reporting
def slot($k): (.batteries[$k] | slotstate) as $s | if $s == "nodata" and $k == "compartmentB" then "empty" else $s end;
def liverange: (slot("compartmentA") == "ok" or slot("compartmentB") == "ok") as $live
  | .estimatedMileage | if ($live | not) and (. == 0 or . == "0") then null else u("km") end;
def slottext($k): (.batteries[$k]) as $b | slot($k) as $s |
  if $s == "absent" then (if $k == "compartmentB" then "not supported (no 2nd slot reported)" else "not reported" end)
  elif $s == "empty" then "empty (no battery installed, slot available)"
  elif $s == "nodata" then "no live data (scooter offline or battery disconnected)"
  elif $s == "disconnected" then "installed, not connected" + (if ($b.batteryCharging | num0) > 0 then " (last \($b.batteryCharging) %)" else "" end)
  else "\($b.batteryCharging) %" end;
def batrows: [ ["Battery A", slottext("compartmentA")], ["Battery B", slottext("compartmentB")],
  ["Dual battery", (slot("compartmentB") as $s
    | if $s == "absent" then "no" elif $s == "empty" then "supported, 1 battery installed" else "yes, 2 batteries installed" end)] ];
'

print_rows() { # stdin: label<TAB>value
  awk -F'\t' -v b="$B" -v n="$N" '
    { k[NR]=$1; v[NR]=$2; if (length($1) > w) w = length($1) }
    END { for (i = 1; i <= NR; i++) printf "  %s%-*s%s  %s\n", b, w, k[i], n, v[i] }'
}

# print_table "Col1<TAB>Col2..." <<< TSV rows
print_table() {
  local head=$1 body
  body=$(cat)
  if [ -z "$body" ]; then echo "${D}  (no entries)${N}"; return 0; fi
  { printf '%s\n' "$head"; printf '%s\n' "$body"; } | column -t -s $'\t' | sed 's/^/  /'
}

# ---------- servers ----------
REGION=""; ACCOUNT_BASE=""; API_BASE=""

region_label() {
  case "$REGION" in eu) echo "EU (Frankfurt)" ;; us) echo "US / Global" ;; *) echo "not set" ;; esac
}

apply_region() {
  case "$REGION" in
    us) ACCOUNT_BASE="https://account.niu.com";    API_BASE="https://app-api.niu.com" ;;
    *)  ACCOUNT_BASE="https://account-fk.niu.com"; API_BASE="https://app-api-fk.niu.com" ;;
  esac
  ACCOUNT_BASE="${NIU_ACCOUNT_BASE:-$ACCOUNT_BASE}"
  API_BASE="${NIU_API_BASE:-$API_BASE}"
}

set_region() { # set_region eu|us [quiet]
  if [ "$1" != "$REGION" ]; then TOKEN=""; EXPIRES=0; SN=""; SNAME=""; NIU_USER_JSON="{}"; fi  # tokens are per server
  REGION=$1; apply_region; save_session
  [ "${2:-}" = quiet ] || ok "Server: $(region_label)  ($ACCOUNT_BASE | $API_BASE)"
}

choose_region() {
  local def=1 ch
  [ "$REGION" = us ] && def=2
  echo; echo "${B}Select NIU server:${N}"
  echo "  ${B}1${N}) EU (Frankfurt)  ${D}https://account-fk.niu.com | https://app-api-fk.niu.com${N}"
  echo "  ${B}2${N}) US / Global     ${D}https://account.niu.com | https://app-api.niu.com${N}"
  read -r -p "Choice [1-2] ($def): " ch
  case "${ch:-$def}" in 2) set_region us ;; *) set_region eu ;; esac
}

# ---------- session ----------
TOKEN=""; EXPIRES=0; SN=""; SNAME=""; NIU_USER_JSON="{}"

load_session() {
  [ -f "$CACHE" ] || return 0
  TOKEN=$(jq -r '.access_token // ""' "$CACHE" 2>/dev/null)
  EXPIRES=$(jq -r '.expires // 0' "$CACHE" 2>/dev/null)
  SN=$(jq -r '.sn // ""' "$CACHE" 2>/dev/null)
  SNAME=$(jq -r '.name // ""' "$CACHE" 2>/dev/null)
  NIU_USER_JSON=$(jq -c '.user // {}' "$CACHE" 2>/dev/null || echo '{}')
  REGION=$(jq -r '.region // ""' "$CACHE" 2>/dev/null)
}

save_session() {
  mkdir -p "$(dirname "$CACHE")"
  ( umask 077
    jq -n --arg t "$TOKEN" --argjson e "${EXPIRES:-0}" --arg s "$SN" --arg n "$SNAME" --arg r "$REGION" \
      --argjson u "${NIU_USER_JSON:-{\}}" \
      '{access_token:$t, expires:$e, sn:$s, name:$n, region:$r, user:$u}' > "$CACHE" )
}

md5hex() {
  if command -v md5sum >/dev/null 2>&1; then printf '%s' "$1" | md5sum | cut -d' ' -f1
  else printf '%s' "$1" | md5 -q; fi
}

status_hint() {
  case "$1" in
    1131)  echo " -> token invalid or expired" ;;
    1304)  echo " -> requires owner permission (check 'You are owner' in option 2)" ;;
    20038) echo " -> account does not exist on this server (switch server with option 's')" ;;
  esac
}

login() {
  local email="${NIU_EMAIL:-}" pw="${NIU_PASSWORD:-}" resp status exp now code
  [ -n "$REGION" ] || choose_region
  [ -n "$email" ] || read -r -p "NIU account (email or phone): " email
  if [ -z "$pw" ]; then read -r -s -p "Password: " pw; echo; fi
  resp=$(curl -sS -m 20 -w $'\n%{http_code}' -X POST "$ACCOUNT_BASE/v3/api/oauth2/token" -A "openniu-cli/$VERSION" \
    --data-urlencode "account=$email" \
    --data-urlencode "password=$(md5hex "$pw")" \
    -d grant_type=password -d scope=base -d app_id="$APP_ID") || { err "network error during login"; return 1; }
  code=${resp##*$'\n'}; resp=${resp%$'\n'*}
  # note: the debug line would contain the access token, same as for api calls
  [ "${NIU_DEBUG:-0}" = 1 ] && echo "${D}[debug] POST /v3/api/oauth2/token -> HTTP $code: ${resp:0:400}${N}" >&2
  status=$(jq -r '.status // empty' <<<"$resp" 2>/dev/null)
  if [ "$status" != "0" ]; then
    err "login failed: $(jq -r '"\(.status) \(.desc)"' <<<"$resp" 2>/dev/null || echo "$resp")$(status_hint "$status")"
    return 1
  fi
  TOKEN=$(jq -r '.data.token.access_token' <<<"$resp")
  NIU_USER_JSON=$(jq -c '.data.user // {}' <<<"$resp")
  exp=$(jq -r '.data.token.token_expires_in // 0 | floor' <<<"$resp")
  now=$(date +%s)
  if [ "$exp" -lt 1000000000 ]; then EXPIRES=$((now + exp)); else EXPIRES=$exp; fi
  save_session
  ok "Logged in to $(region_label). Token valid until $(jq -rn --argjson e "$EXPIRES" '$e | strflocaltime("%Y-%m-%d %H:%M")')"
}

ensure_token() {
  local now; now=$(date +%s)
  if [ -z "$TOKEN" ] || { [ "${EXPIRES:-0}" -gt 0 ] && [ "$now" -gt "$EXPIRES" ]; }; then
    login || return 1
  fi
}

# api METHOD PATH [extra curl args...]
# On success stores the response's .data JSON in $DATA. Sets API_STATUS for fallbacks.
# Not meant to be called inside $(...) so token refreshes persist. QUIET=1 hides errors.
API_STATUS=0; API_DESC=""; DATA=""; QUIET=0
# Optional per-call User-Agent override: API_UA="..." api ...   (NIU_DEBUG=1 prints raw responses)
api() {
  local method=$1 path=$2 resp code attempt ua="${API_UA:-openniu-cli/$VERSION}"
  shift 2
  ensure_token || return 1
  for attempt in 1 2; do
    resp=$(curl -sS -m 20 -w $'\n%{http_code}' -X "$method" -H "token: $TOKEN" -H "Accept: application/json" \
      -H "Accept-Language: en-US" -A "$ua" "$@" "$API_BASE/$path") \
      || { API_STATUS=-1; API_DESC="network error"; err "network error calling /$path"; return 1; }
    code=${resp##*$'\n'}; resp=${resp%$'\n'*}
    [ "${NIU_DEBUG:-0}" = 1 ] && echo "${D}[debug] $method /$path (UA: $ua) -> HTTP $code: ${resp:0:400}${N}" >&2
    if ! jq -e . >/dev/null 2>&1 <<<"$resp"; then
      API_STATUS=-2
      API_DESC="HTTP $code, non-JSON: $( [ -n "$resp" ] && printf '%s' "$resp" | tr -s '[:space:]' ' ' | cut -c1-160 || echo '(empty body)')"
      err "/$path: $API_DESC"; return 1
    fi
    API_STATUS=$(jq -r '.status // 0' <<<"$resp")
    API_DESC=$(jq -r '.desc // ""' <<<"$resp")
    if [ "$API_STATUS" = "1131" ] && [ "$attempt" = 1 ]; then
      warn "Token rejected, logging in again..."; TOKEN=""; login || return 1; continue
    fi
    if [ "$API_STATUS" != "0" ]; then
      err "API error on /$path: $API_STATUS $API_DESC$(status_hint "$API_STATUS")"; return 1
    fi
    DATA=$(jq '.data' <<<"$resp"); return 0
  done
}

# show TITLE DATA_JSON JQ_ROWS_PROGRAM
show() {
  local title=$1 data=$2 prog=$3 out
  header "$title"
  out=$(jq -r "$JQH $prog | rows" <<<"$data" 2>/dev/null)
  if [ -n "$out" ]; then print_rows <<<"$out"; fi
  if [ -z "$out" ] || [ "$VERBOSE" = 1 ]; then
    [ -n "$out" ] && echo "${D}"$'\n'"  All fields:${N}"
    out=$(jq -r "$JQH flat" <<<"$data")
    if [ -n "$out" ]; then print_rows <<<"$out"; else echo "${D}  (empty response)${N}"; fi
  fi
}

raw_if_verbose() { [ "$VERBOSE" = 1 ] && { echo "${D}"$'\n'"  Raw:${N}"; jq . <<<"$1"; }; return 0; }

# ---------- commands ----------
fetch_scooters() { # v5 list first, fall back to the older motoinfo/list (result in $DATA)
  local n
  ensure_token || return 1
  if QUIET=1 api GET "v5/scooter/list"; then
    n=$(jq "$JQH items | length" <<<"$DATA")
    [ "$n" -gt 0 ] && return 0
  fi
  api POST "motoinfo/list" -d masterOnly=0
}

print_profile() {
  local out
  header "Account ($(region_label))"
  out=$(jq -r "$JQH"'
    def pos(s): if . == null or . == "" or . == 0 or . == "0" then null else "\(.) \(s)" end;
    [ ["User ID",      (.user_id // .uid)],
      ["Nickname",     (.nick_name // .nickname)],
      ["Real name",    (.real_name // .realname)],
      ["Last name",    .last_name],
      ["Email",        (.email // (.emails[0].address? // null))],
      ["Mobile",       .mobile],
      ["Country code", ((.country_code // .countryCode) | if . == null or . == "" then null else "+\(.)" end)],
      ["Birthdate",    .birthdate],
      ["Gender (raw)", (.gender | if . == 0 or . == "0" or . == "" then null else . end)],
      ["Height",       (.height | pos("cm"))],
      ["Weight",       (.weight | pos("kg"))],
      ["Signature",    .sign],
      ["Avatar",       (.avatar // .headimg)] ] | rows' <<<"${NIU_USER_JSON:-{\}}" 2>/dev/null)
  if [ -n "$out" ]; then print_rows <<<"$out"
  else echo "${D}  No profile saved yet. Log in again (option 'l') to load it.${N}"; fi
}

cmd_list() {
  local d table count choice
  fetch_scooters || return 1; d=$DATA
  print_profile
  table=$(jq -r "$JQH"' items | to_entries[]
    | [(.key + 1 | tostring),
       (.value.scooter_name // .value.name | d),
       (.value.sn_id // .value.sn | d),
       (.value.product_type // .value.productType // .value.type | d)] | @tsv' <<<"$d")
  header "Your scooters ($(region_label))"
  print_table $'#\tName\tSerial (SN)\tType' <<<"$table"
  [ -n "$table" ] || return 1
  count=$(wc -l <<<"$table" | tr -d ' ')
  choice=1
  if [ "$count" -gt 1 ]; then
    read -r -p $'\n'"Select scooter [1-$count]: " choice
    case "$choice" in ''|*[!0-9]*) choice=1 ;; esac
    { [ "$choice" -lt 1 ] || [ "$choice" -gt "$count" ]; } && choice=1
  fi
  SNAME=$(sed -n "${choice}p" <<<"$table" | cut -f2)
  SN=$(sed -n "${choice}p" <<<"$table" | cut -f3)
  save_session
  echo; ok "Selected: $SNAME ($SN)"
}

need_sn() { [ -n "$SN" ] || cmd_list; [ -n "$SN" ]; }

cmd_details() {
  need_sn || return 1
  local d it feats
  api POST "motoinfo/list" -d masterOnly=0 || return 1; d=$DATA
  it=$(jq --arg sn "$SN" "$JQH"' items | (map(select((.sn // .sn_id) == $sn)) | .[0]) // .[0] // {}' <<<"$d")
  show "Scooter details — ${SNAME:-$SN}" "$it" '
    [ ["Name",             (.name // .scooter_name)],
      ["Serial (SN)",      (.sn // .sn_id)],
      ["Product type",     (.productType // .product_type)],
      ["Type",             .type],
      ["Brand",            .brand],
      ["Special edition",  .specialEdition],
      ["Frame no.",        .frameNo],
      ["Engine no.",       .engineNo],
      ["Vehicle type ID",  .vehicleTypeId],
      ["Dual battery",     (.isDoubleBattery | yn)],
      ["Lite model",       (.isLite | yn)],
      ["You are owner",    (.isMaster | yn)],
      ["Bound users",      .bindNum],
      ["Bound since",      (.bindDate | ts)],
      ["Last GPS update",  (.gpsTimestamp | ts)],
      ["Last info update", (.infoTimestamp | ts)] ]'
  feats=$(jq -r "$JQH"' (.features // [])[] | [(.featureName | d), ((.isSupport | yn) // "-"), (.switch_status | d)] | @tsv' <<<"$it")
  if [ -n "$feats" ]; then echo; echo "  ${B}Features${N}"; print_table $'Feature\tSupported\tSwitch' <<<"$feats"; fi
}

# v5 lists a blank 2nd slot even on single-battery models; trust the scooter record. Updates $DATA.
drop_unused_slot() {
  local d=$DATA single
  [ "$(jq -r "$JQH"' slot("compartmentB")' <<<"$d")" = empty ] || return 0
  if QUIET=1 api POST "motoinfo/list" -d masterOnly=0; then
    single=$(jq -r --arg sn "$SN" "$JQH"' items | map(select((.sn // .sn_id) == $sn)) | .[0].isDoubleBattery | yn' <<<"$DATA")
    [ "$single" = no ] && d=$(jq 'del(.batteries.compartmentB)' <<<"$d")
  fi
  DATA=$d
}

# Live status in $DATA. v5 (needs the app User-Agent) has data where v3 is blank on some models.
live_info() {
  local d track v3="v3/motor_data/index_info?sn=$SN"
  if API_UA="$APP_UA" QUIET=1 api GET "v5/scooter/motor_data/index_info?sn=$SN" \
      && jq -e 'type == "object" and length > 0' >/dev/null <<<"$DATA"; then
    d=$DATA
    # v5 can leave the last trip empty
    if jq -e '(.lastTrack.time // 0) == 0' >/dev/null <<<"$d" && QUIET=1 api GET "$v3"; then
      track=$(jq -c '.lastTrack // empty' <<<"$DATA")
      [ -n "$track" ] && d=$(jq --argjson t "$track" '.lastTrack = $t' <<<"$d")
    fi
    DATA=$d
  else
    api GET "$v3" || return 1
  fi
  drop_unused_slot
}

# merge_live V3_JSON LIVE_JSON: overlay live values on v3 battery data, which keeps cycles,
# temperature, faults etc. Result in $DATA.
merge_live() {
  DATA=$(jq --argjson live "$2" "$JQH"'
    . as $old | reduce (($live.batteries // {}) | to_entries[] | select(.value | type == "object")) as $c (.;
      .batteries[$c.key] = (($old.batteries[$c.key] // {})
        | if ($old | slot($c.key)) != "ok" then del(.temperature, .temperatureDesc, .chargedTimes) else . end)  # placeholders
        + ($c.value | with_entries(select(.value != null and .value != ""))))
    | . + ($live | {isCharging, estimatedMileage, centreCtrlBattery} | with_entries(select(.value != null and .value != "")))' <<<"$1")
  drop_unused_slot
}

cmd_status() {
  need_sn || return 1
  local d; live_info || return 1; d=$DATA
  show "Live status — ${SNAME:-$SN}" "$d" '
    ((.position // .postion) // {}) as $p | ($p.lng // $p.lon) as $lng |
    [ ["Online",               (.ss_online_sta | yn)],
      ["Connected",            (.isConnected | yn)],
      ["Ignition (ACC)",       (.isAccOn | yn)],
      ["Alarm armed",          (.isFortificationOn | yn)],
      ["Lock status (raw)",    .lockStatus],
      ["Charging",             (.isCharging | yn)] ] + batrows + [
      ["Est. range",           liverange],
      ["Time to full",         (.leftTime | u("h"))],
      ["Speed",                (.nowSpeed | u("km/h"))],
      ["ECU backup battery",   (.centreCtrlBattery | u("%"))],
      ["GPS signal",           .gps],
      ["GPS accuracy (HDOP)",  .hdop],
      ["GSM signal",           .gsm],
      ["Position",             (if $p.lat and $lng then "\($p.lat), \($lng)  https://maps.google.com/?q=\($p.lat),\($lng)" else null end)],
      ["Last trip distance",   (.lastTrack.distance | u("m"))],
      ["Last trip duration",   (.lastTrack.ridingTime | u("s"))],
      ["Last trip at",         (.lastTrack.time | ts)],
      ["ECU protocol version", .ss_protocol_ver],
      ["GPS updated",          (.gpsTimestamp | ts)],
      ["Info updated",         ((.infoTimestamp // .time) | ts)] ]'
}

cmd_battery() {
  need_sn || return 1
  local d live; api GET "v3/motor_data/battery_info?sn=$SN" || return 1; d=$DATA
  live_info || return 1; live=$DATA
  merge_live "$d" "$live"; d=$DATA
  show "Battery details — ${SNAME:-$SN}" "$d" '
    [ ["Charging",           (.isCharging | yn)] ] + batrows + [
      ["Est. range",         liverange],
      ["ECU backup battery", (.centreCtrlBattery | u("%"))] ] +
    [ (.batteries // {}) | to_entries[] | select(.value | type == "object")
      | select((.key == "compartmentB" and (.value | slotstate) == "nodata") | not) | (.key[-1:]) as $t | .value |
      (slotstate == "ok") as $live |   # otherwise zeros and temperatures are placeholders
      ["[\($t)] Connected",        (.isConnected | yn)],
      ["[\($t)] Charge",           (.batteryCharging | if ($live | not) and (. == 0 or . == "0") then null else u("%") end)],
      ["[\($t)] Charge cycles",    .chargedTimes],
      ["[\($t)] Temperature",      (if $live then .temperature | u("°C") else null end)],
      ["[\($t)] Temperature note", (if $live then .temperatureDesc else null end)],
      ["[\($t)] Grade",            .gradeBattery],
      ["[\($t)] Total energy",     .totalPoint],
      ["[\($t)] Battery ID",       .bmsId] ]'
}

cmd_health() {
  need_sn || return 1
  local d live recs
  api GET "v3/motor_data/battery_info/health?sn=$SN" || return 1; d=$DATA
  live_info || return 1; live=$DATA
  merge_live "$d" "$live"; d=$DATA
  show "Battery health — ${SNAME:-$SN}" "$d" '
    [ ["Dual battery", ((if .isDoubleBattery != null then .isDoubleBattery else .batteries.isDoubleBattery end) | yn)] ] +
    [ (.batteries // {}) | to_entries[] | select(.value | type == "object")
      | select((.key == "compartmentB" and (.value | slotstate) == "nodata")) | ["[\(.key[-1:])] Slot", "empty (no battery installed)"] ] +
    [ (.batteries // {}) | to_entries[] | select(.value | type == "object")
      | select((.key == "compartmentB" and (.value | slotstate) == "nodata") | not) | (.key[-1:]) as $t | .value |
      ["[\($t)] Connected",  (.isConnected | yn)],
      ["[\($t)] Charge",     (.batteryCharging | u("%"))],
      ["[\($t)] Grade",      .gradeBattery],
      ["[\($t)] Battery ID", .bmsId],
      ["[\($t)] Faults",     (if .faults == null then null elif (.faults | length) == 0 then "none" else (.faults | map(tostring) | join(", ")) end)] ]'
  recs=$(jq -r "$JQH"' (.batteries // {}) | to_entries[] | select(.value | type == "object") | (.key[-1:]) as $t
    | (.value.healthRecords // empty) | (if type == "array" then .[] else . end)
    | [$t, ((.time | ts) // "-"), (.name | d), (.result | d), (.chargeCount | d)] | @tsv' <<<"$d")
  if [ -n "$recs" ]; then echo; echo "  ${B}Health records${N}"; print_table $'Batt\tTime\tName\tResult\tCharge count' <<<"$recs"; fi
}

cmd_stats() {
  need_sn || return 1
  local d; api POST "motoinfo/overallTally" --data-urlencode "sn=$SN" || return 1; d=$DATA
  show "Overall stats — ${SNAME:-$SN}" "$d" '
    [ ["Total distance (odometer)", (.totalMileage | u("km"))],
      ["Days since activation",     .bindDaysCount] ]'
}

cmd_daily() {
  need_sn || return 1
  local d; api GET "v3/motor_data/cycling_statistics?sn=$SN&sortby=1" || return 1; d=$DATA
  header "Daily riding stats — ${SNAME:-$SN}"
  jq -r "$JQH"' items[] | [(.date | d), (.everydayMileage | d), (.ridingTime | d), (.maxSpeed | d), ((.AvgSpeed // .avgSpeed) | d)] | @tsv' <<<"$d" \
    | print_table $'Date\tDistance\tRiding time\tMax speed\tAvg speed'
  raw_if_verbose "$d"
}

TRIP_ERRS=""
trip_try() { # trip_try LABEL api-args...  (collects errors in TRIP_ERRS)
  local label=$1; shift
  QUIET=1 api "$@" && return 0
  TRIP_ERRS="${TRIP_ERRS}  ${B}${label}${N}  $API_STATUS $API_DESC$(status_hint "$API_STATUS")"$'\n'
  return 1
}

cmd_trips() {
  need_sn || return 1
  local d body
  body=$(jq -nc --arg sn "$SN" '{index:"0", pagesize:10, sn:$sn}')
  ensure_token || return 1
  TRIP_ERRS=""
  # Try request variants in order. A successful call with an empty list just means "no trips".
  # The legacy v3 endpoint (bonnee/niu-app-api, app 3.7.2) is the last resort.
  if   trip_try "v5 JSON          " POST "v5/track/list/v2" -H "Content-Type: application/json" -d "$body"; then :
  elif API_UA="$APP_UA" trip_try "v5 JSON (app UA) " POST "v5/track/list/v2" -H "Content-Type: application/json" -d "$body"; then :
  elif trip_try "v5 form          " POST "v5/track/list/v2" -d index=0 -d pagesize=10 --data-urlencode "sn=$SN"; then :
  elif trip_try "v3 legacy        " POST "v3/motor_data/track" -d index=0 -d pagesize=10 --data-urlencode "sn=$SN" --data-urlencode "token=$TOKEN"; then :
  else
    err "trips could not be loaded"
    printf '%s' "$TRIP_ERRS" >&2
    echo "  ${D}Tip: run 'NIU_DEBUG=1 ./openniu_cli.sh trips' to see the raw responses${N}" >&2
    return 1
  fi
  d=$DATA
  header "Recent trips — ${SNAME:-$SN}"
  jq -r "$JQH"' items[] |
    [ ((.startTime | ts) // (.date | d)),
      ((.endTime | ts) // "-"),
      ((.ridingtime // .ridingTime) as $s | if $s == null then "-" else "\(($s | tonumber) / 60 | floor) min" end),
      (if .distance == null then "-" else "\(((.distance | tonumber) / 10 | round) / 100) km" end),
      (if .avespeed == null then "-" else "\(.avespeed) km/h" end),
      (if .startPoint.battery != null and .lastPoint.battery != null then "\(.startPoint.battery)→\(.lastPoint.battery) %" else "-" end) ] | @tsv' <<<"$d" \
    | print_table $'Start\tEnd\tDuration\tDistance\tAvg speed\tBattery'
  raw_if_verbose "$d"
}

cmd_notifications() {
  need_sn || return 1
  local d; api POST "v3/msg/card_lists" --data-urlencode "sn=$SN" --data-urlencode "token=$TOKEN" || return 1; d=$DATA
  header "Notifications — ${SNAME:-$SN}"
  jq -r "$JQH"' items[] | [((.time | ts) // "-"), (.title | d), (.motorName | d), "\(.mainCate | d)/\(.subCate | d)"] | @tsv' <<<"$d" \
    | print_table $'Time\tTitle\tVehicle\tCategory'
  raw_if_verbose "$d"
}

cmd_raw() {
  local method path kind body d
  read -r -p "Method [GET/POST] (GET): " method; method=$(tr '[:lower:]' '[:upper:]' <<<"${method:-GET}")
  read -r -p "Path (e.g. v3/motor_data/index_info?sn=${SN:-SN}): " path; path="${path#/}"
  [ -n "$path" ] || return 0
  if [ "$method" = "POST" ]; then
    read -r -p "Body type [form/json] (form): " kind
    read -r -p "Body (form: a=1&b=2 | json: {...}, empty for none): " body
    if [ "${kind:-form}" = json ]; then
      api POST "$path" -H "Content-Type: application/json" -d "${body:-{\}}" || return 1; d=$DATA
    else
      api POST "$path" -d "$body" || return 1; d=$DATA
    fi
  else
    api GET "$path" || return 1; d=$DATA
  fi
  header "$method /$path"
  if [ -t 1 ]; then jq -C . <<<"$d"; else jq . <<<"$d"; fi
}

cmd_server()  { choose_region; }
cmd_about() {
  header "OpenNIU CLI v$VERSION"
  echo "  Made by ${B}$AUTHOR${N} - $AUTHOR_URL"
  echo "  Copyright (c) 2026 $AUTHOR. All rights reserved."
  echo "  ${D}Unofficial tool, not affiliated with NIU Technologies.${N}"
}
cmd_verbose() { if [ "$VERBOSE" = 1 ]; then VERBOSE=0; else VERBOSE=1; fi; ok "Show all fields: $([ "$VERBOSE" = 1 ] && echo on || echo off)"; }
cmd_login()   { login; }
cmd_logout()  { TOKEN=""; EXPIRES=0; SN=""; SNAME=""; NIU_USER_JSON="{}"; save_session; ok "Logged out (token, profile and selected scooter removed)."; }

menu() {
  echo
  echo "${B}${C}OpenNIU CLI v$VERSION${N}${D}  by $AUTHOR · $AUTHOR_URL${N}"
  echo "${D}server=$(region_label)  scooter=${SNAME:-${SN:-none}}${N}"
  echo "  ${B}1${N}) Account & scooters / select SN"
  echo "  ${B}2${N}) Scooter details & features"
  echo "  ${B}3${N}) Live status"
  echo "  ${B}4${N}) Battery details"
  echo "  ${B}5${N}) Battery health & faults"
  echo "  ${B}6${N}) Overall stats (odometer)"
  echo "  ${B}7${N}) Daily riding stats"
  echo "  ${B}8${N}) Recent trips"
  echo "  ${B}9${N}) Notifications"
  echo "  ${B}0${N}) Custom API call"
  echo "  ${B}s${N}) Switch server (EU / US)"
  echo "  ${B}v${N}) Toggle 'show all fields'"
  echo "  ${B}l${N}) Log in again"
  echo "  ${B}x${N}) Log out (delete saved token)"
  echo "  ${B}a${N}) About"
  echo "  ${B}q${N}) Quit"
}

dispatch() {
  case "$1" in
    1|list)          cmd_list ;;
    2|details)       cmd_details ;;
    3|status)        cmd_status ;;
    4|battery)       cmd_battery ;;
    5|health)        cmd_health ;;
    6|stats)         cmd_stats ;;
    7|daily)         cmd_daily ;;
    8|trips)         cmd_trips ;;
    9|notifications) cmd_notifications ;;
    0|raw)           cmd_raw ;;
    s|server)        cmd_server ;;
    v|verbose)       cmd_verbose ;;
    l|login)         cmd_login ;;
    x|logout)        cmd_logout ;;
    a|about|version|--version) cmd_about ;;
    *) warn "Unknown option: $1"; return 2 ;;
  esac
}

load_session
apply_region
case "${NIU_REGION:-}" in eu|us) [ "$NIU_REGION" != "$REGION" ] && set_region "$NIU_REGION" quiet ;; esac

if [ $# -gt 0 ]; then dispatch "$1"; exit $?; fi

[ -n "$REGION" ] || choose_region

while true; do
  menu
  read -r -p $'\n'"Select: " choice || { echo; break; }
  case "$choice" in q|Q|quit|exit) break ;; esac
  dispatch "$choice"
done
