#!/usr/bin/env bash
# Offline test of bastion.sh: a stub `aws` is put first on PATH; it logs its argv (one line per
# call) to a file and answers with canned JSON, so create/info/teardown run here with no
# credentials and no network. Checks: the create call order and shapes (exactly one tcp/22 rule
# from the given /32, HttpTokens=required, no --iam-instance-profile, no --user-data, the first
# public subnet, both tags, the given AMI, no ssm call), the /32 and --ami refusals before any AWS call,
# --dry-run making zero stub calls, the teardown order with the local key removed, and teardown
# with nothing to delete exiting 0. Terminate/delete calls flip a state file so later describe
# lookups answer "gone", the way a real account would — the leftover PASS lines verify that path.
#
#   cloudformation/c2s/tests/bastion-offline.sh
set -uo pipefail

# Hermetic: never see (or print) the caller's own AWS credentials or region.
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_REGION AWS_DEFAULT_REGION AWS_PROFILE AWS_CA_BUNDLE

here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fails=0
log=$work/calls.log
stub_dir=$work/canned
state=$work/stub.state
mkdir -p "$stub_dir"

check() { # check <what> <expected> <actual>
  if [ "$2" = "$3" ]; then echo "PASS $1"
  else echo "FAIL $1: expected '$2', got '$3'"; fails=$((fails + 1)); fi
}

# ---------------------------------------------------------------- the stub aws
cat > "$work/aws" <<'EOF'
#!/usr/bin/env bash
# Stub aws CLI: appends its argv to $STUB_LOG (one line per call), then prints canned JSON from
# $STUB_DIR/<command>.json. terminate/delete calls append to $STUB_STATE so the describe lookups
# afterwards answer "gone" (an empty collection), like the real account after the deletion.
printf '%s\n' "$*" >>"$STUB_LOG"
case $* in
  *terminate-instances*)           printf 'instances\n' >>"$STUB_STATE"; echo '{"TerminatingInstances":[]}' ;;
  *delete-security-group*)         printf 'sg\n' >>"$STUB_STATE"; echo '{"Return":true}' ;;
  *delete-key-pair*)               printf 'key\n' >>"$STUB_STATE"; echo '{"Return":true}' ;;
  *describe-stacks*)               cat "$STUB_DIR/describe-stacks.json" ;;
  *import-key-pair*)               echo '{"KeyName":"stub","KeyFingerprint":"aa:bb:cc:dd:00:11"}' ;;
  *create-security-group*)         cat "$STUB_DIR/create-security-group.json" ;;
  *authorize-security-group-ingress*) echo '{"Return":true}' ;;
  *run-instances*)                 cat "$STUB_DIR/run-instances.json" ;;
  *instance-running*|*instance-terminated*) : ;;
  *describe-instances*)            if grep -q '^instances$' "$STUB_STATE" 2>/dev/null; then echo '{"Reservations":[]}'; else cat "$STUB_DIR/describe-instances.json"; fi ;;
  *describe-security-groups*)      if grep -q '^sg$' "$STUB_STATE" 2>/dev/null; then echo '{"SecurityGroups":[]}'; else cat "$STUB_DIR/describe-security-groups.json"; fi ;;
  *describe-key-pairs*)            if grep -q '^key$' "$STUB_STATE" 2>/dev/null; then echo '{"KeyPairs":[]}'; else cat "$STUB_DIR/describe-key-pairs.json"; fi ;;
  *) echo "stub aws: unhandled call: $*" >&2; exit 42 ;;
esac
EOF
chmod +x "$work/aws"

printf '%s' '{"Stacks":[{"StackName":"t1-vpc","Outputs":[{"OutputKey":"VpcId","OutputValue":"vpc-0stack1"},{"OutputKey":"PublicSubnetIds","OutputValue":"subnet-pub1,subnet-pub2"}]}]}' >"$stub_dir/describe-stacks.json"
printf '%s' '{"GroupId":"sg-0bastion","Return":true}' >"$stub_dir/create-security-group.json"
printf '%s' '{"Instances":[{"InstanceId":"i-0bastion"}]}' >"$stub_dir/run-instances.json"
printf '%s' '{"Reservations":[{"Instances":[{"InstanceId":"i-0bastion","State":{"Name":"running"},"PublicIpAddress":"198.51.100.23"}]}]}' >"$stub_dir/describe-instances.json"
printf '%s' '{"SecurityGroups":[{"GroupId":"sg-0bastion","GroupName":"t1-bastion"}]}' >"$stub_dir/describe-security-groups.json"
printf '%s' '{"KeyPairs":[{"KeyName":"t1-bastion","KeyFingerprint":"aa:bb:cc:dd:00:11"}]}' >"$stub_dir/describe-key-pairs.json"

