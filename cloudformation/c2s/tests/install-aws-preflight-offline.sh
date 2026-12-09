#!/usr/bin/env bash
# Offline test of playbooks/roles/provision_aws/tasks/install_aws_preflight.yml (P20): the read-only
# preflight for the install_aws.yaml path (create_nodes.yml). The AWS tasks (tag aws_api) are skipped
# and their answers are passed in with -e, so this checks the logic only: the input assert, the
# VPC/subnet/AZ checks, the RHCOS AMI, instance type offerings, instance profiles and the key pair.
# No AWS calls.
#
#   cloudformation/c2s/tests/install-aws-preflight-offline.sh
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
roles=$(cd "$here/../../../playbooks/roles" && pwd)
d=${KEEP_DIR:-$(mktemp -d)}; [ -n "${KEEP_DIR:-}" ] || trap 'rm -rf "$d"' EXIT
fails=0
export ANSIBLE_ROLES_PATH="$roles" ANSIBLE_STDOUT_CALLBACK=default ANSIBLE_NOCOLOR=1

cat > "$d/p.yml" <<EOF
- hosts: localhost
  gather_facts: false
  tasks:
    - ansible.builtin.include_role: {name: provision_aws, tasks_from: install_aws_preflight, public: true}
EOF

cat > "$d/vars.yml" <<EOF
ocp_cluster_publish: External
aws_region: us-east-1
aws_ssl_enabled: true
worker_count: 2
ec2_key_name: k
vpc_id: vpc-0b0
rhcos_ami_id: ami-0123456789abcdef0
private_subnet_ids: [subnet-a, subnet-b, subnet-c]
public_subnet_ids: [subnet-d, subnet-e]
EOF

