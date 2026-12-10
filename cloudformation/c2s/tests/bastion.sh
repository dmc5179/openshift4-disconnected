#!/usr/bin/env bash
# Throwaway SSH bastion for the Internal install access path: one small instance in a public
# subnet of a VPC built by 01_vpc.yaml, used to reach an Internal-publish OpenShift API through
# `ssh -D` (SOCKS) from a workstation. Publish=Internal puts the API on an internal NLB with no
# public name and no public route, so something inside the VPC has to forward: this bastion.
# It is deliberately minimal — no IAM instance profile, no user data, IMDSv2 required
# (HttpTokens=required) — and its only ingress is tcp/22 from --ssh-cidr, which must be a single
# host /32 (the workstation's address): 22 from one place, nothing else, never 0.0.0.0/0.
#
#   bastion.sh create   --vpc-stack <01 stack name> --ssh-cidr <a.b.c.d/32> --name <prefix>
#                       [--region <r>] [--ami <ami-id>] [--key-dir <dir>]
#                       [--instance-type t3.micro] [--dry-run]
#   bastion.sh info     --name <prefix> [--region <r>] [--key-dir <dir>]
#   bastion.sh teardown --name <prefix> [--region <r>] [--key-dir <dir>] [--dry-run]
#
# --region defaults to $AWS_REGION; --key-dir to ./bastion-keys. create generates an ed25519 key
# <key-dir>/<prefix>-bastion (mode 600), imports it as key pair <prefix>-bastion, creates security
# group <prefix>-bastion (tcp/22 from the /32 only) in the 01 stack's VPC and runs the instance in
# its first public subnet, tagged Name=<prefix>-bastion (instance and volume). The AMI is --ami,
# or the latest AL2023 x86_64 from SSM Parameter Store — that public parameter does not exist in
# the ISO partitions (us-iso-*, us-isob-*), so there --ami is required. create ends with the
# public IP and two ready-to-paste lines: the ssh -D command, and the HTTPS_PROXY/NO_PROXY values
# for the shell that runs oc / openshift-install (NO_PROXY keeps the AWS endpoints, instance
# metadata and localhost off the SOCKS proxy). info prints the same for a running bastion.
#
# teardown is idempotent — a missing resource is "already gone", not an error — and removes, in
# order: the instance(s) tagged Name=<prefix>-bastion (then wait instance-terminated), the
# <prefix>-bastion security group (looked up by group name), the key pair, and the local key
# files; a leftover check (instances, security group, key pair) ends the run with PASS/FAIL lines
# and exit 1 on any FAIL. --dry-run prints every AWS command instead of running it and makes no
# AWS calls at all. Credentials come from the environment; the script never prints them or any
# other environment variable value. Offline test: bastion-offline.sh (a stub aws, no credentials).
set -euo pipefail

usage() { sed -n '2,34p' "$0"; }

cmd=${1:-}
[ -n "$cmd" ] || { usage >&2; exit 2; }
shift

region=${AWS_REGION:-}
key_dir=./bastion-keys
vpc_stack=""
ssh_cidr=""
name=""
ami=""
instance_type=t3.micro
dry_run=false

while [ $# -gt 0 ]; do
  case $1 in
    --vpc-stack) vpc_stack=$2; shift 2 ;;
    --ssh-cidr) ssh_cidr=$2; shift 2 ;;
    --name) name=$2; shift 2 ;;
    --region) region=$2; shift 2 ;;
    --ami) ami=$2; shift 2 ;;
    --key-dir) key_dir=$2; shift 2 ;;
    --instance-type) instance_type=$2; shift 2 ;;
    --dry-run) dry_run=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown option $1" >&2; usage >&2; exit 2 ;;
  esac
done

# ---------------------------------------------------------------- input checks (no AWS calls)
[ -n "$name" ] || { echo "--name is required" >&2; exit 2; }
if [[ ! $name =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$ ]]; then
  echo "refusing --name '$name': letters, digits, . _ - only (it names the key pair, security group and tags)" >&2
  exit 2
