#!/usr/bin/env bash
# Offline checks of the install_aws.yaml path (bundle 8). AWS tasks (tag aws_api) are skipped; their
# answers are passed in with -e.
# - create_nodes.yml: the per-node plan (P12 subnets in turn, names, security groups; P11 instance
#   profile, gp3, IMDS; user data), the input assert (P14 two workers) and the instance count assert.
# - bootstrap_complete.yml (P13): runs with and without a bootstrap instance.
# - defaults: cf_* follow the shared aws_* values.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
roles=$(cd "$here/../../../playbooks/roles" && pwd)
d=${KEEP_DIR:-$(mktemp -d)}; [ -n "${KEEP_DIR:-}" ] || trap 'rm -rf "$d"' EXIT
fails=0
export ANSIBLE_ROLES_PATH="$roles" ANSIBLE_STDOUT_CALLBACK=default ANSIBLE_NOCOLOR=1
cat > "$d/p.yml" <<EOF
- hosts: localhost
  gather_facts: false
  tasks:
    - ansible.builtin.include_role: {name: provision_aws, tasks_from: "{{ tasks }}", public: true}
    - ansible.builtin.copy:
        dest: "$d/out.json"
        content: "{{ {'specs': aws_node_specs | default([]), 'cf_profiles': cf_instance_profiles,
                      'cf_volume': cf_root_volume_type, 'cf_tokens': cf_metadata_http_tokens,
                      'bootstrap_ids': ec2_bootstrap_ids | default([])} | to_json }}"
EOF
cat > "$d/vars.yml" <<EOF
ocp_cluster_name: c
ocp_base_domain: example.com
ocp_cluster_publish: Internal
aws_region: us-iso-east-1
aws_ssl_enabled: true
master_count: 3
worker_count: 2
ec2_key_name: k
vpc_id: vpc-1
rhcos_ami_id: ami-0123456789abcdef0
aws_ignition_url_base: 'http://10.0.255.100/c/ignition/'
ec2_volume_size_root: {bootstrap: 50, master: 60, worker: 70}
EOF
# aws_node_info: what ec2_instance_info returns (instances tagged OpenShiftRole)
fake() { # fake <bootstrap> <masters> <workers> -> json
  jq -nc --argjson b "$1" --argjson m "$2" --argjson w "$3" '{aws_node_info: {instances: (
    [range($b) | {instance_id: "i-b\(.)", tags: {OpenShiftRole: "bootstrap"}}]
    + [range($m) | {instance_id: "i-m\(.)", tags: {OpenShiftRole: "master"}}]
    + [range($w) | {instance_id: "i-w\(.)", tags: {OpenShiftRole: "worker"}}]
    + [{instance_id: "i-other", tags: {}}])}}'
}
run() { # run <tasks file> [-e json]... -> 0/1, output in $d/log and $d/out.json
  rm -f "$d/out.json"
  local t=$1; shift
  ansible-playbook -i localhost, -c local "$d/p.yml" --skip-tags aws_api -e @"$d/vars.yml" -e tasks="$t" "$@" > "$d/log" 2>&1
}
check() { # check <description> <expected> <actual>
  if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1"; echo "  expected: $2"; echo "  got:      $3"; fails=$((fails + 1)); fi
}
q() { jq -r "$1" "$d/out.json" 2>/dev/null; }

echo "== create_nodes.yml plan (P11, P12)"
run create_nodes -e '{"private_subnet_ids": ["subnet-a", "subnet-b", "subnet-c"]}' -e "$(fake 1 3 2)"
check "runs with 3 subnets" 0 $?
check "names" "c-bootstrap c-master-0 c-master-1 c-master-2 c-worker-0 c-worker-1" "$(q '[.specs[].name] | join(" ")')"
check "subnets in turn" "subnet-a subnet-a subnet-b subnet-c subnet-a subnet-b" "$(q '[.specs[].subnet] | join(" ")')"
check "node index tags" "0 0 1 2 0 1" "$(q '[.specs[].index] | join(" ")')"
check "security groups" "c-bootstrap,c-master|c-master|c-master|c-master|c-worker|c-worker" "$(q '[.specs[].groups | join(",")] | join("|")')"
check "instance profiles (default names)" "openshift4-bootstrap-profile openshift4-master-profile openshift4-worker-profile" \
  "$(q '[.specs[0], .specs[1], .specs[4] | .profile] | join(" ")')"
check "root volume sizes per role" "50 60 60 60 70 70" "$(q '[.specs[].volume_size] | join(" ")')"
check "instance types per role" "m5.xlarge m5.xlarge m5.2xlarge" "$(q '[.specs[0], .specs[1], .specs[4] | .instance_type] | join(" ")')"
check "user data: replace source, trailing / dropped" \
  "http://10.0.255.100/c/ignition/bootstrap.ign http://10.0.255.100/c/ignition/master.ign http://10.0.255.100/c/ignition/worker.ign" \
  "$(q '[.specs[0], .specs[1], .specs[4] | .user_data | fromjson | .ignition.config.replace.source] | join(" ")')"
