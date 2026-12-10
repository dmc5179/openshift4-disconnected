#!/usr/bin/env bash
# CLI test runner for the c2s templates and the Ansible AWS roles, with AWS credentials from a file.
# Levels (TESTING.md, "CLI runner"):
#
#   static  L0   no AWS calls: static.sh (cfn-lint, yamllint, syntax checks, offline role tests)
#   read    L1r  read-only AWS calls, no cost: identity, real-region preflight (AZs, endpoint
#                services, instance types, RHCOS AMI) plus negative cases, validate-template for every
#                c2s template, instance profiles, and (with --subnet) run-instances --dry-run with the
#                node parameters the 04-06 templates use
#   stacks  L1s  stack-test.sh scenarios: creates and deletes VPC, NLB and security group stacks (costs
#                money while they exist). Dry run unless --yes
#
#   aws-check.sh [--env FILE] [--level static|read|stacks|all] [--region R] [--ami ami-...]
#                [--ami-owner ACCOUNT] [--subnet subnet-...] [--region-ca PEM] [--scenarios "a b"] [--yes]
#   aws-check.sh --env FILE --check-env   # parse the env file and name the keys read; no AWS calls
#
# Default: --env secrets/aws.env (relative to the current directory), --level read (runs static first).
#
# The env file holds KEY=VALUE lines (also `export KEY=...` and `declare -x KEY="..."`, the output of
# `export -p`). Only these keys are read (the file is parsed, never sourced):
#   AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_SESSION_TOKEN, AWS_REGION, AWS_DEFAULT_REGION,
#   AWS_PROFILE, AWS_CA_BUNDLE
# Values are never printed. Results go to tests/results/<time>-<region>/ (git-ignored); at the end every
# log there is scanned for the secret values, and the run fails if one is found.
set -uo pipefail
set +x

here=$(cd "$(dirname "$0")" && pwd)
c2s=$(dirname "$here")
repo=$(cd "$c2s/../.." && pwd)
env_file=secrets/aws.env
level='read'
region=""
ami=""
ami_owner=531415883065      # Red Hat's RHCOS AMI owner in commercial AWS; pass --ami elsewhere
subnet=""
region_ca=""
scenarios="internal-isolated external-isolated internal-nat internal-nat-shared nacl negative"
yes=false
check_env=false

while [ $# -gt 0 ]; do
  case $1 in
    --env) env_file=$2; shift 2 ;;
    --level) level=$2; shift 2 ;;
    --region) region=$2; shift 2 ;;
    --ami) ami=$2; shift 2 ;;
    --ami-owner) ami_owner=$2; shift 2 ;;
    --subnet) subnet=$2; shift 2 ;;
    --region-ca) region_ca=$2; shift 2 ;;
    --scenarios) scenarios=$2; shift 2 ;;
    --yes) yes=true; shift ;;
    --check-env) check_env=true; shift ;;
    -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
case $level in static|read|stacks|all) ;; *) echo "--level must be static, read, stacks or all" >&2; exit 2 ;; esac

pass=0 fail=0 skip=0
say() { echo "$*" | tee -a "$out/summary.txt"; }
ok() { pass=$((pass + 1)); say "PASS $*"; }
bad() { fail=$((fail + 1)); say "FAIL $*"; }
skp() { skip=$((skip + 1)); say "SKIP $*"; }

