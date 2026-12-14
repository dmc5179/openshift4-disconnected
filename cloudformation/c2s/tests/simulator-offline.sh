#!/usr/bin/env bash
# Offline structural and embedded-shell checks for the long-lived disconnected VPC simulator.
# Makes no AWS calls.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../../.." && pwd)
template=$repo/cloudformation/disconnected_vpc/disconnected_vpc.yaml
retired=$repo/cloudformation/disconnected_vpc/disconnected_vpc_plus.yaml
failures=0

fail() {
  echo "FAIL: $*" >&2
  failures=$((failures + 1))
}

echo "== simulator cfn-lint"
cfn-lint -t "$template" --regions us-east-2 us-gov-west-1 || fail "cfn-lint"

[ ! -e "$retired" ] || fail "retired disconnected_vpc_plus.yaml still exists"

tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT

for forbidden in \
  docker_registry \
  registry:2 \
  169.254.169.254/latest/meta-data \
  modify-instance-attribute \
  opentlc \
  ssm \
  AmazonSSM \
  resolve:ssm \
  cloudfront.net; do
  if rg -n -F -- "$forbidden" "$template"; then
    fail "forbidden string '$forbidden'"
  fi
done

# A region-qualified or hostname-qualified AWS allow is intentional; a bare suffix is not.
if rg -n "^[[:space:]]*(-[[:space:]]*)?['\"]?\\.amazonaws\\.com(['\"])?[[:space:]]*$" "$template"; then
  fail "bare .amazonaws.com allow-list entry"
fi

nat_userdata=$tmpdir/NatInstance.raw
yq -r '.Resources.NatInstance.Properties.UserData."Fn::Base64"."Fn::Sub"[0]' \
  "$template" > "$nat_userdata"
cluster_allow=$tmpdir/cluster-allow.txt
sed -n "/cat > \/etc\/squid\/whitelist.txt <<'ALLOW'/,/cat > \/etc\/squid\/mirror-whitelist.txt/p" \
  "$nat_userdata" > "$cluster_allow"
for forbidden in redhat quay openshift.com cloudfront; do
  if rg -ni -F -- "$forbidden" "$cluster_allow"; then
    fail "cluster allow-list contains '$forbidden'"
  fi
done
if rg -n "^[[:space:]]*\\.(s3\\.)?amazonaws\\.com[[:space:]]*$" "$cluster_allow"; then
  fail "cluster allow-list contains a bare AWS or global S3 suffix"
fi

# Egress hardening from the 2026-12-13 adversarial review: SNI spoofing (step-3 fall-through to
# splice), Host-header spoofing, explicit-proxy port exposure, and fail-closed forwarding.
for line in 'ssl_bump terminate step3 all' 'host_verify_strict on' 'http_port 127.0.0.1:3128' \
  'tls_outgoing_options cafile=/etc/squid/redhat-entitlement-ca.pem' \
  'access_log daemon:/var/log/squid/access.log simulator' \
  'iptables -P FORWARD DROP' 'net.ipv4.ip_forward = 0'; do
  rg -q -F -x -- "$line" <(sed 's/^[[:space:]]*//' "$nat_userdata") || \
    fail "NAT user data lacks '$line'"
done
if rg -n '^[[:space:]]*http_port[[:space:]]+3128' "$nat_userdata"; then
  fail "explicit-proxy port 3128 listens on all interfaces"
fi

# Live test 2026-12-13: the registry's dnf failed before the AWS CLI existed, so it could not signal
# CloudFormation. The first-boot script must install the CLI before any dnf or FIPS command.
registry_userdata=$tmpdir/RegistryInstance.raw
yq -r '.Resources.RegistryInstance.Properties.UserData."Fn::Base64"' "$template" > "$registry_userdata"
cli_line=$(rg -n -m1 'aws/install' "$registry_userdata" | cut -d: -f1 || true)
first_dnf=$(rg -n -m1 '^[[:space:]]*dnf ' "$registry_userdata" | cut -d: -f1 || true)
if [ -z "$cli_line" ] || [ -z "$first_dnf" ] || [ "$cli_line" -ge "$first_dnf" ]; then
  fail "registry user data must install the AWS CLI (line ${cli_line:-none}) before the first dnf (line ${first_dnf:-none})"
fi

# Live test 2026-12-13 (run 3): runuser from phase 2's root-only work directory failed. The registry
# logs in as root (writing ec2-user's auth file) after trusting its own CA.
if rg -n 'runuser' "$registry_userdata" >&2; then
  fail "registry user data must not use runuser (log in as root with --compat-auth-file)"
fi
ca_line=$(rg -n -m1 'anchors/quay.pem' "$registry_userdata" | cut -d: -f1 || true)
login_line=$(rg -n -m1 'podman login' "$registry_userdata" | cut -d: -f1 || true)
if [ -z "$ca_line" ] || [ -z "$login_line" ] || [ "$ca_line" -ge "$login_line" ]; then
  fail "registry must trust its CA (line ${ca_line:-none}) before podman login (line ${login_line:-none})"