fi
[ -n "$region" ] || { echo "no region: pass --region or export AWS_REGION" >&2; exit 2; }

export AWS_REGION=$region AWS_DEFAULT_REGION=$region AWS_PAGER=""

key_name=$name-bastion      # key pair, security group and Name tag all share this name
key_file=$key_dir/$key_name # local private key
sg_name=$key_name
ssm_ami_param=/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64

fails=0
check() { # check <description> <expected> <actual> (the teardown leftover check)
  if [ "$2" = "$3" ]; then echo "PASS $1"
  else echo "FAIL $1: expected '$2', got '$3'"; fails=$((fails + 1)); fi
}

run() { # run <cmd...>: execute, or print on a dry run (no AWS call)
  if $dry_run; then printf 'DRY RUN:'; printf ' %q' "$@"; echo; return 0; fi
  "$@"
}

run_get() { # run_get <canned-dry-json> <cmd...>: like run for use in command substitution — the
            # DRY RUN line goes to stderr and the placeholder JSON (or the real output) to stdout
  if $dry_run; then printf 'DRY RUN:' >&2; printf ' %q' "${@:2}" >&2; echo >&2; echo "$1"; return 0; fi
  "${@:2}"
}

print_connect() { # print_connect <public-ip>: the ready-to-paste lines
  local ip=$1
  echo "ssh -i $key_file -o StrictHostKeyChecking=accept-new -o ExitOnForwardFailure=yes -N -D 127.0.0.1:1080 ec2-user@$ip"
  echo "HTTPS_PROXY=socks5://127.0.0.1:1080 NO_PROXY=.amazonaws.com,169.254.169.254,localhost,127.0.0.1"
}

sg_create() { # sg_create -> the new security group's ID (placeholder on a dry run)
  local json
  json=$(run_get '{"GroupId":"<security-group-id>"}' \
    aws ec2 create-security-group --group-name "$sg_name" \
      --description "SSH bastion for $vpc_stack (c2s tests)" --vpc-id "$vpc_id" --output json) \
    || { echo "FAIL: create-security-group $sg_name" >&2; return 1; }
  jq -r '.GroupId' <<<"$json"
}

instance_create() { # instance_create -> the new instance's ID (placeholder on a dry run).
  # No --iam-instance-profile and no --user-data: a forward-only bastion needs no role and no
  # bootstrap, and both are credentials-adjacent surface on an internet-facing host.
  local json
  json=$(run_get '{"Instances":[{"InstanceId":"<instance-id>"}]}' \
    aws ec2 run-instances --subnet-id "$subnet" --image-id "$ami" --instance-type "$instance_type" \
      --key-name "$key_name" --security-group-ids "$sg_id" --associate-public-ip-address \
      --metadata-options HttpTokens=required \
      --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$key_name}]" \
                           "ResourceType=volume,Tags=[{Key=Name,Value=$key_name}]" \
      --output json) || { echo "FAIL: run-instances" >&2; return 1; }
  jq -r '.Instances[0].InstanceId' <<<"$json"
}

