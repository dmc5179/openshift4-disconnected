#!/usr/bin/env bash
# Offline regression checks for resumed install zone discovery, log redaction and teardown of
# local secret-bearing files. All AWS, OpenShift and installer calls are stubbed.
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
script=$here/install-test.sh
fails=0

check() { # check <what> <expected> <actual>
  if [ "$2" = "$3" ]; then echo "PASS $1"
  else echo "FAIL $1: expected '$2', got '$3'"; fails=$((fails + 1)); fi
}

have() { # have <what> <file> <fixed string>
  if grep -qF -- "$3" "$2"; then echo "PASS $1"
  else echo "FAIL $1: '$3' not found in $2"; fails=$((fails + 1)); fi
}

absent() { # absent <what> <file> <fixed string>
  if grep -qF -- "$3" "$2"; then echo "FAIL $1: '$3' found in $2"; fails=$((fails + 1))
  else echo "PASS $1"; fi
}

tmp=$(mktemp -d /tmp/resume-offline.XXXXXX)
if [ -n "${RESUME_KEEP:-}" ]; then trap 'echo "scratch dir kept: $tmp"' EXIT
else trap 'rm -rf -- "$tmp"' EXIT; fi
bin=$tmp/bin
mkdir -p "$bin" "$tmp/params" "$tmp/mirror" "$tmp/outside"

# The zone mode controls only list-hosted-zones-by-name. All teardown inventory counts are zero;
# stack and bucket presence checks answer absent. Other calls succeed and are logged.
cat > "$bin/aws" <<'EOF'
#!/usr/bin/env bash
printf 'aws %s\n' "$*" >>"${RESUME_CALLS:?}"
case "$1 $2" in
  "route53 list-hosted-zones-by-name")
    if [ "${RESUME_ZONE_MODE:-found}" = missing ]; then echo None
    elif [[ $* == *"Config.PrivateZone"* && $* != *'PrivateZone==`false`'* ]]; then
      echo /hostedzone/ZRESUMEPRIVATE
    else
      echo /hostedzone/ZRESUMEPUBLIC
    fi ;;
  "route53 list-resource-record-sets") echo '[]' ;;
  "cloudformation describe-stacks"|"s3api head-bucket") exit 1 ;;
  "cloudformation list-stacks"|"ec2 describe-instances"|"s3api list-buckets"|"route53 list-hosted-zones") echo 0 ;;
  "elbv2 describe-load-balancers")
    if [[ $* == *'length('* ]]; then echo 0; else echo ZROUTER; fi ;;
esac
exit 0
EOF

cat > "$bin/oc" <<'EOF'
#!/usr/bin/env bash
printf 'oc %s\n' "$*" >>"${RESUME_CALLS:?}"
case "$*" in
  *"get svc router-default"*) echo router.resume.example ;;
esac
exit 0
EOF

cat > "$bin/openshift-install" <<'EOF'
#!/bin/sh
printf 'openshift-install %s\n' "$*" >>"${RESUME_CALLS:?}"
exit 0
EOF

cat > "$bin/ansible-playbook" <<'EOF'
#!/bin/sh
printf 'ansible-playbook %s\n' "$*" >>"${RESUME_CALLS:?}"
exit 0
EOF
chmod +x "$bin/aws" "$bin/oc" "$bin/openshift-install" "$bin/ansible-playbook"
export PATH="$bin:$PATH"
printf '[all]\nlocalhost ansible_connection=local\n' > "$tmp/inventory"

write_vars() { # write_vars <file> <publish> <mirror-base> <ssh-key>
  cat > "$1" <<EOF
infrastructure_id: resume01
aws_region: us-east-2
ocp_cluster_name: resume
ocp_base_domain: example.com
ocp_cluster_publish: $2
worker_count: 2
cf_params_dir: $tmp/params
cf_bootstrap_ignition_location: s3://resume01-ignition
mirror_base: $3
ssh_key_file: $4
openshift_install: $bin/openshift-install
EOF
}

echo "== resumed External install finds both zones"
write_vars "$tmp/install.yml" External "$tmp/mirror" "$tmp/mirror/resume_rsa"
: > "$tmp/install.calls"
RESUME_CALLS=$tmp/install.calls RESUME_ZONE_MODE=found timeout 60 bash "$script" \
  --vars "$tmp/install.yml" --inventory "$tmp/inventory" --log-dir "$tmp/log-install" \
  --yes --from install --stop-after install --keep >"$tmp/install.out" 2>&1
install_rc=$?
check "resumed install exits 0" 0 "$install_rc"
have "private apps lookup uses restored zone ID" "$tmp/install.calls" \
  "list-resource-record-sets --hosted-zone-id ZRESUMEPRIVATE"
have "private apps record uses restored zone ID" "$tmp/install.calls" \
  "change-resource-record-sets --hosted-zone-id ZRESUMEPRIVATE"
have "public apps lookup uses restored zone ID" "$tmp/install.calls" \
  "list-resource-record-sets --hosted-zone-id ZRESUMEPUBLIC"
