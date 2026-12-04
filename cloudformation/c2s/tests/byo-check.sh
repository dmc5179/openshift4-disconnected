#!/usr/bin/env bash
# Bring-your-own-network checks for the c2s templates and the Ansible AWS roles: TESTING.md rows
# T32 (run-instances --dry-run with the create_nodes.yml parameters), T34 (cf_existing_vpc: no 01,
# 02/03 created from the generated parameter files), T35 (cf_existing_security_groups: no 03, the
# group IDs flow into 04-06) and T39 (install_aws_preflight) against one real commercial or
# GovCloud region. AWS credentials must already be exported in the environment by the caller; this
# script never reads, sets or prints any AWS_* value, and without --yes it makes no AWS calls at
# all. Costs the same as stack-test.sh internal-isolated while the stacks exist.
#
#   byo-check.sh --region <region> --ami ami-... [--yes] [--keep] [--id <infra-id>]
#
#   --region  region to test, commercial or GovCloud (ISO regions need region_ca, which this
#             script does not pass; run those checks by hand per TESTING.md)
#   --ami     the RHCOS AMI in that region (required; every check needs it)
#   --yes     run for real. Without it only the commands are printed (dry run, exit 0)
#   --keep    keep the stacks and the key pair this run created (prints "kept: ...")
#   --id      infra ID, at most 26 characters (default byo<MMDDhhmm>; the BYO stacks and parameter
#             files use ${id}b: ${id}b-infra, ${id}b-sec, ${id}b-security.json, ...)
#
# With --yes (every step logged under tests/results/<time>-byo-<region>/, summary in summary.txt):
#   1. stack-test.sh internal-isolated --yes --keep builds and keeps $id-vpc (01), $id-infra (02)
#      and $id-sec (03); the stack outputs give VpcId, PrivateSubnetIds and the two security group
#      IDs, and aws ec2 describe-vpcs gives the CIDR.
#   2. T32: ec2 run-instances --dry-run with the AMI, m5.xlarge, the first private subnet, IMDS
#      HttpTokens=optional and hop limit 2, a gp3 120 GiB root volume and — only when
#      openshift4-master-profile exists — the master instance profile; EC2 must answer
#      DryRunOperation.
#   3. T34 (A32): the preflight and parameter play runs with cf_existing_vpc, vpc_id,
#      private_subnet_ids and vpc_cidr; 02 and 03 are then created from the generated files. A
#      vpc_cidr outside the VPC, and one subnet listed twice, must each fail at "Fail on subnets
#      or a VPC CIDR that don't match".
#   4. T35 (A30): the same play, plus cf_existing_security_groups with the two $id-sec group IDs;
#      the masters parameter file must carry that MasterSecurityGroupId. An unknown group ID must
#      fail at "Fail on security groups that are missing or in another VPC".
#   5. T39: a key pair $id-key is created for the run (its private key material goes to /dev/null,
#      never to a file or a log) and install_aws_preflight runs; when the openshift4-*-profile
#      instance profiles are absent, the failure at "Fail on missing instance profiles" is
#      recorded as a pass with the note "profiles absent (run iam scenario first)". One wrong
#      value per check: vpc_id, rhcos_ami_id, ec2_key_name, the master instance type and the
#      master instance profile.
#   6. cleanup on EXIT (unless --keep): the key pair, then ${id}b-sec, ${id}b-infra, $id-sec,
#      $id-infra and $id-vpc, waiting for each delete.
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
c2s=$(dirname "$here")
repo=$(cd "$c2s/../.." && pwd)

region=""
ami=""
yes=false
keep=false
id="byo$(date +%m%d%H%M)"

usage() { sed -n '2,42p' "$0"; }

while [ $# -gt 0 ]; do
  case $1 in
    --region) region=$2; shift 2 ;;
    --ami) ami=$2; shift 2 ;;
    --yes) yes=true; shift ;;
    --keep) keep=true; shift ;;
    --id) id=$2; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown option $1" >&2; usage >&2; exit 2 ;;
  esac
