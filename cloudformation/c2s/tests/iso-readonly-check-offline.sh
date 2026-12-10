#!/usr/bin/env bash
# Offline test of iso-readonly-check.sh: a stub `aws` is put first on PATH (it logs its argv, one
# line per call, and answers canned JSON per subcommand; STUB_FAIL makes a matching call exit 255
# with an error message that carries an account ID) and ISO_CHECK_PYTHON points the botocore
# checks at a stub python that emulates get_partition_for_region / get_available_regions. No
# credentials, no network. Checks: a commercial region (us-east-1) is refused before any aws
# call; every logged aws call is read-only (the operation starts with describe-/list-/get-, or
# the call is --version) and no write verb appears in any call; no 12-digit number (the canned
# data is full of account IDs) reaches any output; C1 passes for a matching partition and fails
# for a mismatching ARN (arn:aws: in an ISO region); C9 prints DNS suffixes but no host names; a
# failing call (stub exit 255) is reported masked while later checks still run; --only c3 runs
# exactly one check; --out writes the same bytes as stdout; the run ends "failures: N" and exits
# non-zero when any check failed.
#
#   cloudformation/c2s/tests/iso-readonly-check-offline.sh
set -uo pipefail

# Hermetic: never see (or print) the caller's own AWS credentials or region.
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_REGION AWS_DEFAULT_REGION \
      AWS_PROFILE AWS_CA_BUNDLE ISO_CHECK_PYTHON STUB_LOG STUB_DIR STUB_FAIL STUB_CALLER_ARN

here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fails=0
stub_dir=$work/canned
mkdir -p "$stub_dir"
extra_env=()

check() { # check <what> <expected> <actual>
  if [ "$2" = "$3" ]; then echo "PASS $1"
  else echo "FAIL $1: expected '$2', got '$3'"; fails=$((fails + 1)); fi
}

run_iso() { # run_iso <outfile> <call-log> <region> [script args...]; env extras in extra_env
  local outfile=$1 log=$2 region=$3
  shift 3
  env "${extra_env[@]}" PATH="$work:$PATH" STUB_LOG="$log" STUB_DIR="$stub_dir" \
    ISO_CHECK_PYTHON="$work/pystub" AWS_PAGER="" \
    "$here/iso-readonly-check.sh" --region "$region" "$@" >"$outfile" 2>&1
}

# ---------------------------------------------------------------- the stub aws
cat > "$work/aws" <<'EOF'
#!/usr/bin/env bash
# Stub aws CLI: appends its argv to $STUB_LOG (one line per call), then prints canned JSON from
# $STUB_DIR/<answer>.json. $STUB_FAIL is a substring: a call whose argv contains it exits 255
# with an error message that carries an account ID, to test the script's masking of errors.
printf '%s\n' "$*" >>"$STUB_LOG"
if [ -n "${STUB_FAIL:-}" ] && [[ "$*" == *"$STUB_FAIL"* ]]; then
  echo "An error occurred (AccessDenied) when calling the operation: user arn:aws-iso:iam::123456789012:user/bob is not authorized to perform it" >&2
  exit 255
fi
case $* in
  --version)                          echo "aws-cli/2.15.0 Python/3.9.0 stub" ;;
  *get-caller-identity*)              printf '{"Arn":"%s","Account":"123456789012"}' "${STUB_CALLER_ARN:-arn:aws-iso-f:iam::123456789012:user/stub-runner}" ;;
  *describe-vpc-endpoint-services*)   cat "$STUB_DIR/vpce-services.json" ;;
  *list-roles*)                       cat "$STUB_DIR/list-roles.json" ;;
  *list-resource-record-sets*)        cat "$STUB_DIR/records.json" ;;
  *list-hosted-zones*)                cat "$STUB_DIR/zones.json" ;;
  *describe-load-balancers*)          cat "$STUB_DIR/nlbs.json" ;;
  *get-account-summary*)              echo '{"SummaryMap":{"Users":3}}' ;;
  *get-resources*)                    echo '{"ResourceTagMappingList":[{"ResourceARN":"arn:aws-iso:route53:::hostedzone/ZPRIV1"}]}' ;;
  *list-distributions*)               echo '{"DistributionList":{"Items":[]}}' ;;
  *describe-instances*)               cat "$STUB_DIR/instances.json" ;;
  *) echo "stub aws: unhandled call: $*" >&2; exit 42 ;;
esac
EOF
chmod +x "$work/aws"

