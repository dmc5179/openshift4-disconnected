#!/usr/bin/env bash
# Offline render of playbooks/roles/generate_ignition/templates/install-config.yaml.j2 for AWS: amiID
# comes from rhcos_ami_id, and serviceEndpoints are built per ISO partition from aws_region (none for
# commercial and GovCloud). Expected hostnames are the AWS SDK partition data (botocore endpoints.json:
# iam and route53 are global per partition). No AWS calls.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
role=$(cd "$here/../../../playbooks/roles/generate_ignition" && pwd)
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
fails=0
b64=$(printf 'x' | base64)
cat > "$d/p.yml" <<EOF
- hosts: localhost
  gather_facts: false
  vars_files: [$role/defaults/main.yml]
  tasks:
    - ansible.builtin.template: {src: $role/templates/install-config.yaml.j2, dest: "$d/out.yaml"}
EOF
# -e outranks the role defaults loaded with vars_files
cat > "$d/vars.yml" <<EOF
platform: aws
slurped_pull_secret_b64: {content: '$b64'}
slurped_key_b64: {content: '$b64'}
private_registry: false
ocp_base_domain: example.com
ocp_cluster_name: c
ocp_cluster_publish: Internal
cluster_network_cidr: 10.128.0.0/14
cluster_network_prefix: 23
service_network_cidr: 172.30.0.0/16
ocp_sdn: OVNKubernetes
master_count: 3
worker_count: 0
fips_enabled: false
rhcos_ami_id: ami-0123456789abcdef0
EOF
render() { # render <region> [extra -e json] -> endpoints as "name=url ..." (or "none")
  ANSIBLE_STDOUT_CALLBACK=default ansible-playbook -i localhost, -c local "$d/p.yml" -e @"$d/vars.yml" \
    -e aws_region="$1" ${2:+-e "$2"} > "$d/log" 2>&1 || { echo "RENDER-FAILED"; return; }
  yamllint -d "{extends: default, rules: {line-length: disable, document-start: disable, indentation: {indent-sequences: whatever}}}" "$d/out.yaml" > "$d/lint" || echo "LINT-FAILED"
  yq -o json '.platform.aws.serviceEndpoints // []' "$d/out.yaml" | jq -r 'if length == 0 then "none" else map("\(.name)=\(.url)") | join(" ") end'
}
check() { # check <description> <expected> <actual>
  if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1"; echo "  expected: $2"; echo "  got:      $3"; fails=$((fails + 1)); fi
}
iso() { # iso <region> <suffix> <iam host region>
  echo "ec2=https://ec2.$1.$2 s3=https://s3.$1.$2 elasticloadbalancing=https://elasticloadbalancing.$1.$2 iam=https://iam.$3.$2 route53=https://route53.$2"
}
check "us-iso-east-1 (aws-iso)" "$(iso us-iso-east-1 c2s.ic.gov us-iso-east-1)" "$(render us-iso-east-1)"
check "amiID from rhcos_ami_id" ami-0123456789abcdef0 "$(yq '.platform.aws.amiID' "$d/out.yaml")"
check "us-iso-west-1: IAM stays in us-iso-east-1" "$(iso us-iso-west-1 c2s.ic.gov us-iso-east-1)" "$(render us-iso-west-1)"
check "us-isob-east-1 (aws-iso-b)" "$(iso us-isob-east-1 sc2s.sgov.gov us-isob-east-1)" "$(render us-isob-east-1)"
check "us-isob-west-1" "$(iso us-isob-west-1 sc2s.sgov.gov us-isob-east-1)" "$(render us-isob-west-1)"
check "us-isof-east-1 (aws-iso-f): IAM in us-isof-south-1" "$(iso us-isof-east-1 csp.hci.ic.gov us-isof-south-1)" "$(render us-isof-east-1)"
check "us-isof-south-1" "$(iso us-isof-south-1 csp.hci.ic.gov us-isof-south-1)" "$(render us-isof-south-1)"
check "us-east-1: no serviceEndpoints" none "$(render us-east-1)"
check "us-gov-west-1: no serviceEndpoints" none "$(render us-gov-west-1)"
check "aws_service_endpoints overrides" "ec2=https://ec2.custom" \
  "$(render us-iso-east-1 '{"aws_service_endpoints":[{"name":"ec2","url":"https://ec2.custom"}]}')"
echo "failures: $fails"
exit "$fails"