out=""
rc=0
run_bastion() { # run_bastion <bastion.sh args...>: output in $out, exit code in $rc, the stub
                # log reset to only this invocation's calls
  out=""
  : >"$log"
  out=$(STUB_LOG="$log" STUB_DIR="$stub_dir" STUB_STATE="$state" PATH="$work:$PATH" AWS_PAGER='' \
    "$here/bastion.sh" "$@" 2>&1)
  rc=$?
}

calls() { # calls <alternation> -> the tracked subcommand tokens, in call order, space-joined
  grep -ohE "$1" "$log" 2>/dev/null | tr '\n' ' ' | sed 's/ $//'
}
create_seq='describe-stacks|import-key-pair|create-security-group|authorize-security-group-ingress|run-instances|instance-running|describe-instances'
teardown_seq='terminate-instances|instance-terminated|delete-security-group|delete-key-pair'

# ---------------------------------------------------------------- a. create: call order and shapes
echo "== create (stub aws, canned answers)"
run_bastion create --vpc-stack t1-vpc --ssh-cidr 203.0.113.7/32 --name t1 --region us-east-1 \
  --ami ami-0abc123 --key-dir "$work/keys"
check "create exits 0" 0 "$rc"
check "create call order" \
  "describe-stacks import-key-pair create-security-group authorize-security-group-ingress run-instances instance-running describe-instances" \
  "$(calls "$create_seq")"
check "exactly one ingress rule: tcp 22 from the /32, nothing else" \
  "ec2 authorize-security-group-ingress --group-id sg-0bastion --protocol tcp --port 22 --cidr 203.0.113.7/32" \
  "$(grep 'authorize-security-group-ingress' "$log")"
ri=$(grep ' run-instances ' "$log")
check "run-instances sets HttpTokens=required" yes "$(grep -q 'HttpTokens=required' <<<"$ri" && echo yes || echo no)"
check "run-instances has no --iam-instance-profile" no "$(grep -q -- '--iam-instance-profile' <<<"$ri" && echo yes || echo no)"
check "run-instances has no --user-data" no "$(grep -q -- '--user-data' <<<"$ri" && echo yes || echo no)"
check "run-instances: first public subnet of the 01 stack" yes "$(grep -q -- '--subnet-id subnet-pub1 ' <<<"$ri" && echo yes || echo no)"
check "run-instances: public IP requested" yes "$(grep -q -- '--associate-public-ip-address' <<<"$ri" && echo yes || echo no)"
check "instance and volume tagged Name=t1-bastion" 2 "$(grep -o 'Value=t1-bastion' <<<"$ri" | wc -l)"
check "run-instances uses the given AMI" yes "$(grep -q -- '--image-id ami-0abc123 ' <<<"$ri" && echo yes || echo no)"
check "no Systems Manager (ssm) call" 0 "$(grep -c '^ssm ' "$log")"
check "private key mode 600" 600 "$(stat -c %a "$work/keys/t1-bastion")"
check "prints the public IP" yes "$(grep -q '198.51.100.23' <<<"$out" && echo yes || echo no)"
check "prints the ssh -D line" yes "$(grep -q -- '-D 127.0.0.1:1080 ec2-user@198.51.100.23' <<<"$out" && echo yes || echo no)"
check "prints the HTTPS_PROXY/NO_PROXY line" yes \
  "$(grep -q 'HTTPS_PROXY=socks5://127.0.0.1:1080 NO_PROXY=\.amazonaws.com,169.254.169.254,localhost,127.0.0.1' <<<"$out" && echo yes || echo no)"

# ---------------------------------------------------------------- b. /32 refusals, before any AWS call
echo "== --ssh-cidr refusals (before any AWS call)"
run_bastion create --vpc-stack t1-vpc --ssh-cidr 0.0.0.0/0 --name t1 --region us-east-1 \
  --ami ami-0abc123 --key-dir "$work/keys-bad"
check "0.0.0.0/0 exits nonzero" yes "$([ "$rc" -ne 0 ] && echo yes || echo no)"
check "0.0.0.0/0 makes no AWS calls" 0 "$(wc -l <"$log")"
check "refusal names /32" yes "$(grep -q '/32' <<<"$out" && echo yes || echo no)"
run_bastion create --vpc-stack t1-vpc --ssh-cidr 10.0.0.0/16 --name t1 --region us-east-1 \
  --ami ami-0abc123 --key-dir "$work/keys-bad"
check "a /16 exits nonzero too" yes "$([ "$rc" -ne 0 ] && echo yes || echo no)"
check "a /16 makes no AWS calls" 0 "$(wc -l <"$log")"

# ---------------------------------------------------------------- c. --ami is required, before any AWS call
echo "== --ami required (no AMI lookup of any kind)"
run_bastion create --vpc-stack t1-vpc --ssh-cidr 203.0.113.7/32 --name t1 --region us-east-1 \
  --key-dir "$work/keys-noami"