have "public apps record uses restored zone ID" "$tmp/install.calls" \
  "change-resource-record-sets --hosted-zone-id ZRESUMEPUBLIC"
absent "no Route 53 call receives an empty zone ID" "$tmp/install.calls" "--hosted-zone-id  "

echo "== resumed install fails before writes when its zone is missing"
: > "$tmp/missing.calls"
RESUME_CALLS=$tmp/missing.calls RESUME_ZONE_MODE=missing timeout 60 bash "$script" \
  --vars "$tmp/install.yml" --inventory "$tmp/inventory" --log-dir "$tmp/log-missing" \
  --yes --from install --stop-after install --keep >"$tmp/missing.out" 2>&1
missing_rc=$?
check "missing zone run fails" yes "$([ "$missing_rc" -ne 0 ] && echo yes || echo no)"
have "missing zone error is clear" "$tmp/missing.out" \
  "FAIL private hosted zone for resume.example.com was not found"
absent "missing zone makes no record change" "$tmp/missing.calls" \
  "route53 change-resource-record-sets"

echo "== redact_stream masks account IDs without changing existing protections"
sed -n '/^redact_stream() {/,/^}/p' "$script" > "$tmp/redact-function.sh"
# shellcheck source=/dev/null
source "$tmp/redact-function.sh"
printf '%s\n' \
  'arn:aws:iam::123456789012:role/x' \
  'key AKIAIOSFODNN7EXAMPLE' \
  'kubeadmin password: secret' \
  'timestamp 20261212123456789' | redact_stream > "$tmp/redacted.out"
have "account ID is masked" "$tmp/redacted.out" "arn:aws:iam::<acct>:role/x"
have "AKIA key is still masked" "$tmp/redacted.out" "<REDACTED-AWS-KEY>"
absent "password line is dropped" "$tmp/redacted.out" "kubeadmin password"
have "long digit run is unchanged" "$tmp/redacted.out" "20261212123456789"

run_teardown() { # run_teardown <name> <mirror-base> <ssh-key>
  local name=$1 mirror=$2 key=$3
  write_vars "$tmp/$name.yml" Internal "$mirror" "$key"
  : > "$tmp/$name.calls"
  RESUME_CALLS=$tmp/$name.calls RESUME_ZONE_MODE=missing timeout 60 bash "$script" \
    --vars "$tmp/$name.yml" --inventory "$tmp/inventory" --log-dir "$tmp/log-$name" \
    --yes --teardown-only >"$tmp/$name.out" 2>&1
  TEARDOWN_RC=$?
}

echo "== teardown removes only local generated secrets under mirror_base"
touch "$tmp/mirror/resume-install-config.yaml" "$tmp/mirror/resume_rsa" \
  "$tmp/mirror/resume_rsa.pub"
run_teardown inside "$tmp/mirror" "$tmp/mirror/resume_rsa"
check "inside-key teardown exits 0" 0 "$TEARDOWN_RC"
check "saved install-config removed" no "$([ -e "$tmp/mirror/resume-install-config.yaml" ] && echo yes || echo no)"
check "inside private key removed" no "$([ -e "$tmp/mirror/resume_rsa" ] && echo yes || echo no)"
check "inside public key removed" no "$([ -e "$tmp/mirror/resume_rsa.pub" ] && echo yes || echo no)"
have "install-config leftover check passes" "$tmp/inside.out" \
  "PASS no leftover saved install-config for resume"
have "SSH pair leftover check passes" "$tmp/inside.out" \
  "PASS no leftover cluster SSH key pair under mirror_base"

touch "$tmp/mirror/resume-install-config.yaml" "$tmp/outside/resume_rsa" \
  "$tmp/outside/resume_rsa.pub"
run_teardown outside "$tmp/mirror" "$tmp/outside/resume_rsa"
check "outside-key teardown exits 0" 0 "$TEARDOWN_RC"
check "outside private key kept" yes "$([ -e "$tmp/outside/resume_rsa" ] && echo yes || echo no)"
check "outside public key kept" yes "$([ -e "$tmp/outside/resume_rsa.pub" ] && echo yes || echo no)"
have "outside key is reported kept" "$tmp/outside.out" "kept: SSH key outside mirror_base"

echo "== teardown dry run prints both eligible local removals"
RESUME_CALLS=$tmp/dry.calls bash "$script" --vars "$tmp/inside.yml" --inventory "$tmp/inventory" \
  --log-dir "$tmp/log-dry" --teardown-only >"$tmp/dry.out" 2>&1
check "teardown dry run exits 0" 0 "$?"
have "dry run prints saved install-config removal" "$tmp/dry.out" \
  "rm -f -- $tmp/mirror/resume-install-config.yaml"
have "dry run prints key-pair removal" "$tmp/dry.out" \
  "rm -f -- $tmp/mirror/resume_rsa $tmp/mirror/resume_rsa.pub"

echo "failures: $fails"
[ "$fails" -eq 0 ] || exit 1
echo "resume-offline: all checks passed"