# ---------------------------------------------------------------- create
do_create() {
  local stack_json public_subnets subnet ami_json sg_id iid json ip

  # 1. VPC and a public subnet from the 01 stack's outputs (one describe-stacks call). With
  #    Publish=Internal and EgressMode=none, 01's PublicSubnetIds output does not exist at all
  #    (its DoPublic condition is false): no public subnet, no bastion — say so clearly instead
  #    of failing later in run-instances.
  stack_json=$(run_get '{"Stacks":[]}' aws cloudformation describe-stacks --stack-name "$vpc_stack" \
    --output json) || { echo "FAIL: cannot read the outputs of stack '$vpc_stack'" >&2; exit 1; }
  if $dry_run; then
    vpc_id="<$vpc_stack.VpcId>"
    public_subnets="<$vpc_stack.PublicSubnetIds>"
  else
    vpc_id=$(jq -r --arg k VpcId \
      '.Stacks[0].Outputs[]? | select(.OutputKey == $k) | .OutputValue' <<<"$stack_json")
    public_subnets=$(jq -r --arg k PublicSubnetIds \
      '.Stacks[0].Outputs[]? | select(.OutputKey == $k) | .OutputValue' <<<"$stack_json")
  fi
  if [ -z "$vpc_id" ] || [ "$vpc_id" = null ]; then
    echo "FAIL: stack '$vpc_stack' has no VpcId output (is it a 01_vpc.yaml stack?)" >&2
    exit 1
  fi
  if [ -z "$public_subnets" ] || [ "$public_subnets" = null ]; then
    echo "FAIL: stack '$vpc_stack' has no PublicSubnetIds output: it built no public subnets" >&2
    echo "(Publish=Internal with EgressMode=none creates none). A bastion needs one: rebuild the" >&2
    echo "01 stack with EgressMode=nat (or Publish=external), or pass a 01 stack that has public subnets." >&2
    exit 1
  fi
  subnet=${public_subnets%%,*} # comma-separated; the first is fine (all are public)
  echo "VPC: $vpc_id, public subnet: $subnet (of: $public_subnets)"

  # 2. AMI: --ami wins; otherwise the AL2023 latest parameter, which does not exist in the ISO
  #    partitions — there the message has to send the user to --ami.
  if [ -n "$ami" ]; then
    echo "AMI: $ami (--ami)"
  else
    echo "AMI: $ssm_ami_param (latest AL2023 x86_64)"
    ami_json=$(run_get '{"Parameter":{"Value":"<ami-id>"}}' \
      aws ssm get-parameter --name "$ssm_ami_param" --output json) || {
      echo "FAIL: cannot read $ssm_ami_param from SSM Parameter Store." >&2
      echo "That public parameter does not exist in the AWS ISO partitions (us-iso-*, us-isob-*)." >&2
      echo "Pass --ami <ami-id> with an AMI that exists in $region." >&2
      exit 1
    }
    ami=$(jq -r '.Parameter.Value' <<<"$ami_json")
  fi

  # 3. Local ed25519 key, imported as a key pair. Refuse to clobber an existing local key.
  if [ -e "$key_file" ] || [ -e "$key_file.pub" ]; then
    echo "FAIL: $key_file or $key_file.pub already exists; remove them or choose another --name" >&2
    exit 1
  fi
  run mkdir -p -- "$key_dir"
  run ssh-keygen -t ed25519 -N '' -C "$key_name" -f "$key_file"
  run chmod 600 "$key_file"
  echo "key: $key_file (importing as key pair $key_name)"
  run aws ec2 import-key-pair --key-name "$key_name" \
    --public-key-material "fileb://$key_file.pub" \
    || { echo "FAIL: could not import key pair $key_name (already in this account? run teardown first)" >&2; exit 1; }

  # 4. Security group in the VPC, one ingress rule: tcp/22 from the /32, nothing else.
  sg_id=$(sg_create) || exit 1
  run aws ec2 authorize-security-group-ingress --group-id "$sg_id" \
    --protocol tcp --port 22 --cidr "$ssh_cidr" \
    || { echo "FAIL: could not authorize tcp/22 from $ssh_cidr on $sg_id" >&2; exit 1; }
  echo "security group: $sg_id (tcp/22 from $ssh_cidr only)"

  # 5. Instance: public subnet, public IP, IMDSv2 required, no instance profile, no user data.
  iid=$(instance_create) || exit 1
  echo "instance: $iid (waiting for it to run)"
  run aws ec2 wait instance-running --instance-ids "$iid" \
    || { echo "FAIL: instance $iid did not reach running" >&2; exit 1; }

  # 6. Public IP and the connect lines.
  if $dry_run; then
    ip="<public-ip>"
  else
    json=$(aws ec2 describe-instances --instance-ids "$iid" --output json) \
      || { echo "FAIL: describe-instances $iid" >&2; exit 1; }
    ip=$(jq -r '.Reservations[0].Instances[0].PublicIpAddress // empty' <<<"$json")
    [ -n "$ip" ] || { echo "FAIL: instance $iid has no public IP" >&2; exit 1; }
  fi
  echo
  echo "bastion ready: instance $iid, public IP $ip, key $key_file"
  echo "In one terminal (leave it running):"
  print_connect "$ip"
  echo "In the shell that runs oc / openshift-install:"
  echo "  (the HTTPS_PROXY line above; NO_PROXY keeps AWS endpoints, metadata and localhost direct)"
}

