#!/usr/bin/env bash
# Offline checks for install-test.sh's --keep flag and its SIGINT handling during the install
# stage (install-test.sh header lines: the background CSR-approval loop, kill_csr_loop, the
# EXIT/INT/TERM trap and "teardown ... Skipped with --keep"). Nothing real is called: aws, oc,
# openshift-install, ansible-playbook and sleep come first on PATH from a temp bin dir, log their
# argv to a per-run call log and return canned answers (02's outputs, an empty CSR list, healthy
# clusteroperators, nodes and target groups). While KIO_INSTALL_HOLD is set the stub holds
# `wait-for install-complete` open (that is when the interrupt lands); the sleep stub renames its
# process with `exec -a kio-sleep-<marker>` so the CSR loop's `sleep 30` child is visible to pgrep
# and an orphan cannot hide.
#
# The interrupt has the shape of a terminal Ctrl-C: every run starts in its own process group
# (set -m) and gets SIGINT on the whole group — script, CSR loop and sleeper. The inner
# `timeout 90m` puts itself and the installer in their own process group, which that signal does
# not reach (same as on a real terminal), so the held installer stub dies through the stopfile the
# test touches when it sends the SIGINT — what a real interrupt does to openshift-install — and
# the script's EXIT/INT/TERM trap fires when `wait-for install-complete` returns. Runs are
# bounded: a run still alive 60 s after the SIGINT is killed with kill -9 on its group and
# reported FAIL; the complete-run case is wrapped in `timeout` directly.
#
#   cloudformation/c2s/tests/keep-interrupt-offline.sh
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
script=$here/install-test.sh
fails=0

check() { # check <what> <expected> <actual>
  if [ "$2" = "$3" ]; then echo "PASS $1"
  else echo "FAIL $1: expected '$2', got '$3'"; fails=$((fails + 1)); fi
}

have() { # have <what> <file> <literal>
  if grep -qF -- "$3" "$2"; then echo "PASS $1"
  else echo "FAIL $1: '$3' not found in $2"; fails=$((fails + 1)); fi
}

absent() { # absent <what> <file> <literal>
  if grep -qF -- "$3" "$2"; then echo "FAIL $1: '$3' found in $2"; fails=$((fails + 1))
  else echo "PASS $1"; fi
}

tmp=$(mktemp -d /tmp/kio-ki-offline.XXXXXX)
# KIO_KEEP=1 keeps the scratch dir (and the run outputs in it) for debugging a failure.
if [ -n "${KIO_KEEP:-}" ]; then trap 'echo "scratch dir kept: $tmp"' EXIT
else trap 'rm -rf -- "$tmp"' EXIT; fi

# ---------------------------------------------------------------- stubs
bin=$tmp/bin
mkdir -p "$bin" "$tmp/params" "$tmp/mirror"

cat > "$bin/aws" <<'EOF'
# Canned AWS for the --from install stage range: stack outputs for verify, zero counts for the
# leftover check, an existing bucket, empty record sets. Everything else: rc 0, no output.
printf 'aws %s\n' "$*" >>"${KIO_CALLLOG:?}"
q=""
i=1
while [ "$i" -le $# ]; do
  if [ "${!i}" = "--query" ]; then j=$((i + 1)); q=${!j-}; fi
  i=$((i + 1))
done
case "$1 $2" in
  "cloudformation describe-stacks")
    [ -n "$q" ] || exit 0 # cfn_delete's presence check
    case "$q" in
      *InternalApiTargetGroupArn*) echo "arn:aws:elasticloadbalancing:us-east-2:123456789012:targetgroup/kit01-int/tg1" ;;
      *InternalServiceTargetGroupArn*) echo "arn:aws:elasticloadbalancing:us-east-2:123456789012:targetgroup/kit01-svc/tg2" ;;
    esac ;;
  "cloudformation list-stacks"|"ec2 describe-instances"|"s3api list-buckets") echo 0 ;;
  "elbv2 describe-load-balancers")
    case "$q" in
      *"length("*) echo 0 ;;
      *CanonicalHostedZoneId*) echo "ZKIT01ROUTER0" ;;
    esac ;;
  "elbv2 describe-target-health") case "$q" in *"length("*) echo 0 ;; esac ;;
  "route53 list-resource-record-sets") echo "[]" ;;
  "route53 list-hosted-zones"|"route53 list-hosted-zones-by-name") echo 0 ;;
esac
exit 0
EOF