done
[ -n "$region" ] || { echo "--region is required" >&2; usage >&2; exit 2; }
[ -n "$ami" ] || { echo "--ami is required (the RHCOS AMI in $region)" >&2; usage >&2; exit 2; }
[[ $region =~ ^[a-z]{2}(-[a-z]+)+-[0-9]+$ ]] || { echo "region '$region' isn't a region name (like us-east-2 or us-gov-west-1)" >&2; exit 2; }
[[ $ami =~ ^ami-[0-9a-f]{8}([0-9a-f]{9})?$ ]] || { echo "--ami must be ami- followed by 8 or 17 hex digits" >&2; exit 2; }
# ${id}b is a second infra ID (assert: at most 27 characters), so ${id} has one less to spend.
[[ $id =~ ^[a-z][a-z0-9-]{0,25}$ ]] || { echo "--id must be lower case letters, digits and hyphens, at most 26 characters" >&2; exit 2; }
for b in aws jq ansible-playbook; do
  command -v "$b" > /dev/null 2>&1 || { echo "missing required binary: $b" >&2; exit 2; }
done

# The caller's environment holds the credentials; only the region and pager settings are touched.
export AWS_REGION="$region" AWS_DEFAULT_REGION="$region" AWS_PAGER=""
export ANSIBLE_ROLES_PATH="$repo/playbooks/roles" ANSIBLE_STDOUT_CALLBACK=default ANSIBLE_NOCOLOR=1

out="$here/results/$(date +%Y%m%d-%H%M%S)-byo-$region"
mkdir -p "$out" || exit 2

pass=0 fail=0
created=()          # stacks this run created: for cleanup and --keep
key_created=false   # whether this run created the $id-key key pair (only then is it deleted)

say() { echo "$*" | tee -a "$out/summary.txt"; }
ok() { pass=$((pass + 1)); say "PASS $*"; }
bad() { fail=$((fail + 1)); say "FAIL $*"; }
finish() { say "== $pass passed, $fail failed"; exit "$((fail > 0))"; }

dry() { # dry <cmd...>: print a command without running it (dry-run mode)
  printf 'DRY RUN:'; printf ' %q' "$@"; echo
}
runlog() { # runlog <step> <cmd...>: run it with output in <out>/<step>.log; dry-run prints instead
  local step=$1; shift
  if $yes; then "$@" > "$out/$step.log" 2>&1; else dry "$@"; fi
}
failed_task() { # the last provision_aws task the playbook reached before it failed
  grep -oE 'TASK \[provision_aws : [^]]*\]' "$out/$1.log" 2>/dev/null | tail -1 \
    | sed -E 's/^TASK \[provision_aws : (.*)\]$/\1/'
}
expect_ok() { # expect_ok <step> <description> <cmd...>: PASS when the command succeeds
  local step=$1 desc=$2; shift 2
  if $yes; then
    if runlog "$step" "$@"; then ok "$desc"
    else bad "$desc: failed at '$(failed_task "$step")' (see $step.log)"; fi
  else
    dry "$@"; say "INFO would check: $desc"
  fi
}
expect_fail() { # expect_fail <step> <description> <expected task name>... -- <cmd...>: PASS when the
                # command fails at one of the named provision_aws tasks (see failed_task)
  local step=$1 desc=$2; shift 2
  local want=() t got
  while [ "${1:-}" != "--" ]; do want+=("$1"); shift; done
  shift
  if $yes; then
    if runlog "$step" "$@"; then
      bad "$desc: accepted, expected failure at '${want[*]}'"
    else
      got=$(failed_task "$step")
      for t in "${want[@]}"; do
        [ "$got" = "$t" ] && { ok "$desc (failed at '$got')"; return 0; }
      done
      bad "$desc: expected failure at '${want[*]}', got '$got'"
    fi
  else
    dry "$@"; say "INFO would check: $desc (expected failing task: ${want[*]})"
  fi
}
stack_output() { # stack_output <stack> <output-key> <dry-run-value> -> the value on stdout
  local stack=$1 key=$2 dryv=$3 v
  if ! $yes; then
    # The dry-run line goes to stderr: the caller captures this function's stdout.
    dry aws cloudformation describe-stacks --stack-name "$stack" \
      --query "Stacks[0].Outputs[?OutputKey=='$key'].OutputValue | [0]" --output text >&2
    printf '%s' "$dryv"
    return 0
  fi
  v=$(aws cloudformation describe-stacks --stack-name "$stack" \
      --query "Stacks[0].Outputs[?OutputKey=='$key'].OutputValue | [0]" --output text 2>"$out/read-stacks.err") || {
    bad "describe-stacks $stack ($key): $(grep -m1 . "$out/read-stacks.err" 2>/dev/null)"; printf '%s' "$dryv"; return 1; }
  printf '%s %s=%s\n' "$stack" "$key" "$v" >> "$out/read-stacks.log"
  printf '%s' "$v"
}
# shellcheck disable=SC2329 # called from cleanup, which the EXIT trap calls
in_list() { local v=$1 x; shift; for x in "$@"; do [ "$x" = "$v" ] && return 0; done; return 1; }

