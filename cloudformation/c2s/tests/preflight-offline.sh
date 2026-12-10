#!/usr/bin/env bash
# Offline test of playbooks/roles/provision_aws/tasks/cloudformation_preflight.yml and
# cloudformation_params.yml. The tasks that call AWS (tag aws_api) are skipped and their results
# supplied as fake data, so this checks the logic only: AZ count, endpoint and instance type
# checks, the RHCOS AMI and region CA checks, and the parameter files. No AWS calls.
#
#   cloudformation/c2s/tests/preflight-offline.sh
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fails=0
export ANSIBLE_STDOUT_CALLBACK=default ANSIBLE_ROLES_PATH="$repo/playbooks/roles" ANSIBLE_NOCOLOR=1

mkdir -p "$work/ign"
printf '%s' '{"ignition":{"security":{"tls":{"certificateAuthorities":[{"source":"data:text/plain;charset=utf-8;base64,VEVTVENB"}]}},"version":"3.2.0"}}' \
  > "$work/ign/master.ign"

cat > "$work/play.yml" <<EOF
- hosts: localhost
  gather_facts: false
  tasks:
    - ansible.builtin.import_role: {name: provision_aws, tasks_from: cloudformation_preflight}
    - ansible.builtin.import_role: {name: provision_aws, tasks_from: cloudformation_params}
EOF

azs() { # azs a b c -> fake aws_az_info result for us-east-1
  local z out=""
  for z in "$@"; do out+="{\"zone_name\":\"us-east-1$z\"},"; done
  echo "{\"availability_zones\":[${out%,}]}"
}
offers() { # offers "type@zone ..." -> fake describe-instance-type-offerings stdout
  local o out=""
  for o in $1; do out+="[\\\"${o%@*}\\\",\\\"${o#*@}\\\"],"; done
  echo "{\"stdout\":\"[${out%,}]\"}"
}
all_offers() { # every type in every listed zone
  local z t out=""
  for z in "$@"; do for t in m5.xlarge m5.2xlarge; do out+="$t@us-east-1$z "; done; done
  echo "$out"
}
stacks='{"results":[{"cloudformation":{"t1-vpc":{"stack_outputs":{"VpcId":"vpc-1","PrivateSubnetIds":"subnet-a,subnet-b,subnet-c","PublicSubnetIds":"subnet-d,subnet-e,subnet-f"}}}},{"cloudformation":{"t1-security":{"stack_outputs":{"MasterSecurityGroupId":"sg-m","WorkerSecurityGroupId":"sg-w"}}}}]}'
nostacks='{"results":[{"cloudformation":{}},{"cloudformation":{}}]}'
# aws_nlb_security_groups: the cloudformation_info loop then also reads <id>-infra (a third result),
# whose outputs feed 03's NLB security group IDs.
lbsg_infra='{"cloudformation":{"t1-infra":{"stack_outputs":{"InternalLbSecurityGroupId":"sg-0intlb0000000001","ExternalLbSecurityGroupId":"sg-0extlb0000000001"}}}}'
stacks_lbsg="${stacks%"]}"},$lbsg_infra]}"
# Publish=Internal: 02 creates only the internal NLB security group, so it has no
# ExternalLbSecurityGroupId output (02's UseExtNlbSg condition).
lbsg_infra_int='{"cloudformation":{"t1-infra":{"stack_outputs":{"InternalLbSecurityGroupId":"sg-0intlb0000000001"}}}}'
stacks_lbsg_int="${stacks%"]}"},$lbsg_infra_int]}"
# 02 not created yet: the third result is empty, so 03 has no IDs and stays pending.
stacks_lbsg_pending="${stacks%"]}"},{\"cloudformation\":{}}]}"
ami='{"images":[{"image_id":"ami-0123456789abcdef0","state":"available","name":"rhcos-422-test"}]}'
vpce='{"service_names":["com.amazonaws.us-east-1.s3","com.amazonaws.us-east-1.ec2","com.amazonaws.us-east-1.elasticloadbalancing"]}'
# All three instance profiles found (one result per loop item, non-empty list = found).
profiles='{"results":[{"iam_instance_profiles":[{"instance_profile_name":"openshift4-bootstrap-profile"}]},{"iam_instance_profiles":[{"instance_profile_name":"openshift4-master-profile"}]},{"iam_instance_profiles":[{"instance_profile_name":"openshift4-worker-profile"}]}]}'

