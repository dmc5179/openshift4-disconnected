#!/usr/bin/env bash
# Full UPI install test through the c2s CloudFormation path (cloudformation/c2s/), driven by the
# repo playbooks: the 01-06 + iam_roles.yaml stacks, DNS, ignition, nodes, bootstrap, install,
# verify and teardown. This is the L2 run book (TESTING.md) in script form; each stage is one
# step of the "Order" section in cloudformation/c2s/README.md.
#
#   install-test.sh --vars <extra-vars.yml> --inventory <hosts> [--yes] [--stop-after <stage>]
#                   [--from <stage>] [--teardown-only] [--keep] [--iam] [--log-dir <dir>]
#
# Stages, in order:
#   iam             only with --iam: <infra>-iam from iam_roles.yaml (IgnitionBucketName from
#                   cf_bootstrap_ignition_location)
#   bucket          create the ignition bucket if missing, block public access
#   vpc             preflight + create <infra>-vpc (01). With cf_existing_vpc: true in the vars file,
#                   preflight only: no 01 stack, the VPC is vpc_id (and teardown never deletes it)
#   infra-security  preflight + create <infra>-infra (02), preflight again + create
#                   <infra>-security (03: its file is pending until 02 exists). With
#                   cf_existing_security_groups: true in the vars file, only 02: 04-06 take the
#                   caller's master/worker security group IDs and teardown never deletes them
#   dns             private zone <cluster>.<base> in the VPC (unless aws_private_zone_id), alias
#                   api-int and api to the internal NLB; External: api in the public zone to the
#                   external NLB; NLB names and zone IDs come from 02's outputs
#   ignition        generate_ignition.yaml; metadata.json infraID must match infrastructure_id
#   nodes           upload bootstrap.ign, preflight, create -bootstrap and -masters in parallel,
#                   register targets, one -worker-N stack per -worker-N.json parameter file
#   bootstrap       wait-for bootstrap-complete, drop the bootstrap from the target groups
#                   (cf_targets_bootstrap_state=absent), delete the -bootstrap stack
#   install         approve pending CSRs every 30 s in the background, wait-for install-complete
#                   (timeout), then *.apps in each zone the script owns: a Route 53 lookup first,
#                   and an existing record is kept when ingress_dns_management_policy is Managed
#                   (the ingress operator wrote it: the private zone carries the installer's tags,
#                   or aws_private_zone_id/aws_public_zone_id name the zone); written otherwise
#                   (record missing, or Unmanaged: ISO-F) (README "Order" step 9, apps.sh)
#   verify          clusteroperators, node counts, target-group health
#   teardown        destroy cluster, stacks in reverse, bucket, DNS, local ignition dir, leftover
#                   check. Skipped with --keep (the run says so); also run with --teardown-only. A --yes run reaches
#                   it through the EXIT/INT/TERM trap, also after a failed stage, unless --keep or
#                   --stop-after ended the run. --teardown-only finds the zones by name and comment.
#
# Credentials come from the environment (the caller loads them); the script never prints them:
# ansible-playbook runs without -v and all command output is piped through a redactor before it
# reaches a log or the screen (pullSecret/auths values, AWS access-key shapes, and any line
# containing "password" — wait-for install-complete prints the kubeadmin password). Without
# --yes nothing is called: every aws/ansible/openshift-install command is printed with
# placeholders where a value would come from AWS, and the run exits 0.
# Exit code: the number of failed checks, like stack-test.sh.
#
# ISO partitions (us-iso-*, us-isob-*, us-isof-*): the AWS partition comes from the aws_region prefix
# and is printed in the header. Every AWS endpoint there is signed by a private region CA, so the run
# exits 2 before any stage when region_ca is empty (the playbooks need it: README "Order" step 0), and
# for a --yes run when AWS_CA_BUNDLE is unset or not a readable file (the aws CLI, boto3 in the
# playbooks and openshift-install need it to trust the endpoints; README "ISO region notes"). A dry
# run only warns about the bundle. region_ca and the AWS_* values are never printed; the AWS_CA_BUNDLE
# path is.

# The stage functions and helpers are only reached through the dynamic "stage_$s" dispatch,
# so shellcheck sees them as never invoked.
# shellcheck disable=SC2329
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
c2s=$(dirname "$here")
repo=$(dirname "$(dirname "$c2s")")
playbooks=$repo/playbooks

usage() { sed -n '2,41p' "$0"; }

# ---------------------------------------------------------------- options
vars_file=""
inventory=""
yes=false
stop_after=""
from_stage=""
teardown_only=false
keep=false
do_iam=false
log_dir=""

while [ $# -gt 0 ]; do
  case $1 in
    --vars) vars_file=$2; shift 2 ;;
    --inventory) inventory=$2; shift 2 ;;
    --yes) yes=true; shift ;;
    --stop-after) stop_after=$2; shift 2 ;;
    --from) from_stage=$2; shift 2 ;;
    --teardown-only) teardown_only=true; shift ;;
    --keep) keep=true; shift ;;
    --iam) do_iam=true; shift ;;
    --log-dir) log_dir=$2; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown option $1" >&2; usage >&2; exit 2 ;;
  esac
done
[ -n "$vars_file" ] && [ -n "$inventory" ] || { echo "--vars and --inventory are required" >&2; usage >&2; exit 2; }
[ -f "$vars_file" ] || { echo "vars file not found: $vars_file" >&2; exit 2; }

# ---------------------------------------------------------------- variables from the vars file
vget() { # vget <yaml-key> [default]
  local v
  v=$(yq -r ".$1 // \"${2-}\"" "$vars_file") || { echo "cannot read .$1 from $vars_file" >&2; exit 2; }
  [ "$v" = null ] && v=${2-}
  printf '%s' "$v"
}
infrastructure_id=$(vget infrastructure_id)
aws_region=$(vget aws_region)
ocp_cluster_name=$(vget ocp_cluster_name)
ocp_base_domain=$(vget ocp_base_domain)
ocp_cluster_publish=$(vget ocp_cluster_publish)
publish=$(printf '%s' "$ocp_cluster_publish" | tr '[:upper:]' '[:lower:]')
worker_count=$(vget worker_count 2)
master_count=$(vget master_count 3)
cf_params_dir=$(vget cf_params_dir)
cf_bootstrap_ignition_location=$(vget cf_bootstrap_ignition_location)
mirror_base=$(vget mirror_base)
ssh_key_file=$(vget ssh_key_file)
aws_private_zone_id=$(vget aws_private_zone_id)
aws_public_zone_id=$(vget aws_public_zone_id)
openshift_install=$(vget openshift_install openshift-install)
# cf_existing_vpc (A32): no 01 stack; vpc_id names the VPC (the playbooks also take private_subnet_ids,
# public_subnet_ids for External, and vpc_cidr; their preflight checks them).
case $(vget cf_existing_vpc false | tr "[:upper:]" "[:lower:]") in
  true|yes|on|1) existing_vpc=true ;;
  *) existing_vpc=false ;;
