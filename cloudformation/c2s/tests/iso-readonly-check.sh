#!/usr/bin/env bash
# Read-only checks for an AWS secret/ISO partition (aws-iso, aws-iso-b, aws-iso-f), meant to be
# run by someone who HAS access to the partition, and built so the output is safe to send back:
# every AWS call is read-only (describe/list/get, or --version), credentials and account IDs are
# never printed (any 12-digit number is masked as <acct>), and no resource names are printed
# beyond what a check needs (counts and name forms, not role/zone/instance host names).
#
#   iso-readonly-check.sh --region <us-iso*-...> [--out <file>] [--only <id,...>]
#   iso-readonly-check.sh --help
#
# --region is required and must start us-iso-, us-isob- or us-isof- (us-east-1 and friends are
# refused). Everything else is derived from the prefix:
#   us-iso-*  -> partition aws-iso    suffix c2s.ic.gov     global region us-iso-east-1
#   us-isob-* -> partition aws-iso-b  suffix sc2s.sgov.gov  global region us-isob-east-1
#   us-isof-* -> partition aws-iso-f  suffix csp.hci.ic.gov global region us-isof-south-1
# Credentials come from the environment (or instance role); the script never prints them. When
# AWS_CA_BUNDLE is unset an INFO line says so (ISO endpoints present a partition CA; without the
# bundle the aws CLI may fail TLS before any check, see install-test.sh T47). The botocore checks
# (C2, C8) run with ${ISO_CHECK_PYTHON:-python3}. Parsed with jq, not --query, so every call is
# the plain operation name and the output is filtered locally.
#
# Checks (each has an ID, makes only read-only calls, prints what it found and a one-line
# meaning; a failing call is reported with the error's first line, masked, and never stops the
# rest — the run's exit status says whether anything failed):
#   C1  sts get-caller-identity — the ARN's partition only (arn:<partition>:), expected to be
#       the partition derived from --region
#   C2  aws --version, and botocore's partition for the region — expected to match the derived
#       partition (an older SDK puts us-isof-* in the commercial "aws" partition)
#   C3  ec2 describe-vpc-endpoint-services — which of com.amazonaws.<region>.{s3,ec2,
#       elasticloadbalancing,sts} are offered, and the distinct service-name prefixes seen (F4)
#   C4  iam list-roles (first 50) — how many trust policies name ec2.<suffix> vs
#       ec2.amazonaws.com (counts only, no role names) (F5)
#   C5  route53 list-hosted-zones — private zone count; in up to 3 private zones, how many alias
#       records point at an NLB (AliasTarget.HostedZoneId equals a CanonicalHostedZoneId from
#       elbv2 describe-load-balancers) (F6; counts only)
#   C6  which endpoint hosts answer: https://route53.<suffix> and https://route53.<region>.<suffix>
#       (list-hosted-zones via --endpoint-url) and https://iam.<global-region>.<suffix>
#       (get-account-summary via --endpoint-url) (P17)
#   C7  resourcegroupstaggingapi get-resources — reachable or not (install-test.sh's tag-based
#       zone lookup and openshift-install destroy depend on it, T49)
#   C8  cloudfront list-distributions — service present or not, plus botocore's
#       get_available_regions("cloudfront", partition_name=<partition>) (Q8)
#   C9  ec2 describe-instances — the distinct private DNS domain suffixes only (host names are
#       not printed): .<region>.compute.internal vs .ec2.internal, the installer's no_proxy
#       question
#   C10 elbv2 describe-load-balancers — network LBs with vs without SecurityGroups (ISO NLBs do
#       accept security groups; the templates gate them behind NlbSecurityGroups, T40-T42)
#
# --out <file> writes the same (masked) output to <file>. --only c1,c3 runs a subset. --help
# prints this text. Offline test: iso-readonly-check-offline.sh (a stub aws and a stub python;
# it asserts every call is read-only and that account IDs never reach the output). TESTING.md T53.
set -uo pipefail