# Fakes for the results the skipped aws_api tasks would have registered.
subnets() { # subnets <id>@<azletter>[@<vpc>] ... -> fake ec2_vpc_subnet_info
  local s id az v out=""
  for s in "$@"; do
    id=${s%%@*}; s=${s#*@}; az=us-east-1${s%%@*}; v=${s#*@}; [ "$v" = "$s" ] && v='vpc-0b0'
    out+="{\"id\":\"$id\",\"availability_zone\":\"$az\",\"vpc_id\":\"$v\"},"
  done
  echo "{\"subnets\":[${out%,}]}"
}
profiles() { # profiles <present name>... -> fake iam_instance_profile_info result (one entry per role)
  local p out=""
  for p in openshift4-bootstrap-profile openshift4-master-profile openshift4-worker-profile; do
    if [[ " $* " == *" $p "* ]]; then
      out+="{\"item\":\"$p\",\"iam_instance_profiles\":[{\"instance_profile_name\":\"$p\"}]},"
    else
      out+="{\"item\":\"$p\"},"
    fi
  done
  echo "{\"results\":[${out%,}]}"
}
offers() { # offers "type@zone ..." -> fake describe-instance-type-offerings stdout
  local o out="" items
  read -r -a items <<<"$1"
  for o in "${items[@]}"; do out+="[\\\"${o%@*}\\\",\\\"${o#*@}\\\"],"; done
  echo "{\"stdout\":\"[${out%,}]\"}"
}
all_offers() { # every type in every listed zone
  local z t out=""
  for z in "$@"; do for t in m5.xlarge m5.2xlarge; do out+="$t@us-east-1$z "; done; done
  echo "$out"
}
vpc='{"vpcs":[{"id":"vpc-0b0"}]}'
ami='{"images":[{"image_id":"ami-0123456789abcdef0","state":"available","name":"rhcos-422-test"}]}'
key='{"keypairs":[{"key_name":"k","key_pair_id":"key-1"}]}'
all_profiles='openshift4-bootstrap-profile openshift4-master-profile openshift4-worker-profile'
# The good answers: VPC found, all five subnets in vpc-0b0, three private AZs, every type offered
# in them, all three profiles and the key pair present.
subnets_ok=$(subnets subnet-a@b subnet-b@c subnet-c@d subnet-d@b subnet-e@c)
offers_ok=$(offers "$(all_offers b c d)")
# shellcheck disable=SC2086 # one argument per profile name
profiles_ok=$(profiles $all_profiles)

base() { # base <subnets json> [extra key:value json pairs]
  echo "{\"aws_preflight_vpc\":$vpc,\"aws_preflight_subnets\":$1,\"aws_preflight_ami_info\":$ami,
    \"aws_preflight_offerings\":$offers_ok,\"aws_preflight_profiles\":$profiles_ok,
    \"aws_preflight_key\":$key${2:+,$2}}"
}

run() { # run <name> <expect ok|fail> <extra-vars json> [expected failing task]
  local name=$1 expect=$2 vars=$3 out rc
  out=$(ansible-playbook -i localhost, -c local "$d/p.yml" --skip-tags aws_api -e @"$d/vars.yml" -e "$vars" 2>&1)
  rc=$?
  if { [ "$expect" = ok ] && [ $rc -eq 0 ]; } || { [ "$expect" = fail ] && [ $rc -ne 0 ]; }; then
    echo "PASS $name"
    if [ "$expect" = fail ]; then # it must fail at the expected task, not for some other reason
      check "failed at '${4:-}'" "${4:-}" "$(grep -oE 'TASK \[provision_aws : [^]]*\]' <<<"$out" | tail -1 | sed -E 's/^TASK \[provision_aws : (.*)\]$/\1/')"
    fi
  else
    echo "FAIL $name (rc=$rc)"; echo "$out" | grep -E 'FAILED|fatal|msg' | head -5; fails=$((fails + 1))
  fi
  last_out=$out
}
check() { # check <description> <expected> <actual>
  if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1: expected '$2', got '$3'"; fails=$((fails + 1)); fi
}
says() { # says <text> -> yes when the last run's output contains it
  grep -qF -- "$1" <<<"$last_out" && echo yes || echo no
}

echo "== all good"
run "external, 3 private subnets in 3 AZs" ok "$(base "$subnets_ok")"
check "summary lists the private AZs" yes "$(says 'private subnet(s) in AZs us-east-1b, us-east-1c, us-east-1d')"
check "summary says the types are offered" yes "$(says 'm5.2xlarge, m5.xlarge offered in every private subnet AZ')"
run "internal without public subnets" ok "$(base "$subnets_ok" \
  '"ocp_cluster_publish":"Internal","public_subnet_ids":[]')"
run "cf_check_instance_types false skips the offerings check" ok "$(base "$subnets_ok" \
  '"cf_check_instance_types":false,"aws_preflight_offerings":{"stdout":"[]"}')"
check "summary says the types were not checked" yes "$(says 'Instance types not checked (cf_check_instance_types false)')"

echo "== 1. inputs"
run "rhcos_ami_id not an AMI ID fails" fail "$(base "$subnets_ok" '"rhcos_ami_id":"rhcos-4.22"')" "Check the install_aws inputs"
check "assertion names rhcos_ami_id" yes "$(says "rhcos_ami_id is match")"
run "vpc_id not a VPC ID fails" fail "$(base "$subnets_ok" '"vpc_id":"vpc"')" "Check the install_aws inputs"
check "assertion names vpc_id" yes "$(says "vpc_id is match")"
run "four private subnets fail" fail "$(base "$subnets_ok" \
  '"private_subnet_ids":["subnet-a","subnet-b","subnet-c","subnet-f"]')" "Check the install_aws inputs"
check "assertion names the 1-3 limit" yes "$(says 'private_subnet_ids | length in [1, 2, 3]')"
run "no private subnets fail" fail "$(base "$subnets_ok" '"private_subnet_ids":[]')" "Check the install_aws inputs"
run "bad subnet ID format fails" fail "$(base "$subnets_ok" \
  '"private_subnet_ids":["subnet-a","not-a-subnet"]')" "Check the install_aws inputs"
check "assertion names the subnet format" yes "$(says "select('match', '^subnet-")"
run "worker_count 1 fails" fail "$(base "$subnets_ok" '"worker_count":1')" "Check the install_aws inputs"
check "assertion names worker_count" yes "$(says 'worker_count | int')"
run "empty ec2_key_name fails" fail "$(base "$subnets_ok" '"ec2_key_name":""')" "Check the install_aws inputs"
check "assertion names ec2_key_name" yes "$(says 'ec2_key_name | default')"
run "external without public_subnet_ids fails" fail "$(base "$subnets_ok" '"public_subnet_ids":[]')" "Check the install_aws inputs"
check "assertion names public_subnet_ids" yes "$(says 'public_subnet_ids')"

echo "== 2. VPC and subnets"
run "VPC not found fails" fail "$(base "$subnets_ok" '"aws_preflight_vpc":{"vpcs":[]}')" \
  "Fail on the VPC, subnets or their AZs"
check "error names the VPC" yes "$(says 'VPC vpc-0b0 not found in us-east-1')"
run "missing subnet fails" fail "$(base "$(subnets subnet-a@b subnet-b@c subnet-d@b subnet-e@c)")" \
  "Fail on the VPC, subnets or their AZs"
check "error names the subnet" yes "$(says 'Subnets not found in us-east-1: subnet-c')"
run "subnet in another VPC fails" fail \
  "$(base "$(subnets subnet-a@b subnet-b@c@vpc-0ff subnet-c@d subnet-d@b subnet-e@c)")" \
  "Fail on the VPC, subnets or their AZs"
check "error names the subnet" yes "$(says 'Subnets not in vpc-0b0: subnet-b')"
run "two private subnets in one AZ fail" fail \
  "$(base "$(subnets subnet-a@b subnet-b@b subnet-c@d subnet-d@b subnet-e@c)")" \
  "Fail on the VPC, subnets or their AZs"
check "error names the subnets and the AZ" yes \
  "$(says 'share an AZ (subnet-a@us-east-1b, subnet-b@us-east-1b)')"

echo "== 3. RHCOS AMI"
run "AMI unknown in the region fails" fail "$(base "$subnets_ok" \
  '"aws_preflight_ami_info":{"failed":true,"msg":"InvalidAMIID.NotFound"}')" \
  "Fail when the RHCOS AMI isn't usable in this region"
check "error says AMIs are per region" yes "$(says 'AMIs are per region')"
check "error names the API error" yes "$(says 'InvalidAMIID.NotFound')"
run "AMI still pending fails" fail "$(base "$subnets_ok" \
  '"aws_preflight_ami_info":{"images":[{"image_id":"ami-0123456789abcdef0","state":"pending"}]}')" \
  "Fail when the RHCOS AMI isn't usable in this region"
check "error names the state" yes "$(says 'state: pending')"

echo "== 4. instance types"
offers_missing_d=$(offers "$(all_offers b c)")
run "instance type missing in one AZ fails" fail "$(base "$subnets_ok" \
  "\"aws_preflight_offerings\":$offers_missing_d")" \
  "Fail on instance types missing from a private subnet AZ"
check "error names type@zone" yes "$(says 'm5.2xlarge@us-east-1d')"

echo "== 5. instance profiles"
profiles_missing_master=$(profiles openshift4-bootstrap-profile openshift4-worker-profile)
run "missing instance profile fails" fail "$(base "$subnets_ok" \
  "\"aws_preflight_profiles\":$profiles_missing_master")" \
  "Fail on missing instance profiles"
check "error names the profile" yes "$(says 'IAM instance profile not found: openshift4-master-profile')"

echo "== 6. key pair"
run "key pair not found fails" fail "$(base "$subnets_ok" '"aws_preflight_key":{"keypairs":[]}')" \
  "Fail when the key pair isn't found"
check "error names the key pair" yes "$(says 'EC2 key pair k not found in us-east-1')"

echo "== 7. NLB security groups"
run "aws_nlb_security_groups=true fails on the direct path" fail "$(base "$subnets_ok" \
  '"aws_nlb_security_groups":true')" "Fail when aws_nlb_security_groups is set on the direct path"
check "error names elb_network_lb" yes "$(says 'elb_network_lb')"

[ "$fails" -eq 0 ] && echo "install-aws-preflight-offline: all passed" || echo "install-aws-preflight-offline: $fails failed"
exit "$((fails > 0))"
