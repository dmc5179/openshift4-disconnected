#!/usr/bin/env bash
# Offline dry-run matrix for install-test.sh: each vars combination from the TESTING.md install
# rows runs once WITHOUT --yes, so every aws/ansible-playbook/openshift-install command is only
# printed ("DRY RUN:", install-test.sh dry()/run()/run_in()/out(), lines 292-336) and nothing is
# called. Guard stubs for aws, ansible-playbook, oc and openshift-install sit first on PATH and
# fail the case if anything ever reaches them: a dry run needs only the local yq and jq
# (install-test.sh lines 226-227), and if that ever changes this test catches it.
#
# The fake vars files carry an AWS docs example access key, a fake secret key and a fake pull
# secret: no output line may contain them (case 7). The dry run prints commands — the vars file
# only ever by path (preflight(), line 334) — and the run is not --yes, so the redactor is not
# in play; the assertion pins that down.
#
# Every run passes --stop-after teardown: teardown is not in the default stage list
# (install-test.sh "stage list", ~line 180), so that is the only way a dry run reaches it, and
# with stop-after=teardown no "stopped after stage" block is printed. Region us-east-2 (partition
# aws) so the ISO region_ca/AWS_CA_BUNDLE checks are skipped. Dry runs print commands, not
# parameter files: values that travel through the preflight-written files (Publish into 02,
# NlbSecurityGroups, the security group IDs into 04-06, ExternalApiAllowedCidr into 03) can only
# be asserted as "the stack create is printed / the value is never printed"; the file contents
# are preflight-offline.sh's checks (T35/T40).
#
# Cases:
#   1. External, new VPC (x1): 01 deploy printed (stage_vpc, line 500); header "publish: External"
#      (line 240); the public-zone record steps printed (stage_dns: list-hosted-zones-by-name
#      line 562, the external NLB outputs line 566); 03 deploy printed (stage_infra_security).
#   2. Internal, new VPC (x2): 01 and 03 printed; "publish: Internal"; no public-zone lookup and
#      no ExternalApi* output (stage_dns only reaches them when publish is external).
#   3. Internal, cf_existing_vpc (x3): no 01 deploy; the given vpc_id in create-hosted-zone's
#      VPCId (stage_dns vpc_ref, lines 528/538); teardown keeps the VPC (line 735).
#   4. Internal, cf_existing_vpc + cf_existing_security_groups (x4): no 01, no 03 (stage_infra_
#      security, line 503); 04-06 creates printed; the given SG IDs appear in the teardown
#      "kept" line (line 728 — 04-06 take them through the preflight-written parameter files,
#      never printed); teardown deletes no 03 stack (line 731) but still deletes 02.
#   5. aws_nlb_security_groups true then false (x5a/x5b): both reach the 02 create
#      (stage_infra_security); the flag itself is never printed (it only lands in 02's parameter
#      file, cloudformation_params.yml).
#   6. cf_existing_security_groups without the two SG IDs (x6): exit 2 naming both variables
#      (missing check, install-test.sh lines 168-172), before any stage runs.
#   7. every case: no fake secret from the vars files in any output line.
#
#   cloudformation/c2s/tests/dryrun-matrix-offline.sh
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
script=$here/install-test.sh
fails=0

check() { # check <what> <expected> <actual>
  if [ "$2" = "$3" ]; then echo "PASS $1"
  else echo "FAIL $1: expected '$2', got '$3'"; fails=$((fails + 1)); fi
}

have() { # have <what> <file> <fixed string>
  if grep -qF -- "$3" "$2"; then echo "PASS $1"
  else echo "FAIL $1: '$3' not found in $(basename "$2")"; fails=$((fails + 1)); fi
}

have_not() { # have_not <what> <file> <fixed string>
  if grep -qF -- "$3" "$2"; then echo "FAIL $1: '$3' found in $(basename "$2")"; fails=$((fails + 1))
  else echo "PASS $1"; fi
}

tmp=$(mktemp -d /tmp/dmo-matrix.XXXXXX)
if [ -n "${DMO_KEEP:-}" ]; then trap 'echo "scratch dir kept: $tmp"' EXIT
else trap 'rm -rf -- "$tmp"' EXIT; fi

# ---------------------------------------------------------------- guard stubs
# First on PATH for the dry runs; every one of them is a failure if reached.
bin=$tmp/bin
mkdir -p "$bin"
for c in aws ansible-playbook oc openshift-install; do
  cat > "$bin/$c" <<EOF
#!/bin/sh
# Guard stub: a dry run must print commands, never run them.
printf '%s\n' "\$*" >>"\${DMO_CALLS:?}"
echo "\$0 called with: \$*" >&2
exit 99
EOF
  chmod +x "$bin/$c"
done
export PATH="$bin:$PATH"

# ---------------------------------------------------------------- inputs
printf '[all]\nlocalhost ansible_connection=local\n' > "$tmp/inventory"