# -------------------------------------------------------------- the stub python
cat > "$work/pystub" <<'EOF'
#!/usr/bin/env bash
# Stub python for ISO_CHECK_PYTHON: emulates the two botocore snippets iso-readonly-check.sh
# runs. argv: -c <code> <region-or-partition>. The C2 code mentions get_partition_for_region,
# the C8 code mentions cloudfront. STUB_OLD_SDK=1 makes us-isof-* resolve to "aws" (what an SDK
# from before ISO-F existed answers).
code=$2
case $code in
  *get_partition_for_region*)
    region=${3:-}
    case $region in
      us-isob-*) echo "2.9.0-stub"; echo "aws-iso-b" ;;
      us-iso-*)  echo "2.9.0-stub"; echo "aws-iso" ;;
      us-isof-*) if [ -n "${STUB_OLD_SDK:-}" ]; then echo "2.9.0-stub"; echo "aws"
                 else echo "2.9.0-stub"; echo "aws-iso-f"; fi ;;
      *)         echo "2.9.0-stub"; echo "aws" ;;
    esac ;;
  *cloudfront*) echo "us-isof-south-1" ;;
  *) echo "stub python: unhandled code: $code" >&2; exit 3 ;;
esac
EOF
chmod +x "$work/pystub"

# ---------------------------------------------------------------- canned answers
# Every ARN below carries an account ID; if any of them reaches the output, the masking checks fail.
printf '%s' '{"ServiceNames":["com.amazonaws.us-isof-south-1.s3","com.amazonaws.us-isof-south-1.ec2","com.amazonaws.us-isof-south-1.elasticloadbalancing","com.amazonaws.us-isof-south-1.sts","com.amazonaws.vpce.us-isof-south-1.vpce-svc-x"]}' >"$stub_dir/vpce-services.json"
cat >"$stub_dir/list-roles.json" <<'EOF'
{"Roles":[
 {"Arn":"arn:aws-iso:iam::123456789012:role/alpha","RoleName":"alpha","AssumeRolePolicyDocument":{"Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.csp.hci.ic.gov"},"Action":"sts:AssumeRole"}]}},
 {"Arn":"arn:aws-iso:iam::987654321098:role/beta","RoleName":"beta","AssumeRolePolicyDocument":{"Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}},
 {"Arn":"arn:aws-iso:iam::123456789012:role/gamma","RoleName":"gamma","AssumeRolePolicyDocument":{"Statement":[{"Effect":"Allow","Principal":{"Service":"sts.csp.hci.ic.gov"},"Action":"sts:AssumeRole"}]}}]}
EOF
printf '%s' '{"HostedZones":[{"Id":"/hostedzone/ZPRIV1","Name":"cluster.example.","Config":{"PrivateZone":true}},{"Id":"/hostedzone/ZPRIV2","Name":"other.example.","Config":{"PrivateZone":true}},{"Id":"/hostedzone/ZPUB1","Name":"public.example.","Config":{"PrivateZone":false}},{"Id":"/hostedzone/ZPRIV3","Name":"third.example.","Config":{"PrivateZone":true}}]}' >"$stub_dir/zones.json"
printf '%s' '{"ResourceRecordSets":[{"Name":"api.cluster.example.","Type":"A","AliasTarget":{"HostedZoneId":"ZNLB1","DNSName":"dualstack-nlb1.example"}},{"Name":"api-int.cluster.example.","Type":"A","AliasTarget":{"HostedZoneId":"ZNLB2","DNSName":"nlb2.example"}},{"Name":"www.example.","Type":"A","TTL":60,"ResourceRecords":[{"Value":"192.0.2.1"}]}]}' >"$stub_dir/records.json"
printf '%s' '{"LoadBalancers":[{"LoadBalancerArn":"arn:aws-iso:elasticloadbalancing:us-isof-south-1:123456789012:loadbalancer/net/nlb1/abc","Type":"network","CanonicalHostedZoneId":"ZNLB1","SecurityGroups":[]},{"LoadBalancerArn":"arn:aws-iso:elasticloadbalancing:us-isof-south-1:987654321098:loadbalancer/net/nlb2/def","Type":"network","CanonicalHostedZoneId":"ZNLB2","SecurityGroups":["sg-0abc"]},{"LoadBalancerArn":"arn:aws-iso:elasticloadbalancing:us-isof-south-1:123456789012:loadbalancer/app/alb/ghi","Type":"application","CanonicalHostedZoneId":"ZALB","SecurityGroups":["sg-0def"]}]}' >"$stub_dir/nlbs.json"
printf '%s' '{"Reservations":[{"Instances":[{"InstanceId":"i-0001","PrivateDnsName":"ip-10-0-0-5.us-isof-south-1.compute.internal"},{"InstanceId":"i-0002","PrivateDnsName":"ip-10-0-1-6.us-isof-south-1.compute.internal"}]}]}' >"$stub_dir/instances.json"

# ---------------------------------------------------------------- 1. refusal
run_iso "$work/refusal.out" "$work/refusal.log" us-east-1
check "--region us-east-1 is refused (exit 2)" 2 "$?"
check "refusal names the ISO prefixes" "y" "$(grep -q 'us-iso-\*' "$work/refusal.out" && echo y)"
check "refusal happens before any aws call" "" "$(cat "$work/refusal.log" 2>/dev/null)"