run() { # run <name> <expect ok|fail> <extra-vars json>
  local name=$1 expect=$2 vars=$3 out rc
  rm -rf "$work/params"
  out=$(ansible-playbook -i localhost, -c local "$work/play.yml" --skip-tags aws_api -e "$vars" 2>&1)
  rc=$?
  if { [ "$expect" = ok ] && [ $rc -eq 0 ]; } || { [ "$expect" = fail ] && [ $rc -ne 0 ]; }; then
    echo "PASS $name"
    if [ "$expect" = fail ]; then # it must fail at the expected task, not for some other reason
      check "failed at '$4'" "$4" "$(grep -oE 'TASK \[provision_aws : [^]]*\]' <<<"$out" | tail -1 | sed -E 's/^TASK \[provision_aws : (.*)\]$/\1/')"
    fi
  else
    echo "FAIL $name (rc=$rc)"; echo "$out" | grep -E 'FAILED|fatal|msg' | head -5; fails=$((fails + 1))
  fi
  last_out=$out
}
param() { # param <file> <key> -> value
  jq -r --arg k "$2" '.[] | select(.ParameterKey == $k) | .ParameterValue' "$work/params/$1.json"
}
hasparam() { # hasparam <file> <key> -> yes when the file has an entry with that ParameterKey. param
  # can't tell a missing key from an empty value, which matters for the NLB security group IDs.
  [ "$(jq --arg k "$2" '[.[] | select(.ParameterKey == $k)] | length' "$work/params/$1.json")" -gt 0 ] \
    && echo yes || echo no
}
check() { # check <description> <expected> <actual>
  if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1: expected '$2', got '$3'"; fails=$((fails + 1)); fi
}
base() { # base <az json> <offers json> <stacks json> [extra key:value json pairs]
  echo "{\"infrastructure_id\":\"t1\",\"aws_region\":\"us-east-1\",\"ocp_cluster_name\":\"c\",\"ocp_base_domain\":\"example.com\",
    \"ocp_cluster_publish\":\"External\",\"external_api_allowed_cidr\":\"203.0.113.0/24\",\"worker_count\":3,
    \"ignition_configs\":\"$work/ign\",\"cf_params_dir\":\"$work/params\",\"cf_template_dir\":\"/t\",
    \"rhcos_ami_id\":\"ami-0123456789abcdef0\",\"cf_bootstrap_ignition_location\":\"s3://b/bootstrap.ign\",
    \"cf_az_info\":$1,\"cf_offerings\":$2,\"cf_existing\":$3,\"cf_vpce_info\":$vpce,\"cf_ami_info\":$ami,
    \"cf_profile_info\":$profiles${4:+,$4}}"
}

run "external, 4 AZs, all stacks present" ok "$(base "$(azs b a c d)" "$(offers "$(all_offers a b c)")" "$stacks")"
check "01 AvailabilityZoneCount capped at 3" 3 "$(param t1-vpc AvailabilityZoneCount)"
check "01 Publish lower case" external "$(param t1-vpc Publish)"
check "02 PublicSubnets set for external" subnet-d,subnet-e,subnet-f "$(param t1-infra PublicSubnets)"
check "03 ExternalApiAllowedCidr" 203.0.113.0/24 "$(param t1-security ExternalApiAllowedCidr)"
check "04 VpcCidr (journal gateway source)" 10.0.0.0/16 "$(param t1-bootstrap VpcCidr)"
check "05 Master2Subnet" subnet-c "$(param t1-masters Master2Subnet)"
check "05 IgnitionLocation" https://api-int.c.example.com:22623/config/master "$(param t1-masters IgnitionLocation)"
check "04/05/06 RhcosAmi from rhcos_ami_id" ami-0123456789abcdef0 "$(cat "$work"/params/t1-{bootstrap,masters,worker-0}.json | jq -r '.[] | select(.ParameterKey == "RhcosAmi") | .ParameterValue' | sort -u)"
check "06 one file per worker (3)" 3 "$(find "$work/params" -name 't1-worker-*.json' | wc -l)"
check "06 worker-2 subnet" subnet-c "$(param t1-worker-2 Subnet)"
check "same InfrastructureName in every file" t1 "$(jq -r '.[] | select(.ParameterKey == "InfrastructureName") | .ParameterValue' "$work"/params/*.json | sort -u)"

