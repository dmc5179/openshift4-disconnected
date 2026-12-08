#!/usr/bin/env bash
# Deploy-level tests of the c2s templates in commercial AWS or GovCloud. Creates no instances: only
# 01 (VPC), 02 (load balancers), 03 (security groups), and optionally iam_roles.yaml, then checks
# what AWS actually built and deletes the stacks.
#
#   stack-test.sh <scenario> --region <region> [--yes] [--keep] [--id <infra-id>]
#
# Without --yes it only prints what it would do. See TESTING.md for what each scenario verifies.
#
# Scenarios:
#   internal-isolated   Publish=internal, EgressMode=none, EC2/ELB/STS endpoints (the ISO default shape)
#   external-isolated   Publish=external, EgressMode=none: public subnets + IGW, no NAT, external NLB
#   internal-nat        Publish=internal, EgressMode=nat
#   internal-nat-shared Publish=internal, EgressMode=nat-shared: one NAT gateway, one private route table (A31)
#   nacl                internal-isolated with CreateNetworkAcl=yes (A22)
#   nlb-sg              internal-isolated + NlbSecurityGroups=yes: the internal NLB carries exactly one
#                       security group, 02's InternalLbSecurityGroupId output, and the master SG accepts
#                       6443 from that group (03's conditional rules)
#   nlb-sg-external     external-isolated + NlbSecurityGroups=yes: the external NLB carries exactly one
#                       security group, 02's ExternalLbSecurityGroupId output, and it allows 6443 from the
#                       test CIDR (the internal NLB carries its group too)
#   negative            Rules: external without PublicSubnets (02) or ExternalApiAllowedCidr (03) must fail;
#                       NlbSecurityGroups=yes without VpcCidr (02) must fail
#   iam                 iam_roles.yaml (fixed openshift4-* names: refuses if they already exist)
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
c2s=$(dirname "$here")
scenario=${1:-}
shift || true
region=${AWS_REGION:-}
yes=false
keep=false
id="c2st$(date +%m%d%H%M)"
# Documentation range (RFC 5737): the rule exists but admits no real client.
test_cidr=203.0.113.0/24

while [ $# -gt 0 ]; do
  case $1 in
    --region) region=$2; shift 2 ;;
    --yes) yes=true; shift ;;
    --keep) keep=true; shift ;;
    --id) id=$2; shift 2 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
[ -n "$scenario" ] && [ -n "$region" ] || { sed -n '2,24p' "$0"; exit 2; }

export AWS_REGION=$region AWS_PAGER=""
fails=0
created=()