# ---------------------------------------------------------------- 2. happy path
: > "$work/happy.log"
extra_env=()
run_iso "$work/happy.out" "$work/happy.log" us-isof-south-1
check "happy path exit 0" 0 "$?"
check "all ten checks ran and passed" 10 "$(grep -c '^PASS ' "$work/happy.out")"
check "C1 reports the derived partition" "y" "$(grep -q 'arn:aws-iso-f:' "$work/happy.out" && echo y)"
check "AWS_CA_BUNDLE warning shown" "y" "$(grep -q 'AWS_CA_BUNDLE is unset' "$work/happy.out" && echo y)"
check "C9 prints the DNS suffix" "y" "$(grep -q 'us-isof-south-1.compute.internal' "$work/happy.out" && echo y)"
check "C9 prints no host names" "" "$(grep -o 'ip-10-[0-9-]*' "$work/happy.out" | tr '\n' ' ')"
check "summary counts 0 failures" 0 "$(sed -n 's/^== [0-9]* passed, \([0-9]*\) failed$/\1/p' "$work/happy.out")"

# Every logged aws call must be read-only: operation starts with describe-/list-/get-, or --version.
bad_ops=$(grep -vcE '^--version$|^[a-z0-9-]+ (describe-|list-|get-)' "$work/happy.log" 2>/dev/null || true)
check "every logged aws call is read-only" 0 "$bad_ops"
check "no write verb in any aws call" "" \
  "$(grep -E '(^|[[:space:]])(create|put|delete|modify|update|run|start|stop|terminate|authorize|revoke|attach|detach)(-|[[:space:]]|$)' "$work/happy.log" | tr '\n' ' ')"
check "canned data offers the four endpoint services" 4 \
  "$(jq '[.ServiceNames[] | select(startswith("com.amazonaws.us-isof-south-1"))] | length' "$stub_dir/vpce-services.json")"

# ---------------------------------------------------------------- 3. mismatching caller ARN
extra_env=(STUB_CALLER_ARN="arn:aws:iam::123456789012:user/x")
run_iso "$work/mismatch.out" "$work/mismatch.log" us-iso-east-1
rc=$?
check "mismatching ARN fails the run (exit 1)" 1 "$rc"
check "C1 FAILs on arn:aws: in an ISO region" "y" "$(grep -q '^FAIL C1' "$work/mismatch.out" && echo y)"
check "the mismatching partition is named" "y" "$(grep -q "partition 'aws', expected aws-iso" "$work/mismatch.out" && echo y)"

# ---------------------------------------------------------------- 4. one failing call
extra_env=(STUB_FAIL=describe-vpc-endpoint-services)
run_iso "$work/failcall.out" "$work/failcall.log" us-isof-south-1
rc=$?
check "one failing call fails the run (exit 1)" 1 "$rc"
check "C3 FAILs on the stub 255" "y" "$(grep -q '^FAIL C3' "$work/failcall.out" && echo y)"
check "the error line is masked" "y" "$(grep -q '<acct>' "$work/failcall.out" && echo y)"
check "later checks still ran (C10 PASS)" "y" "$(grep -q '^PASS C10' "$work/failcall.out" && echo y)"
check "exactly one check failed" 1 "$(sed -n 's/^== [0-9]* passed, \([0-9]*\) failed$/\1/p' "$work/failcall.out")"

# ---------------------------------------------------------------- 5. --only c3
extra_env=()
run_iso "$work/only.out" "$work/only.log" us-isof-south-1 --only c3
check "--only c3 exit 0" 0 "$?"
check "--only c3 runs exactly one check" 1 "$(grep -c '^\(PASS\|FAIL\) ' "$work/only.out")"
check "--only c3 runs check C3" "y" "$(grep -q '^PASS C3' "$work/only.out" && echo y)"
check "--only c3 runs no other check (no C1)" 0 "$(grep -c 'C1' "$work/only.out" || true)"
check "--only c3 makes exactly one aws call" 1 "$(wc -l < "$work/only.log")"

# ---------------------------------------------------------------- 6. --out writes the same bytes
run_iso "$work/outflag.stdout" "$work/outflag.log" us-isof-south-1 --out "$work/outflag.file"
check "--out file matches stdout" "same" "$(cmp -s "$work/outflag.stdout" "$work/outflag.file" && echo same || echo differs)"

# ---------------------------------------------------------------- no account IDs anywhere
leaks=$(grep -hoE '[0-9]{12}' "$work"/happy.out "$work"/mismatch.out "$work"/failcall.out \
  "$work"/only.out "$work"/outflag.stdout "$work"/outflag.file "$work"/refusal.out 2>/dev/null | sort -u | tr '\n' ' ')
check "no 12-digit number in any output" "" "$leaks"

echo "failures: $fails"
[ "$fails" -eq 0 ] || exit 1
echo "iso-readonly-check-offline: all checks passed"