run "internal, region with 2 AZs" ok "$(base "$(azs a b)" "$(offers "$(all_offers a b)")" \
  '{"results":[{"cloudformation":{"t1-vpc":{"stack_outputs":{"VpcId":"vpc-1","PrivateSubnetIds":"subnet-a,subnet-b"}}}},{"cloudformation":{"t1-security":{"stack_outputs":{"MasterSecurityGroupId":"sg-m","WorkerSecurityGroupId":"sg-w"}}}}]}' \
  '"ocp_cluster_publish":"Internal"')"
check "01 AvailabilityZoneCount lowered to 2" 2 "$(param t1-vpc AvailabilityZoneCount)"
check "02 PublicSubnets empty for internal" "" "$(param t1-infra PublicSubnets)"
check "05 Master2Subnet wraps to the first subnet" subnet-a "$(param t1-masters Master2Subnet)"

run "no stacks yet: only 01 written" ok "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$nostacks")"
check "only the 01 file" t1-vpc.json "$(find "$work/params" -type f -printf '%f ' | sed 's/ $//')"

run "missing elasticloadbalancing endpoint service fails" fail "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$stacks" \
  '"cf_vpce_info":{"service_names":["com.amazonaws.us-east-1.s3","com.amazonaws.us-east-1.ec2"]}')" "Fail on endpoint services the region doesn't offer"
run "wrong endpoint prefix fails" fail "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$stacks" '"cf_vpc_endpoint_service_prefix":"gov.example"')" "Fail on endpoint services the region doesn't offer"
check "error names the S3 services the region has" yes "$(grep -q 'com.amazonaws.us-east-1.s3' <<<"$last_out" && echo yes || echo no)"
run "instance type missing in one AZ fails" fail "$(base "$(azs a b c)" "$(offers "$(all_offers a b) m5.xlarge@us-east-1c")" "$stacks")" "Fail on instance types missing from an AZ"
run "worker_count 1 fails" fail "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$stacks" '"worker_count":1')" "Check the cluster variables"
run "external without external_api_allowed_cidr fails" fail "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$stacks" '"external_api_allowed_cidr":""')" "Check the cluster variables"
run "upper-case infrastructure_id fails" fail "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$stacks" '"infrastructure_id":"T1"')" "Check the cluster variables"
run "NLB security groups with existing security groups fails" fail "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$stacks" '"aws_nlb_security_groups":true,"cf_existing_security_groups":true')" "Fail when NLB security groups are combined with existing security groups"
run "rhcos_ami_id missing fails" fail "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$stacks" '"rhcos_ami_id":""')" "Check the cluster variables"
run "rhcos_ami_id not an AMI ID fails" fail "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$stacks" '"rhcos_ami_id":"rhcos-4.22"')" "Check the cluster variables"
# The AWS SDK partition check (C7 F7): an SDK older than ISO-F puts us-isof-south-1 in the commercial
# partition. A fake interpreter that answers "aws" stands in for it; the host's real botocore must pass.
printf '#!/bin/sh\necho aws\n' > "$work/old-sdk-python"; chmod +x "$work/old-sdk-python"
run "SDK without the ISO-F partition fails" fail "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$stacks" \
  "\"aws_region\":\"us-isof-south-1\",\"cf_sdk_python\":\"$work/old-sdk-python\"")" "Fail when the AWS SDK doesn't know the region's partition"
check "error names the expected partition" yes "$(grep -q 'not aws-iso-f' <<<"$last_out" && echo yes || echo no)"
out=$(ansible-playbook -i localhost, -c local "$work/play.yml" --skip-tags aws_api \
  -e "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$stacks" '"aws_region":"us-isof-south-1"')" 2>&1)