# ---- credentials ----
load_env() {
  [ -f "$env_file" ] || { echo "no env file $env_file (see --env)" >&2; exit 2; }
  local mode
  mode=$(stat -c %a "$env_file")
  [ "${mode: -2}" = "00" ] || echo "WARNING: $env_file is readable by group or others (mode $mode); chmod 600 it" >&2
  if git -C "$(dirname "$env_file")" rev-parse --is-inside-work-tree > /dev/null 2>&1 \
     && ! git -C "$(dirname "$env_file")" check-ignore -q "$(basename "$env_file")"; then
    echo "$env_file is in a git work tree and not ignored; add it to .gitignore first" >&2; exit 2
  fi
  # Accepted line forms: KEY=value, export KEY=value, declare -x KEY="value" (export -p output), one
  # assignment per line. Values: unquoted (no spaces), 'single-quoted' or "double-quoted" (\\ \" \$ \`
  # unescaped as bash does), optionally followed by a # comment. CRLF line endings are fine.
  # Messages name keys and line numbers only, never values or whole lines.
  local line key val n=0 ln=0 names=() hint=false pre c
  local re_dq='^"(([^"\\]|\\.)*)"[[:space:]]*(#.*)?$'
  local re_sq="^'([^']*)'[[:space:]]*(#.*)?\$"
  local re_uq='^([^[:space:]"'"'"']*)[[:space:]]*(#.*)?$'
  while IFS= read -r line || [ -n "$line" ]; do
    ln=$((ln + 1))
    line=${line%$'\r'}
    line=${line#"${line%%[![:space:]]*}"}
    [[ $line =~ ^(#|$) ]] && continue
    [[ $line =~ ^\[.*\]$ ]] && hint=true
    if [[ $line =~ ^declare[[:space:]]+-[A-Za-z]+[[:space:]]+(.*)$ ]]; then line=${BASH_REMATCH[1]}
    elif [[ $line =~ ^export[[:space:]]+(.*)$ ]]; then line=${BASH_REMATCH[1]}; fi
    if [[ ! $line =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
      echo "ignoring line $ln of $env_file (not KEY=value)" >&2; continue
    fi
    key=${BASH_REMATCH[1]}; val=${BASH_REMATCH[2]}
    if [[ $val =~ $re_dq ]]; then
      val=${BASH_REMATCH[1]} c=""
      while [[ $val =~ ^([^\\]*)\\(.)(.*)$ ]]; do
        pre=${BASH_REMATCH[1]}
        # shellcheck disable=SC1003 # '\' is a backslash pattern, not an escaped quote
        case ${BASH_REMATCH[2]} in '\'|'"'|'$'|'`') c+="$pre${BASH_REMATCH[2]}" ;; *) c+="$pre\\${BASH_REMATCH[2]}" ;; esac
        val=${BASH_REMATCH[3]}
      done
      val=$c$val
    elif [[ $val =~ $re_sq ]] || [[ $val =~ $re_uq ]]; then val=${BASH_REMATCH[1]}
    else
      echo "ignoring line $ln of $env_file (key $key: unbalanced quotes, a space in an unquoted value, or more than one assignment)" >&2
      continue
    fi
    case $key in
      AWS_ACCESS_KEY_ID|AWS_SECRET_ACCESS_KEY|AWS_SESSION_TOKEN|AWS_REGION|AWS_DEFAULT_REGION|AWS_PROFILE|AWS_CA_BUNDLE)
        export "$key=$val"; n=$((n + 1)); names+=("$key")
        case $key in AWS_REGION) file_region=$val ;; AWS_DEFAULT_REGION) file_region=${file_region:-$val} ;; esac ;;
      *) echo "ignoring key $key (line $ln of $env_file)" >&2
         [[ $key =~ ^(aws_|region$) ]] && hint=true ;;
    esac
  done < "$env_file"
  $hint && echo "note: $env_file looks like an ~/.aws/credentials (INI) file; use upper-case KEY=value lines instead" >&2
  echo "read $n key(s) from $env_file: ${names[*]:-none} (values not shown)"
  # Values to scan the logs for at the end: each credential value of 8 or more characters, and its
  # whitespace-trimmed form. Shorter values would match ordinary log text.
  secrets_list=$(mktemp) || { echo "mktemp failed" >&2; exit 2; }
  chmod 600 "$secrets_list"
  local k v t
  for k in AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN; do
    v=${!k:-}
    [ -z "$v" ] && continue
    t=${v#"${v%%[![:space:]]*}"}; t=${t%"${t##*[![:space:]]}"}
    if [ ${#t} -lt 8 ]; then echo "note: $k is shorter than 8 characters; the results aren't scanned for it" >&2; continue; fi
    printf '%s\n' "$v" >> "$secrets_list"
    [ "$t" != "$v" ] && printf '%s\n' "$t" >> "$secrets_list"
  done
  [ -s "$secrets_list" ] || echo "note: no credential values to scan the results for (AWS_PROFILE or an instance role?)" >&2
}

# Region: --region, else the env file's AWS_REGION / AWS_DEFAULT_REGION, else the caller's environment.
region_arg=$region
file_region=""
secrets_list=""
# shellcheck disable=SC2329 # called by the traps
cleanup() { [ -n "$secrets_list" ] && rm -f "$secrets_list"; }
trap cleanup EXIT
trap 'cleanup; exit 130' INT TERM
if $check_env; then load_env; exit 0; fi
if [ "$level" != static ]; then
  load_env
  region=${region_arg:-${file_region:-${AWS_REGION:-${AWS_DEFAULT_REGION:-}}}}
  [ -n "$region" ] || { echo "no region: set AWS_REGION in $env_file or pass --region" >&2; exit 2; }
  [[ $region =~ ^[a-z]{2}(-[a-z]+)+-[0-9]+$ ]] || { echo "region '$region' isn't a region name (like us-east-1 or us-iso-east-1)" >&2; exit 2; }
  export AWS_REGION=$region AWS_DEFAULT_REGION=$region AWS_PAGER=""
fi
out="$here/results/$(date +%Y%m%d-%H%M%S)-${region:-offline}"
mkdir -p "$out"
say "== aws-check level=$level region=${region:-none} results=$out"

# ---- L0 ----
run_static() {
  say "== L0 static"
  if "$here/static.sh" > "$out/static.log" 2>&1; then ok "static.sh"; else bad "static.sh (see static.log)"; fi
}

# ---- L1r ----
preflight() { # preflight <log name> [extra -e json]; runs cloudformation_preflight.yml against the region
  local name=$1; shift
  cat > "$out/preflight-play.yml" <<EOF
- hosts: localhost
  gather_facts: false
  tasks:
    - ansible.builtin.import_role: {name: provision_aws, tasks_from: cloudformation_preflight}
EOF
  ANSIBLE_ROLES_PATH="$repo/playbooks/roles" ANSIBLE_STDOUT_CALLBACK=default ANSIBLE_NOCOLOR=1 \
    ansible-playbook -i localhost, -c local "$out/preflight-play.yml" \
    -e "{\"aws_region\": \"$region\", \"aws_ssl_enabled\": true, \"infrastructure_id\": \"awscheck\",
         \"ocp_cluster_publish\": \"Internal\", \"worker_count\": 2, \"rhcos_ami_id\": \"$ami\",
         \"cf_params_dir\": \"$out/params\"}" \
    ${region_ca:+-e "{\"region_ca\": $(jq -Rs . < "$region_ca")}"} "$@" > "$out/$name.log" 2>&1
}
failed_task() { grep -oE 'TASK \[provision_aws : [^]]*\]' "$out/$1.log" | tail -1 | sed -E 's/^TASK \[provision_aws : (.*)\]$/\1/'; }

run_read() {
  say "== L1r read-only checks in $region"
  local arn partition
  if arn=$(aws sts get-caller-identity --query Arn --output text 2> "$out/sts.err"); then
    partition=$(cut -d: -f2 <<<"$arn")
    ok "credentials work (partition $partition, account ending $(cut -d: -f5 <<<"$arn" | tail -c 5))"
  else
    bad "sts get-caller-identity: $(grep -m1 . "$out/sts.err")"; return
  fi
  [ -n "$region_ca" ] && export AWS_CA_BUNDLE=$region_ca

  if [ -z "$ami" ]; then
    ami=$(aws ec2 describe-images --owners "$ami_owner" \
      --filters 'Name=name,Values=rhcos-4*' 'Name=architecture,Values=x86_64' 'Name=state,Values=available' \
      --query 'sort_by(Images,&CreationDate)[-1].ImageId' --output text 2> "$out/ami.err")
    if [[ $ami =~ ^ami- ]]; then ok "RHCOS AMI lookup (owner $ami_owner): $ami"
    else skp "no RHCOS AMI from owner $ami_owner in $region; pass --ami (preflight AMI checks skipped)"; ami=""; fi
  fi

  if [ -n "$ami" ]; then
    if preflight preflight; then ok "preflight passes ($(grep -oE 'AZs [a-z]{2}-[^"]*' "$out/preflight.log" | head -1))"
    else bad "preflight failed at '$(failed_task preflight)' (see preflight.log)"; fi
    preflight neg-ami -e '{"rhcos_ami_id": "ami-00000000000000000"}'
    if [ "$(failed_task neg-ami)" = "Fail when the RHCOS AMI isn't usable in this region" ]; then
      ok "unknown AMI fails at the AMI check"
    else bad "unknown AMI: failed at '$(failed_task neg-ami)'"; fi
    preflight neg-vpce -e '{"cf_vpc_endpoint_service_prefix": "com.example.none"}'
    if [ "$(failed_task neg-vpce)" = "Fail on endpoint services the region doesn't offer" ]; then
      ok "wrong endpoint prefix fails at the endpoint check"
    else bad "wrong endpoint prefix: failed at '$(failed_task neg-vpce)'"; fi
    preflight neg-type -e '{"ec2_instance_type": {"bootstrap": "m5.xlarge", "master": "x9.nonexistent", "worker": "m5.2xlarge"}}'
    if [ "$(failed_task neg-type)" = "Fail on instance types missing from an AZ" ]; then
      ok "unknown instance type fails at the offerings check"
    else bad "unknown instance type: failed at '$(failed_task neg-type)'"; fi
  fi

  local t
  for t in "$c2s"/*.yaml; do
    if aws cloudformation validate-template --template-body "file://$t" > /dev/null 2> "$out/validate.err"; then
      ok "validate-template $(basename "$t")"
    else bad "validate-template $(basename "$t"): $(grep -m1 . "$out/validate.err")"; fi
  done

  local role profiles_ok=true
  for role in bootstrap master worker; do
    if aws iam get-instance-profile --instance-profile-name "openshift4-$role-profile" > /dev/null 2>&1; then
      say "INFO instance profile openshift4-$role-profile exists"
    else say "INFO instance profile openshift4-$role-profile missing (iam_roles.yaml creates it)"; profiles_ok=false; fi
  done

  if [ -n "$subnet" ] && [ -n "$ami" ]; then
    # The node parameters the 04-06 templates use (gp3 root, IMDS hop limit 2, instance profile),
    # checked by EC2 without launching anything.
    # shellcheck disable=SC2054  # commas are inside AWS CLI shorthand values
    local args=(ec2 run-instances --dry-run --image-id "$ami" --instance-type m5.xlarge --subnet-id "$subnet"
      --metadata-options HttpEndpoint=enabled,HttpTokens=optional,HttpPutResponseHopLimit=2
      --block-device-mappings 'DeviceName=/dev/xvda,Ebs={VolumeType=gp3,VolumeSize=120,DeleteOnTermination=true}')
    $profiles_ok && args+=(--iam-instance-profile Name=openshift4-master-profile)
    aws "${args[@]}" > /dev/null 2> "$out/dryrun.err"
    if grep -q DryRunOperation "$out/dryrun.err"; then
      ok "run-instances --dry-run with gp3, IMDS hop limit 2$($profiles_ok && echo ', instance profile')"
    else bad "run-instances --dry-run: $(grep -m1 . "$out/dryrun.err")"; fi
  else
    skp "run-instances --dry-run (needs --subnet and an AMI)"
  fi
}

# ---- L1s ----
run_stacks() {
  say "== L1s stack scenarios in $region ($($yes && echo 'creating stacks' || echo 'dry run'))"
  local s yes_flag=()
  $yes && yes_flag=(--yes)
  for s in $scenarios; do
    if "$here/stack-test.sh" "$s" --region "$region" "${yes_flag[@]}" > "$out/stack-$s.log" 2>&1; then
      ok "stack-test $s$($yes || echo ' (dry run)')"
    else bad "stack-test $s (see stack-$s.log)"; fi
  done
}

case $level in
  static) run_static ;;
  read) run_static; run_read ;;
  stacks) run_stacks ;;
  all) run_static; run_read; run_stacks ;;
esac

# ---- no secrets in the results ----
if [ -n "$secrets_list" ] && [ -s "$secrets_list" ]; then
  if grep -rlFf "$secrets_list" "$out" > "$out/.leak" 2>/dev/null; then
    bad "secret value found in: $(tr '\n' ' ' < "$out/.leak") (delete them)"
  else ok "no secret values in $out"; fi
  rm -f "$out/.leak"
fi
say "== $pass passed, $fail failed, $skip skipped"
exit "$((fail > 0))"