# ---------------------------------------------------------------- info
do_info() {
  local json n row
  json=$(aws ec2 describe-instances \
    --filters "Name=tag:Name,Values=$key_name" "Name=instance-state-name,Values=pending,running" \
    --output json) || { echo "FAIL: describe-instances" >&2; exit 1; }
  n=$(jq '[.Reservations[].Instances[]] | length' <<<"$json")
  [ "$n" -gt 0 ] || { echo "no instance tagged Name=$key_name in pending/running state (region: $region)"; exit 1; }
  while read -r row; do
    echo "instance: ${row%%$'\t'*}  public IP: ${row##*$'\t'}"
    print_connect "${row##*$'\t'}"
  done < <(jq -r '.Reservations[].Instances[] | [.InstanceId, (.PublicIpAddress // "<no-public-ip>")] | @tsv' <<<"$json")
}

# ---------------------------------------------------------------- teardown
leftover_checks() { # everything the bastion creates must be gone; PASS/FAIL lines, fails++
  local json n
  json=$(aws ec2 describe-instances \
    --filters "Name=tag:Name,Values=$key_name" "Name=instance-state-name,Values=pending,running,stopping,stopped" \
    --output json 2>/dev/null) || json=""
  [ -n "$json" ] || json='{"Reservations":[]}'
  n=$(jq '[.Reservations[].Instances[]] | length' <<<"$json" 2>/dev/null) || n="?"
  check "no leftover instance tagged Name=$key_name" 0 "$n"
  json=$(aws ec2 describe-security-groups --filters "Name=group-name,Values=$sg_name" \
    --output json 2>/dev/null) || json=""
  [ -n "$json" ] || json='{"SecurityGroups":[]}'
  n=$(jq '[.SecurityGroups[]] | length' <<<"$json" 2>/dev/null) || n="?"
  check "no leftover security group named $sg_name" 0 "$n"
  json=$(aws ec2 describe-key-pairs --key-names "$key_name" --output json 2>/dev/null) || json=""
  [ -n "$json" ] || json='{"KeyPairs":[]}'
  n=$(jq '[.KeyPairs[]] | length' <<<"$json" 2>/dev/null) || n="?"
  check "no leftover key pair $key_name" 0 "$n"
}