check "host SDK knows aws-iso-f (the SDK check passes)" yes \
  "$(grep -A2 "TASK \[provision_aws : Fail when the AWS SDK doesn't know the region's partition\]" <<<"$out" | grep -q 'skipping' && echo yes || echo no)"
check "commercial region skips the SDK lookup" yes \
  "$(run_out=$(ansible-playbook -i localhost, -c local "$work/play.yml" --skip-tags aws_api -e "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$stacks")" 2>&1); grep -A2 "TASK \[provision_aws : Look up the AWS SDK's partition for the region\]" <<<"$run_out" | grep -q 'skipping' && echo yes || echo no)"
run "AMI unknown in the region fails" fail "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$stacks" \
  '"cf_ami_info":{"failed":true,"msg":"InvalidAMIID.NotFound"}')" "Fail when the RHCOS AMI isn't usable in this region"
check "error says AMIs are per region" yes "$(grep -q 'AMIs are per region' <<<"$last_out" && echo yes || echo no)"
run "AMI still pending fails" fail "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$stacks" \
  '"cf_ami_info":{"images":[{"image_id":"ami-0123456789abcdef0","state":"pending"}]}')" "Fail when the RHCOS AMI isn't usable in this region"

# B5a: region CA. The only CA in 04's pointer config; 05/06 keep the cluster root CA.
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$work/ca.key" -out "$work/ca.pem" -days 1 -subj '/CN=Test Region CA' 2>/dev/null
pem=$(jq -Rs . < "$work/ca.pem")
run "region_ca set" ok "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$stacks" "\"region_ca\":$pem")"
check "04 RegionCertificateAuthority decodes to the PEM" yes \
  "$(param t1-bootstrap RegionCertificateAuthority | sed 's/^data:text\/plain;charset=utf-8;base64,//' | base64 -d | cmp -s - "$work/ca.pem" && echo yes || echo no)"
check "04 has no CertificateAuthorities" "" "$(param t1-bootstrap CertificateAuthorities)"
check "05 keeps the cluster root CA" "data:text/plain;charset=utf-8;base64,VEVTVENB" "$(param t1-masters CertificateAuthorities)"
run "no region_ca outside ISO" ok "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$stacks")"
check "04 RegionCertificateAuthority empty" "" "$(param t1-bootstrap RegionCertificateAuthority)"
run "ISO region without region_ca fails" fail "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$stacks" '"aws_region":"us-isob-west-1"')" "Check the region CA"
run "region_ca not a PEM fails" fail "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$stacks" '"region_ca":"MIIB..."')" "Check the region CA"
pem3=$(cat "$work/ca.pem" "$work/ca.pem" "$work/ca.pem" | jq -Rs .)
run "region_ca over 4,096 bytes as a data URL fails" fail "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$stacks" "\"region_ca\":$pem3")" "Check the region CA"


# A31: one NAT gateway for every AZ.
run "EgressMode nat-shared" ok "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$stacks" '"cf_egress_mode":"nat-shared"')"
check "01 EgressMode nat-shared" nat-shared "$(param t1-vpc EgressMode)"
run "unknown EgressMode fails" fail "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$stacks" '"cf_egress_mode":"proxy"')" "Check the cluster variables"

