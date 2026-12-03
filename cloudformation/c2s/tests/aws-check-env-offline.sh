#!/usr/bin/env bash
# Offline test of aws-check.sh's env file parser (--check-env). Fake values only; no AWS calls.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
fails=0
check() { if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1"; echo "  expected: $2"; echo "  got:      $3"; fails=$((fails + 1)); fi; }
leak() { grep -qE 'FAKEKEYID1234|fakeSecret/Value\+1|faketoken==|rawSecretLine' "$1" && echo leaked || echo clean; }
run() { "$here/aws-check.sh" --env "$1" --check-env > "$d/out" 2>&1; }
w() { printf '%s\n' "$@" > "$d/env"; chmod 600 "$d/env"; }

w 'AWS_ACCESS_KEY_ID=FAKEKEYID1234' 'AWS_SECRET_ACCESS_KEY=fakeSecret/Value+1' 'AWS_REGION=us-east-1'
run "$d/env"; check "plain KEY=value" "read 3 key(s) from $d/env: AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_REGION (values not shown)" "$(grep '^read' "$d/out")"
w 'export AWS_ACCESS_KEY_ID="FAKEKEYID1234"' "export AWS_SECRET_ACCESS_KEY='fakeSecret/Value+1'" '  export AWS_SESSION_TOKEN=faketoken=='
run "$d/env"; check "export, quotes, leading spaces, = inside value" "read 3 key(s) from $d/env: AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN (values not shown)" "$(grep '^read' "$d/out")"
w 'declare -x AWS_ACCESS_KEY_ID="FAKEKEYID1234"' 'declare -x AWS_DEFAULT_REGION="us-east-2"' 'declare -x AWS_SECRET_ACCESS_KEY="fakeSecret/Value+1"'
run "$d/env"; check "declare -x (export -p output)" "read 3 key(s) from $d/env: AWS_ACCESS_KEY_ID AWS_DEFAULT_REGION AWS_SECRET_ACCESS_KEY (values not shown)" "$(grep '^read' "$d/out")"
check "declare -x: no value in output" clean "$(leak "$d/out")"
w '# comment' '' 'rawSecretLine' 'OTHER=FAKEKEYID1234' 'AWS_REGION=us-east-1'
run "$d/env"; check "line without = reported by number only" "ignoring line 3 of $d/env (not KEY=value)" "$(grep '^ignoring line' "$d/out")"
check "unknown key named, value not shown" "ignoring key OTHER (line 4 of $d/env)" "$(grep '^ignoring key' "$d/out")"
check "bad lines: no value or raw line in output" clean "$(leak "$d/out")"
cat > "$d/inner.sh" <<'EOF'
# the parsed values reach the environment unchanged
source <(sed -n '/^load_env()/,/^}/p' "$1"); env_file=$2; load_env > /dev/null 2>&1
printf '%s|%s|%s\n' "$AWS_ACCESS_KEY_ID" "$AWS_SECRET_ACCESS_KEY" "$AWS_SESSION_TOKEN"; rm -f "$secrets_list"
EOF
w 'declare -x AWS_ACCESS_KEY_ID="FAKEKEYID1234"' "export AWS_SECRET_ACCESS_KEY='fakeSecret/Value+1'" 'AWS_SESSION_TOKEN=faketoken=='
check "values exported exactly" "FAKEKEYID1234|fakeSecret/Value+1|faketoken==" "$(bash "$d/inner.sh" "$here/aws-check.sh" "$d/env")"
exit "$((fails > 0))"