check "user data: Ignition version 3.1.0, no CA list" "3.1.0 null" \
  "$(q '.specs[0].user_data | fromjson | "\(.ignition.version) \(.ignition.security)"')"
check "cf_* follow aws_* defaults" "openshift4-master-profile gp3 optional" "$(q '"\(.cf_profiles.master) \(.cf_volume) \(.cf_tokens)"')"
# the module arguments that aren't in the plan (P11)
nodes=$roles/provision_aws/tasks/create_nodes.yml
check "ec2_instance sets profile, volume type, IMDS" \
  'iam_instance_profile: "{{ item.profile }}"|http_tokens: "{{ aws_metadata_http_tokens }}"|http_put_response_hop_limit: 2|volume_type: "{{ aws_root_volume_type }}"' \
  "$(grep -oE 'iam_instance_profile: .*|volume_type: .*|http_tokens: .*|http_put_response_hop_limit: .*' "$nodes" | paste -sd'|')"

run create_nodes -e '{"aws_instance_profiles": {"bootstrap": "b", "master": "m", "worker": "w"}, "aws_root_volume_type": "gp2", "aws_metadata_http_tokens": "required", "subnet_id": "subnet-x"}' -e "$(fake 1 3 2)"
check "overrides apply to both paths; subnet_id fallback" "b m w | gp2 required | subnet-x" \
  "$(q '"\(.specs[0].profile) \(.specs[1].profile) \(.specs[4].profile) | \(.cf_volume) \(.cf_tokens) | \([.specs[].subnet] | unique | join(","))"')"

run create_nodes -e '{"private_subnet_ids": ["subnet-a", "subnet-b"], "master_count": 3, "worker_count": 3}' -e "$(fake 1 3 3)"
check "2 subnets: masters a b a, workers a b a" "subnet-a subnet-b subnet-a subnet-a subnet-b subnet-a" "$(q '[.specs[1:][].subnet] | join(" ")')"

echo "== create_nodes.yml asserts (P14 and counts)"
run create_nodes -e '{"subnet_id": "subnet-x", "worker_count": 0}' -e "$(fake 1 3 0)"
check "worker_count 0 fails" "2 yes" "$? $(grep -q 'worker_count of at least 2' "$d/log" && echo yes)"
run create_nodes -e '{"subnet_id": "subnet-x", "worker_count": 1}' -e "$(fake 1 3 1)"
check "worker_count 1 fails" 2 $?
run create_nodes -e '{"subnet_id": ""}' -e "$(fake 1 3 2)"
check "no subnets fails" 2 $?
run create_nodes -e '{"subnet_id": "subnet-x", "aws_metadata_http_tokens": "sometimes"}' -e "$(fake 1 3 2)"
check "bad IMDS setting fails" 2 $?
run create_nodes -e '{"subnet_id": "subnet-x"}' -e "$(fake 1 4 2)"
check "extra control plane instance fails the count check" "2 yes" "$? $(grep -q 'Found 1 bootstrap, 4 control plane' "$d/log" && echo yes)"

echo "== bootstrap_complete.yml (P13)"
run bootstrap_complete -e '{"aws_bootstrap_info": {"instances": [{"instance_id": "i-b0"}]}}'
check "one bootstrap: reported as removed, not terminated" "0 i-b0 yes" \
  "$? $(q '.bootstrap_ids | join(",")') $(grep -q 'Removed i-b0 from the target groups; the instance is still running' "$d/log" && echo yes)"
run bootstrap_complete -e '{"aws_bootstrap_info": {"instances": [{"instance_id": "i-b0"}]}, "aws_terminate_bootstrap": true}'
check "aws_terminate_bootstrap: reported as terminated" "0 yes" "$? $(grep -q 'terminated it' "$d/log" && echo yes)"
run bootstrap_complete -e '{"aws_bootstrap_info": {"instances": []}}'
check "no bootstrap left: nothing to do" "0 yes" "$? $(grep -q 'No bootstrap instance found for c' "$d/log" && echo yes)"
check "install_aws.yaml hook tagged never + bootstrap_complete" "never,bootstrap_complete" \
  "$(yq -o json '.[0].tasks[] | select(.import_role.tasks_from == "bootstrap_complete") | .tags' "$here/../../../playbooks/install_aws.yaml" | jq -r 'join(",")')"

echo "== P15: orphaned defaults and commented blocks gone"
check "no orphaned defaults" 0 "$(grep -cE '^(bootstrap_instance_type|ssh_key_name|subnet|security_group_ids|tag_specs|aws_openshift_hosts):|^#(ip_addr|--user-data)' "$roles/provision_aws/defaults/main.yml")"
check "no commented ingress blocks" 0 "$(grep -c '^#- name: Ingress' "$roles/provision_aws/tasks/load_balancer.yml")"
check "internal NLB on private_subnet_ids" 1 "$(grep -c "subnets: '{{ private_subnet_ids }}'" "$roles/provision_aws/tasks/load_balancer.yml")"

[ "$fails" -eq 0 ] && echo "install-aws-offline: all passed" || echo "install-aws-offline: $fails failed"
exit "$((fails > 0))"