fi

# Live test 2026-12-13 (run 2): phase 2's dnf update can update systemd and drop a synchronous
# `systemctl start`'s D-Bus connection, so the ERR trap sent a false FAILURE. Start phase 2 with
# --no-block; phase 2 signals CloudFormation itself.
if rg -n 'systemctl start configure-' "$template" | rg -v -- '--no-block' >&2; then
  fail "phase-2 services must be started with systemctl start --no-block"
fi
for unit in configure-helper configure-registry; do
  rg -q "systemctl start --no-block $unit.service" "$template" \
    || fail "$unit.service is not started with --no-block"
done

# MirrorHostsAmiId (2026-12-14): helper and registry may use their own AMI; the NAT always uses RhelAmiId.
[ "$(yq '.Resources.NatInstance.Properties.ImageId' "$template")" = RhelAmiId ] \
  || fail "NatInstance must use RhelAmiId"
for host in HelperInstance RegistryInstance; do
  got=$(yq ".Resources.$host.Properties.ImageId | (tag + \" \" + (map(.) | join(\" \")))" "$template" 2>/dev/null || true)
  [ "$got" = '!If HasMirrorHostsAmi MirrorHostsAmiId RhelAmiId' ] \
    || fail "$host ImageId must be !If [HasMirrorHostsAmi, !Ref MirrorHostsAmiId, !Ref RhelAmiId] (got: $got)"