base_vars() { # base_vars <infra-id> <publish> >> a vars file: everything every case needs
  cat <<EOF
infrastructure_id: $1
aws_region: us-east-2
ocp_cluster_name: m1
ocp_base_domain: example.com
ocp_cluster_publish: $2
worker_count: 2
cf_params_dir: $tmp/params
cf_bootstrap_ignition_location: s3://$1-ignition
mirror_base: $tmp/mirror
# Fake secrets for case 7 — none of these may reach a printed line. The access key is the AWS
# documentation example key, not a real credential. # gitleaks:allow
aws_access_key_id: AKIAIOSFODNN7EXAMPLE
aws_secret_access_key: FAKESECRETVALUE0000000000000000000000000001
pullSecret: '{"auths":{"cloud.openshift.com":{"auth":"ZmFrZS1wdWxsLXNlY3JldC1iYXNlNjQ="}}}'
EOF
}

run_case() { # run_case <name>: a dry run of the full stage list including teardown
  : > "$tmp/calls-$1"
  DMO_CALLS=$tmp/calls-$1 timeout 120 bash "$script" --vars "$tmp/vars-$1.yml" \
    --inventory "$tmp/inventory" --log-dir "$tmp/logs-$1" --stop-after teardown \
    >"$tmp/out-$1" 2>&1
  CASE_RC=$?
}

no_calls() { # no_calls <name>: the guard stubs must be silent
  if [ -s "$tmp/calls-$1" ]; then
    echo "FAIL $1: the dry run called a real command:"; sed 's/^/    /' "$tmp/calls-$1"
    fails=$((fails + 1))
  else
    echo "PASS $1: dry run called nothing (guard stubs silent)"
  fi
}

# ---------------------------------------------------------------- case 1: External, new VPC
echo "== case 1: External, new VPC (x1)"
base_vars x1 External > "$tmp/vars-x1.yml"
printf 'external_api_allowed_cidr: 203.0.113.0/24\n' >> "$tmp/vars-x1.yml"
run_case x1
check "case 1: exit 0" 0 "$CASE_RC"
have "case 1: 01 vpc deploy printed" "$tmp/out-x1" "create-stack --stack-name x1-vpc"
have "case 1: 01 template" "$tmp/out-x1" "01_vpc.yaml"
have "case 1: header publish: External" "$tmp/out-x1" "publish: External"
have "case 1: 02 create printed" "$tmp/out-x1" "create-stack --stack-name x1-infra"
have "case 1: 02 template" "$tmp/out-x1" "02_cluster_infra.yaml"
have "case 1: public zone lookup printed" "$tmp/out-x1" "list-hosted-zones-by-name"
have "case 1: api record targets the external NLB outputs" "$tmp/out-x1" \
  "ExternalApiLoadBalancerDnsName"
# ExternalApiAllowedCidr rides the preflight-written 03 parameter file, which a dry run never
# prints; the printed evidence is the 03 create referencing that file (preflight-offline.sh
# checks the file's contents).
have "case 1: 03 create printed" "$tmp/out-x1" "create-stack --stack-name x1-security"
have "case 1: 03 template" "$tmp/out-x1" "03_cluster_security.yaml"
have "case 1: 03 parameters from the preflight file" "$tmp/out-x1" "params/x1-security.json"
have "case 1: failures: 0" "$tmp/out-x1" "failures: 0"
no_calls x1

# ---------------------------------------------------------------- case 2: Internal, new VPC
echo "== case 2: Internal, new VPC (x2)"
base_vars x2 Internal > "$tmp/vars-x2.yml"
run_case x2
check "case 2: exit 0" 0 "$CASE_RC"
have "case 2: 01 vpc deploy printed" "$tmp/out-x2" "create-stack --stack-name x2-vpc"
have "case 2: 03 create printed" "$tmp/out-x2" "create-stack --stack-name x2-security"
have "case 2: header publish: Internal" "$tmp/out-x2" "publish: Internal"
have_not "case 2: no public zone record step" "$tmp/out-x2" "list-hosted-zones-by-name"
have_not "case 2: no external NLB parameters" "$tmp/out-x2" "ExternalApiLoadBalancerDnsName"
have "case 2: failures: 0" "$tmp/out-x2" "failures: 0"
no_calls x2

# ---------------------------------------------------------------- case 3: existing VPC
echo "== case 3: Internal, cf_existing_vpc (x3)"
base_vars x3 Internal > "$tmp/vars-x3.yml"
cat >> "$tmp/vars-x3.yml" <<'EOF'
cf_existing_vpc: true
vpc_id: vpc-033333333333333333
EOF
run_case x3
check "case 3: exit 0" 0 "$CASE_RC"
have_not "case 3: no 01 deploy" "$tmp/out-x3" "create-stack --stack-name x3-vpc"
have "case 3: existing VPC message" "$tmp/out-x3" "existing VPC vpc-033333333333333333 (cf_existing_vpc)"
have "case 3: given vpc_id used for the private zone" "$tmp/out-x3" \
  "VPCId=vpc-033333333333333333"
have "case 3: teardown keeps the VPC" "$tmp/out-x3" "kept: existing VPC vpc-033333333333333333"
have_not "case 3: teardown deletes no 01" "$tmp/out-x3" "delete-stack --stack-name x3-vpc"
have "case 3: failures: 0" "$tmp/out-x3" "failures: 0"
no_calls x3

