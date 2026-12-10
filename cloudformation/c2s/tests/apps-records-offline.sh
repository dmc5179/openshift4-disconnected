#!/usr/bin/env bash
# Offline test of install-test.sh's *.apps existence check (apps_record): the jq programs are
# extracted from the script itself, so a change there that drifts from the Route 53 wildcard
# handling fails here. Route 53 returns a wildcard record name as "\052.apps..." (a literal
# backslash, JSON-escaped to \\052 in its output) and the filter must match that spelling and the
# literal "*.apps..." one, and nothing else. No AWS calls.
#
#   cloudformation/c2s/tests/apps-records-offline.sh
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
script=$here/install-test.sh
fails=0

# The two jq programs from apps_record, verbatim from install-test.sh (the first quoted word on each
# line is the program: [^']* skips the jq flags, \(.*\)' takes everything up to the closing quote).
seg=$(sed -n '/^apps_record() {/,/^}/p' "$script")
names_prog=$(sed -n "s/^ *names=\$(jq -nc[^']*'\(.*\)')$/\1/p" <<<"$seg")
match_prog=$(sed -n "s/^ *n_found=\$(jq [^']*'\(.*\)'.*/\1/p" <<<"$seg")
if [ -z "$names_prog" ] || [ -z "$match_prog" ]; then
  echo "FAIL: cannot extract the apps_record jq programs from install-test.sh (renamed or reformatted?)"
  exit 1
fi
echo "names program: $names_prog"
echo "match program: $match_prog"

check() { # check <what> <expected> <actual>
  if [ "$2" = "$3" ]; then echo "PASS $1"
  else echo "FAIL $1: expected '$2', got '$3'"; fails=$((fails + 1)); fi
}

# A ResourceRecordSets array like `aws route53 list-resource-record-sets --query ResourceRecordSets`
# returns. Each name is already a JSON string literal: the \052 form carries an escaped backslash.
records() { # records <json-name>...
  local out="[" first=1 n
  for n in "$@"; do
    [ "$first" = 1 ] || out+=","
    out+="{\"Name\":$n,\"Type\":\"A\",\"TTL\":60,\"ResourceRecords\":[{\"Value\":\"10.0.0.1\"}]}"
    first=0
  done
  printf '%s]' "$out"
}

# What the script's filter matches: the name list built with names_prog, then the zone's records
# through match_prog — exactly what apps_record does with the lookup output.
matches() { # matches <json-name>...
  local json
  json=$(records "$@")
  jq --argjson n "$names" "$match_prog" <<<"$json"
}

# Route 53 spells a wildcard "\052.apps..." (JSON-escaped here); a record made by anything else may
# carry the literal "*.apps..." form. Both belong to the cluster, nothing else does.
bslash='"\\052.apps.c.example.com."'
star='"*.apps.c.example.com."'
api='"api.c.example.com."'
apiint='"api-int.c.example.com."'
other_cluster='"*.apps.other.example.com."'
other_record='"api.other.example.com."'

names=$(jq -nc --arg d "c.example.com." "$names_prog")

got=$(matches "$bslash")
check "Route 53 \\052 wildcard spelling matches" 1 "$got"
got=$(matches "$star")
check "literal * wildcard spelling matches" 1 "$got"
got=$(matches "$api" "$apiint")
check "api/api-int do not match" 0 "$got"
got=$(matches "$other_cluster" "$other_record")
check "another cluster's wildcard and an unrelated record do not match" 0 "$got"
got=$(matches "$bslash" "$star" "$api" "$apiint" "$other_cluster" "$other_record")
check "both spellings match in one zone, nothing else" 2 "$got"

# The decision must test the count numerically: testing the matched list as a string ([ -n ]) took
# "[]" (no record) for a record and never wrote *.apps.
# shellcheck disable=SC2016 # a literal pattern, not an expansion
if grep -q '\[ "${n_found:-0}" -gt 0 \]' <<<"$seg"; then echo "PASS decision tests the count (-gt 0)"
else echo "FAIL apps_record no longer tests n_found with -gt 0"; fails=$((fails + 1)); fi

[ "$fails" -eq 0 ] || { echo "$fails failure(s)"; exit 1; }
echo "apps-records-offline: all checks passed"
