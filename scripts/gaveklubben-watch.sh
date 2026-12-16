#!/bin/sh
# Overvaager gaveklubben.dk's produktkatalog via shoppens tRPC-API.
#
# Henter hele produktlisten (ca. 513 varer) i ét kald og sammenligner med
# forrige snapshot:
#   - nye varer (nye varenumre)         -> Discord-besked
#   - aendret pris eller foerpris (RRP) -> Discord-besked
#
# Foerste gang (eller hvis snapshot er tabt, fx efter genstart) gemmes blot en
# baseline, saa der ikke sendes falske "ny vare"-beskeder.
#
# Miljoevariabler:
#   DISCORD_WEBHOOK   webhook-URL
#   INTERVAL          sekunder mellem tjek (default 300)
#   BASE_URL          shoppens base-URL
#   STATE_FILE        snapshotsfil (default /state/products.tsv)
#   DETECT_ONLY=1     hent og vis antal varer, afslut
#   DRY_RUN=1         vis beskeder i stedet for at poste dem
#   RUN_ONCE=1        koer ét tjek og afslut (til test)

set -u

BASE="${BASE_URL:-https://a58uy1lh5t1oilb67l0gaveklubben.dk}"
HOOK="${DISCORD_WEBHOOK:-}"
INTERVAL="${INTERVAL:-300}"
STATE_FILE="${STATE_FILE:-/state/products.tsv}"
UA="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
TAB=$(printf '\t')

# tRPC-batch-query: hele kataloget i ét kald. API'et kraever "meta"-blokken.
INPUT='{"0":{"json":{"brand_names":[],"supplier_names":null,"price_min":null,"price_max":null,"limit":1000,"offset":0,"sort_by":null,"skip":0,"take":1000,"category_ids":[]},"meta":{"values":{"supplier_names":["undefined"],"price_min":["undefined"],"price_max":["undefined"],"sort_by":["undefined"]},"v":1}}}'

TMP="${TMPDIR:-/tmp}/gaveklubben-watch"
mkdir -p "$TMP" "$(dirname "$STATE_FILE")" 2>/dev/null || true

log() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*"; }

