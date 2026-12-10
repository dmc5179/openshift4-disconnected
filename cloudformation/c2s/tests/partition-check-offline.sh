#!/usr/bin/env bash
# Offline test of static.sh's partition-neutral check filters: the comment filter and the
# aws_iso_partitions allowlist are extracted from static.sh itself, so a change there that drifts
# from what is tested here fails. The check must ignore comment-only lines (a comment that merely
# mentions amazonaws.com is prose, not a hard-coded partition) but still flag code lines whose
# trailing comment carries a suffix, and keep allowlisting the partition data map. No AWS calls.
#
#   cloudformation/c2s/tests/partition-check-offline.sh
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
script=$here/static.sh
fails=0

# The two grep filters from the partition-neutral section, verbatim from static.sh (each is a
# one-function block, extracted with its braces and eval'd here).
comment_fn=$(sed -n '/^partition_comment_filter() {/,/^}/p' "$script")
allow_fn=$(sed -n '/^partition_allowlist_filter() {/,/^}/p' "$script")
if [ -z "$comment_fn" ] || [ -z "$allow_fn" ]; then
  echo "FAIL: cannot extract the partition filters from static.sh (renamed or reformatted?)"
  exit 1
fi
# shellcheck disable=SC2317 # the functions are only reached through the evals below
eval "$comment_fn"
eval "$allow_fn"

check() { # check <what> <expected> <actual>
  if [ "$2" = "$3" ]; then echo "PASS $1"
  else echo "FAIL $1: expected '$2', got '$3'"; fails=$((fails + 1)); fi
}

# What the check runs every candidate line through: the comment filter, then the allowlist —
# exactly the playbooks pipeline (the allowlist pattern requires a playbooks/ path, so it never
# touches a template line).
filters() {
  partition_comment_filter | partition_allowlist_filter
}

# A template line carrying a literal arn:aws: is live code: flagged (survives the filters).
arn_line='c2s/vpc.yaml:12:  RoleArn: arn:aws:iam::123456789012:role/x'
got=$(printf '%s\n' "$arn_line" | filters)
check "template line with arn:aws: is flagged" "$arn_line" "$got"

# A playbook comment that mentions amazonaws.com is prose, not a hard-coded URL: not flagged.
got=$(printf '%s\n' 'playbooks/roles/provision_aws/tasks/main.yml:7:# see amazonaws.com for the endpoint format' | filters)
check "playbook comment line is not flagged" '' "$got"

# Same for an indented comment: optional whitespace, then '#'.
got=$(printf '%s\n' 'playbooks/roles/provision_aws/defaults/main.yml:9:  # amazonaws.com appears in the SDK data' | filters)
check "indented playbook comment line is not flagged" '' "$got"

# A code line whose trailing comment mentions a suffix is live code carrying the suffix: flagged.
url_line='c2s/vpc.yaml:31:  Url: x.amazonaws.com  # note'
got=$(printf '%s\n' "$url_line" | filters)
check "code line with trailing comment is flagged" "$url_line" "$got"

# The aws_iso_partitions map lines are the partition data itself (the suffix in the line is the
# data): allowlisted by exact file plus line shape, not flagged.
map_line='playbooks/roles/generate_ignition/defaults/main.yml:107:  us-isob-: {partition: aws-iso-b, suffix: sc2s.sgov.gov, global_region: us-isob-east-1}'
got=$(printf '%s\n' "$map_line" | filters)
check "aws_iso_partitions map line is not flagged" '' "$got"

[ "$fails" -eq 0 ] || { echo "$fails failure(s)"; exit 1; }
echo "partition-check-offline: all checks passed"