# shellcheck disable=SC2329 # called by the EXIT trap
cleanup() {
  $yes || return 0
  if $keep; then say "kept: ${created[*]:-none}$($key_created && echo " + key pair $id-key")"; return 0; fi
  say "INFO cleanup: deleting key pair $id-key and stacks ${id}b-sec ${id}b-infra $id-sec $id-infra $id-vpc (see cleanup.log)"
  {
    $key_created && aws ec2 delete-key-pair --key-name "$id-key"
    local s
    # The BYO stacks reference the first VPC's subnets, so their groups and load balancers go first.
    for s in "${id}b-sec" "${id}b-infra" "$id-sec" "$id-infra" "$id-vpc"; do
      in_list "$s" "${created[@]}" || continue
      aws cloudformation delete-stack --stack-name "$s"
      aws cloudformation wait stack-delete-complete --stack-name "$s" \
        || echo "WARN: wait for delete of $s failed"
    done
  } >> "$out/cleanup.log" 2>&1
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# The plays: cloudformation_preflight + cloudformation_params (T34/T35) and install_aws_preflight
# (T39). The variables come in with -e, exactly as aws-check.sh's preflight() passes them.
cat > "$out/byo-play.yml" <<'EOF'
- hosts: localhost
  gather_facts: false
  tasks:
    - ansible.builtin.import_role: {name: provision_aws, tasks_from: cloudformation_preflight}
    - ansible.builtin.import_role: {name: provision_aws, tasks_from: cloudformation_params}
EOF
cat > "$out/install-play.yml" <<'EOF'
- hosts: localhost
  gather_facts: false
  tasks:
    - ansible.builtin.import_role: {name: provision_aws, tasks_from: install_aws_preflight}
EOF

cf_vars() { # cf_vars <params-dir> <extra json merged last> -> extra-vars for the preflight+params play
  jq -cn --arg r "$region" --arg ami "$ami" --arg id "${id}b" --arg dir "$1" \
    --arg vpc "$vpc_id" --arg cidr "$cidr" --argjson priv "$priv_json" --arg tpl "$c2s" \
    --arg ign "$out/ign" --argjson extra "$2" \
    '{aws_region: $r, aws_ssl_enabled: true, infrastructure_id: $id,
      ocp_cluster_name: "byo", ocp_base_domain: "example.com",
      ocp_cluster_publish: "Internal", worker_count: 2, rhcos_ami_id: $ami,
      cf_template_dir: $tpl, cf_params_dir: $dir, cf_existing_vpc: true,
      ignition_configs: $ign,
      vpc_id: $vpc, private_subnet_ids: $priv, vpc_cidr: $cidr} + $extra'
}
install_vars() { # install_vars <extra json merged last> -> extra-vars for install_aws_preflight
  jq -cn --arg r "$region" --arg ami "$ami" --arg vpc "$vpc_id" --argjson priv "$priv_json" \
    --arg key "$id-key" --argjson extra "$1" \
    '{aws_region: $r, aws_ssl_enabled: true, rhcos_ami_id: $ami, vpc_id: $vpc,
      private_subnet_ids: $priv, ocp_cluster_publish: "Internal", worker_count: 2,
      ec2_key_name: $key,
      aws_instance_profiles: {bootstrap: "openshift4-bootstrap-profile",
                              master: "openshift4-master-profile",
                              worker: "openshift4-worker-profile"},
      ec2_instance_type: {bootstrap: "m5.xlarge", master: "m5.xlarge", worker: "m5.2xlarge"}} + $extra'
}