run() {
  if $yes; then "$@"; else printf 'DRY RUN:'; printf ' %q' "$@"; echo; fi
}
check() { # check <description> <expected> <actual>
  if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1: expected '$2', got '$3'"; fails=$((fails + 1)); fi
}
out() { # out <stack> <output key>
  aws cloudformation describe-stacks --stack-name "$1" \
    --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue | [0]" --output text
}
deploy() { # deploy <stack> <template> [Key=Value ...]
  local stack=$1 tpl=$2
  shift 2
  run aws cloudformation deploy --stack-name "$stack" --template-file "$c2s/$tpl" \
    --capabilities CAPABILITY_NAMED_IAM --no-fail-on-empty-changeset \
    --tags Purpose=c2s-template-test "Scenario=$scenario" \
    --parameter-overrides "$@"
  created+=("$stack")
}
# shellcheck disable=SC2329 # called by the EXIT trap
cleanup() {
  $yes || return 0
  if $keep; then echo "kept: ${created[*]:-none}"; return 0; fi
  local i
  for ((i = ${#created[@]} - 1; i >= 0; i--)); do
    aws cloudformation delete-stack --stack-name "${created[$i]}"
    aws cloudformation wait stack-delete-complete --stack-name "${created[$i]}" || echo "WARN: delete ${created[$i]} failed"
  done
}
trap cleanup EXIT

if $yes; then
  echo "Account: $(aws sts get-caller-identity --query Account --output text), region $region, infra ID $id"
  partition=$(aws sts get-caller-identity --query Arn --output text | cut -d: -f2)
  echo "Partition: $partition"
fi

vpc_stack() { # vpc_stack <publish> <egress> [nacl yes|no]
  deploy "$id-vpc" 01_vpc.yaml InfrastructureName="$id" Publish="$1" EgressMode="$2" \
    AvailabilityZoneCount=2 CreateEc2Endpoint=yes CreateElbEndpoint=yes CreateStsEndpoint=yes \
    CreateNetworkAcl="${3:-no}"
}
infra_stacks() { # infra_stacks <publish> [nlb-sg yes|no]
  local publish=$1 nsg=${2:-no} vpc priv pub cidr intsg extsg
  local nsg_params=() sec_params=()
  if $yes; then
    vpc=$(out "$id-vpc" VpcId); priv=$(out "$id-vpc" PrivateSubnetIds); pub=$(out "$id-vpc" PublicSubnetIds)
    cidr=$(out "$id-vpc" VpcCidr)
  else
    vpc="vpc-DRYRUN"; priv="subnet-a,subnet-b"; pub="subnet-c,subnet-d"; cidr="10.0.0.0/16"
  fi
  [ "$pub" = None ] && pub=""
  # NlbSecurityGroups=yes (nlb-sg scenarios): 02 gets the VPC CIDR from 01's VpcCidr output and, for
  # external, the test CIDR; 03 gets the NLB security group IDs from 02's outputs. With the default
  # ("no") none of these parameters are passed, so the old scenarios deploy the templates unchanged.
  if [ "$nsg" = yes ]; then
    nsg_params+=(NlbSecurityGroups=yes VpcCidr="$cidr")
    [ "$publish" = external ] && nsg_params+=(ExternalApiAllowedCidr="$test_cidr")
  fi
  deploy "$id-infra" 02_cluster_infra.yaml InfrastructureName="$id" VpcId="$vpc" PrivateSubnets="$priv" \
    Publish="$publish" PublicSubnets="$([ "$publish" = external ] && echo "$pub")" "${nsg_params[@]}"
  # 03 needs the NLB security group IDs from 02's outputs, so read them only after 02 exists.
  if [ "$nsg" = yes ]; then
    if $yes; then intsg=$(out "$id-infra" InternalLbSecurityGroupId); else intsg="sg-DRYRUN-int"; fi
    sec_params+=(InternalLbSecurityGroupId="$intsg")
    if [ "$publish" = external ]; then
      if $yes; then extsg=$(out "$id-infra" ExternalLbSecurityGroupId); else extsg="sg-DRYRUN-ext"; fi
      sec_params+=(ExternalLbSecurityGroupId="$extsg")
    fi
  fi
  deploy "$id-sec" 03_cluster_security.yaml InfrastructureName="$id" VpcId="$vpc" Publish="$publish" \
    ExternalApiAllowedCidr="$([ "$publish" = external ] && echo "$test_cidr")" "${sec_params[@]}"
}
verify() { # verify <publish> <egress> [int-nlb-sg-count] [ext-nlb-sg-count]
  $yes || return 0
  local publish=$1 egress=$2 intsg=${3:-0} extsg=${4:-0} vpc igw nat lbs names
  vpc=$(out "$id-vpc" VpcId)
  igw=$(aws ec2 describe-internet-gateways --filters "Name=attachment.vpc-id,Values=$vpc" --query 'length(InternetGateways)')
  nat=$(aws ec2 describe-nat-gateways --filter "Name=vpc-id,Values=$vpc" "Name=state,Values=available" --query 'length(NatGateways)')
  check "internet gateway present" "$([ "$publish" = external ] || [ "$egress" != none ] && echo 1 || echo 0)" "$igw"
  check "NAT gateways" "$(case $egress in nat) echo 2 ;; nat-shared) echo 1 ;; *) echo 0 ;; esac)" "$nat"
  if [ "$egress" = nat-shared ]; then
    # One private route table (Name <id>-private), both private subnets in it, default route to the NAT gateway.
    local rts
    # shellcheck disable=SC2016 # JMESPath literals, not shell
    rts=$(aws ec2 describe-route-tables --filters "Name=vpc-id,Values=$vpc" "Name=tag:Name,Values=$id-private*" \
      --query 'RouteTables[].[Tags[?Key==`Name`].Value | [0], length(Associations[?SubnetId != null]), length(Routes[?DestinationCidrBlock==`0.0.0.0/0` && NatGatewayId != null])]' \
      --output text)
    check "one private route table: name, subnets, NAT default route" "$id-private 2 1" "$(echo "$rts" | tr '\t' ' ')"
  fi
  check "private subnets tagged internal-elb" 2 \
    "$(aws ec2 describe-subnets --filters "Name=vpc-id,Values=$vpc" "Name=tag-key,Values=kubernetes.io/role/internal-elb" --query 'length(Subnets)')"
  check "public subnets tagged elb" "$([ "$igw" = 1 ] && echo 2 || echo 0)" \
    "$(aws ec2 describe-subnets --filters "Name=vpc-id,Values=$vpc" "Name=tag-key,Values=kubernetes.io/role/elb" --query 'length(Subnets)')"
  check "interface endpoints available" 3 \
    "$(aws ec2 describe-vpc-endpoints --filters "Name=vpc-id,Values=$vpc" "Name=vpc-endpoint-type,Values=Interface" "Name=vpc-endpoint-state,Values=available" --query 'length(VpcEndpoints)')"
  names=("$id-int")
  [ "$publish" = external ] && names+=("$id-ext")
  # shellcheck disable=SC2016 # JMESPath literals, not shell
  lbs=$(aws elbv2 describe-load-balancers --names "${names[@]}" \
    --query 'LoadBalancers[].[LoadBalancerName,Scheme,length(SecurityGroups || `[]`)]' --output text)
  # The expected security group count is 0 (SG-less by design) unless the scenario set
  # NlbSecurityGroups=yes, which attaches exactly one group per NLB.
  check "internal NLB internal, security group count" "$id-int internal $intsg" "$(echo "$lbs" | awk -v n="$id-int" '$1==n{print $1, $2, $3}')"
  if [ "$publish" = external ]; then
    check "external NLB internet-facing, security group count" "$id-ext internet-facing $extsg" "$(echo "$lbs" | awk -v n="$id-ext" '$1==n{print $1, $2, $3}')"
    check "02 outputs ExternalApiTargetGroupArn" yes "$([ "$(out "$id-infra" ExternalApiTargetGroupArn)" != None ] && echo yes || echo no)"
  fi
  check "02 Publish output" "$publish" "$(out "$id-infra" Publish)"
  check "master SG 6443 from ExternalApiAllowedCidr" "$([ "$publish" = external ] && echo 1 || echo 0)" \
    "$(aws ec2 describe-security-groups --group-ids "$(out "$id-sec" MasterSecurityGroupId)" \
      --query "length(SecurityGroups[0].IpPermissions[?FromPort==\`6443\`].IpRanges[] | [?CidrIp=='$test_cidr'])")"
}
expect_fail() { # expect_fail <description> <stack> <template> [Key=Value ...]
  local desc=$1 stack=$2 tpl=$3 params=() kv
  shift 3
  for kv in "$@"; do params+=("ParameterKey=${kv%%=*},ParameterValue=${kv#*=}"); done
  if ! $yes; then run aws cloudformation create-stack --stack-name "$stack" --template-body "file://$c2s/$tpl" --parameters "${params[@]}"; return 0; fi
  if aws cloudformation create-stack --stack-name "$stack" --template-body "file://$c2s/$tpl" --parameters "${params[@]}" >/dev/null 2>"$here/.err"; then
    # CloudFormation may accept the call and fail the Rule afterwards: the stack rolls back with
    # "Parameter validation failed: assertion error: <AssertDescription>" in its events.
    created+=("$stack")
    aws cloudformation wait stack-create-complete --stack-name "$stack" 2>/dev/null || true
    # shellcheck disable=SC2016 # JMESPath literals, not shell
    if aws cloudformation describe-stack-events --stack-name "$stack" \
         --query 'StackEvents[].ResourceStatusReason' --output text | grep -q 'assertion error'; then
      check "$desc" rejected rejected
    else check "$desc" "rejected" "accepted"; fi
  else
    if grep -q ValidationError "$here/.err"; then check "$desc" rejected rejected; else check "$desc" rejected "$(cat "$here/.err")"; fi
  fi
  rm -f "$here/.err"
}

case $scenario in
  internal-isolated) vpc_stack internal none; infra_stacks internal; verify internal none ;;
  external-isolated) vpc_stack external none; infra_stacks external; verify external none ;;
  internal-nat) vpc_stack internal nat; infra_stacks internal; verify internal nat ;;
  internal-nat-shared) vpc_stack internal nat-shared; infra_stacks internal; verify internal nat-shared ;;
  nacl)
    vpc_stack internal none yes; infra_stacks internal; verify internal none
    if $yes; then
      vpc=$(out "$id-vpc" VpcId)
      check "every subnet uses the stack's network ACL" 2 \
        "$(aws ec2 describe-network-acls --filters "Name=vpc-id,Values=$vpc" "Name=tag:Name,Values=$id-nacl" \
          --query 'length(NetworkAcls[0].Associations)')"
    fi
    ;;
  nlb-sg)
    vpc_stack internal none; infra_stacks internal yes; verify internal none 1 0
    if $yes; then
      intsg=$(out "$id-infra" InternalLbSecurityGroupId)
      check "internal NLB has 1 security group" 1 \
        "$(aws elbv2 describe-load-balancers --names "$id-int" \
          --query 'length(LoadBalancers[0].SecurityGroups)' --output text)"
      check "internal NLB security group is 02's InternalLbSecurityGroupId" "$intsg" \
        "$(aws elbv2 describe-load-balancers --names "$id-int" \
          --query 'LoadBalancers[0].SecurityGroups | [0]' --output text)"
      # shellcheck disable=SC2016 # JMESPath literals, not shell
      check "master SG accepts 6443 from the internal NLB security group" 1 \
        "$(aws ec2 describe-security-groups --group-ids "$(out "$id-sec" MasterSecurityGroupId)" \
          --query "length(SecurityGroups[0].IpPermissions[?FromPort==\`6443\`].UserIdGroupPairs[] | [?GroupId=='$intsg'])")"
    fi
    ;;
  nlb-sg-external)
    vpc_stack external none; infra_stacks external yes; verify external none 1 1
    if $yes; then
      extsg=$(out "$id-infra" ExternalLbSecurityGroupId)
      check "external NLB has 1 security group" 1 \
        "$(aws elbv2 describe-load-balancers --names "$id-ext" \
          --query 'length(LoadBalancers[0].SecurityGroups)' --output text)"
      check "external NLB security group is 02's ExternalLbSecurityGroupId" "$extsg" \
        "$(aws elbv2 describe-load-balancers --names "$id-ext" \
          --query 'LoadBalancers[0].SecurityGroups | [0]' --output text)"
      # shellcheck disable=SC2016 # JMESPath literals, not shell
      check "external NLB security group allows 6443 from the test CIDR" 1 \
        "$(aws ec2 describe-security-groups --group-ids "$extsg" \
          --query "length(SecurityGroups[0].IpPermissions[?FromPort==\`6443\`].IpRanges[] | [?CidrIp=='$test_cidr'])")"
    fi
    ;;
  negative)
    vpc_stack internal none
    vpc="vpc-DRYRUN"; priv="subnet-a"
    if $yes; then vpc=$(out "$id-vpc" VpcId); priv=$(out "$id-vpc" PrivateSubnetIds); fi
    expect_fail "02 rejects external without PublicSubnets" "$id-neg-infra" 02_cluster_infra.yaml \
      InfrastructureName="$id" VpcId="$vpc" PrivateSubnets="${priv//,/\\,}" Publish=external
    expect_fail "03 rejects external without ExternalApiAllowedCidr" "$id-neg-sec" 03_cluster_security.yaml \
      InfrastructureName="$id" VpcId="$vpc" Publish=external
    expect_fail "02 rejects NlbSecurityGroups=yes without VpcCidr" "$id-neg-nlb" 02_cluster_infra.yaml \
      InfrastructureName="$id" VpcId="$vpc" PrivateSubnets="${priv//,/\\,}" Publish=internal NlbSecurityGroups=yes
    ;;
  iam)
    if $yes && aws iam get-role --role-name openshift4-master-role >/dev/null 2>&1; then
      echo "openshift4-* roles already exist in this account; not touching them"; trap - EXIT; exit 1
    fi
    deploy "$id-iam" iam_roles.yaml IgnitionBucketName="$id-ignition"
    if $yes; then
      check "EC2 trust principal uses the partition's URL suffix" "ec2.amazonaws.com" \
        "$(aws iam get-role --role-name openshift4-master-role --query 'Role.AssumeRolePolicyDocument.Statement[0].Principal.Service' --output text)"
      # shellcheck disable=SC2016 # JMESPath literals, not shell
      check "bootstrap S3 resource uses the partition" "arn:$partition:s3:::$id-ignition/*" \
        "$(aws iam get-role-policy --role-name openshift4-bootstrap-role --policy-name "$(aws iam list-role-policies --role-name openshift4-bootstrap-role --query 'PolicyNames[0]' --output text)" \
          --query 'PolicyDocument.Statement[?contains(to_string(Action), `s3:GetObject`)].Resource | [0]' --output text)"
    fi
    ;;
  *) echo "unknown scenario $scenario" >&2; exit 2 ;;
esac

$yes && echo "failures: $fails"
exit "$fails"
