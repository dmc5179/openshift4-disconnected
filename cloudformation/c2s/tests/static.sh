#!/usr/bin/env bash
# Static checks for the c2s templates and the Ansible pieces they depend on. Makes no AWS calls.
#
#   cloudformation/c2s/tests/static.sh
#
# cfn-lint runs against commercial, GovCloud and ISO region specs, so a resource type or property
# missing from an ISO region's spec shows up here, before any deployment.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
c2s=$(dirname "$here")
repo=$(cd "$c2s/../.." && pwd)
regions=(us-east-1 us-gov-west-1 us-iso-east-1 us-iso-west-1 us-isob-east-1 us-isob-west-1 us-isof-east-1 us-isof-south-1)
rc=0

echo "== cfn-lint (${regions[*]})"
cfn-lint --regions "${regions[@]}" -- "$c2s"/*.yaml || rc=1

echo "== yamllint (repo .yamllint)"
(cd "$repo" && yamllint cloudformation/c2s/*.yaml \
  playbooks/cloudformation_targets.yaml \
  playbooks/roles/provision_aws/tasks/cloudformation_targets.yml \
  playbooks/cloudformation_preflight.yaml \
  playbooks/roles/provision_aws/tasks/cloudformation_preflight.yml \
  playbooks/roles/provision_aws/tasks/cloudformation_params.yml \
  playbooks/roles/provision_aws/defaults/main.yml \
  playbooks/group_vars/all/infra/aws.yml.example) || rc=1

echo "== ansible-playbook --syntax-check"
for pb in cloudformation_targets.yaml cloudformation_preflight.yaml; do
  (cd "$repo/playbooks" && ANSIBLE_STDOUT_CALLBACK=default ansible-playbook -i localhost, --syntax-check "$pb") || rc=1
done

echo "== preflight and parameter files (offline, fake AWS answers)"
"$here/preflight-offline.sh" || rc=1
echo "== generate_ignition: install-config, IngressController, ISO-F cloud CA (offline)"
"$here/generate-ignition-offline.sh" || rc=1
echo "== generate_ignition: aws-creds stringData + infra-ID rewrite (offline)"
"$here/ignition-fixes-offline.sh" || rc=1
echo "== disconnected VPC simulator template and UserData (offline)"
"$here/simulator-offline.sh" || rc=1
echo "== generate_ignition never writes ~/.kube"
if rg -n '^[[:space:]]+(dest|path):[[:space:]].*(\.kube|\{\{[[:space:]]*kubeconfig([[:space:]|}]))' \
  "$repo/playbooks/roles/generate_ignition/tasks" --glob '*.yml' --glob '*.yaml'; then
  echo "FAIL: generate_ignition task writes .kube or kubeconfig" >&2
  rc=1
fi
echo "== every role defaults kubeconfig to the installer's auth/kubeconfig"
if rg -n '^kubeconfig:' "$repo/playbooks/roles" --glob '**/defaults/*.yml' | rg -v 'kubeconfig: "\{\{ ignition_configs \}\}/auth/kubeconfig"$'; then
  echo "FAIL: a role's kubeconfig default is not {{ ignition_configs }}/auth/kubeconfig" >&2
  rc=1
fi
echo "== install-test.sh *.apps existence check (offline)"
"$here/apps-records-offline.sh" || rc=1
echo "== install-test.sh --keep and SIGINT cleanup (offline, stubbed aws/oc/openshift-install)"
"$here/keep-interrupt-offline.sh" || rc=1
echo "== install-test.sh dry-run matrix: publish/cf_existing_* combinations (offline, guard stubs)"
"$here/dryrun-matrix-offline.sh" || rc=1
echo "== install-test.sh resume zones, redaction and local-secret teardown (offline, stubbed aws/oc)"
"$here/resume-offline.sh" || rc=1
echo "== aws-check.sh env file parser (offline, fake values)"
"$here/aws-check-env-offline.sh" || rc=1
echo "== partition-neutral filters: comment lines and aws_iso_partitions allowlist (offline)"
"$here/partition-check-offline.sh" || rc=1
echo "== bastion.sh create/teardown with a stub aws (offline)"
"$here/bastion-offline.sh" || rc=1
echo "== iso-readonly-check.sh read-only-only calls and account-ID masking (offline, stubbed aws/python)"
"$here/iso-readonly-check-offline.sh" || rc=1

echo "== partition-neutral strings (no literal partitions or suffixes in live lines)"
# Scanned: the c2s templates plus the playbooks the CloudFormation path uses. A literal arn:aws: or
# partition suffix there would hard-code one partition. The filters are functions so
# partition-check-offline.sh runs this exact code.

# The literal partitions and service suffixes that must not appear on a live line.
PARTITION_RE='arn:aws(-[a-z-]+)?:|amazonaws\.com|c2s\.ic\.gov|sc2s\.sgov\.gov|csp\.hci\.ic\.gov'

# Comment-only lines are ignored: after the grep "file:line:" prefix, optional whitespace then
# '#'. A comment may mention amazonaws.com in prose; that is not a hard-coded partition. A code
# line with a trailing comment is not a comment line and still fails, because '#' is only ignored
# when it starts the content.
partition_comment_filter() {
  grep -vE ':[0-9]+:[[:space:]]*#'
}

# Allowed hits are listed exactly (file plus line shape), each with a reason: the
# aws_iso_partitions map entries in generate_ignition defaults are the partition data itself
# (region prefix -> partition, suffix, global region, from the AWS SDK partition data), not a
# hard-coded API URL. The template builds URLs from the map.
partition_allowlist_filter() {
  grep -vE 'playbooks/roles/generate_ignition/defaults/main\.yml:[0-9]+:  us-iso[bf]?-: \{partition: aws-iso'
}

partition_hits() {
  { grep -HnE "$PARTITION_RE" "$c2s"/*.yaml | partition_comment_filter
    (cd "$repo" && grep -rHnE "$PARTITION_RE" \
        playbooks/cloudformation_preflight.yaml \
        playbooks/cloudformation_targets.yaml \
        playbooks/generate_ignition.yaml \
        playbooks/roles/provision_aws \
        playbooks/roles/generate_ignition \
        --include='*.yml' --include='*.j2') \
      | partition_comment_filter | partition_allowlist_filter
  }
}

if partition_hits; then
  echo "literal partition or service suffix found (use \${AWS::Partition} / \${AWS::URLSuffix};"
  echo "playbooks: data-by-design exceptions are allowlisted per line above)"
  rc=1
fi

echo "== no SecurityGroups on load balancers (except the exact NLBSG-SPEC conditional form)"
# An NLB SecurityGroups line is allowed only in exactly the spec's conditional form:
#   IntApiElb:  SecurityGroups: !If [UseNlbSg, [!Ref IntApiSecurityGroup], !Ref AWS::NoValue]
#   ExtApiElb:  SecurityGroups: !If [UseExtNlbSg, [!Ref ExtApiSecurityGroup], !Ref AWS::NoValue]
# Anything else fails: a bare list, a different condition, or the conditional form on the wrong load
# balancer. With NlbSecurityGroups=no (the default) every NLB must still be created without security
# groups (access control is on the node SGs), so any unconditional SecurityGroups property is a bug.
if awk '
  /^  [A-Za-z0-9]+:$/ {name=$1; lb=0}
  /Type: AWS::ElasticLoadBalancingV2::LoadBalancer/ {lb=1}
  lb && /SecurityGroups:/ {
    ok=0
    if (name=="IntApiElb:" && /SecurityGroups: !If \[UseNlbSg,/) ok=1
    if (name=="ExtApiElb:" && /SecurityGroups: !If \[UseExtNlbSg,/) ok=1
    if (!ok) {print FILENAME": "FNR; f=1}
  }
  END{exit f}' "$c2s"/*.yaml; then
  :
else
  echo "an NLB has SecurityGroups outside the allowed conditional form (IntApiElb: !If [UseNlbSg, ...], ExtApiElb: !If [UseExtNlbSg, ...]); with NlbSecurityGroups=no (the default) NLBs must be SG-less (access control is on the node SGs)"
  rc=1
fi

exit "$rc"