# A32: existing VPC and subnets, no 01 stack. Fake answers for the VPC, subnet and endpoint lookups.
secstack='{"results":[{"cloudformation":{}},{"cloudformation":{"t1-security":{"stack_outputs":{"MasterSecurityGroupId":"sg-m","WorkerSecurityGroupId":"sg-w"}}}}]}'
subnet() { # subnet <id> <az letter> [vpc] [tagged yes|no]
  local t='{}'; [ "${4:-yes}" = yes ] && t='{"kubernetes.io/role/internal-elb":"1"}'
  echo "{\"id\":\"$1\",\"availability_zone\":\"us-east-1$2\",\"vpc_id\":\"${3:-vpc-0b0}\",\"tags\":$t}"
}
byo() { # byo <subnets json array> [extra pairs]
  echo "\"cf_existing_vpc\":true,\"vpc_id\":\"vpc-0b0\",\"private_subnet_ids\":[\"subnet-a\",\"subnet-b\",\"subnet-c\"],
    \"public_subnet_ids\":[\"subnet-d\",\"subnet-e\"],
    \"cf_byo_vpc\":{\"vpcs\":[{\"cidr_block_association_set\":[{\"cidr_block\":\"10.0.0.0/16\",\"cidr_block_state\":{\"state\":\"associated\"}}]}]},
    \"cf_byo_subnets\":{\"subnets\":$1},
    \"cf_byo_endpoints\":{\"vpc_endpoints\":[{\"service_name\":\"com.amazonaws.us-east-1.s3\",\"state\":\"available\"},
      {\"service_name\":\"com.amazonaws.us-east-1.ec2\",\"state\":\"available\"},
      {\"service_name\":\"com.amazonaws.us-east-1.elasticloadbalancing\",\"state\":\"available\"}]}${2:+,$2}"
}
good="[$(subnet subnet-a b),$(subnet subnet-b c),$(subnet subnet-c d),$(subnet subnet-d b),$(subnet subnet-e c)]"
run "existing VPC, external" ok "$(base "$(azs a b c d)" "$(offers "$(all_offers b c d)")" "$secstack" "$(byo "$good")")"
check "no 01 parameter file" no "$([ -f "$work/params/t1-vpc.json" ] && echo yes || echo no)"
check "02 VpcId from vpc_id" vpc-0b0 "$(param t1-infra VpcId)"
check "02 PrivateSubnets from private_subnet_ids" subnet-a,subnet-b,subnet-c "$(param t1-infra PrivateSubnets)"
check "02 PublicSubnets from public_subnet_ids" subnet-d,subnet-e "$(param t1-infra PublicSubnets)"
check "03 VpcId" vpc-0b0 "$(param t1-security VpcId)"
check "05 Master1Subnet" subnet-b "$(param t1-masters Master1Subnet)"
check "06 worker-2 subnet" subnet-c "$(param t1-worker-2 Subnet)"
check "next steps say 01 is skipped" yes "$(grep -q 'skipped: t1-vpc (cf_existing_vpc' <<<"$last_out" && echo yes || echo no)"
check "no warning when endpoints and tags exist" no "$(grep -q 'No available VPC endpoint\|without the kubernetes.io' <<<"$last_out" && echo yes || echo no)"
run "existing VPC: instance types checked in the subnets' AZs" fail \
  "$(base "$(azs a b c d)" "$(offers "$(all_offers a b c)")" "$secstack" "$(byo "$good")")" "Fail on instance types missing from an AZ"
run "existing VPC: missing endpoint and tag only warn" ok "$(base "$(azs a b c d)" "$(offers "$(all_offers b c d)")" "$secstack" \
  "$(byo "[$(subnet subnet-a b),$(subnet subnet-b c x no),$(subnet subnet-c d),$(subnet subnet-d b),$(subnet subnet-e c)]" \
     '"cf_byo_endpoints":{"vpc_endpoints":[{"service_name":"com.amazonaws.us-east-1.s3","state":"available"}]}' | sed 's/vpc_id\":\"x\"/vpc_id\":\"vpc-0b0\"/')")"
check "warns about ec2 and elasticloadbalancing endpoints" yes "$(grep -q 'No available VPC endpoint for ec2, elasticloadbalancing in' <<<"$last_out" && echo yes || echo no)"
check "warns about the untagged subnet" yes "$(grep -q 'internal-elb tag: subnet-b' <<<"$last_out" && echo yes || echo no)"
run "existing VPC: subnet in another VPC fails" fail "$(base "$(azs a b c d)" "$(offers "$(all_offers b c d)")" "$secstack" \
  "$(byo "[$(subnet subnet-a b),$(subnet subnet-b c vpc-0ff),$(subnet subnet-c d),$(subnet subnet-d b),$(subnet subnet-e c)]")")" "Fail on subnets or a VPC CIDR that don't match"
check "error names the subnet" yes "$(grep -q 'Subnets not in vpc-0b0: subnet-b' <<<"$last_out" && echo yes || echo no)"
run "existing VPC: two private subnets in one AZ fail" fail "$(base "$(azs a b c d)" "$(offers "$(all_offers b c d)")" "$secstack" \
  "$(byo "[$(subnet subnet-a b),$(subnet subnet-b b),$(subnet subnet-c d),$(subnet subnet-d b),$(subnet subnet-e c)]")")" "Fail on subnets or a VPC CIDR that don't match"
run "existing VPC: subnet not found fails" fail "$(base "$(azs a b c d)" "$(offers "$(all_offers b c d)")" "$secstack" \
  "$(byo "[$(subnet subnet-a b),$(subnet subnet-b c),$(subnet subnet-d b),$(subnet subnet-e c)]")")" "Fail on subnets or a VPC CIDR that don't match"
check "error names the missing subnet" yes "$(grep -q 'Subnets not found in us-east-1: subnet-c' <<<"$last_out" && echo yes || echo no)"
run "existing VPC: vpc_cidr not the VPC's fails" fail "$(base "$(azs a b c d)" "$(offers "$(all_offers b c d)")" "$secstack" \
  "$(byo "$good" '"vpc_cidr":"10.1.0.0/16"')")" "Fail on subnets or a VPC CIDR that don't match"
run "existing VPC: External without public_subnet_ids fails" fail "$(base "$(azs a b c d)" "$(offers "$(all_offers b c d)")" "$secstack" \
  "$(byo "$good" '"public_subnet_ids":[]')")" "Check the existing VPC variables"
run "existing VPC: four private subnets fail" fail "$(base "$(azs a b c d)" "$(offers "$(all_offers b c d)")" "$secstack" \
  "$(byo "$good" '"private_subnet_ids":["subnet-a","subnet-b","subnet-c","subnet-f"]')")" "Check the existing VPC variables"

# A30: existing security groups, no 03 stack. Fake answers for the security group and profile lookups.
sgvars='"cf_existing_security_groups":true,"cf_master_security_group_id":"sg-0aaa1111aaaa1111a","cf_worker_security_group_id":"sg-0bbb2222bbbb2222b"'
tcprules() { # tcprules 6443 22623 -> JSON array with one tcp rule per port
  local p out=""
  for p in "$@"; do out+="{\"ip_protocol\":\"tcp\",\"from_port\":$p,\"to_port\":$p},"; done
  echo "[${out%,}]"
}
fakesg() { # fakesg <id> <vpc> <rules json>
  echo "{\"group_id\":\"$1\",\"vpc_id\":\"$2\",\"ip_permissions\":$3}"
}
sgpair() { # sgpair <vpc> <master-rules> <worker-rules> -> fake ec2_security_group_info result
  echo "{\"security_groups\":[$(fakesg sg-0aaa1111aaaa1111a "$1" "$2"),$(fakesg sg-0bbb2222bbbb2222b "$1" "$3")]}"
}
full_master="$(tcprules 6443 22623 22)"
full_worker="$(tcprules 10250 22)"

run "existing security groups" ok "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$stacks" \
  "$sgvars,\"cf_byo_sgs\":$(sgpair vpc-1 "$full_master" "$full_worker")")"
check "no 03 parameter file" no "$([ -f "$work/params/t1-security.json" ] && echo yes || echo no)"
check "04 MasterSecurityGroupId from the variable" sg-0aaa1111aaaa1111a "$(param t1-bootstrap MasterSecurityGroupId)"
check "05 MasterSecurityGroupId from the variable" sg-0aaa1111aaaa1111a "$(param t1-masters MasterSecurityGroupId)"
check "06 WorkerSecurityGroupId from the variable" sg-0bbb2222bbbb2222b "$(param t1-worker-0 WorkerSecurityGroupId)"
check "next steps say 03 is skipped" yes "$(grep -q 'skipped: t1-security (cf_existing_security_groups)' <<<"$last_out" && echo yes || echo no)"
check "no ingress warning when the rules exist" no "$(grep -q 'no ingress rule covering' <<<"$last_out" && echo yes || echo no)"
check "no instance profile warning when they exist" no "$(grep -q 'Instance profile(s) not found' <<<"$last_out" && echo yes || echo no)"

run "malformed security group ID fails" fail "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$stacks" \
  '"cf_existing_security_groups":true,"cf_master_security_group_id":"sg-M","cf_worker_security_group_id":"sg-0bbb2222bbbb2222b"')" \
  "Check the existing security group variables"