do_teardown() {
  local json ok try sg_id
  local ids=() sg_ids=()

  # 1. Terminate the instance(s) first: their network interfaces hold the security group.
  if $dry_run; then
    run aws ec2 describe-instances \
      --filters "Name=tag:Name,Values=$key_name" "Name=instance-state-name,Values=pending,running,stopping,stopped" \
      --output json
    run aws ec2 terminate-instances --instance-ids "<instance-ids>"
    run aws ec2 wait instance-terminated --instance-ids "<instance-ids>"
  else
    json=$(aws ec2 describe-instances \
      --filters "Name=tag:Name,Values=$key_name" "Name=instance-state-name,Values=pending,running,stopping,stopped" \
      --output json 2>/dev/null) || json=""
    [ -n "$json" ] || json='{"Reservations":[]}'
    mapfile -t ids < <(jq -r '[.Reservations[].Instances[]] | .[].InstanceId' <<<"$json" 2>/dev/null)
    if [ "${#ids[@]}" -gt 0 ]; then
      echo "terminating: ${ids[*]}"
      if ! aws ec2 terminate-instances --instance-ids "${ids[@]}" >/dev/null 2>&1; then
        echo "WARN: terminate-instances failed for: ${ids[*]}"; fails=$((fails + 1))
      fi
      if ! aws ec2 wait instance-terminated --instance-ids "${ids[@]}" 2>/dev/null; then
        echo "WARN: did not reach terminated in time: ${ids[*]}"; fails=$((fails + 1))
      fi
    else
      echo "gone: no instance tagged Name=$key_name"
    fi
  fi

  # 2. Security group, by group name (this script owns that name in this account). A right-after-
  #    terminate delete can hit a DependencyViolation while the ENI detaches: retry briefly.
  if $dry_run; then
    run aws ec2 describe-security-groups --filters "Name=group-name,Values=$sg_name" --output json
    run aws ec2 delete-security-group --group-id "<security-group-id>"
  else
    json=$(aws ec2 describe-security-groups --filters "Name=group-name,Values=$sg_name" \
      --output json 2>/dev/null) || json=""
    [ -n "$json" ] || json='{"SecurityGroups":[]}'
    mapfile -t sg_ids < <(jq -r '[.SecurityGroups[].GroupId] | .[]' <<<"$json" 2>/dev/null)
    if [ "${#sg_ids[@]}" -gt 0 ]; then
      for sg_id in "${sg_ids[@]}"; do
        ok=0
        for try in 1 2 3; do
          if aws ec2 delete-security-group --group-id "$sg_id" >/dev/null 2>&1; then ok=1; break; fi
          [ "$try" = 3 ] || sleep 10
        done
        if [ "$ok" = 1 ]; then echo "deleted: security group $sg_id"
        else echo "WARN: could not delete security group $sg_id (still in use?)"; fails=$((fails + 1)); fi
      done
    else
      echo "gone: no security group named $sg_name"
    fi
  fi

  # 3. Key pair.
  if $dry_run; then
    run aws ec2 describe-key-pairs --key-names "$key_name" --output json
    run aws ec2 delete-key-pair --key-name "$key_name"
  else
    json=$(aws ec2 describe-key-pairs --key-names "$key_name" --output json 2>/dev/null) || json=""
    if [ -n "$json" ] && [ "$(jq '[.KeyPairs[]] | length' <<<"$json" 2>/dev/null)" -gt 0 ]; then
      if aws ec2 delete-key-pair --key-name "$key_name" >/dev/null 2>&1; then
        echo "deleted: key pair $key_name"
      else
        echo "WARN: could not delete key pair $key_name"; fails=$((fails + 1))
      fi
    else
      echo "gone: key pair $key_name"
    fi
  fi

  # 4. The local key files (the private key is the only credential for this bastion).
  if [ -e "$key_file" ] || [ -e "$key_file.pub" ]; then
    if $dry_run; then
      run rm -f -- "$key_file" "$key_file.pub"
    else
      rm -f -- "$key_file" "$key_file.pub"
      echo "removed: $key_file, $key_file.pub"
    fi
  else
    echo "gone: no local key files ($key_file, $key_file.pub)"
  fi

  # 5. Leftover check: PASS/FAIL per resource, exit 1 on any FAIL.
  if $dry_run; then
    echo "leftover check: skipped (dry run)"
  else
    leftover_checks
  fi
  if [ "$fails" -gt 0 ]; then
    echo "teardown: $fails failure(s)"
    exit 1
  fi
}

case $cmd in
  create)
    [ -n "$vpc_stack" ] || { echo "create requires --vpc-stack <01 stack name>" >&2; exit 2; }
    # The /32 rule first of all: a bastion that accepts 22 from a whole CIDR is a footgun, and
    # the wider form must be refused before anything is created (before any AWS call, and on a
    # dry run too).
    [ -n "$ssh_cidr" ] || { echo "create requires --ssh-cidr (a single host, a.b.c.d/32)" >&2; exit 2; }
    if [[ ! $ssh_cidr =~ ^[0-9.]+/32$ ]]; then
      echo "refusing --ssh-cidr '$ssh_cidr': must be a single host a.b.c.d/32 (not 0.0.0.0/0, not wider)" >&2
      exit 2
    fi
    do_create
    ;;
  info) do_info ;;
  teardown) do_teardown ;;
  *) echo "unknown command: $cmd (create | info | teardown)" >&2; usage >&2; exit 2 ;;
esac
