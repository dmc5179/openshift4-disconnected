#!/usr/bin/env bash
# Offline checks of the generate_ignition pieces the other suites do not cover. No AWS calls, no
# openshift-install, no cluster.
#
# - 99_cloud-creds-secret.yaml.j2: the aws-creds secret must render as stringData with the raw key
#   values (data: values must be base64, and raw keys there decode to garbage, which the cloud
#   credential operator reports as "insufficient"), with aws_session_token omitted when empty and
#   kept verbatim when set. Nothing in the render path may need kubectl/oc: the manifest is written
#   into ignition_configs/openshift/ for the installer to pick up, not applied by hand.
# - the infra-ID rewrite in tasks/main.yml ("Change random infrastructure name to configured name"
#   and the two leftover tasks after it): the with_fileglob list must cover manifests/*.yaml|yml,
#   openshift/*.yaml|yml, cluster-api/*.yaml, cluster-api/machines/*.yaml and .openshift* (the
#   installer writes both .yaml and .yml, and 4.16+ adds the Cluster API manifests), and the
#   leftover check must fail when a file outside those globs still carries the random ID.
#
#   cloudformation/c2s/tests/ignition-fixes-offline.sh
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
role=$(cd "$here/../../../playbooks/roles/generate_ignition" && pwd)
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
fails=0
check() { # check <description> <expected> <actual>
  if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1"; echo "  expected: $2"; echo "  got:      $3"; fails=$((fails + 1)); fi
}
lint() { yamllint -d "{extends: default, rules: {line-length: disable, document-start: disable, indentation: {indent-sequences: whatever}}}" "$1" > "$d/lint" 2>&1 || echo "LINT-FAILED"; }

echo "== aws-creds secret: stringData, verbatim values, optional session token"
cat > "$d/creds.yml" <<EOF
- hosts: localhost
  gather_facts: false
  tasks:
    - ansible.builtin.template: {src: $role/templates/99_cloud-creds-secret.yaml.j2, dest: "$d/creds.yaml"}
EOF
# kubectl/oc stubs earlier on PATH: any call leaves a line in the marker file and fails the play, so
# a successful render with an empty marker proves the template needs neither.
mkdir -p "$d/fakebin"
for c in kubectl oc; do
  cat > "$d/fakebin/$c" <<STUB
#!/bin/sh
printf '%s\n' "\$0 \$*" >> "$d/kubectl-oc-called"
exit 1
STUB
  chmod +x "$d/fakebin/$c"
done
creds() { # creds <session token> -> render $d/creds.yaml
  rm -f "$d/kubectl-oc-called"
  PATH="$d/fakebin:$PATH" ANSIBLE_STDOUT_CALLBACK=default ansible-playbook -i localhost, -c local "$d/creds.yml" \
    -e aws_access_key_id=AKIAFAKEFAKEFAKEFAKE -e aws_secret_access_key_id='fakesecret/with+chars' \
    -e aws_session_token="$1" > "$d/log" 2>&1
}
ok_nocall() { # ok_nocall <rc> -> ok-no-call when the render succeeded and no stub was called
  if [ "$1" -eq 0 ] && [ ! -e "$d/kubectl-oc-called" ]; then echo ok-no-call; else echo bad; fi
}
creds ''
rc=$?
check "renders with kubectl/oc stubbed out (no call, play ok)" "ok-no-call" "$(ok_nocall "$rc")"
check "uses stringData, not data" true "$(yq 'has("stringData") and (has("data") | not)' "$d/creds.yaml")"
check "aws_access_key_id verbatim" AKIAFAKEFAKEFAKEFAKE "$(yq '.stringData.aws_access_key_id' "$d/creds.yaml")"
check "aws_secret_access_key verbatim (/ and + preserved)" 'fakesecret/with+chars' "$(yq '.stringData.aws_secret_access_key' "$d/creds.yaml")"
check "aws_session_token absent when empty" null "$(yq '.stringData.aws_session_token' "$d/creds.yaml")"
lint "$d/creds.yaml"
check "valid YAML (yamllint relaxed), token empty" "" "$(cat "$d/lint")"
creds faketoken
rc=$?
check "renders with token set, kubectl/oc still not called" "ok-no-call" "$(ok_nocall "$rc")"
check "aws_session_token verbatim when set" faketoken "$(yq '.stringData.aws_session_token' "$d/creds.yaml")"
lint "$d/creds.yaml"
check "valid YAML (yamllint relaxed), token set" "" "$(cat "$d/lint")"

echo "== infra-ID rewrite: glob coverage and leftover check"
# Extracted from main.yml by name so the test follows future edits to those tasks. The length check
# below keeps a rename from silently turning this suite into a no-op.
yq '[.[] | select(.name == "Change random infrastructure name to configured name" or .name == "Find files that still contain the random infrastructure name" or .name == "Fail if any file still contains the random infrastructure name")]' \
  "$role/tasks/main.yml" > "$d/infra-tasks.yml"
check "the three infra-ID tasks still exist in tasks/main.yml" 3 "$(yq 'length' "$d/infra-tasks.yml")"
rand='rand-12345'
id=c2stest123
build_ign() { # build_ign <dir> [extra file with the random ID, outside the globs]
  local dir=$1
  rm -rf "$dir"
  mkdir -p "$dir/manifests" "$dir/openshift" "$dir/cluster-api/machines"
  for f in manifests/x.yaml manifests/y.yml openshift/z.yaml cluster-api/01_capi-cluster-0.yaml \
           "cluster-api/machines/10_machine_${rand}-master-0.yaml"; do
    printf 'kind: Something\ninfrastructureName: %s\n' "$rand" > "$dir/$f"
  done
  printf '{"infra_id":"%s"}' "$rand" > "$dir/.openshift_install_state.json"
  if [ -n "${2:-}" ]; then
    mkdir -p "$dir/$(dirname "$2")"
    printf 'cluster: %s\n' "$rand" > "$dir/$2"
  fi
}
cat > "$d/infra.yml" <<EOF
- hosts: localhost
  gather_facts: false
  tasks:
    - ansible.builtin.include_tasks: $d/infra-tasks.yml
EOF
run_infra() { # run_infra <ign dir> -> ansible-playbook exit code
  ANSIBLE_STDOUT_CALLBACK=default ansible-playbook -i localhost, -c local "$d/infra.yml" \
    -e ignition_configs="$1" -e random_infra_id="$rand" -e infrastructure_id="$id" > "$d/log" 2>&1
}
build_ign "$d/ign"
run_infra "$d/ign"
check "play succeeds when every file is covered by the globs" 0 "$?"
check "no random ID left in any file" "" "$(grep -r -- "$rand" "$d/ign" || true)"
check "every file (6) carries the configured ID" 6 "$(grep -rl -- "$id" "$d/ign" | wc -l)"
build_ign "$d/ign2" auth/kubeconfig
run_infra "$d/ign2"; rc=$?
check "play fails when a file outside the globs keeps the random ID" fail "$([ "$rc" -ne 0 ] && echo fail || echo ok)"
check "fails at the leftover task (Still contain $rand)" "Still contain $rand" \
  "$(grep -o "Still contain [a-z0-9-]*" "$d/log" | head -1)"

echo "failures: $fails"
exit "$fails"