run "security group not found fails" fail "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$stacks" \
  "$sgvars,\"cf_byo_sgs\":{\"security_groups\":[$(fakesg sg-0bbb2222bbbb2222b vpc-1 "$full_worker")]}")" \
  "Fail on security groups that are missing or in another VPC"
check "error names the missing group" yes "$(grep -q 'Security groups not found in us-east-1: sg-0aaa1111aaaa1111a' <<<"$last_out" && echo yes || echo no)"

run "existing security groups in the existing VPC" ok "$(base "$(azs a b c d)" "$(offers "$(all_offers b c d)")" "$secstack" \
  "$(byo "$good"),$sgvars,\"cf_byo_sgs\":$(sgpair vpc-0b0 "$full_master" "$full_worker")")"
check "06 worker-2 keeps the worker group" sg-0bbb2222bbbb2222b "$(param t1-worker-2 WorkerSecurityGroupId)"
run "existing security groups: group in another VPC fails" fail "$(base "$(azs a b c d)" "$(offers "$(all_offers b c d)")" "$secstack" \
  "$(byo "$good"),$sgvars,\"cf_byo_sgs\":$(sgpair vpc-0ff "$full_master" "$full_worker")")" \
  "Fail on security groups that are missing or in another VPC"
check "error names the VPC mismatch" yes "$(grep -q 'Security groups not in vpc-0b0' <<<"$last_out" && echo yes || echo no)"