usage() { sed -n '2,42p' "$0"; }

region=""
out_file=""
only=""

while [ $# -gt 0 ]; do
  case $1 in
    --region) region=$2; shift 2 ;;
    --out) out_file=$2; shift 2 ;;
    --only) only=$2; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown option $1 (see --help)" >&2; exit 2 ;;
  esac
done

[ -n "$region" ] || { echo "--region is required (see --help)" >&2; exit 2; }
[[ $region =~ ^us-iso[bf]?-[a-z]+-[0-9]+$ ]] || {
  echo "--region '$region' is not an ISO partition region (us-iso-*, us-isob-* or us-isof-*); refusing" >&2
  exit 2
}
case $region in
  us-isob-*) partition=aws-iso-b; suffix=sc2s.sgov.gov;    global_region=us-isob-east-1  ;;
  us-isof-*) partition=aws-iso-f; suffix=csp.hci.ic.gov;   global_region=us-isof-south-1 ;;
  us-iso-*)  partition=aws-iso;   suffix=c2s.ic.gov;       global_region=us-iso-east-1   ;;
esac

command -v aws >/dev/null || { echo "aws CLI not found on PATH" >&2; exit 2; }
command -v jq >/dev/null || { echo "jq not found on PATH" >&2; exit 2; }
py=${ISO_CHECK_PYTHON:-python3}

tmp=$(mktemp -d) || exit 2
trap 'rm -rf "$tmp"' EXIT

# Output hygiene: mask() replaces any 12-digit number (an account ID) with <acct>; say() routes
# EVERY printed line through it, so nothing unmasked reaches stdout or the --out file.
out=/dev/null
if [ -n "$out_file" ]; then
  : > "$out_file" || { echo "cannot write --out $out_file" >&2; exit 2; }
  out=$out_file
fi
mask() { sed -E 's/[0-9]{12}/<acct>/g'; }
say() { printf '%s\n' "$*" | mask | tee -a "$out"; }
ok() { pass=$((pass + 1)); say "PASS $*"; }
bad() { fail=$((fail + 1)); say "FAIL $*"; }
first_err() { grep -m1 . "$tmp/err" 2>/dev/null | mask; }
pass=0
fail=0

all_ids="c1 c2 c3 c4 c5 c6 c7 c8 c9 c10"
run_ids=$all_ids
if [ -n "$only" ]; then
  run_ids=""
  for id in ${only//,/ }; do
    case " $all_ids " in
      *" $id "*) run_ids+=" $id" ;;
      *) echo "--only: unknown check id '$id' (one of: $all_ids)" >&2; exit 2 ;;
    esac
  done
fi

export AWS_REGION=$region AWS_DEFAULT_REGION=$region AWS_PAGER=""
say "== iso-readonly-check region=$region partition=$partition suffix=$suffix global-region=$global_region $(date +%Y%m%d-%H%M%S)"
[ -n "${AWS_CA_BUNDLE:-}" ] || say "INFO AWS_CA_BUNDLE is unset: ISO endpoints present a partition CA; without the bundle the aws CLI may fail TLS before any check (T47)"

check_c1() { # caller identity: the ARN's partition only, never the account or user name
  local j arn part
  if ! j=$(aws sts get-caller-identity --output json 2>"$tmp/err"); then
    bad "C1 sts get-caller-identity failed: $(first_err)"; return
  fi
  arn=$(jq -r '.Arn // empty' <<<"$j")
  part=$(cut -d: -f2 <<<"$arn")
  say "INFO C1 caller ARN partition: arn:${part}: (account and user name withheld)"
  if [ "$part" = "$partition" ]; then
    ok "C1 credentials are in partition $partition"
  else
    bad "C1 credentials are in partition '${part:-none}', expected $partition (wrong partition's credentials for $region?)"
  fi
}