esac
vpc_id=$(vget vpc_id)
# cf_existing_security_groups (A30): no 03 stack; 04-06 take the master/worker security group IDs
# from cf_master_security_group_id / cf_worker_security_group_id instead of 03's outputs (the
# preflight checks that the groups exist and sit in vpc_id). Teardown deletes no 03 stack and
# never touches the caller's groups.
case $(vget cf_existing_security_groups false | tr "[:upper:]" "[:lower:]") in
  true|yes|on|1) existing_sgs=true ;;
  *) existing_sgs=false ;;
esac
master_sg_id=$(vget cf_master_security_group_id)
worker_sg_id=$(vget cf_worker_security_group_id)
# C5: region_ca (README "Order" step 0: the CA that signs every AWS endpoint in an ISO region, S3
# included) and the ingress operator's DNS management policy (README "Order" step 9). region_ca also
# feeds 04's RegionCertificateAuthority through the vars file; checked for the ISO partitions after
# the header. The values are never printed.
region_ca=$(vget region_ca)
ingress_dns_management_policy=$(vget ingress_dns_management_policy)
# The AWS partition from the region prefix, the regions the SDK's partition data puts in each: the
# ISO partitions need region_ca and AWS_CA_BUNDLE (checks after the header); aws-us-gov and aws need
# neither.
case $aws_region in
  us-isof-*) aws_partition=aws-iso-f ;;
  us-isob-*) aws_partition=aws-iso-b ;;
  us-iso-*)  aws_partition=aws-iso ;;
  us-gov-*)  aws_partition=aws-us-gov ;;
  *)         aws_partition=aws ;;
esac
# Same default as playbooks/roles/generate_ignition/defaults/main.yml: Unmanaged in ISO-F, where the
# ingress operator's Route 53 calls fail; Managed everywhere else. The vars file wins.
if [ -z "$ingress_dns_management_policy" ]; then
  if [ "$aws_partition" = aws-iso-f ]; then ingress_dns_management_policy=Unmanaged
  else ingress_dns_management_policy=Managed; fi
fi

missing=()
[ -n "$infrastructure_id" ] || missing+=(infrastructure_id)
[ -n "$aws_region" ] || missing+=(aws_region)
[ -n "$ocp_cluster_name" ] || missing+=(ocp_cluster_name)
[ -n "$ocp_base_domain" ] || missing+=(ocp_base_domain)
[ -n "$ocp_cluster_publish" ] || missing+=(ocp_cluster_publish)
[ -n "$cf_params_dir" ] || missing+=(cf_params_dir)
[ -n "$cf_bootstrap_ignition_location" ] || missing+=(cf_bootstrap_ignition_location)
[ -n "$mirror_base" ] || missing+=(mirror_base)
$existing_vpc && { [ -n "$vpc_id" ] || missing+=("vpc_id (cf_existing_vpc is true)"); }
$existing_sgs && {
  [ -n "$master_sg_id" ] || missing+=("cf_master_security_group_id (cf_existing_security_groups is true)")
  [ -n "$worker_sg_id" ] || missing+=("cf_worker_security_group_id (cf_existing_security_groups is true)")
}
[ "${#missing[@]}" -eq 0 ] || { echo "missing required variables: ${missing[*]}" >&2; exit 2; }
case $worker_count in ''|*[!0-9]*) echo "worker_count must be a number, got '$worker_count'" >&2; exit 2 ;; esac