check "no --ami exits nonzero" yes "$([ "$rc" -ne 0 ] && echo yes || echo no)"
check "no --ami makes no AWS calls" 0 "$(wc -l <"$log")"
check "refusal names --ami" yes "$(grep -q -- '--ami' <<<"$out" && echo yes || echo no)"
run_bastion create --vpc-stack t1-vpc --ssh-cidr 203.0.113.7/32 --name t1 --region us-east-1 \
  --ami /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64 --key-dir "$work/keys-noami"
check "an SSM parameter path as --ami is refused" yes "$([ "$rc" -ne 0 ] && echo yes || echo no)"
check "an SSM parameter path makes no AWS calls" 0 "$(wc -l <"$log")"

# ---------------------------------------------------------------- d. --dry-run: zero AWS calls
echo "== --dry-run makes zero AWS calls"
run_bastion create --vpc-stack t1-vpc --ssh-cidr 203.0.113.7/32 --name t1 --region us-east-1 \
  --ami ami-0abc123 --key-dir "$work/keys-dry" --dry-run
check "create --dry-run exits 0" 0 "$rc"
check "create --dry-run makes no stub calls" 0 "$(wc -l <"$log")"
check "create --dry-run prints the commands" yes "$(grep -q '^DRY RUN:' <<<"$out" && echo yes || echo no)"
check "create --dry-run creates no key" no "$([ -e "$work/keys-dry/t1-bastion" ] && echo yes || echo no)"
run_bastion teardown --name t1 --region us-east-1 --key-dir "$work/keys-dry" --dry-run
check "teardown --dry-run exits 0" 0 "$rc"
check "teardown --dry-run makes no stub calls" 0 "$(wc -l <"$log")"

# ---------------------------------------------------------------- e. teardown order
echo "== teardown (all three resources exist)"
mkdir -p "$work/keys-t"
: >"$work/keys-t/t1-bastion"; : >"$work/keys-t/t1-bastion.pub"
rm -f "$state"
run_bastion teardown --name t1 --region us-east-1 --key-dir "$work/keys-t"
check "teardown exits 0" 0 "$rc"
check "teardown order" "terminate-instances instance-terminated delete-security-group delete-key-pair" \
  "$(calls "$teardown_seq")"
check "terminate-instances targeted the bastion instance" yes \
  "$(grep 'terminate-instances' "$log" | grep -q -- '--instance-ids i-0bastion' && echo yes || echo no)"
check "delete-security-group used the looked-up group ID" yes \
  "$(grep 'delete-security-group' "$log" | grep -q -- '--group-id sg-0bastion' && echo yes || echo no)"
check "delete-key-pair used the key name" yes \
  "$(grep 'delete-key-pair' "$log" | grep -q -- '--key-name t1-bastion' && echo yes || echo no)"
check "local private key removed" no "$([ -e "$work/keys-t/t1-bastion" ] && echo yes || echo no)"
check "local public key removed" no "$([ -e "$work/keys-t/t1-bastion.pub" ] && echo yes || echo no)"
check "leftover checks all PASS (the stub answers gone after the deletes)" 3 \
  "$(grep -c '^PASS no leftover' <<<"$out")"

# ---------------------------------------------------------------- info
echo "== info"
rm -f "$state"
run_bastion info --name t1 --region us-east-1 --key-dir "$work/keys-t"
check "info exits 0" 0 "$rc"
check "info prints the IP and the ssh -D line" yes \
  "$(grep -q -- '-D 127.0.0.1:1080 ec2-user@198.51.100.23' <<<"$out" && echo yes || echo no)"
printf 'instances\n' >"$state" # the describe answers gone: no bastion under that tag
run_bastion info --name nope --region us-east-1 --key-dir "$work/keys-t"
check "info with no instance exits nonzero" yes "$([ "$rc" -ne 0 ] && echo yes || echo no)"
check "info with no instance makes only one AWS call" 1 "$(wc -l <"$log")"

# ---------------------------------------------------------------- f. teardown with nothing to delete
echo "== teardown with nothing to delete"
printf 'instances\nsg\nkey\n' >"$state" # the lookups answer gone, like after a previous teardown
mkdir -p "$work/keys-t2"
run_bastion teardown --name t1 --region us-east-1 --key-dir "$work/keys-t2"
check "teardown with nothing to delete exits 0" 0 "$rc"
check "no terminate/delete calls" "" "$(calls "$teardown_seq")"
check "the three lookups ran (each twice: teardown + leftover check)" 6 "$(grep -c 'describe-' "$log")"
check "gone for instance, security group, key pair and local keys" 4 "$(grep -c '^gone:' <<<"$out")"
check "leftover checks all PASS" 3 "$(grep -c '^PASS no leftover' <<<"$out")"

echo "failures: $fails"
[ "$fails" -eq 0 ] || exit 1