# Hent kataloget og skriv én linje pr. vare (laveste variantpris):
#   id <TAB> titel <TAB> brand <TAB> pris <TAB> foerpris
fetch_products() {
  out="$1"
  code=$(curl -sS --compressed -m 90 -A "$UA" -H 'Accept: application/json' \
    -G --data-urlencode 'batch=1' --data-urlencode "input=$INPUT" \
    -o "$out.raw" -w '%{http_code}' "${BASE}/api/trpc/products.list" 2>/dev/null) || code=000
  if [ "$code" != "200" ]; then
    log "API svarede HTTP $code"
    rm -f "$out.raw"
    return 1
  fi

  if ! jq -r '
    .[0].result.data.json.products[]
    | . as $p
    | ([ .variants[]?
         | select(.calculated_price != null and .calculated_price.calculated_amount != null)
       ] | sort_by(.calculated_price.calculated_amount) | .[0]) as $v
    | select($v != null)
    | [ (.external_id // ""),
        ((.title // "") | gsub("[\\t\\r\\n]+"; " ")),
        ((.brand.name // "") | gsub("[\\t\\r\\n]+"; " ")),
        ($v.calculated_price.calculated_amount | tostring),
        (((($v.metadata.recommended_retail_prices // {}) | if type == "object" then .DKK else null end) // 0) | tostring)
      ] | @tsv
  ' "$out.raw" > "$out.tmp" 2>/dev/null; then
    log "kunne ikke laese API-svaret"
    rm -f "$out.raw" "$out.tmp"
    return 1
  fi
  rm -f "$out.raw"

  if [ ! -s "$out.tmp" ]; then
    log "tom produktliste i API-svaret"
    rm -f "$out.tmp"
    return 1
  fi
  mv "$out.tmp" "$out"
  return 0
}

# Sammenlign snapshot ($1) med forrige ($STATE_FILE).
# Output-linjer:
#   NEW  <TAB> id <TAB> titel <TAB> brand <TAB> pris <TAB> foerpris
#   DROP/UP <TAB> id <TAB> titel <TAB> brand <TAB> gl.pris <TAB> ny.pris <TAB> gl.foerpris <TAB> ny.foerpris
compute_events() {
  awk -F "$TAB" -v OFS="$TAB" '
    NR==FNR { op[$1]=$4; orr[$1]=$5; next }
    {
      if (!($1 in op)) { print "NEW", $0; next }
      if (op[$1] + 0 != $4 + 0 || orr[$1] + 0 != $5 + 0) {
        if (($4 + 0) < (op[$1] + 0)) dir = "DROP"
        else if (($4 + 0) > (op[$1] + 0)) dir = "UP"
        else if (($5 + 0) < (orr[$1] + 0)) dir = "DROP"
        else dir = "UP"
        print dir, $1, $2, $3, op[$1], $4, orr[$1], $5
      }
    }
  ' "$STATE_FILE" "$1"
}

# Byg Discord-payload (JSON) for én gruppe haendelser.
# $1 = kind (NEW|DROP|UP), $2 = titel, $3 = farve (decimal), $4 = event-fil
make_payload() {
  jq -R -s -c \
    --arg kind "$1" --arg title "$2" --argjson color "$3" \
    --arg base "$BASE" --arg ts "$TS" --arg footer "$FOOTER" '
    split("\n") | map(select(length > 0) | split("\t")) as $rows
    | ($rows | map(
        if $kind == "NEW" then
          "• **" + .[2] + "**" + (if .[3] != "" then " — " + .[3] else "" end)
          + "\n   " + .[4] + " kr."
          + (if (.[5] | tonumber) > (.[4] | tonumber) then
               " (før " + .[5] + " kr. · spar "
               + (((.[5] | tonumber) - (.[4] | tonumber)) | floor | tostring) + " kr. · "
               + ((((.[5] | tonumber) - (.[4] | tonumber)) / (.[5] | tonumber) * 100) | floor | tostring)
               + " % rabat)"
             else "" end)
          + " · [åbn vare](" + $base + "/da/products/" + .[1] + ")"
        else
          "• **" + .[2] + "**" + (if .[3] != "" then " — " + .[3] else "" end)
          + "\n   "
          + (if (.[4] | tonumber) != (.[5] | tonumber) then
               .[4] + " → " + .[5] + " kr."
               + (if (.[4] | tonumber) > 0 then
                    " (" + (if (.[5] | tonumber) < (.[4] | tonumber) then "−" else "+" end)
                    + (((((.[5] | tonumber) - (.[4] | tonumber)) / (.[4] | tonumber) * 100)
                        | if . < 0 then -. else . end | floor) | tostring) + " %)"
                  else "" end)
             else "pris " + .[4] + " kr. (uændret)" end)
          + (if (.[6] | tonumber) != (.[7] | tonumber) then
               " · førpris " + .[6] + " → " + .[7] + " kr."
             else "" end)
          + " · [åbn vare](" + $base + "/da/products/" + .[1] + ")"
        end
      ) | join("\n")) as $desc
    | { allowed_mentions: { parse: [] },
        embeds: [{
          title: $title,
          description: $desc,
          color: $color,
          footer: { text: $footer },
          timestamp: $ts
        }] }
  ' "$4"
}

# Send event-filen som Discord-beskeder (max 15 varer pr. besked).
# $1 = kind, $2 = event-fil, $3 = titel, $4 = farve
send_events() {
  file="$2"
  [ -s "$file" ] || return 0
  total=$(wc -l < "$file" | tr -d ' ')

  chunks="$TMP/chunks"
  rm -rf "$chunks"
  mkdir -p "$chunks"
  split -l 15 "$file" "$chunks/part."
  parts=$(ls "$chunks" | wc -l | tr -d ' ')

  n=0
  for part in "$chunks"/part.*; do
    n=$((n + 1))
    if [ "$parts" -gt 1 ]; then
      part_title="$3 ($n/$parts)"
    else
      part_title="$3 ($total)"
    fi
    payload=$(make_payload "$1" "$part_title" "$4" "$part")
    if [ -z "$payload" ]; then
      ok=0
      log "kunne ikke bygge Discord-besked ($1)"
      continue
    fi
    if [ "${DRY_RUN:-0}" = "1" ]; then
      log "DRY_RUN $1: $payload"
    else
      http=$(printf '%s' "$payload" | curl -sS -m 30 -o /dev/null -w '%{http_code}' \
        -X POST -H 'Content-Type: application/json' --data-binary @- "$HOOK" 2>/dev/null) || http=000
      case "$http" in
        2*) log "$1: Discord-besked sendt (HTTP $http, $total varer)" ;;
        *) ok=0; log "$1: Discord svarede HTTP $http" ;;
      esac
    fi
  done
  rm -rf "$chunks"
}

TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)
FOOTER="gaveklubben-watch · tjek hvert ${INTERVAL}. sekund"

if [ "${DETECT_ONLY:-0}" = "1" ]; then
  if fetch_products "$TMP/products.tsv"; then
    log "DETECT_ONLY: $(wc -l < "$TMP/products.tsv" | tr -d ' ') varer"
    head -n 3 "$TMP/products.tsv"
  else
    log "DETECT_ONLY: kunne ikke hente produktlisten"
    exit 1
  fi
  exit 0
fi

if [ -z "$HOOK" ] && [ "${DRY_RUN:-0}" != "1" ]; then
  log "FEJL: DISCORD_WEBHOOK er ikke sat"
  exit 1
fi

log "starter: ${BASE}/da/products (hvert ${INTERVAL}. sekund)"

while :; do
  if fetch_products "$TMP/products.tsv"; then
    count=$(wc -l < "$TMP/products.tsv" | tr -d ' ')

    if [ ! -s "$STATE_FILE" ]; then
      cp "$TMP/products.tsv" "$STATE_FILE.tmp" && mv "$STATE_FILE.tmp" "$STATE_FILE"
      log "baseline gemt: $count varer (ingen beskeder sendt)"
    else
      events=$(compute_events "$TMP/products.tsv")

      if [ -n "$events" ]; then
        printf '%s\n' "$events" > "$TMP/events.tsv"
        grep '^NEW' "$TMP/events.tsv" > "$TMP/new.tsv" || true
        grep '^DROP' "$TMP/events.tsv" > "$TMP/drop.tsv" || true
        grep '^UP' "$TMP/events.tsv" > "$TMP/up.tsv" || true

        ok=1
        send_events NEW "$TMP/new.tsv" "🆕 Nye varer hos Gaveklubben" 3447003
        send_events DROP "$TMP/drop.tsv" "📉 Priser sænket hos Gaveklubben" 3066993
        send_events UP "$TMP/up.tsv" "📈 Priser hævet hos Gaveklubben" 15158332

        if [ "$ok" = "1" ]; then
          cp "$TMP/products.tsv" "$STATE_FILE.tmp" && mv "$STATE_FILE.tmp" "$STATE_FILE"
        else
          log "state ikke opdateret pga. fejl - proever igen ved naeste tjek"
        fi
      else
        cp "$TMP/products.tsv" "$STATE_FILE.tmp" && mv "$STATE_FILE.tmp" "$STATE_FILE"
      fi
    fi
  fi

  [ "${RUN_ONCE:-0}" = "1" ] && break
  sleep "$INTERVAL"
done
