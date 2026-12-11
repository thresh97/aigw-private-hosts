#!/usr/bin/env bash
# retest.sh — scenarios added for gateway 2.36.0 that don't fit the saved-integration matrix.
#
#   MGMT_CREDS_FILE=<tenant json|toml> [AIRS_TENANT=<name>] bash retest.sh egress-public [run-label]
#       Save an integration whose custom host is PUBLIC and not on the SCM egress allowlist; if SCM refuses it, add the host to the
#       allowlist (tagged) and save again. Objects: integrations kbp-<run id>-<n>, allowlist entries described kbp-<run id>.
#       Changes shared state in the SCM tenant (org egress allowlist) for the length of the run; removed on exit.
#   GW_URL=https://<gateway> GW_KEY=<key or JWT> bash retest.sh ip-literal hosts.tsv [label] >> results/ip-literal.tsv
#       Private IP literal as an inline custom host (x-portkey-custom-host), no saved integration: for the none and env cells'
#       svc-ip and pod-ip rows. Run before and after the IP is in TRUSTED_CUSTOM_HOSTS (labels before-env / after-env) to see
#       the connection-time check. Creates nothing. Orgs that block inline custom hosts will show that as an error row.
#
# egress-public env: PUBLIC_URLS (space-separated, default "https://httpbin.org/anything https://example.org/v1").
# Output is TSV on stdout. Secrets: none printed; the integration credential is the literal string "dummy"; GW_KEY goes in a
# header file (process substitution), never on a command line.
set -euo pipefail

verdict_of() {  # body -> verdict<TAB>detail, same rules as probe.sh
  local body=$1
  case $body in
    *"mock cell="*) printf 'reached\t%s' "$(grep -o 'mock cell=[^"]*' <<<"$body" | head -1)" ;;
    *"Invalid custom host"*) printf 'refused\tInvalid custom host' ;;
    *) local d; d=$(jq -r '.error.message? // empty' <<<"$body" 2>/dev/null | head -1 || true)
       [ -n "$d" ] || d=$(cut -c1-200 <<<"$body"); printf 'error\t%s' "$d" ;;
  esac
}

case ${1:-} in
  ip-literal)
    : "${GW_URL:?set GW_URL}"; : "${GW_KEY:?set GW_KEY}"; label=${3:-run}
    awk -F'\t' '($1 == "none" || $1 == "env") && ($2 == "svc-ip" || $2 == "pod-ip") {print $1 "\t" $2 "\t" $3}' "$2" |
      while IFS=$'\t' read -r cell form url; do
        out=$(curl -sS -m 30 -w '\n%{http_code}' "$GW_URL/v1/chat/completions" -H 'Content-Type: application/json' \
          -H "x-portkey-trace-id: aigw-private-hosts-$label-ip-$cell-$form" -H 'x-portkey-provider: openai' \
          -H "x-portkey-custom-host: $url" -H @<(printf 'x-portkey-api-key: %s\nAuthorization: Bearer dummy\n' "$GW_KEY") \
          -d '{"model":"gpt-4o","messages":[{"role":"user","content":"hi"}]}' 2>&1) || true
        code=${out##*$'\n'}; body=$(tr -d '\n' <<<"${out%$'\n'*}")
        printf '%s\tip-literal\t%s\t%s\t%s\t%s\t%s\n' "$label" "$cell" "$form" "$url" "$code" "$(verdict_of "$body")"
      done ;;
  egress-public)
    : "${MGMT_CREDS_FILE:?set MGMT_CREDS_FILE}"; label=${2:-run}
    here=$(cd "$(dirname "$0")" && pwd)
    run=$(date -u +%m%d%H%M%S)$RANDOM; run=${run:0:14}; pre=kbp-$run
    # Reuse matrix.sh's helpers (creds, airs-cli group and tenant, token) by sourcing its preamble.
    # shellcheck disable=SC1090
    . <(sed -n '/^: "\${MGMT_CREDS_FILE/,/^int_id()/p' "$here/matrix.sh")
    cleanup() {
      "${AI[@]}" list --output json 2>/dev/null | jq -r --arg p "$pre-" '.[] | select(.slug | startswith($p)) | .id' |
        while read -r id; do "${AI[@]}" delete "$id" --organisation-id "$TSG" --force >/dev/null 2>&1 || echo "cleanup: could not delete integration $id" >&2; done
      t=$(token); [ -z "$t" ] || curl -s "$ALLOW?page_size=100" -H "Authorization: Bearer $t" |
        jq -r --arg d "$pre" '.data[]? | select(.description == $d) | .id' |
        while read -r id; do curl -s -o /dev/null -X DELETE "$ALLOW/$id" -H "Authorization: Bearer $t" || true; done
    }
    trap cleanup EXIT
    save() {  # slug url -> saved | rejected<TAB>reason
      local out
      out=$(echo dummy | "${AI[@]}" create --organisation-id "$TSG" --name "$1" --slug "$1" --description "$pre" \
        --ai-provider open-ai --key-stdin --base-url "$2" --output json 2>&1 | tr -d '\n') || true
      if [ -n "$(int_id "$1")" ]; then printf 'saved\t-'; else printf 'rejected\t%s' "$(sed -E 's/.*(Error|Invalid)[: ]*//' <<<"$out" | cut -c1-160)"; fi
    }
    n=0
    for url in ${PUBLIC_URLS:-https://httpbin.org/anything https://example.org/v1}; do
      n=$((n + 1)); host=${url#*://}; host=${host%%[/:]*}
      printf '%s\tegress-public\t%s\tno-allowlist-entry\t%s\t%s\n' "$label" "$pre-$n" "$url" "$(save "$pre-$n" "$url")"
      id=$(int_id "$pre-$n"); [ -z "$id" ] || "${AI[@]}" delete "$id" --organisation-id "$TSG" --force >/dev/null 2>&1 || true
      t=$(token)
      code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$ALLOW" -H "Authorization: Bearer $t" -H 'Content-Type: application/json' \
        -d "$(jq -nc --arg d "$host" --arg t "$pre" '{domain: $d, description: $t}')")
      printf '%s\tegress-public\t%s\tscm-add\t%s\t%s\t%s\n' "$label" "$pre-$n" "$host" "$code" "-"
      printf '%s\tegress-public\t%s\twith-allowlist-entry\t%s\t%s\n' "$label" "$pre-$n" "$url" "$(save "$pre-$n" "$url")"
      id=$(int_id "$pre-$n"); [ -z "$id" ] || "${AI[@]}" delete "$id" --organisation-id "$TSG" --force >/dev/null 2>&1 || true
      eid=$(curl -s "$ALLOW?page_size=100" -H "Authorization: Bearer $t" | jq -r --arg d "$pre" --arg h "$host" '.data[]? | select(.description == $d and .domain == $h) | .id')
      [ -z "$eid" ] || curl -s -o /dev/null -X DELETE "$ALLOW/$eid" -H "Authorization: Bearer $t"
    done ;;
  *) sed -n '2,17p' "$0"; exit 1 ;;
esac