run "missing 6443 rule only warns" ok "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$stacks" \
  "$sgvars,\"cf_byo_sgs\":$(sgpair vpc-1 "$(tcprules 22623 22)" "$full_worker")")"
check "warning names 6443" yes "$(grep -q 'no ingress rule covering TCP 6443' <<<"$last_out" && echo yes || echo no)"
check "warning doesn't cover 22623" no "$(grep -q 'covering TCP 22623' <<<"$last_out" && echo yes || echo no)"
run "all-protocol rule covers the kubelet port" ok "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$stacks" \
  "$sgvars,\"cf_byo_sgs\":{\"security_groups\":[$(fakesg sg-0aaa1111aaaa1111a vpc-1 "$full_master"),$(fakesg sg-0bbb2222bbbb2222b vpc-1 '[{"ip_protocol":"-1"}]')]}")"
check "no 10250 warning with an all-protocol rule" no "$(grep -q 'covering TCP 10250' <<<"$last_out" && echo yes || echo no)"
run "missing 10250 rule only warns" ok "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$stacks" \
  "$sgvars,\"cf_byo_sgs\":$(sgpair vpc-1 "$full_master" "$(tcprules 22)")")"
check "warning names 10250" yes "$(grep -q 'no ingress rule covering TCP 10250' <<<"$last_out" && echo yes || echo no)"

run "instance profiles not found only warn" ok "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$stacks" \
  '"cf_profile_info":{"results":[{"iam_instance_profiles":[]},{"failed":true},{"iam_instance_profiles":[]}]}')"
check "warning names the missing profiles" yes "$(grep -q 'not found: openshift4-bootstrap-profile, openshift4-master-profile, openshift4-worker-profile' <<<"$last_out" && echo yes || echo no)"
check "warning says how to fix" yes "$(grep -q 'iam_roles.yaml creates the default names' <<<"$last_out" && echo yes || echo no)"