dom="$ocp_cluster_name.$ocp_base_domain"          # cluster FQDN base for every record
ign_dir="$mirror_base/$ocp_cluster_name"          # like the role: ignition_configs = mirror_base/<cluster>
bucket=${cf_bootstrap_ignition_location#s3://}
bucket=${bucket%%/*}

# ---------------------------------------------------------------- stage list
valid_stages="iam bucket vpc infra-security dns ignition nodes bootstrap install verify teardown"
stage_ok() { case " $valid_stages " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }
for s in "$from_stage" "$stop_after"; do
  [ -z "$s" ] && continue
  stage_ok "$s" || { echo "unknown stage: $s (stages: $valid_stages)" >&2; exit 2; }
  [ "$s" = iam ] && { $do_iam || { echo "stage iam requires --iam" >&2; exit 2; }; }
done
if [ -n "$from_stage" ] && [ -n "$stop_after" ]; then
  # shellcheck disable=SC2086 # word splitting is the point: one stage per line
  from_idx=$(printf '%s\n' $valid_stages | grep -nx "^$from_stage$" | cut -d: -f1)
  # shellcheck disable=SC2086
  stop_idx=$(printf '%s\n' $valid_stages | grep -nx "^$stop_after$" | cut -d: -f1)
  [ "$from_idx" -le "$stop_idx" ] || { echo "--from $from_stage is after --stop-after $stop_after" >&2; exit 2; }
fi

if $teardown_only; then
  stages=(teardown)
else
  stages=()
  $do_iam && stages+=(iam)
  stages+=(bucket vpc infra-security dns ignition nodes bootstrap install verify)
  [ "$stop_after" = teardown ] && stages+=(teardown)
  if [ -n "$from_stage" ] || [ -n "$stop_after" ]; then
    sliced=()
    started=1
    [ -n "$from_stage" ] && started=0
    for s in "${stages[@]}"; do
      [ "$started" = 0 ] && [ "$s" = "$from_stage" ] && started=1
      [ "$started" = 1 ] && sliced+=("$s")
      if [ "$started" = 1 ] && [ -n "$stop_after" ] && [ "$s" = "$stop_after" ]; then break; fi
    done
    stages=("${sliced[@]}")
  fi
fi
[ "${#stages[@]}" -gt 0 ] || { echo "no stages to run (from=$from_stage stop-after=$stop_after)" >&2; exit 2; }

# ---------------------------------------------------------------- environment
export AWS_REGION=$aws_region AWS_DEFAULT_REGION=$aws_region AWS_PAGER=""
# ansible.cfg in playbooks/ sets collections_path; only export it when the caller didn't.
export ANSIBLE_COLLECTIONS_PATH="${ANSIBLE_COLLECTIONS_PATH:-$HOME/.ansible/collections}"
export ANSIBLE_NOCOLOR=1 ANSIBLE_FORCE_COLOR=0
# Every oc call (CSR loop, *.apps lookup, verify) uses the installer's kubeconfig, whichever stage
# the run starts from.
export KUBECONFIG="$ign_dir/auth/kubeconfig"

command -v yq >/dev/null || { echo "yq is required" >&2; exit 2; }
command -v jq >/dev/null || { echo "jq is required" >&2; exit 2; }
if $yes; then
  for b in aws ansible-playbook oc timeout; do
    command -v "$b" >/dev/null || { echo "$b is required" >&2; exit 2; }
  done
  if [ -x "$openshift_install" ]; then :
  elif command -v "$openshift_install" >/dev/null; then :
  else echo "openshift-install not found: $openshift_install" >&2; exit 2; fi
fi

log_dir=${log_dir:-$here/results/$(date +%Y%m%d-%H%M%S)}
mkdir -p "$log_dir" || exit 2
echo "log dir: $log_dir"
echo "infra ID: $infrastructure_id, region: $aws_region, partition: $aws_partition, cluster: $dom, publish: $ocp_cluster_publish"
echo "stages: ${stages[*]}"

# ---------------------------------------------------------------- ISO region inputs (C5)
# In the ISO partitions every AWS endpoint is signed by a private region CA (README "ISO region
# notes"): region_ca becomes 04's RegionCertificateAuthority and part of additionalTrustBundle, and
# AWS_CA_BUNDLE lets the aws CLI, boto3 (behind the amazon.aws modules) and openshift-install trust
# those endpoints. Fail here, before anything runs: a --yes run cannot work without either, a dry run
# only warns about the bundle (no credentials or bundle are expected there). Values are never
# printed; the AWS_CA_BUNDLE path is.
case $aws_partition in
  aws-iso|aws-iso-b|aws-iso-f)
    if [ -z "$region_ca" ] && ! $teardown_only; then  # deleting needs no region_ca
      echo "region_ca is empty, but $aws_region is in the $aws_partition partition: the playbooks need" >&2
      echo "it (generate_ignition puts it into additionalTrustBundle, 04 takes it as" >&2
      echo "RegionCertificateAuthority; see cloudformation/c2s/README.md \"Order\" step 0). Set" >&2
      echo "region_ca in the vars file." >&2
      exit 2
    fi
    if [ -n "${AWS_CA_BUNDLE:-}" ] && [ -f "$AWS_CA_BUNDLE" ] && [ -r "$AWS_CA_BUNDLE" ]; then
      echo "AWS_CA_BUNDLE: $AWS_CA_BUNDLE"
    elif [ -n "${AWS_CA_BUNDLE:-}" ]; then
      if $yes; then
        echo "AWS_CA_BUNDLE is set but not a readable file: the aws CLI, boto3 and openshift-install" >&2
        echo "need it to trust the $aws_partition endpoints (export it to the region CA PEM file)." >&2
        exit 2
      fi
      echo "WARN dry run: AWS_CA_BUNDLE is set but not a readable file (a real run would exit 2)"
    elif $yes; then
      echo "AWS_CA_BUNDLE is unset: the aws CLI, boto3 and openshift-install need it to trust the" >&2
      echo "$aws_partition endpoints (export it to the region CA PEM file; README \"ISO region notes\")." >&2
      exit 2
    else
      echo "WARN dry run: AWS_CA_BUNDLE is unset (export it to the region CA PEM file for a real run)"
    fi
    ;;
esac

# ---------------------------------------------------------------- helpers
fails=0
stage_fails=0
cur_log=""
csr_pid=""
priv_zone=""
pub_zone=""
zone_created=false
bucket_created=false
teardown_done=false
stopped_at=""
failed_at=""
created_stacks=()

dry() { # print what would run without calling anything
  printf 'DRY RUN:'; printf ' %q' "$@"; echo
}

redact_stream() { # filter credentials out of command output before it reaches a log or the screen
  sed -E \
    -e '/[Pp]assword/d' \
    -e ':account' \
    -e 's/(^|[^[:digit:]])[[:digit:]]{12}([^[:digit:]]|$)/\1<acct>\2/' \
    -e 't account' \
    -e 's/(pullSecret|[Aa]uths|aws_secret_access_key|aws_access_key_id|AWS_SECRET_ACCESS_KEY|AWS_ACCESS_KEY_ID|AWS_SESSION_TOKEN|secretAccessKey|sessionToken|session_token)([[:space:]]*["'"'"']?[:=]["'"'"']?[[:space:]]*).*/\1\2<REDACTED>/' \
    -e 's/(A[K]IA|A[S]IA|A[S]UC|A[B]CA)[0-9A-Z]{12,}/<REDACTED-AWS-KEY>/g'
}

run() { # run <cmd...>: print (dry run) or execute, redacting what goes into the stage log
  if ! $yes; then dry "$@"; return 0; fi
  if [ -n "$cur_log" ]; then
    "$@" 2>&1 | redact_stream | tee -a "$cur_log"
  else
    "$@" 2>&1 | redact_stream
  fi
}

run_in() { # run_in <dir> <cmd...>: like run, from a directory (playbooks/, so ansible.cfg applies)
  local dir=$1
  shift
  if ! $yes; then printf 'DRY RUN: (cd %q &&' "$dir"; printf ' %q' "$@"; echo ')'; return 0; fi
  if [ -n "$cur_log" ]; then
    ( cd "$dir" && "$@" ) 2>&1 | redact_stream | tee -a "$cur_log"
  else
    ( cd "$dir" && "$@" ) 2>&1 | redact_stream
  fi
}

check() { # check <description> <expected> <actual>
  if [ "$2" = "$3" ]; then echo "PASS $1"
  else echo "FAIL $1: expected '$2', got '$3'"; stage_fails=$((stage_fails + 1)); fi
}

out() { # out <stack> <output key>: a stack output value, or a placeholder on a dry run
  if ! $yes; then echo "<$1.$2>"; return 0; fi
  aws cloudformation describe-stacks --stack-name "$1" \
    --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue | [0]" --output text
}

preflight() { # ansible cloudformation_preflight.yaml (writes <cf_params_dir>/<stack>.json)
  run_in "$playbooks" ansible-playbook cloudformation_preflight.yaml -i "$inventory" -e @"$vars_file"
}

cfn_create() { # cfn_create <stack> <template>
  local stack=$1 tpl=$2
  run aws cloudformation create-stack --stack-name "$stack" \
    --template-body "file://$c2s/$tpl" \
    --parameters "file://$cf_params_dir/$(basename "$stack").json" \
    --capabilities CAPABILITY_NAMED_IAM || return 1
  run aws cloudformation wait stack-create-complete --stack-name "$stack" || return 1
  $yes && created_stacks+=("$stack")
  echo "created: $stack"
}

cfn_create_iam() { # the IAM roles have one parameter and no preflight parameter file
  run aws cloudformation deploy --stack-name "$infrastructure_id-iam" \
    --template-file "$c2s/iam_roles.yaml" --capabilities CAPABILITY_NAMED_IAM \
    --no-fail-on-empty-changeset --parameter-overrides "IgnitionBucketName=$bucket" || return 1
  $yes && created_stacks+=("$infrastructure_id-iam")
  echo "created: $infrastructure_id-iam"
}

cfn_delete() { # cfn_delete <stack>: delete and wait, skipping stacks that are already gone
  local stack=$1
  if $yes && ! aws cloudformation describe-stacks --stack-name "$stack" >/dev/null 2>&1; then
    echo "gone: $stack"
    return 0
  fi
  run aws cloudformation delete-stack --stack-name "$stack" || return 1
  run aws cloudformation wait stack-delete-complete --stack-name "$stack" || {
    echo "WARN: delete $stack failed"; return 1; }
  echo "deleted: $stack"
}

alias_record() { # alias_record <zone-id> <record-name> <lb-zone-id> <lb-dns>
  local zone=$1 name=$2 zid=$3 dns=$4 batch
  batch=$(printf '{"Changes":[{"Action":"UPSERT","ResourceRecordSet":{"Name":"%s","Type":"A","AliasTarget":{"HostedZoneId":"%s","DNSName":"%s","EvaluateTargetHealth":false}}}]}' \
    "$name" "$zid" "$dns")
  run aws route53 change-resource-record-sets --hosted-zone-id "$zone" --change-batch "$batch" || return 1
  echo "record: $2 -> alias $dns (zone $zone)"
}

apps_record() { # apps_record <zone-id> <lb-zone-id> <lb-dns>: *.apps, unless the operator wrote it
  # A 2026-12-09 run showed the ingress operator creates *.apps itself when the private zone carries
  # the installer's tags (stage_dns sets them) or aws_private_zone_id/aws_public_zone_id name the
  # zone, so the script's record is redundant there. Look the record up first: keep when it exists
  # and ingress_dns_management_policy is Managed, write otherwise (record missing, or Unmanaged —
  # ISO-F, where the operator's Route 53 calls fail and it never writes; the defaults file's
  # ingress_dns_management_policy). jq like purge_records, not a JMESPath filter: Route 53 returns a
  # wildcard name as "\052.apps...", not "*.apps...". apps-records-offline.sh extracts these two jq
  # programs from here and tests them against sample Route 53 output.
  local zone=$1 zid=$2 dns=$3 names sets n_found
  if ! $yes; then
    dry aws route53 list-resource-record-sets --hosted-zone-id "$zone" --query ResourceRecordSets \
      --output json
    printf "  rule: a '*.apps.%s.' record exists (Route 53 spells the wildcard '\\\\052.apps.%s.') and\n" "$dom" "$dom"
    echo "  ingress_dns_management_policy is Managed (here: $ingress_dns_management_policy)"
    echo "    -> kept: *.apps in zone $zone (managed by the ingress operator), nothing written"
    echo "  record missing, or the policy Unmanaged ->"
    dry aws route53 change-resource-record-sets --hosted-zone-id "$zone" \
      --change-batch "<*.apps alias UPSERT to the router NLB>"
    return 0
  fi
  names=$(jq -nc --arg d "$dom." '["*.apps.\($d)", "\\052.apps.\($d)"]')
  sets=$(aws route53 list-resource-record-sets --hosted-zone-id "$zone" --query ResourceRecordSets \
    --output json) || { echo "WARN: could not list the records in zone $zone"; return 1; }
  # A count, not the matched list: an empty list "[]" is still a non-empty string.
  n_found=$(jq --argjson n "$names" '[.[] | select(.Name as $x | $n | index($x))] | length' <<<"$sets")
  if [ "${n_found:-0}" -gt 0 ] && [ "$ingress_dns_management_policy" = Managed ]; then
    echo "kept: *.apps in zone $zone (managed by the ingress operator)"
    return 0
  fi
  alias_record "$zone" "*.apps.$dom" "$zid" "$dns" || return 1
}

purge_records() { # purge_records <zone-id> <apps yes|no>: delete the records this script makes
  # Filtered with jq, not JMESPath: Route 53 returns a wildcard name as "\052.apps...", not "*.apps...".
  local z=$1 apps=$2 names
  names=$(jq -nc --arg d "$dom." --arg apps "$apps" \
    '["api.\($d)", "api-int.\($d)"] + (if $apps == "yes" then ["*.apps.\($d)", "\\052.apps.\($d)"] else [] end)')
  if ! $yes; then
    dry aws route53 list-resource-record-sets --hosted-zone-id "$z" --query ResourceRecordSets --output json
    echo "  (records named one of $names)"
    dry aws route53 change-resource-record-sets --hosted-zone-id "$z" \
      --change-batch '{"Changes":[{"Action":"DELETE","ResourceRecordSet":"<each record matched above>"}]}'
    return 0
  fi
  aws route53 get-hosted-zone --id "$z" >/dev/null 2>&1 || { echo "gone: zone $z"; return 0; }
  local sets batch rc=0
  sets=$(aws route53 list-resource-record-sets --hosted-zone-id "$z" --query ResourceRecordSets \
    --output json) || { echo "WARN: could not list the records in zone $z"; return 1; }
  while read -r batch; do
    [ -n "$batch" ] || continue
    run aws route53 change-resource-record-sets --hosted-zone-id "$z" --change-batch "$batch" \
      || { echo "WARN: could not delete a record in zone $z"; rc=1; }
  done < <(jq -c --argjson n "$names" \
      '.[] | select(.Name as $x | $n | index($x)) | {Changes:[{Action:"DELETE",ResourceRecordSet:.}]}' \
      <<<"$sets")
  return "$rc"
}

worker_stacks() { # worker_stacks: the worker stack names, from the preflight's parameter files
  local names=() f i
  if $yes; then
    for f in "$cf_params_dir/$infrastructure_id-worker-"*.json; do
      [ -e "$f" ] && names+=("$(basename "$f" .json)")
    done
  fi
  if [ "${#names[@]}" -eq 0 ]; then
    for ((i = 0; i < worker_count; i++)); do names+=("$infrastructure_id-worker-$i"); done
  fi
  printf '%s\n' "${names[@]}"
}

kill_csr_loop() {
  if [ -n "$csr_pid" ]; then
    kill "$csr_pid" 2>/dev/null || true
    wait "$csr_pid" 2>/dev/null || true
    csr_pid=""
  fi
}

find_zones() { # find_zones [required]: restore IDs for resumed stages and teardown-only runs
  local required=${1:-false} found
  if [ -z "$priv_zone" ]; then
    if [ -n "$aws_private_zone_id" ]; then
      priv_zone=${aws_private_zone_id#/hostedzone/}
    elif ! $yes; then
      priv_zone="<private-zone-id>"
      dry aws route53 list-hosted-zones-by-name --dns-name "$dom." \
        --query "HostedZones[?Name=='$dom.' && Config.PrivateZone && Config.Comment=='c2s-install-test $infrastructure_id'].Id | [0]" \
        --output text
    else
      found=$(aws route53 list-hosted-zones-by-name --dns-name "$dom." \
        --query "HostedZones[?Name=='$dom.' && Config.PrivateZone && Config.Comment=='c2s-install-test $infrastructure_id'].Id | [0]" \
        --output text 2>/dev/null) || found=""
      priv_zone=${found#/hostedzone/}
      [ "$priv_zone" = None ] && priv_zone=""
      [ -n "$priv_zone" ] && zone_created=true
    fi
  fi
  if [ "$publish" = external ] && [ -z "$pub_zone" ]; then
    if [ -n "$aws_public_zone_id" ]; then
      pub_zone=${aws_public_zone_id#/hostedzone/}
    elif ! $yes; then
      pub_zone="<public-zone-id>"
      dry aws route53 list-hosted-zones-by-name --dns-name "$ocp_base_domain." \
        --query "HostedZones[?Config.PrivateZone==\`false\` && Name=='$ocp_base_domain.'].Id | [0]" \
        --output text
    else
      found=$(aws route53 list-hosted-zones-by-name --dns-name "$ocp_base_domain." \
        --query "HostedZones[?Config.PrivateZone==\`false\` && Name=='$ocp_base_domain.'].Id | [0]" \
        --output text 2>/dev/null) || found=""
      pub_zone=${found#/hostedzone/}
      [ "$pub_zone" = None ] && pub_zone=""
    fi
  fi
  if $required && [ -z "$priv_zone" ]; then
    echo "FAIL private hosted zone for $dom was not found; run the dns stage or set aws_private_zone_id" >&2
    return 1
  fi
  if $required && [ "$publish" = external ] && [ -z "$pub_zone" ]; then
    echo "FAIL public hosted zone for $ocp_base_domain was not found; set aws_public_zone_id" >&2
    return 1
  fi
}

ssh_key_is_in_mirror() { # only generated keys under mirror_base belong to this teardown
  local mirror_path key_path
  [ -n "$ssh_key_file" ] || return 1
  mirror_path=$(realpath -m -- "$mirror_base") || return 1
  key_path=$(realpath -m -- "$ssh_key_file") || return 1
  case $key_path in "$mirror_path"/*) return 0 ;; *) return 1 ;; esac
}

# ---------------------------------------------------------------- stages
stage_iam() {
  cfn_create_iam || return 1
}

stage_bucket() {
  if $yes; then
    if aws s3api head-bucket --bucket "$bucket" >/dev/null 2>&1; then
      echo "bucket exists: $bucket"
    elif [ "$aws_region" = us-east-1 ]; then
      run aws s3api create-bucket --bucket "$bucket" || return 1
      bucket_created=true
    else
      run aws s3api create-bucket --bucket "$bucket" \
        --create-bucket-configuration "LocationConstraint=$aws_region" || return 1
      bucket_created=true
    fi
  elif [ "$aws_region" = us-east-1 ]; then
    run aws s3api create-bucket --bucket "$bucket"
  else
    run aws s3api create-bucket --bucket "$bucket" \
      --create-bucket-configuration "LocationConstraint=$aws_region"
  fi
  run aws s3api put-public-access-block --bucket "$bucket" \
    --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true \
    || return 1
}

vpc_ref() { # the cluster's VPC ID: vpc_id with cf_existing_vpc, else the 01 stack's output
  if $existing_vpc; then echo "$vpc_id"; else out "$infrastructure_id-vpc" VpcId; fi
}

stage_vpc() {
  preflight || return 1
  if $existing_vpc; then
    # The preflight has checked vpc_id, the subnets and vpc_cidr and written no 01 file.
    echo "existing VPC $vpc_id (cf_existing_vpc): no $infrastructure_id-vpc stack"
    if $yes && [ -e "$cf_params_dir/$infrastructure_id-vpc.json" ]; then
      echo "FAIL the preflight wrote $infrastructure_id-vpc.json although cf_existing_vpc is true"; return 1
    fi
    return 0
  fi
  cfn_create "$infrastructure_id-vpc" 01_vpc.yaml
}

stage_infra_security() {
  preflight || return 1
  cfn_create "$infrastructure_id-infra" 02_cluster_infra.yaml || return 1
  if $existing_sgs; then
    # A30: the master/worker security groups already exist (cf_existing_security_groups); 04-06
    # take their IDs from the variables, so there is no 03 stack and nothing to delete later.
    echo "existing security groups $master_sg_id, $worker_sg_id (cf_existing_security_groups): no $infrastructure_id-security stack"
    return 0
  fi
  # 03's parameter file is only written once 02 exists (the NLB security group outputs), so run
  # the preflight again between the two stacks.
  preflight || return 1
  cfn_create "$infrastructure_id-security" 03_cluster_security.yaml
}

stage_dns() {
  local int_dns int_zid ext_dns ext_zid
  # Private zone: use aws_private_zone_id when given, else create one in the VPC, tagged the way
  # the installer expects to find it (dns.sh: Name=<infra>-int, kubernetes.io/cluster/<infra>=owned).
  if [ -n "$aws_private_zone_id" ]; then
    priv_zone=${aws_private_zone_id#/hostedzone/}
    echo "private zone: $priv_zone (aws_private_zone_id)"
  elif $yes; then
    priv_zone=$(aws route53 create-hosted-zone --name "$dom" \
      --caller-reference "install-test-$(date +%s)" \
      --vpc "VPCRegion=$aws_region,VPCId=$(vpc_ref)" \
      --hosted-zone-config "Comment=c2s-install-test $infrastructure_id" \
      --query HostedZone.Id --output text | sed 's|/hostedzone/||') || return 1
    zone_created=true
    run aws route53 change-tags-for-resource --resource-type hostedzone --resource-id "$priv_zone" \
      --add-tags "Key=Name,Value=$infrastructure_id-int" \
      "Key=kubernetes.io/cluster/$infrastructure_id,Value=owned" || return 1
  else
    priv_zone="<private-zone-id>"
    dry aws route53 create-hosted-zone --name "$dom" --caller-reference "install-test-<ts>" \
      --vpc "VPCRegion=$aws_region,VPCId=$(vpc_ref)" \
      --hosted-zone-config "Comment=c2s-install-test $infrastructure_id" \
      --query HostedZone.Id --output text
    dry aws route53 change-tags-for-resource --resource-type hostedzone --resource-id "$priv_zone" \
      --add-tags "Key=Name,Value=$infrastructure_id-int" \
      "Key=kubernetes.io/cluster/$infrastructure_id,Value=owned"
  fi
  # Alias api-int and api to the internal NLB (02's outputs, dns.sh).
  int_dns=$(out "$infrastructure_id-infra" InternalApiLoadBalancerDnsName)
  int_zid=$(out "$infrastructure_id-infra" InternalApiLoadBalancerHostedZoneId)
  alias_record "$priv_zone" "api-int.$dom" "$int_zid" "$int_dns" || return 1
  alias_record "$priv_zone" "api.$dom" "$int_zid" "$int_dns" || return 1
  # External: api in the public zone (aws_public_zone_id, or the zone serving ocp_base_domain)
  # to the external NLB.
  if [ "$publish" = external ]; then
    find_zones true || return 1
    [ -n "$aws_public_zone_id" ] && echo "public zone: $pub_zone (aws_public_zone_id)"
    ext_dns=$(out "$infrastructure_id-infra" ExternalApiLoadBalancerDnsName)
    ext_zid=$(out "$infrastructure_id-infra" ExternalApiLoadBalancerHostedZoneId)
    alias_record "$pub_zone" "api.$dom" "$ext_zid" "$ext_dns" || return 1
  fi
}

stage_ignition() {
  run_in "$playbooks" ansible-playbook generate_ignition.yaml -i "$inventory" -e @"$vars_file" || return 1
  $yes || return 0
  [ -f "$ign_dir/metadata.json" ] || { echo "FAIL $ign_dir/metadata.json does not exist"; return 1; }
  local meta_id
  meta_id=$(jq -r '.infraID // ""' "$ign_dir/metadata.json")
  check "metadata.json infraID == infrastructure_id" "$infrastructure_id" "$meta_id"
}

stage_nodes() {
  run aws s3 cp "$ign_dir/bootstrap.ign" "$cf_bootstrap_ignition_location" || return 1
  preflight || return 1
  # 04 and 05 are independent: create and wait for both in parallel.
  if $yes; then
    # Separate PID and result variables: a successful wait leaves the PID (non-zero) in place.
    local pb pm rb=0 rm_=0
    cfn_create "$infrastructure_id-bootstrap" 04_cluster_bootstrap.yaml & pb=$!
    cfn_create "$infrastructure_id-masters" 05_cluster_master_nodes.yaml & pm=$!
    wait "$pb" || rb=1
    wait "$pm" || rm_=1
    [ "$rb" = 0 ] && created_stacks+=("$infrastructure_id-bootstrap")
    [ "$rm_" = 0 ] && created_stacks+=("$infrastructure_id-masters")
    if [ "$rb" != 0 ] || [ "$rm_" != 0 ]; then
      echo "FAIL create $infrastructure_id-bootstrap and/or $infrastructure_id-masters"
      return 1
    fi
  else
    cfn_create "$infrastructure_id-bootstrap" 04_cluster_bootstrap.yaml || return 1
    cfn_create "$infrastructure_id-masters" 05_cluster_master_nodes.yaml || return 1
  fi
  run_in "$playbooks" ansible-playbook cloudformation_targets.yaml -i "$inventory" -e @"$vars_file" || return 1
  # One 06 stack per worker parameter file the preflight wrote (docs require at least two).
  local s
  while read -r s; do
    cfn_create "$s" 06_cluster_worker_node.yaml || return 1
  done < <(worker_stacks)
}

stage_bootstrap() {
  run timeout 60m "$openshift_install" wait-for bootstrap-complete --dir "$ign_dir" || return 1
  # Drop the bootstrap from the target groups, then delete its stack (README step 8).
  run_in "$playbooks" ansible-playbook cloudformation_targets.yaml -i "$inventory" \
    -e @"$vars_file" -e cf_targets_bootstrap_state=absent || return 1
  cfn_delete "$infrastructure_id-bootstrap"
}

stage_install() {
  find_zones true || return 1
  # Approve pending CSRs every 30 s in the background until install-complete; killed below and in
  # the cleanup trap. Its output goes to csrs.log through the same redaction.
  if $yes; then
    (
      # kill_csr_loop and the cleanup trap signal this subshell only; without the handler a
      # `sleep 30` in flight would outlive it (an orphan for up to 30 s). Kill the sleeper, exit.
      trap 'kill "${sleep_pid:-}" 2>/dev/null; exit' TERM INT
      while :; do
        oc get csr -o name 2>/dev/null | xargs -r oc adm certificate approve >>"$log_dir/csrs.log" 2>&1
        sleep 30 &
        sleep_pid=$!
        wait "$sleep_pid"
      done
    ) &
    csr_pid=$!
  else
    dry bash -c 'while :; do oc get csr -o name | xargs -r oc adm certificate approve; sleep 30; done  # background, killed after install-complete'
    dry env KUBECONFIG="$ign_dir/auth/kubeconfig" oc get csr
  fi
  # wait-for install-complete prints the kubeadmin password; the redactor drops password lines.
  run timeout 90m "$openshift_install" wait-for install-complete --dir "$ign_dir" || {
    kill_csr_loop; return 1; }
  kill_csr_loop
  # *.apps (README "Order" step 9, apps.sh): the router's load balancer only exists after
  # install-complete. Only the zones this script owns (aws_private_zone_id / aws_public_zone_id name
  # the caller's zones, where the ingress operator manages *.apps itself), and even there the
  # operator may have written the record already (a 2026-12-09 run): apps_record looks before writing.
  local router_dns router_zid
  if $yes; then
    router_dns=$(oc -n openshift-ingress get svc router-default \
      -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
    router_zid=$(aws elbv2 describe-load-balancers \
      --query "LoadBalancers[?DNSName=='$router_dns'].CanonicalHostedZoneId | [0]" --output text)
    if [ -z "$router_zid" ] || [ "$router_zid" = None ]; then # router on a classic ELB
      router_zid=$(aws elb describe-load-balancers \
        --query "LoadBalancerDescriptions[?DNSName=='$router_dns'].CanonicalHostedZoneNameID | [0]" \
        --output text)
    fi
    if [ -z "$router_dns" ] || [ -z "$router_zid" ] || [ "$router_zid" = None ]; then
      echo "FAIL router-default load balancer not found (dns '$router_dns')"; return 1
    fi
  else
    dry oc -n openshift-ingress get svc router-default -o jsonpath='{.status.loadBalancer.ingress[0].hostname}'
    router_dns="<router-nlb-dns>"
    router_zid="<router-nlb-zone-id>"
  fi
  if [ -z "$aws_private_zone_id" ]; then
    apps_record "$priv_zone" "$router_zid" "$router_dns" || return 1
  fi
  if [ "$publish" = external ] && [ -z "$aws_public_zone_id" ]; then
    apps_record "$pub_zone" "$router_zid" "$router_dns" || return 1
  fi
}

stage_verify() {
  run env KUBECONFIG="$ign_dir/auth/kubeconfig" oc get clusteroperators
  run env KUBECONFIG="$ign_dir/auth/kubeconfig" oc get nodes
  $yes || dry aws elbv2 describe-target-health --target-group-arn "<02-output-arn>" \
    --query 'TargetHealthDescriptions[].TargetHealth.State'
  $yes || return 0
  local bad m_ready w_ready k arn unhealthy
  bad=$(oc get clusteroperators -o json | jq '[.items[] | select(
    ([.status.conditions[]? | select(.type=="Available" and .status!="True")] | length > 0)
    or ([.status.conditions[]? | select(.type=="Progressing" and .status=="True")] | length > 0)
    or ([.status.conditions[]? | select(.type=="Degraded" and .status=="True")] | length > 0))]
    | length')
  check "all clusteroperators Available=True Progressing=False Degraded=False" 0 "$bad"
  m_ready=$(oc get nodes -l node-role.kubernetes.io/master --no-headers 2>/dev/null \
    | awk '$2=="Ready" {n++} END {print n+0}')
  check "master nodes Ready" "$master_count" "$m_ready"
  w_ready=$(oc get nodes -l node-role.kubernetes.io/worker --no-headers 2>/dev/null \
    | awk '$2=="Ready" {n++} END {print n+0}')
  check "worker nodes Ready" "$worker_count" "$w_ready"
  # Target groups from 02's outputs, every target healthy (tg.sh). The external API group only
  # exists with Publish=external.
  for k in InternalApiTargetGroupArn InternalServiceTargetGroupArn ExternalApiTargetGroupArn; do
    [ "$k" = ExternalApiTargetGroupArn ] && [ "$publish" != external ] && continue
    arn=$(out "$infrastructure_id-infra" "$k")
    # shellcheck disable=SC2016 # JMESPath literals, not shell
    unhealthy=$(aws elbv2 describe-target-health --target-group-arn "$arn" \
      --query 'length(TargetHealthDescriptions[?TargetHealth.State!=`healthy`])' --output text)
    check "target group $k healthy" 0 "$unhealthy"
  done
}

stage_teardown() {
  teardown_done=true
  # 1. The cluster's own resources (instances, load balancer registrations, ...).
  if $yes && [ ! -f "$ign_dir/metadata.json" ]; then
    echo "skip: destroy cluster (no $ign_dir/metadata.json: ignition never ran or was already removed)"
  else
    run timeout 40m "$openshift_install" destroy cluster --dir "$ign_dir" \
      || echo "WARN: destroy cluster failed; the leftover check below reports what is left"
  fi
  # 2. Stacks in reverse creation order (teardown.sh): workers, masters, security, infra, vpc, iam.
  local s
  while read -r s; do cfn_delete "$s" || echo "WARN: $s not deleted"; done < <(worker_stacks)
  # -bootstrap too: a run that fails or stops before the bootstrap stage still has it.
  for s in "$infrastructure_id-bootstrap" "$infrastructure_id-masters"; do
    cfn_delete "$s" || echo "WARN: $s not deleted"
  done
  # A30 (cf_existing_security_groups): no 03 stack was created, and the caller's security groups
  # ($master_sg_id / $worker_sg_id) are never deleted — nothing in this teardown deletes a group.
  if $existing_sgs; then
    echo "kept: existing security groups $master_sg_id, $worker_sg_id (cf_existing_security_groups)"
  else
    cfn_delete "$infrastructure_id-security" || echo "WARN: $infrastructure_id-security not deleted"
  fi
  cfn_delete "$infrastructure_id-infra" || echo "WARN: $infrastructure_id-infra not deleted"
  # An existing VPC (cf_existing_vpc) belongs to someone else: never delete it.
  if $existing_vpc; then
    echo "kept: existing VPC $vpc_id (cf_existing_vpc)"
  else
    cfn_delete "$infrastructure_id-vpc" || echo "WARN: $infrastructure_id-vpc not deleted"
  fi
  $do_iam && { cfn_delete "$infrastructure_id-iam" || echo "WARN: $infrastructure_id-iam not deleted"; }
  # 3. The ignition bucket.
  if $yes && ! aws s3api head-bucket --bucket "$bucket" >/dev/null 2>&1; then
    echo "gone: bucket $bucket"
  else
    run aws s3 rm --recursive --only-show-errors "s3://$bucket"
    run aws s3api delete-bucket --bucket "$bucket" || echo "WARN: bucket $bucket not deleted"
  fi
  # 4. DNS. A --teardown-only run has no zone IDs from the earlier run, so find them: the private
  #    zone this script creates carries the comment "c2s-install-test <infra>". Records first
  #    (Route 53 refuses to delete a zone that still has them), then the zone if this script made it.
  find_zones false
  ! $yes && [ -z "$aws_private_zone_id" ] && zone_created=true
  if [ -n "$priv_zone" ]; then
    purge_records "$priv_zone" "$([ -z "$aws_private_zone_id" ] && echo yes || echo no)"
    if $zone_created; then
      if ! $yes || aws route53 get-hosted-zone --id "$priv_zone" >/dev/null 2>&1; then
        run aws route53 delete-hosted-zone --id "$priv_zone" || echo "WARN: zone $priv_zone not deleted"
      else
        echo "gone: zone $priv_zone"
      fi
    fi
  fi
  if [ "$publish" = external ] && [ -n "$pub_zone" ]; then
    purge_records "$pub_zone" "$([ -z "$aws_public_zone_id" ] && echo yes || echo no)"
  fi
  # 5. Remove every local secret generated for this cluster. A caller's SSH key outside
  #    mirror_base is never ours to delete.
  run rm -rf -- "$ign_dir"
  run rm -f -- "$mirror_base/$ocp_cluster_name-install-config.yaml"
  if ssh_key_is_in_mirror; then
    run rm -f -- "$ssh_key_file" "$ssh_key_file.pub"
  elif [ -n "$ssh_key_file" ]; then
    echo "kept: SSH key outside mirror_base: $ssh_key_file"
  fi
  # 6. Leftover check scoped to this infra ID (left.sh).
  leftover_checks
}

leftover_checks() {
  $yes || return 0
  local n present
  present=$([ -e "$mirror_base/$ocp_cluster_name-install-config.yaml" ] || \
    [ -L "$mirror_base/$ocp_cluster_name-install-config.yaml" ] && echo yes || echo no)
  check "no leftover saved install-config for $ocp_cluster_name" no "$present"
  if ssh_key_is_in_mirror; then
    present=$({ [ -e "$ssh_key_file" ] || [ -L "$ssh_key_file" ] || \
      [ -e "$ssh_key_file.pub" ] || [ -L "$ssh_key_file.pub" ]; } && echo yes || echo no)
    check "no leftover cluster SSH key pair under mirror_base" no "$present"
  fi
  n=$(aws cloudformation list-stacks --stack-status-filter CREATE_COMPLETE UPDATE_COMPLETE \
      DELETE_FAILED ROLLBACK_COMPLETE \
      --query "length(StackSummaries[?starts_with(StackName, \`$infrastructure_id\`)])" \
      --output text 2>/dev/null) || n="?"
  check "no leftover stacks named $infrastructure_id-*" 0 "$n"
  n=$(aws ec2 describe-instances \
      --filters "Name=tag-key,Values=kubernetes.io/cluster/$infrastructure_id" \
      "Name=instance-state-name,Values=pending,running,stopping,stopped" \
      --query 'length(Reservations[].Instances[])' --output text 2>/dev/null) || n="?"
  check "no leftover instances tagged kubernetes.io/cluster/$infrastructure_id" 0 "$n"
  n=$(aws elbv2 describe-load-balancers \
      --query "length(LoadBalancers[?starts_with(LoadBalancerName, \`$infrastructure_id\`)])" \
      --output text 2>/dev/null) || n="?"
  check "no leftover load balancers named $infrastructure_id-*" 0 "$n"
  n=$(aws s3api list-buckets --query "length(Buckets[?contains(Name, \`$bucket\`)])" \
      --output text 2>/dev/null) || n="?"
  check "no leftover ignition bucket $bucket" 0 "$n"
  if [ -z "$aws_private_zone_id" ]; then # a zone passed in is the caller's to keep
    n=$(aws route53 list-hosted-zones --query "length(HostedZones[?Name=='$dom.'])" \
        --output text 2>/dev/null) || n="?"
    check "no leftover hosted zone for $dom" 0 "$n"
  fi
  if [ "$publish" = external ] && [ -n "$pub_zone" ] && [ "$pub_zone" != "<public-zone-id>" ]; then
    n=$(aws route53 list-resource-record-sets --hosted-zone-id "$pub_zone" \
        --query "length(ResourceRecordSets[?contains(Name, \`$ocp_cluster_name\`)])" \
        --output text 2>/dev/null) || n="?"
    check "no leftover records for $ocp_cluster_name in the public zone" 0 "$n"
  fi
  if $do_iam; then
    n=$(aws iam list-roles --query "length(Roles[?starts_with(RoleName, \`openshift4\`)])" \
        --output text 2>/dev/null) || n="?"
    check "no leftover openshift4-* IAM roles" 0 "$n"
  fi
}

# ---------------------------------------------------------------- trap: teardown on exit
teardown_hint() { # the rerun that deletes what this run left: --yes (else a dry run), --iam if used
  echo "  $0 --vars $vars_file --inventory $inventory --teardown-only --yes$($do_iam && echo " --iam")"
}

stopped_print() {
  echo
  echo "stopped after stage: ${stopped_at:-<none>}"
  echo "left behind:"
  local s
  for s in ${created_stacks[@]+"${created_stacks[@]}"}; do echo "  stack $s"; done
  $zone_created && echo "  private zone ${priv_zone:-<unknown>}"
  $bucket_created && echo "  ignition bucket $bucket"
  [ -d "$ign_dir" ] && echo "  ignition dir $ign_dir (holds credentials)"
  echo "tear down with:"
  teardown_hint
}

# shellcheck disable=SC2329 # called by the EXIT/INT/TERM trap
cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  kill_csr_loop
  if ! $yes; then exit "$rc"; fi
  if $teardown_done || $keep; then
    $keep && [ -n "$failed_at" ] && stopped_at="$failed_at (failed)"
    if $keep && [ -n "$stopped_at" ]; then
      stopped_print
    elif $keep; then
      # A kept run leaves everything behind: say so (header "Skipped with --keep") and point at
      # the --teardown-only rerun that cleans it up.
      echo "teardown skipped (--keep): tear down later with:"
      teardown_hint
    fi
    echo "failures: $fails"
    exit "$fails"
  fi
  if [ -n "$stopped_at" ]; then
    stopped_print
    echo "failures: $fails"
    exit "$fails"
  fi
  echo "== stage teardown (trap)"
  stage_fails=0
  if ! stage_teardown; then
    stage_fails=$((stage_fails + 1))
    echo "FAIL teardown: step failed"
  fi
  if [ "$stage_fails" -gt 0 ]; then
    fails=$((fails + stage_fails))
    echo "FAIL stage teardown ($stage_fails failed check(s))"
  else
    echo "PASS stage teardown"
  fi
  echo "failures: $fails"
  exit "$fails"
}
trap cleanup EXIT INT TERM

# ---------------------------------------------------------------- driver
run_stages() {
  local s
  for s in "${stages[@]}"; do
    echo "== stage $s"
    cur_log="$log_dir/$s.log"
    : > "$cur_log" || cur_log=""
    stage_fails=0
    # stage functions use _ where stage names use - (infra-security -> stage_infra_security)
    if ! "stage_${s//-/_}"; then
      stage_fails=$((stage_fails + 1))
      echo "FAIL stage $s: step failed"
    fi
    if [ "$stage_fails" -gt 0 ]; then
      fails=$((fails + stage_fails))
      echo "FAIL stage $s: $stage_fails failed check(s)"
      # Not stopped_at: a failed --yes run tears down through the trap (nothing left running and
      # billing); use --keep to leave the resources for debugging.
      failed_at=$s
      return 1
    fi
    if $yes; then echo "PASS stage $s"; else echo "PASS stage $s (dry run)"; fi
  done
  # A --stop-after run ends with resources left behind (unless it stopped after teardown);
  # the trap then prints what is left instead of tearing it down.
  [ -n "$stop_after" ] && [ "$stop_after" != teardown ] && stopped_at=$stop_after
  return 0
}

run_stages || true
echo "failures: $fails"
exit "$fails"