cat > "$bin/oc" <<'EOF'
# Empty CSR list (nothing to approve), a router-default service, healthy operators and nodes.
printf 'oc %s\n' "$*" >>"${KIO_CALLLOG:?}"
case "$*" in
  "get csr -o name") ;;
  *"get svc router-default"*) echo "router-default-kit01.us-east-2.elb.amazonaws.com" ;;
  "get clusteroperators -o json") printf '{"items":[]}\n' ;;
  *"node-role.kubernetes.io/master"*) for i in 1 2 3; do printf 'ip-10-0-0-%s.us-east-2.compute.internal Ready master 20m v1.31.5\n' "$i"; done ;;
  *"node-role.kubernetes.io/worker"*) for i in 1 2; do printf 'ip-10-0-1-%s.us-east-2.compute.internal Ready worker 18m v1.31.5\n' "$i"; done ;;
esac
exit 0
EOF

cat > "$bin/openshift-install" <<'EOF'
# Hold install-complete open while KIO_INSTALL_HOLD is set, until the run is interrupted: the
# stopfile appears (the test touches it when it sends the SIGINT — the real installer dies from
# that interrupt) or the parent goes away. Else return immediately.
printf 'openshift-install %s\n' "$*" >>"${KIO_CALLLOG:?}"
case "$*" in
  "wait-for install-complete --dir"*)
    if [ -n "${KIO_INSTALL_HOLD:-}" ]; then
      while [ ! -e "${KIO_STOPFILE:-/nonexistent}" ] && kill -0 "$PPID" 2>/dev/null; do
        /usr/bin/sleep 0.5
      done
    fi
    echo "stub: install-complete" ;;
esac
exit 0
EOF

cat > "$bin/sleep" <<'EOF'
# The CSR loop's `sleep 30` child must be findable after the loop is killed: rename the process
# so its cmdline carries the run marker (an orphaned real `sleep 30` would be invisible to pgrep).
exec -a "kio-sleep-${KIO_MARKER:-none}" /usr/bin/sleep "$@"
EOF

cat > "$bin/ansible-playbook" <<'EOF'
# Not reached from --from install; here so a stray stage call cannot hit a real ansible.
printf 'ansible-playbook %s\n' "$*" >>"${KIO_CALLLOG:?}"
exit 0
EOF
chmod +x "$bin/aws" "$bin/oc" "$bin/openshift-install" "$bin/sleep" "$bin/ansible-playbook"
export PATH="$bin:$PATH"

# The vars: commercial us-east-2 (partition aws: no region_ca / AWS_CA_BUNDLE checks), Internal
# publish and a caller-owned private zone (the narrowest install stage: no *.apps writes), fake
# values everywhere, openshift_install pointing at the stub.
cat > "$tmp/vars.yml" <<EOF
infrastructure_id: kit01
aws_region: us-east-2
ocp_cluster_name: kit1
ocp_base_domain: example.com
ocp_cluster_publish: Internal
cf_params_dir: $tmp/params
cf_bootstrap_ignition_location: s3://kit01-ignition
mirror_base: $tmp/mirror
aws_private_zone_id: /hostedzone/ZKIT01PRIV0
openshift_install: $bin/openshift-install
EOF
printf '[all]\nlocalhost ansible_connection=local\n' > "$tmp/inventory"
printf '{"placeholder": true}\n' > "$tmp/params/kit01-worker-0.json"
cp "$tmp/params/kit01-worker-0.json" "$tmp/params/kit01-worker-1.json"

RUN_RC=""; run_pid=""; run_out=""

start_run() { # start_run <name> <extra install-test.sh args...>: run in its own process group
  # (set -m, so the group SIGINT below cannot reach this test), own call log, hold install-complete
  local name=$1; shift
  run_out=$tmp/$name.out
  set -m
  KIO_CALLLOG=$tmp/$name.calls KIO_MARKER=$tmp KIO_INSTALL_HOLD=1 KIO_STOPFILE=$tmp/stop-$name \
    bash "$script" --vars "$tmp/vars.yml" --inventory "$tmp/inventory" \
    --log-dir "$tmp/logs-$name" --yes --from install "$@" >"$run_out" 2>&1 &
  run_pid=$!
  set +m
}

wait_no_strays() { # wait_no_strays: poll until no process cmdline matches the run marker
  local w=0
  while [ "$w" -lt 20 ]; do
    pgrep -f "$tmp" >/dev/null 2>&1 || return 0
    /usr/bin/sleep 0.5
    w=$((w + 1))
  done
  pgrep -af "$tmp" >&2 || true
  return 1
}

