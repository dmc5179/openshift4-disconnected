#!/usr/bin/env bash
# Offline test of aws-check.sh's env file parser (--check-env). Fake values only; no AWS calls.
set -uo pipefail
# Hermetic: never see (or print) the caller's own AWS credentials or region.
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_REGION AWS_DEFAULT_REGION AWS_PROFILE AWS_CA_BUNDLE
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

# Review findings (R0 adversarial review, 2026-12-03)
printf 'AWS_ACCESS_KEY_ID=FAKEKEYID1234\r\nAWS_SESSION_TOKEN="faketoken=="\r\n' > "$d/env"; chmod 600 "$d/env"
check "F1 CRLF: no trailing CR, quotes stripped" "FAKEKEYID1234||faketoken==" "$(bash "$d/inner.sh" "$here/aws-check.sh" "$d/env")"
# shellcheck disable=SC2016 # literal export -p escapes
w 'declare -x AWS_ACCESS_KEY_ID="FAKE\"KEY\$ID\\12\`34"' 'declare -x AWS_SECRET_ACCESS_KEY="fake\qSecret"'
# shellcheck disable=SC2016
check "F2 export -p escapes undone; other backslashes kept" 'FAKE"KEY$ID\12`34|fake\qSecret|' "$(bash "$d/inner.sh" "$here/aws-check.sh" "$d/env")"
w 'AWS_ACCESS_KEY_ID=FAKEKEYID1234 # rotate' "AWS_SECRET_ACCESS_KEY='fakeSecret/Value+1'  # x" 'AWS_SESSION_TOKEN="faketoken==" # weekly'
check "F3 trailing comments dropped; # inside a value kept below" "FAKEKEYID1234|fakeSecret/Value+1|faketoken==" "$(bash "$d/inner.sh" "$here/aws-check.sh" "$d/env")"
w 'AWS_ACCESS_KEY_ID=FAKE#KEYID1234'
check "F3 # without a space before it is part of the value" "FAKE#KEYID1234||" "$(bash "$d/inner.sh" "$here/aws-check.sh" "$d/env")"
w 'export AWS_ACCESS_KEY_ID=FAKEKEYID1234 AWS_SESSION_TOKEN=faketoken==' 'declare -x AWS_PROFILE="p" AWS_REGION="us-east-1"' 'AWS_REGION=us-east-1'
run "$d/env"
check "F4 two assignments on a line: line rejected, key named" 2 "$(grep -c 'more than one assignment' "$d/out")"
check "F4 only the clean line is read" "read 1 key(s) from $d/env: AWS_REGION (values not shown)" "$(grep '^read' "$d/out")"
check "F4 no value in output" clean "$(leak "$d/out")"
cat > "$d/scan.sh" <<'EOF2'
source <(sed -n '/^load_env()/,/^}/p' "$1"); env_file=$2; load_env > /dev/null 2>"$3"; cat "$secrets_list"; rm -f "$secrets_list"
EOF2
w 'AWS_ACCESS_KEY_ID=a' 'AWS_SECRET_ACCESS_KEY=" fakeSecret/Value+1 "'
check "F5/F6 short value not scanned; padded value scanned as is and trimmed" "$(printf ' fakeSecret/Value+1 \nfakeSecret/Value+1')" "$(bash "$d/scan.sh" "$here/aws-check.sh" "$d/env" "$d/err")"
check "F5 short value noted by key" 1 "$(grep -c 'AWS_ACCESS_KEY_ID is shorter than 8' "$d/err")"
w 'AWS_PROFILE=fakeprofile'
bash "$d/scan.sh" "$here/aws-check.sh" "$d/env" "$d/err" > /dev/null
check "F9 no credential values: noted" 1 "$(grep -c 'no credential values to scan' "$d/err")"
w '[default]' 'aws_access_key_id = FAKEKEYID1234'
run "$d/env"
check "F10 INI file: hint" 1 "$(grep -c 'looks like an ~/.aws/credentials' "$d/out")"
check "F10 INI file: no value in output" clean "$(leak "$d/out")"
w 'AWS_ACCESS_KEY_ID=FAKEKEYID1234' 'AWS_REGION=../../escape'
AWS_REGION=us-east-1 "$here/aws-check.sh" --env "$d/env" --level stacks > "$d/out" 2>&1
check "F7/F8 the file's region wins over the caller's and is validated" "2 yes" "$? $(grep -q "region '../../escape' isn't a region name" "$d/out" && echo yes)"
exit "$((fails > 0))"