# ------------------------------- case 4: existing VPC + existing security groups
echo "== case 4: Internal, cf_existing_vpc + cf_existing_security_groups (x4)"
base_vars x4 Internal > "$tmp/vars-x4.yml"
cat >> "$tmp/vars-x4.yml" <<'EOF'
cf_existing_vpc: true
vpc_id: vpc-044444444444444444
cf_existing_security_groups: true
cf_master_security_group_id: sg-044444444444444441
cf_worker_security_group_id: sg-044444444444444442
EOF
run_case x4
check "case 4: exit 0" 0 "$CASE_RC"
have_not "case 4: no 01 deploy" "$tmp/out-x4" "create-stack --stack-name x4-vpc"
have_not "case 4: no 03 deploy" "$tmp/out-x4" "create-stack --stack-name x4-security"
have "case 4: 02 create printed" "$tmp/out-x4" "create-stack --stack-name x4-infra"
have "case 4: 04 create printed" "$tmp/out-x4" "04_cluster_bootstrap.yaml"
have "case 4: 05 create printed" "$tmp/out-x4" "05_cluster_master_nodes.yaml"
have "case 4: 06 create printed" "$tmp/out-x4" "06_cluster_worker_node.yaml"
# 04-06 take the group IDs through the preflight-written parameter files, which a dry run never
# prints; the printed evidence for the IDs is the teardown "kept" line (install-test.sh line 728).
have "case 4: master SG ID in the output" "$tmp/out-x4" "sg-044444444444444441"
have "case 4: worker SG ID in the output" "$tmp/out-x4" "sg-044444444444444442"
have "case 4: teardown keeps both groups" "$tmp/out-x4" \
  "kept: existing security groups sg-044444444444444441, sg-044444444444444442"
have_not "case 4: teardown deletes no 03" "$tmp/out-x4" "delete-stack --stack-name x4-security"
have "case 4: teardown still deletes 02" "$tmp/out-x4" "delete-stack --stack-name x4-infra"
have "case 4: failures: 0" "$tmp/out-x4" "failures: 0"
no_calls x4

# ------------------------------- case 5: aws_nlb_security_groups true / false
echo "== case 5: aws_nlb_security_groups yes (x5a) / no (x5b), both reach 02"
base_vars x5 Internal > "$tmp/vars-x5a.yml"
printf 'aws_nlb_security_groups: true\n' >> "$tmp/vars-x5a.yml"
run_case x5a
x5a_rc=$CASE_RC
sed 's/^aws_nlb_security_groups: true$/aws_nlb_security_groups: false/' \
  "$tmp/vars-x5a.yml" > "$tmp/vars-x5b.yml"
run_case x5b
check "case 5a (NlbSecurityGroups=yes): exit 0" 0 "$x5a_rc"
check "case 5b (NlbSecurityGroups=no): exit 0" 0 "$CASE_RC"
have "case 5a: 02 create printed" "$tmp/out-x5a" "create-stack --stack-name x5-infra"
have "case 5b: 02 create printed" "$tmp/out-x5b" "create-stack --stack-name x5-infra"
# The flag only reaches 02 through the preflight-written parameter file (cloudformation_params.yml);
# it must never surface in a printed command.
have_not "case 5a: NlbSecurityGroups never printed" "$tmp/out-x5a" "NlbSecurityGroups"
have_not "case 5b: NlbSecurityGroups never printed" "$tmp/out-x5b" "NlbSecurityGroups"
have "case 5a: failures: 0" "$tmp/out-x5a" "failures: 0"
have "case 5b: failures: 0" "$tmp/out-x5b" "failures: 0"
no_calls x5a
no_calls x5b

# ------------------------------- case 6: cf_existing_security_groups without the SG IDs
echo "== case 6: cf_existing_security_groups without the group IDs (x6)"
base_vars x6 Internal > "$tmp/vars-x6.yml"
printf 'cf_existing_security_groups: true\n' >> "$tmp/vars-x6.yml"
run_case x6
check "case 6: exit 2 (missing required variables)" 2 "$CASE_RC"
have "case 6: names the master SG variable" "$tmp/out-x6" "cf_master_security_group_id"
have "case 6: names the worker SG variable" "$tmp/out-x6" "cf_worker_security_group_id"
have_not "case 6: no stage started" "$tmp/out-x6" "== stage"
have_not "case 6: no command printed" "$tmp/out-x6" "DRY RUN:"

# ---------------------------------------------------------------- case 7: secrets
echo "== case 7: no fake secret from the vars files reaches any output"
printf '%s\n' 'AKIAIOSFODNN7EXAMPLE' 'FAKESECRETVALUE0000000000000000000000000001' \
  'ZmFrZS1wdWxsLXNlY3JldC1iYXNlNjQ=' > "$tmp/secrets.txt"
leaked=$(grep -lF -f "$tmp/secrets.txt" "$tmp"/out-* 2>/dev/null || true)
check "case 7: no vars-file value in any case output" "" "$leaked"

echo
echo "failures: $fails"
exit "$fails"