interrupt_run() { # interrupt_run <name> <extra args...>: start the run, wait until the CSR loop
  # is inside its `sleep 30`, then interrupt like a terminal Ctrl-C: SIGINT to the run's process
  # group (script, CSR loop and its sleeper) while the stopfile makes the held installer die, as
  # it would from that interrupt. The trap then fires once `wait-for install-complete` returns.
  local name=$1 w=0
  shift
  start_run "$name" "$@"
  while [ "$w" -lt 20 ]; do
    pgrep -f "kio-sleep-$tmp" >/dev/null 2>&1 && break
    /usr/bin/sleep 0.5
    w=$((w + 1))
  done
  SAW_SLEEP=$([ "$w" -lt 20 ] && echo yes || echo no)
  : > "$tmp/stop-$name"
  kill -INT -- "-$run_pid" 2>/dev/null
  w=0
  while kill -0 "$run_pid" 2>/dev/null && [ "$w" -lt 120 ]; do /usr/bin/sleep 0.5; w=$((w + 1)); done
  if kill -0 "$run_pid" 2>/dev/null; then
    echo "FAIL $name: still running 60 s after SIGINT (hung; killing the group)"
    fails=$((fails + 1))
    RUN_RC=killed
    kill -9 -- "-$run_pid" 2>/dev/null
  else
    wait "$run_pid"
    RUN_RC=$?
  fi
}

# ---------------------------------------------------------------- a + b: SIGINT during install
echo "== SIGINT during install (--yes, no --keep): CSR loop gone, trap teardown runs (a, b)"
interrupt_run a
check "a. CSR loop 'sleep 30' child was running before SIGINT (marker pgrep)" yes "$SAW_SLEEP"
check "a. install-test.sh exited after SIGINT" yes "$([ "$RUN_RC" != killed ] && echo yes || echo no)"
check "a. no CSR loop, sleep child or stub process remains (pgrep marker)" \
  yes "$(wait_no_strays && echo yes || echo no)"
have "b. teardown ran through the trap" "$tmp/a.out" "== stage teardown (trap)"
have "b. teardown deleted the stacks" "$tmp/a.calls" "cloudformation delete-stack"
have "b. teardown deleted the ignition bucket" "$tmp/a.calls" "s3api delete-bucket"

# ---------------------------------------------------------------- c: --keep through verify
echo "== --keep run through verify (--yes): no teardown, output says so (c)"
: > "$tmp/c.calls"
KIO_CALLLOG=$tmp/c.calls KIO_MARKER=$tmp timeout 120 \
  bash "$script" --vars "$tmp/vars.yml" --inventory "$tmp/inventory" \
  --log-dir "$tmp/logs-c" --yes --from install --keep >"$tmp/c.out" 2>&1
c_rc=$?
check "c. --keep run exits 0" 0 "$c_rc"
have "c. install and verify stages ran" "$tmp/c.out" "PASS stage verify"
have "c. CSR loop ran" "$tmp/c.calls" "oc get csr"
check "c. teardown did not run" 0 "$(grep -cF 'cloudformation delete-stack' "$tmp/c.calls")"
absent "c. no teardown stage in the output" "$tmp/c.out" "== stage teardown"
have "c. output says teardown was skipped (--keep)" "$tmp/c.out" "teardown skipped (--keep)"
have "c. teardown hint is a real run (--teardown-only --yes)" "$tmp/c.out" "--teardown-only --yes"
check "c. no stray processes (the CSR sleeper died with the loop)" \
  yes "$(wait_no_strays && echo yes || echo no)"

# ---------------------------------------------------------------- d: SIGINT with --keep
echo "== SIGINT during install with --keep: teardown does not run (d)"
interrupt_run d --keep
check "d. install-test.sh exited after SIGINT" yes "$([ "$RUN_RC" != killed ] && echo yes || echo no)"
check "d. teardown did not run" 0 "$(grep -cF 'cloudformation delete-stack' "$tmp/d.calls")"
absent "d. no teardown stage in the output" "$tmp/d.out" "== stage teardown"
have "d. output says teardown was skipped (--keep)" "$tmp/d.out" "teardown skipped (--keep)"
check "d. no stray processes" yes "$(wait_no_strays && echo yes || echo no)"

echo "failures: $fails"
[ "$fails" -eq 0 ] || exit 1
echo "keep-interrupt-offline: all checks passed"