say "== byo-check region=$region infra ID $id (BYO stacks use ${id}b) results=$out"
say "== step 1: stack-test.sh internal-isolated --yes --keep (the 'existing' VPC, load balancers and security groups)"
if $yes; then
  if acct=$(aws sts get-caller-identity --query Account --output text 2>"$out/sts.err") && [ -n "$acct" ]; then
    say "INFO account $acct (credentials come from the environment; this script never reads or prints them)"
  else
    bad "aws sts get-caller-identity: $(grep -m1 . "$out/sts.err" 2>/dev/null)"; finish
  fi
  # Registered before creating, so a failure partway still cleans up (deleting a missing stack is a no-op).
  created+=("$id-vpc" "$id-infra" "$id-sec")
  if runlog stack-test "$here/stack-test.sh" internal-isolated --region "$region" --yes --keep --id "$id"; then
    ok "step 1: stack-test internal-isolated kept $id-vpc $id-infra $id-sec"
  else
    bad "step 1: stack-test internal-isolated (see stack-test.log)"; finish
  fi
  vpc_id=$(stack_output "$id-vpc" VpcId vpc-DRYRUN)
  priv=$(stack_output "$id-vpc" PrivateSubnetIds "subnet-a,subnet-b")
  msg=$(stack_output "$id-sec" MasterSecurityGroupId sg-DRYRUN-master)
  wsg=$(stack_output "$id-sec" WorkerSecurityGroupId sg-DRYRUN-worker)
  if [[ ! $vpc_id =~ ^vpc-[0-9a-f]+$ ]] || [[ ! $priv =~ ^subnet- ]] || [[ ! $msg =~ ^sg- ]] || [[ ! $wsg =~ ^sg- ]]; then
    bad "step 1: stack outputs incomplete (see read-stacks.log, read-stacks.err)"; finish
  fi
  cidr=$(aws ec2 describe-vpcs --vpc-ids "$vpc_id" --query 'Vpcs[0].CidrBlock' --output text 2>"$out/describe-vpcs.err") || cidr=""
  if [ -z "$cidr" ] || [[ $cidr != */* ]]; then
    bad "describe-vpcs $vpc_id: $(grep -m1 . "$out/describe-vpcs.err" 2>/dev/null)"; finish
  fi
  printf 'VPC %s CIDR %s\n' "$vpc_id" "$cidr" >> "$out/describe-vpcs.log"
  say "INFO existing network: VPC $vpc_id ($cidr), private subnets $priv, master SG $msg, worker SG $wsg"
else
  dry aws sts get-caller-identity --query Account --output text
  dry "$here/stack-test.sh" internal-isolated --region "$region" --yes --keep --id "$id"
  vpc_id=$(stack_output "$id-vpc" VpcId vpc-DRYRUN)
  priv=$(stack_output "$id-vpc" PrivateSubnetIds "subnet-a,subnet-b")
  msg=$(stack_output "$id-sec" MasterSecurityGroupId sg-DRYRUN-master)
  wsg=$(stack_output "$id-sec" WorkerSecurityGroupId sg-DRYRUN-worker)
  dry aws ec2 describe-vpcs --vpc-ids "$vpc_id" --query 'Vpcs[0].CidrBlock' --output text
  cidr="10.0.0.0/16"
  say "INFO dry run: no AWS calls were made; the placeholders above stand for the real stack outputs"
fi
priv_json=$(printf '%s' "$priv" | jq -cR 'split(",")')
first_priv=${priv%%,*}

say "== instance profiles (decide T32's --iam-instance-profile and T39's expectation)"
profiles_ok=true
for p in bootstrap master worker; do
  if $yes; then
    if runlog "iam-profile-$p" aws iam get-instance-profile --instance-profile-name "openshift4-$p-profile"; then
      say "INFO instance profile openshift4-$p-profile exists"
    else
      say "INFO instance profile openshift4-$p-profile missing (stack-test.sh iam creates them)"
      profiles_ok=false
    fi
  else
    dry aws iam get-instance-profile --instance-profile-name "openshift4-$p-profile"
  fi
done
$yes || say "INFO dry run assumes the three openshift4-*-profile instance profiles exist"

say "== T32: ec2 run-instances --dry-run with the create_nodes.yml parameters (P11), first private subnet"
# shellcheck disable=SC2054  # commas are inside AWS CLI shorthand values
args=(aws ec2 run-instances --dry-run --image-id "$ami" --instance-type m5.xlarge --subnet-id "$first_priv"
  --metadata-options HttpEndpoint=enabled,HttpTokens=optional,HttpPutResponseHopLimit=2
  --block-device-mappings 'DeviceName=/dev/xvda,Ebs={VolumeType=gp3,VolumeSize=120,DeleteOnTermination=true}')
if $profiles_ok; then args+=(--iam-instance-profile Name=openshift4-master-profile); fi
if $yes; then
  # --dry-run answers on stderr with DryRunOperation and launches nothing (exit code is 255 either way).
  "${args[@]}" > /dev/null 2>"$out/t32-run-instances.err" || true
  if grep -q DryRunOperation "$out/t32-run-instances.err"; then
    ok "T32 run-instances --dry-run accepted the parameters$($profiles_ok || echo ' (without the instance profile)')"
  else
    bad "T32 run-instances --dry-run: $(grep -m1 . "$out/t32-run-instances.err" 2>/dev/null)"
  fi
else
  dry "${args[@]}"
fi

say "== T34: existing VPC (cf_existing_vpc, A32) — preflight and parameter files, then 02/03 from them"
# A minimal ignition config so cloudformation_params can slurp a CA (the variable must exist; without
# a master.ign the slurp module fails and failed_when can't catch an undefined variable). The masters
# stack is never created from it, so a placeholder CA is fine.
mkdir -p "$out/ign"
printf '%s' '{"ignition":{"version":"3.2.0","security":{"tls":{"certificateAuthorities":[{"source":"data:text/plain;charset=utf-8;base64,VEVTVENB"}]}}}}' \
  > "$out/ign/master.ign"
t34_vars=$(cf_vars "$out/params-vpc" '{}')
neg_cidr_vars=$(cf_vars "$out/params-neg-cidr" '{"vpc_cidr": "192.168.0.0/16"}')
neg_az_vars=$(cf_vars "$out/params-neg-az" "$(jq -cn --arg s "$first_priv" '{private_subnet_ids: [$s, $s]}')")
expect_ok t34-preflight "T34 preflight and parameters pass with the existing VPC" \
  ansible-playbook -i localhost, -c local "$out/byo-play.yml" -e "$t34_vars"
expect_fail t34-neg-cidr "T34 vpc_cidr outside the VPC rejected" \
  "Fail on subnets or a VPC CIDR that don't match" -- \
  ansible-playbook -i localhost, -c local "$out/byo-play.yml" -e "$neg_cidr_vars"
expect_fail t34-neg-az "T34 one subnet listed twice (shared AZ) rejected" \
  "Fail on subnets or a VPC CIDR that don't match" -- \
  ansible-playbook -i localhost, -c local "$out/byo-play.yml" -e "$neg_az_vars"
if $yes; then
  if [ -e "$out/params-vpc/${id}b-vpc.json" ]; then
    bad "T34 wrote ${id}b-vpc.json (cf_existing_vpc must skip 01_vpc.yaml)"
  else
    ok "T34 wrote no ${id}b-vpc.json parameter file"
  fi
else
  say "INFO would check: no $out/params-vpc/${id}b-vpc.json parameter file was written"
fi
if $yes; then
  if [ -f "$out/params-vpc/${id}b-infra.json" ] && [ -f "$out/params-vpc/${id}b-security.json" ]; then
    t34_ok=true
    while IFS='|' read -r stack tpl pf; do
      created+=("$stack")
      if runlog "create-$stack" aws cloudformation create-stack --stack-name "$stack" \
           --template-body "file://$c2s/$tpl" --parameters "file://$out/params-vpc/$pf" \
           --tags Key=Purpose,Value=c2s-template-test \
        && runlog "wait-$stack" aws cloudformation wait stack-create-complete --stack-name "$stack"; then
        say "INFO stack $stack create-complete"
      else
        bad "T34 stack $stack create/wait (see create-$stack.log, wait-$stack.log)"; t34_ok=false
      fi
    done <<< "${id}b-infra|02_cluster_infra.yaml|${id}b-infra.json
${id}b-sec|03_cluster_security.yaml|${id}b-security.json"
    if $t34_ok; then ok "T34 02 and 03 created from the generated parameter files"; fi
  else
    bad "T34 parameter files for 02/03 missing (see t34-preflight.log)"
  fi
else
  dry aws cloudformation create-stack --stack-name "${id}b-infra" --template-body "file://$c2s/02_cluster_infra.yaml" \
    --parameters "file://$out/params-vpc/${id}b-infra.json" --tags Key=Purpose,Value=c2s-template-test
  dry aws cloudformation wait stack-create-complete --stack-name "${id}b-infra"
  dry aws cloudformation create-stack --stack-name "${id}b-sec" --template-body "file://$c2s/03_cluster_security.yaml" \
    --parameters "file://$out/params-vpc/${id}b-security.json" --tags Key=Purpose,Value=c2s-template-test
  dry aws cloudformation wait stack-create-complete --stack-name "${id}b-sec"
fi

say "== T35: existing security groups (cf_existing_security_groups, A30) — preflight and parameter files"
t35_vars=$(cf_vars "$out/params-sg" "$(jq -cn --arg m "$msg" --arg w "$wsg" \
  '{cf_existing_security_groups: true, cf_master_security_group_id: $m,
    cf_worker_security_group_id: $w}')")
t35_neg_vars=$(cf_vars "$out/params-sg-neg" "$(jq -cn --arg w "$wsg" \
  '{cf_existing_security_groups: true, cf_master_security_group_id: "sg-00000000000000000",
    cf_worker_security_group_id: $w}')")
expect_ok t35-preflight "T35 preflight and parameters pass with the existing security groups" \
  ansible-playbook -i localhost, -c local "$out/byo-play.yml" -e "$t35_vars"
expect_fail t35-neg-sg "T35 unknown master security group rejected" \
  "Fail on security groups that are missing or in another VPC" -- \
  ansible-playbook -i localhost, -c local "$out/byo-play.yml" -e "$t35_neg_vars"
if $yes; then
  # The $id-sec groups carry every rule 03 creates, so the ingress warnings must be silent.
  if grep -q "no ingress rule covering" "$out/t35-preflight.log"; then
    bad "T35 ingress warnings for the groups 03 created (see t35-preflight.log)"
  else
    ok "T35 no ingress-rule warnings for the groups 03 created"
  fi
  if [ -e "$out/params-sg/${id}b-security.json" ]; then
    bad "T35 wrote ${id}b-security.json (cf_existing_security_groups must skip 03_cluster_security.yaml)"
  else
    ok "T35 wrote no ${id}b-security.json parameter file"
  fi
  mval=$(jq -r '.[] | select(.ParameterKey == "MasterSecurityGroupId") | .ParameterValue' \
    "$out/params-sg/${id}b-masters.json" 2>/dev/null)
  if [ "$mval" = "$msg" ]; then
    ok "T35 ${id}b-masters.json carries MasterSecurityGroupId from the variable (A30)"
  else
    bad "T35 ${id}b-masters.json missing or its MasterSecurityGroupId '$mval' is not the input '$msg'"
  fi
else
  say "INFO would check: no ingress warnings in t35-preflight.log, no ${id}b-security.json, and ${id}b-masters.json MasterSecurityGroupId == $msg"
fi

say "== T39: install_aws preflight (install_aws_preflight.yml) against the existing VPC"
if $yes; then
  # The private key material is discarded: stdout (KeyMaterial) goes to /dev/null, never to a file
  # or a log; only errors reach t39-create-key.err.
  if aws ec2 create-key-pair --key-name "$id-key" --query KeyPairId --output text > /dev/null 2>"$out/t39-create-key.err"; then
    key_created=true
    ok "T39 key pair $id-key created (private key material discarded)"
  elif aws ec2 describe-key-pairs --key-names "$id-key" > /dev/null 2>&1; then
    say "INFO key pair $id-key already exists; reusing it (it is only deleted again if this run created it)"
  else
    bad "T39 create-key-pair: $(grep -m1 . "$out/t39-create-key.err" 2>/dev/null)"
  fi
else
  dry aws ec2 create-key-pair --key-name "$id-key" --query KeyPairId --output text
  say "INFO would check: the private key material goes to /dev/null, never to a file or the log"
fi
if $yes; then
  if runlog t39-preflight ansible-playbook -i localhost, -c local "$out/install-play.yml" -e "$(install_vars '{}')"; then
    ok "T39 install_aws preflight passes"
  elif ! $profiles_ok && [ "$(failed_task t39-preflight)" = "Fail on missing instance profiles" ]; then
    ok "T39 install_aws preflight — profiles absent (run iam scenario first): stopped at the missing-profile check as expected"
  else
    bad "T39 install_aws preflight failed at '$(failed_task t39-preflight)' (see t39-preflight.log)"
  fi
else
  dry ansible-playbook -i localhost, -c local "$out/install-play.yml" -e "$(install_vars '{}')"
fi
# One wrong value per check (P20), each with the task that must catch it.
expect_fail t39-neg-vpc "T39 unknown vpc_id rejected (VPC read or the composite network check)" \
  "Read the existing VPC" "Fail on the VPC, subnets or their AZs" -- \
  ansible-playbook -i localhost, -c local "$out/install-play.yml" \
  -e "$(install_vars '{"vpc_id": "vpc-00000000000000000"}')"
expect_fail t39-neg-ami "T39 AMI the region doesn't know rejected" \
  "Fail when the RHCOS AMI isn't usable in this region" -- \
  ansible-playbook -i localhost, -c local "$out/install-play.yml" \
  -e "$(install_vars '{"rhcos_ami_id": "ami-00000000000000000"}')"
expect_fail t39-neg-key "T39 missing key pair rejected" \
  "Fail when the key pair isn't found" -- \
  ansible-playbook -i localhost, -c local "$out/install-play.yml" \
  -e "$(install_vars '{"ec2_key_name": "nonexistent-key-xyz"}')"
expect_fail t39-neg-type "T39 instance type missing from a private subnet AZ rejected" \
  "Fail on instance types missing from a private subnet AZ" -- \
  ansible-playbook -i localhost, -c local "$out/install-play.yml" \
  -e "$(install_vars '{"ec2_instance_type": {"bootstrap": "m5.xlarge", "master": "x9.nonexistent", "worker": "m5.2xlarge"}}')"
expect_fail t39-neg-profile "T39 missing instance profile rejected" \
  "Fail on missing instance profiles" -- \
  ansible-playbook -i localhost, -c local "$out/install-play.yml" \
  -e "$(install_vars '{"aws_instance_profiles": {"bootstrap": "openshift4-bootstrap-profile", "master": "no-such-profile", "worker": "openshift4-worker-profile"}}')"

if ! $yes; then
  if $keep; then
    say "INFO would keep: $id-vpc $id-infra $id-sec ${id}b-infra ${id}b-sec and key pair $id-key"
  else
    dry aws ec2 delete-key-pair --key-name "$id-key"
    for s in "${id}b-sec" "${id}b-infra" "$id-sec" "$id-infra" "$id-vpc"; do
      dry aws cloudformation delete-stack --stack-name "$s"
      dry aws cloudformation wait stack-delete-complete --stack-name "$s"
    done
  fi
fi
finish