# aws_nlb_security_groups: 02 carries NlbSecurityGroups/VpcCidr (+ ExternalApiAllowedCidr when
# external) and 03 carries the NLB security group IDs read from 02's outputs; until 02 exists 03
# stays pending. Flag off (the default) must leave both files byte-identical to before.
run "NLB security groups on, external" ok "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$stacks_lbsg" '"aws_nlb_security_groups":true')"
check "02 NlbSecurityGroups" yes "$(param t1-infra NlbSecurityGroups)"
check "02 VpcCidr" 10.0.0.0/16 "$(param t1-infra VpcCidr)"
check "02 ExternalApiAllowedCidr" 203.0.113.0/24 "$(param t1-infra ExternalApiAllowedCidr)"
check "03 InternalLbSecurityGroupId from 02's outputs" sg-0intlb0000000001 "$(param t1-security InternalLbSecurityGroupId)"
check "03 ExternalLbSecurityGroupId from 02's outputs" sg-0extlb0000000001 "$(param t1-security ExternalLbSecurityGroupId)"
check "03 not pending" no "$(grep -q 'pending: needs stack t1-infra' <<<"$last_out" && echo yes || echo no)"

run "NLB security groups on, internal" ok "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$stacks_lbsg_int" '"aws_nlb_security_groups":true,"ocp_cluster_publish":"Internal"')"
check "02 NlbSecurityGroups" yes "$(param t1-infra NlbSecurityGroups)"
check "02 VpcCidr" 10.0.0.0/16 "$(param t1-infra VpcCidr)"
check "02 has no ExternalApiAllowedCidr" no "$(hasparam t1-infra ExternalApiAllowedCidr)"
check "03 InternalLbSecurityGroupId" sg-0intlb0000000001 "$(param t1-security InternalLbSecurityGroupId)"
# An internal 02 has no ExternalLbSecurityGroupId output, so the key is written empty, not absent.
check "03 ExternalLbSecurityGroupId present" yes "$(hasparam t1-security ExternalLbSecurityGroupId)"
check "03 ExternalLbSecurityGroupId empty" "" "$(param t1-security ExternalLbSecurityGroupId)"

run "NLB security groups on, 02 outputs missing" ok "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$stacks_lbsg_pending" '"aws_nlb_security_groups":true')"
check "02 written" yes "$([ -f "$work/params/t1-infra.json" ] && echo yes || echo no)"
check "03 not written" no "$([ -f "$work/params/t1-security.json" ] && echo yes || echo no)"
check "next steps say 03 waits for t1-infra with NlbSecurityGroups=yes" yes \
  "$(grep -q 'pending: needs stack t1-infra created with NlbSecurityGroups=yes' <<<"$last_out" && echo yes || echo no)"

run "NLB security groups off (default)" ok "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$stacks")"
check "02 has no NlbSecurityGroups" no "$(hasparam t1-infra NlbSecurityGroups)"
check "02 has no VpcCidr" no "$(hasparam t1-infra VpcCidr)"
check "02 has no InternalLbSecurityGroupId" no "$(hasparam t1-infra InternalLbSecurityGroupId)"
check "02 has no ExternalLbSecurityGroupId" no "$(hasparam t1-infra ExternalLbSecurityGroupId)"
check "03 has no NlbSecurityGroups" no "$(hasparam t1-security NlbSecurityGroups)"
check "03 has no InternalLbSecurityGroupId" no "$(hasparam t1-security InternalLbSecurityGroupId)"
check "03 has no ExternalLbSecurityGroupId" no "$(hasparam t1-security ExternalLbSecurityGroupId)"
mkdir "$work/flag-off" && cp "$work/params/t1-infra.json" "$work/params/t1-security.json" "$work/flag-off/"
run "NLB security groups explicitly false" ok "$(base "$(azs a b c)" "$(offers "$(all_offers a b c)")" "$stacks" '"aws_nlb_security_groups":false')"
check "02 byte-identical with the flag off and false" same \
  "$(cmp -s "$work/flag-off/t1-infra.json" "$work/params/t1-infra.json" && echo same || echo different)"
check "03 byte-identical with the flag off and false" same \
  "$(cmp -s "$work/flag-off/t1-security.json" "$work/params/t1-security.json" && echo same || echo different)"

echo "failures: $fails"
exit "$fails"