done
# A FIPS AMI skips the enable step and reboot; phase 2 checks the kernel flag, not fips-mode-setup.
[ "$(rg -c "if \[ '\\\$\{FipsMode\}' = Enabled \] && \[ \"\\\$\(cat /proc/sys/crypto/fips_enabled\)\" != 1 \]" "$template")" = 2 ] \
  || fail "helper and registry must skip fips-mode-setup --enable on a host already in FIPS mode"
if rg -n 'fips-mode-setup --check' "$template" >&2; then
  fail "phase 2 must check /proc/sys/crypto/fips_enabled (a FIPS AMI may lack fips-mode-setup)"
fi

for required in \
  ec2.amazonaws.com events.amazonaws.com iam.amazonaws.com route53.amazonaws.com \
  sts.amazonaws.com tagging.us-east-1.amazonaws.com \
  'sts.${AWS::Region}.amazonaws.com' 'ec2.${AWS::Region}.amazonaws.com' \
  'elasticloadbalancing.${AWS::Region}.amazonaws.com' \
  'servicequotas.${AWS::Region}.amazonaws.com' 'tagging.${AWS::Region}.amazonaws.com' \
  '.s3.${AWS::Region}.amazonaws.com' \
  '.s3.dualstack.${AWS::Region}.amazonaws.com' tagging.us-gov-west-1.amazonaws.com \
  route53.us-gov.amazonaws.com; do
  rg -q -F -x "$required" "$cluster_allow" || \
    fail "cluster allow-list is missing '$required'"
done

ce_count=$(rg -F -c '.ce.redhat.com' "$template" || true)
[ "$ce_count" -eq 1 ] || fail ".ce.redhat.com must appear exactly once, in the mirror list"
sed -n "/cat > \/etc\/squid\/mirror-whitelist.txt/,/chmod 640/p" "$nat_userdata" | \
  rg -q -x '\.ce\.redhat\.com' || \
  fail ".ce.redhat.com is not scoped to MirrorWhitelist"

# Squid 5.5 exits with FATAL when a dstdomain list holds both x and .x (found by the
# S0 container test, 2026-12-13). Build the lists the way the NAT user data does, for regions where
# global and regional names coincide, and check for overlaps.
list_build=$tmpdir/build-lists.sh
sed -n "/cat > \/etc\/squid\/whitelist.txt <<'ALLOW'/,/sort -u -o \/etc\/squid\/mirror-whitelist.txt/p" \
  "$nat_userdata" > "$list_build"
[ -s "$list_build" ] || fail "could not extract the allow-list build from the NAT user data"
for region in us-east-1 us-east-2 us-gov-west-1 us-gov-east-1; do
  for mirror in true false; do
    out=$tmpdir/lists-$region-$mirror
    mkdir -p "$out"
    sed -e "s#/etc/squid/#$out/#g" -e "s/\${AWS::Region}/$region/g" -e 's/\${AllowedDomainsCsv}//' \
      -e 's/\${ClusterBaseDomain}//' -e "s/\${MirrorHostsEnabled}/$mirror/" "$list_build" | bash || \
      fail "allow-list build failed for $region mirror=$mirror"
    for list in whitelist.txt mirror-whitelist.txt; do
      overlap=$(awk 'NF { n[NR] = $1 } END {
          for (i in n) for (j in n) if (i != j) {
            a = n[i]; b = n[j]
            if (a == b) { print a " twice"; continue }
            if (substr(a, 1, 1) == "." && (b == substr(a, 2) || (length(b) > length(a) && substr(b, length(b) - length(a) + 1) == a)))
              print b " is covered by " a
          } }' "$out/$list" | sort -u)
      [ -z "$overlap" ] || fail "$list for $region mirror=$mirror overlaps (x with .x is a Squid FATAL; duplicates should be deduped): $overlap"
    done
  done
done

for parameter in CreateMirrorHosts FipsMode RhelAmiId ClusterBaseDomain AllowedDomains; do
  value=$(yq -r ".Parameters.$parameter.Type // \"\"" "$template")
  [ -n "$value" ] || fail "missing $parameter parameter"
done

[ "$(yq -r '.Resources.MirrorSubnet.Type // ""' "$template")" = AWS::EC2::Subnet ] || \
  fail "missing MirrorSubnet"
[ "$(yq -r '.Resources.MirrorSubnet.Condition // ""' "$template")" = WithMirrorHosts ] || \
  fail "MirrorSubnet must use WithMirrorHosts"
if yq -r '.Outputs.PrivateSubnetIds | tostring' "$template" | rg -q -F MirrorSubnet; then
  fail "PrivateSubnetIds must not include MirrorSubnet"
fi
[ "$(yq -r '.Resources.RegistryInstance.Properties.NetworkInterfaces[0].SubnetId' "$template")" = \
  MirrorSubnet ] || fail "RegistryInstance must use MirrorSubnet"

[ "$(yq -r '.Resources.S3GatewayEndpoint.Type // ""' "$template")" = AWS::EC2::VPCEndpoint ] || \
  fail "missing S3 gateway endpoint"
[ "$(yq -r '.Resources.S3GatewayEndpoint.Properties.VpcEndpointType // ""' "$template")" = \
  Gateway ] || fail "S3 endpoint must be Gateway type"
yq -r '.Resources.S3GatewayEndpoint.Properties.PolicyDocument | tostring' "$template" | \
  rg -q -F 'aws:ResourceAccount' || fail "S3 endpoint policy lacks aws:ResourceAccount"
[ "$(yq -r '.Resources.VPC.Properties.Tags // "absent"' "$template")" = absent ] || \
  fail "VPC resource must not have Tags"

expected_mirror_url=https://developers.redhat.com/content-gateway/file/pub/cgw/mirror-registry/2.0.13/mirror-registry-amd64.tar.gz
[ "$(yq -r '.Parameters.MirrorRegistryUrl.Default // ""' "$template")" = \
  "$expected_mirror_url" ] || fail "MirrorRegistryUrl default is not the pinned 2.0.13 URL"

private_tables=$(yq -r '[
  .Resources[] |
  select(.Type == "AWS::EC2::RouteTable") |
  .Properties.Tags[]? |
  select(.Key == "Name") |
  (.Value | tostring) |
  select(contains("Private"))
] | length' "$template")
[ "$private_tables" -eq 1 ] || fail "expected exactly one Private route table, got $private_tables"

mapfile -t userdata_resources < <(
  yq -r '.Resources | to_entries[] | select(.value.Properties.UserData != null) | .key' "$template"
)
[ "${#userdata_resources[@]}" -gt 0 ] || fail "no UserData scripts found"

for resource in "${userdata_resources[@]}"; do
  script=$tmpdir/$resource.sh
  sub_path=".Resources.$resource.Properties.UserData.\"Fn::Base64\".\"Fn::Sub\""
  b64_path=".Resources.$resource.Properties.UserData.\"Fn::Base64\""
  if [ "$(yq -r "$b64_path | type" "$template")" = "!Sub" ]; then
    # Short form: Fn::Base64: !Sub | ... (a tagged scalar, no Fn::Sub key).
    yq -r "$b64_path" "$template" > "$script.raw"
  elif [ "$(yq -r "$sub_path | type" "$template")" = "!!seq" ]; then
    yq -r "$sub_path | .[0]" "$template" > "$script.raw"
  else
    yq -r "$sub_path" "$template" > "$script.raw"
  fi
  if [ "$(head -c 2 "$script.raw")" != '#!' ] || [ "$(wc -l < "$script.raw")" -lt 5 ]; then
    fail "$resource UserData could not be extracted for the syntax check"
    continue
  fi
  sed -E 's/\$\{!?[^}]+\}/CFN_VALUE/g' "$script.raw" > "$script"
  if ! bash -n "$script"; then
    fail "$resource UserData is not valid Bash after CloudFormation substitution"
  fi
  # bash -n does not parse heredoc bodies; check the embedded phase-2 script separately.
  if rg -q "<<'PHASE2'" "$script"; then
    sed -n "/<<'PHASE2'/,/^PHASE2\$/{/<<'PHASE2'/d;/^PHASE2\$/d;p}" "$script" > "$script.phase2"
    if [ "$(wc -l < "$script.phase2")" -lt 5 ] || ! bash -n "$script.phase2"; then
      fail "$resource phase-2 script is missing or not valid Bash"
    fi
  fi
done

if [ "$failures" -ne 0 ]; then
  echo "simulator-offline: $failures failure(s)" >&2
  exit 1
fi
echo "simulator-offline: all checks passed"