check_c2() { # aws --version, and botocore's partition for the region (old SDKs: botocore.utils)
  local v p
  if v=$(aws --version 2>&1); then
    say "INFO C2 aws CLI: $v"
  else
    bad "C2 aws --version failed: $(printf '%s' "$v" | head -1 | mask)"
  fi
  if ! command -v "$py" >/dev/null 2>&1; then
    bad "C2 python interpreter '$py' not found (set ISO_CHECK_PYTHON or install python3 with botocore)"; return
  fi
  if ! p=$("$py" -c 'import sys, botocore, botocore.session
region = sys.argv[1]
s = botocore.session.get_session()
try:
    part = s.get_partition_for_region(region)          # botocore with the ruleset resolver
except AttributeError:
    from botocore.utils import get_partition_for_region  # older botocore
    part = get_partition_for_region(region)
print(botocore.__version__)
print(part)' "$region" 2>&1); then
    bad "C2 botocore partition check failed: $(head -1 <<<"$p" | mask) (is botocore importable with $py?)"
    return
  fi
  say "INFO C2 botocore $(head -1 <<<"$p") says region $region is in partition '$(sed -n 2p <<<"$p")'"
  if [ "$(sed -n 2p <<<"$p")" = "$partition" ]; then
    ok "C2 SDK partition data on this host matches $partition"
  else
    bad "C2 SDK partition data on this host says '$(sed -n 2p <<<"$p")', expected $partition (SDK too old for this partition; upgrade botocore/the aws CLI)"
  fi
}

check_c3() { # VPC endpoint service names (F4): which com.amazonaws.<region>.<svc> exist
  local j svc name have="" missing_req="" missing_opt="" prefixes
  if ! j=$(aws ec2 describe-vpc-endpoint-services 2>"$tmp/err"); then
    bad "C3 describe-vpc-endpoint-services failed: $(first_err)"; return
  fi
  for svc in s3 ec2 elasticloadbalancing sts; do
    name="com.amazonaws.$region.$svc"
    if jq -e --arg n "$name" '.ServiceNames // [] | index($n)' <<<"$j" >/dev/null; then
      have+="$svc "
    elif [ "$svc" = sts ]; then
      missing_opt+="$svc "
    else
      missing_req+="$svc "
    fi
  done
  prefixes=$(jq -r '.ServiceNames // [] | map(split(".") | .[0:2] | join(".")) | unique | .[]' <<<"$j")
  say "INFO C3 endpoint services present (com.amazonaws.<region>.<service>): ${have:-none}"
  [ -z "$missing_opt" ] || say "INFO C3 optional endpoint service absent: ${missing_opt} (only needed with short-term credentials, T49)"
  if [ -n "$missing_req" ]; then
    bad "C3 endpoint service(s) absent: ${missing_req} (01's endpoints and the preflight need them)"
  else
    ok "C3 endpoint services s3, ec2, elasticloadbalancing are offered"
  fi
  say "INFO C3 distinct service-name prefixes seen: $(printf '%s' "$prefixes" | tr '\n' ' ')(the candidates above assume the com.amazonaws.<region>.<service> shape; other prefixes mean this partition orders the name differently)"
}

check_c4() { # IAM trust principal forms (F5): counts only, no role names
  local j n_iso n_com total
  if ! j=$(aws iam list-roles --max-items 50 2>"$tmp/err"); then
    bad "C4 iam list-roles failed: $(first_err)"; return
  fi
  total=$(jq '.Roles // [] | length' <<<"$j")
  n_iso=$(jq --arg p "ec2.$suffix" '[.Roles[]? | select((.AssumeRolePolicyDocument // {} | tostring) | contains($p))] | length' <<<"$j")
  n_com=$(jq --arg p "ec2.amazonaws.com" '[.Roles[]? | select((.AssumeRolePolicyDocument // {} | tostring) | contains($p))] | length' <<<"$j")
  n_iso=${n_iso:-0}
  n_com=${n_com:-0}
  say "INFO C4 trust policies naming ec2.$suffix: $n_iso; naming ec2.amazonaws.com: $n_com (first $total roles; role names not printed)"
  if [ "$n_iso" -eq 0 ] && [ "$n_com" -eq 0 ]; then
    bad "C4 no EC2 trust principal in the first $total roles (inconclusive: are there instance/service roles at all?)"
  elif [ "$n_iso" -eq 0 ]; then
    bad "C4 trust policies here name ec2.amazonaws.com, not ec2.$suffix (roles trusting the partition form would fail; F5)"
  else
    ok "C4 trust policies use the partition principal form ec2.$suffix"
  fi
}

check_c5() { # Route 53 private zones and alias-to-NLB records (F6): counts only
  local j zids=() nlb_zones="" z az scanned=0 n_priv alias_total=0 alias_nlb=0
  if ! j=$(aws route53 list-hosted-zones 2>"$tmp/err"); then
    bad "C5 route53 list-hosted-zones failed: $(first_err)"; return
  fi
  n_priv=$(jq '[.HostedZones[]? | select(.Config.PrivateZone)] | length' <<<"$j")
  mapfile -t zids < <(jq -r '.HostedZones[]? | select(.Config.PrivateZone) | .Id' <<<"$j")
  if j=$(aws elbv2 describe-load-balancers 2>"$tmp/err"); then
    while IFS= read -r az; do
      [ -n "$az" ] && nlb_zones+="$az"$'\n'
    done < <(jq -r '[.LoadBalancers[]? | .CanonicalHostedZoneId] | unique | .[]' <<<"$j")
  else
    say "INFO C5 elbv2 describe-load-balancers failed: $(first_err) (alias-to-NLB counts will all read 0)"
  fi
  for z in "${zids[@]:0:3}"; do
    scanned=$((scanned + 1))
    if j=$(aws route53 list-resource-record-sets --hosted-zone-id "$z" --max-items 100 2>"$tmp/err"); then
      while IFS= read -r az; do
        [ -n "$az" ] || continue
        alias_total=$((alias_total + 1))
        grep -qxF "$az" <<<"$nlb_zones" && alias_nlb=$((alias_nlb + 1))
      done < <(jq -r '.ResourceRecordSets[]? | select(.AliasTarget.HostedZoneId) | .AliasTarget.HostedZoneId' <<<"$j")
    else
      say "INFO C5 list-resource-record-sets failed for a private zone: $(first_err)"
    fi
  done
  say "INFO C5 private hosted zones: $n_priv; alias records in the first $scanned of them: $alias_total, pointing at an NLB: $alias_nlb (counts only, zone and record names not printed)"
  ok "C5 Route 53 private zone scan completed ($n_priv private zones, $alias_nlb alias-to-NLB records)"
}

check_c6() { # which endpoint host forms answer (P17)
  local r1 r2 r3
  if aws route53 list-hosted-zones --max-items 1 --endpoint-url "https://route53.$suffix" >/dev/null 2>"$tmp/err"; then
    r1="answered"
  else
    r1="no answer: $(first_err)"
  fi
  if aws route53 list-hosted-zones --max-items 1 --endpoint-url "https://route53.$region.$suffix" >/dev/null 2>"$tmp/err"; then
    r2="answered"
  else
    r2="no answer: $(first_err)"
  fi
  if aws iam get-account-summary --endpoint-url "https://iam.$global_region.$suffix" >/dev/null 2>"$tmp/err"; then
    r3="answered"
  else
    r3="no answer: $(first_err)"
  fi
  say "INFO C6 route53.$suffix: $r1"
  say "INFO C6 route53.$region.$suffix: $r2"
  say "INFO C6 iam.$global_region.$suffix: $r3"
  if [ "$r1" = answered ] || [ "$r2" = answered ]; then
    ok "C6 Route 53 answers (use the answering host form in serviceEndpoints and no_proxy)"
  else
    bad "C6 Route 53 unreachable at both host forms (P17)"
  fi
  [ "$r3" = answered ] || say "INFO C6 IAM regional endpoint didn't answer (IAM may still work through the default endpoint; T49: IAM is regional in the ISO partitions)"
}

check_c7() { # tagging API reachable or not (the tooling depends on it, T49)
  if aws resourcegroupstaggingapi get-resources --max-items 1 >/dev/null 2>"$tmp/err"; then
    ok "C7 tagging API (resourcegroupstaggingapi) reachable (install-test.sh's tag-based zone lookup and openshift-install destroy need it, T49)"
  else
    bad "C7 tagging API not reachable: $(first_err) (T49: tag-based zone lookup and destroy depend on it)"
  fi
}

check_c8() { # CloudFront present or not (Q8): informational either way
  local regs
  if aws cloudfront list-distributions --max-items 1 >/dev/null 2>"$tmp/err"; then
    say "INFO C8 cloudfront list-distributions answered: the service exists in this partition"
  else
    say "INFO C8 cloudfront list-distributions didn't answer: $(first_err) — treat CloudFront as not offered (or blocked) here"
  fi
  if regs=$("$py" -c 'import sys, botocore, botocore.session
s = botocore.session.get_session()
regs = s.get_available_regions("cloudfront", partition_name=sys.argv[1])
print("\n".join(regs) if regs else "(none)")' "$partition" 2>&1); then
    say "INFO C8 botocore regions for cloudfront in $partition: $(printf '%s' "$regs" | tr '\n' ' ')"
  else
    say "INFO C8 botocore region lookup failed: $(head -1 <<<"$regs" | mask)"
  fi
  ok "C8 CloudFront probe completed (informational: the tooling doesn't use CloudFront)"
}

check_c9() { # private DNS suffixes (no_proxy question): suffixes only, host names not printed
  local j suffixes used=""
  if ! j=$(aws ec2 describe-instances --max-items 20 2>"$tmp/err"); then
    bad "C9 ec2 describe-instances failed: $(first_err)"; return
  fi
  suffixes=$(jq -r '[.Reservations[]? | .Instances[]? | .PrivateDnsName // empty] | map(select(length > 0) | split(".")[1:] | join(".")) | map(select(length > 0)) | unique | .[]' <<<"$j")
  if [ -z "$suffixes" ]; then
    say "INFO C9 no instance private DNS names found (no running instances?)"
    ok "C9 private DNS scan completed (nothing to report)"
    return
  fi
  say "INFO C9 private DNS domain suffixes in use: $(printf '%s' "$suffixes" | tr '\n' ' ')(host names not printed)"
  grep -qxF "$region.compute.internal" <<<"$suffixes" && used+="$region.compute.internal "
  grep -qxF "ec2.internal" <<<"$suffixes" && used+="ec2.internal "
  say "INFO C9 expected forms seen: ${used:-none of .<region>.compute.internal / .ec2.internal}"
  ok "C9 private DNS suffix scan completed (put the suffix above in no_proxy for oc and openshift-install)"
}

check_c10() { # NLB security groups: ISO NLBs accept SecurityGroups (T40-T42)
  local j total with
  if ! j=$(aws elbv2 describe-load-balancers 2>"$tmp/err"); then
    bad "C10 elbv2 describe-load-balancers failed: $(first_err)"; return
  fi
  total=$(jq '[.LoadBalancers[]? | select(.Type == "network")] | length' <<<"$j")
  with=$(jq '[.LoadBalancers[]? | select(.Type == "network") | select((.SecurityGroups // []) | length > 0)] | length' <<<"$j")
  total=${total:-0}
  with=${with:-0}
  say "INFO C10 network load balancers: $total, with SecurityGroups: $with, without: $((total - with)) (counts only)"
  if [ "$with" -gt 0 ]; then
    ok "C10 confirms network LBs here accept SecurityGroups ($with of $total carry them)"
  else
    ok "C10 no SG-carrying NLB found ($total network LB(s), all SG-less; inconclusive for the NlbSecurityGroups flag)"
  fi
}

for id in $run_ids; do
  "check_$id"
done

say "== $pass passed, $fail failed"
exit "$((fail > 0))"
