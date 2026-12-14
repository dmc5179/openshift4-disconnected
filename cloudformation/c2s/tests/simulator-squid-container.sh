#!/bin/bash
# Optional check for the disconnected VPC simulator's NAT (needs podman, and network access to the
# UBI 9 repositories and to the public endpoints tested below). Not run by static.sh.
#
# It renders the NAT user data the way CloudFormation would and runs its Squid part (Red Hat CA,
# allow-lists, squid.conf, TLS key, squid -k parse) in a UBI 9 container (squid 5.5, as on RHEL 9).
#  1. Boot check, every region x CreateMirrorHosts true/false: Squid starts and stays up, and the
#     localhost explicit-proxy port denies quay.io.
#  2. Intercept check, first region only: iptables REDIRECTs the container's own TCP 80/443 to
#     Squid like the NAT does, and the container plays a mirror-subnet host and then a cluster
#     host (by setting the mirror source CIDR to its own address or to nothing). Expected: AWS
#     endpoints pass for both; RHUI only for the mirror source; quay.io, Google, an SNI spoof (allowed
#     name, foreign IP) and a Host-header spoof are blocked.
# Usage: simulator-squid-container.sh [region ...]   (default: us-east-2 us-east-1 us-gov-west-1)
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
template=$here/../../disconnected_vpc/disconnected_vpc.yaml
image=${UBI_IMAGE:-registry.access.redhat.com/ubi9/ubi}
regions=("$@")
[ ${#regions[@]} -gt 0 ] || regions=(us-east-2 us-east-1 us-gov-west-1)

for tool in podman yq; do
  command -v "$tool" >/dev/null || { echo "missing $tool" >&2; exit 2; }
done

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
yq -r '.Resources.NatInstance.Properties.UserData."Fn::Base64"."Fn::Sub"[0]' "$template" > "$work/nat-raw.sh"

# render <region> <mirror true|false> <mirror cidr> <out>: the CA block plus the Squid segment.
render() {
  sed -e "s/\${AWS::Region}/$1/g" -e 's/\${AllowedDomainsCsv}//' -e 's/\${ClusterBaseDomain}//' \
    -e "s/\${MirrorHostsEnabled}/$2/" -e "s#\${MirrorSubnetCidr}#$3#" "$work/nat-raw.sh" > "$work/rendered"
  {
    echo 'set -euo pipefail'
    sed -n '/^for ca in \/etc\/rhsm\/ca\/redhat-uep.pem/,/^\[ -s \/etc\/squid\/redhat-entitlement-ca.pem \]/p' "$work/rendered"
    sed -n '/^install -d -m 750 -o squid -g squid \/etc\/squid\/ssl/,/^\/usr\/sbin\/squid -k parse/p' "$work/rendered"
  } > "$4"
  grep -q 'redhat-entitlement-ca.pem' "$4" && grep -q 'squid -k parse' "$4" || {
    echo "could not extract the CA block and Squid segment" >&2; exit 2; }
}

boot_cases=()
for region in "${regions[@]}"; do
  for mirror in true false; do
    if [ "$mirror" = true ]; then cidr=10.0.96.0/20; else cidr=127.0.0.255/32; fi
    render "$region" "$mirror" "$cidr" "$work/boot-$region-$mirror.sh"
    boot_cases+=("$region-$mirror")
  done
done
# Intercept cases: MIRROR_CIDR is replaced inside the container by its own address.
render "${regions[0]}" true MIRROR_CIDR "$work/icpt-mirror.sh"
render "${regions[0]}" true 127.0.0.255/32 "$work/icpt-cluster.sh"
echo "${regions[0]}" > "$work/icpt-region"

cat > "$work/run.sh" <<'RUN'
#!/bin/bash
set -uo pipefail
dnf -q -y install squid openssl iptables-nft iproute >/dev/null 2>&1 || { echo "FAIL: dnf install"; exit 3; }
echo "squid: $(rpm -q squid)"
failures=0
pass() { echo "PASS $*"; }
fail() { echo "FAIL $*"; failures=$((failures + 1)); }

start_squid() { # $1 script; sets pid
  rm -rf /etc/squid/ssl /var/spool/squid/ssl_db /var/log/squid/access.log
  if ! bash "$1" > /tmp/seg.log 2>&1; then
    grep -E 'ERROR|FATAL' /tmp/seg.log | head -5; return 1
  fi
  /usr/sbin/squid -N -d1 -f /etc/squid/squid.conf > /tmp/squid.log 2>&1 &
  pid=$!
  sleep 4
  kill -0 "$pid" 2>/dev/null || { grep -E 'ERROR|FATAL' /tmp/squid.log | head -5; return 1; }
}
stop_squid() { kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; }

echo "== boot check"
for name in "$@"; do
  if ! start_squid "/work/boot-$name.sh"; then fail "$name: Squid did not start"; continue; fi
  code=$(curl -s -o /dev/null -w '%{http_code}' -x http://127.0.0.1:3128 http://quay.io/ || true)
  stop_squid
  [ "$code" = 403 ] && pass "$name: Squid starts; quay.io via proxy -> 403" || fail "$name: quay.io via proxy -> $code"
done

echo "== intercept check ($(cat /work/icpt-region))"
region=$(cat /work/icpt-region)
myip=$(ip -4 -o addr show scope global | awk '{print $4}' | cut -d/ -f1 | head -1)
sed -i "s#MIRROR_CIDR#$myip/32#" /work/icpt-mirror.sh
iptables -t nat -A OUTPUT -p tcp --dport 80 -m owner ! --uid-owner squid -j REDIRECT --to-port 3129
iptables -t nat -A OUTPUT -p tcp --dport 443 -m owner ! --uid-owner squid -j REDIRECT --to-port 3130
foreign=$(getent ahostsv4 example.com | awk '{print $1; exit}')
# http_code; 000 means the connection was refused, reset, terminated or failed TLS.
code() { curl -4 -s -o /dev/null -w '%{http_code}' --max-time 15 "$@" 2>/dev/null || true; }
expect_open() { local c; c=$(code "${@:2}"); [ "$c" != 000 ] && pass "$1 -> $c (reachable)" || fail "$1 -> $c (want reachable)"; }
expect_blocked() { local c; c=$(code "${@:2}"); case $c in 000|403|409) pass "$1 -> $c (blocked)";; *) fail "$1 -> $c (want blocked)";; esac; }
for who in mirror cluster; do
  if ! start_squid "/work/icpt-$who.sh"; then fail "$who: Squid did not start"; continue; fi
  expect_open    "$who: ec2.$region" "https://ec2.$region.amazonaws.com/"
  expect_open    "$who: sts (global)" https://sts.amazonaws.com/
  if [ "$who" = mirror ]; then
    # The client trusts the RHUI CA itself, as dnf does through the repo sslcacert setting.
    expect_open    "$who: RHUI" --cacert /etc/rhsm/ca/redhat-uep.pem "https://rhui.$region.aws.ce.redhat.com/pulp/content/"
  else
    expect_blocked "$who: RHUI" --cacert /etc/rhsm/ca/redhat-uep.pem "https://rhui.$region.aws.ce.redhat.com/pulp/content/"
  fi
  expect_blocked "$who: quay.io" https://quay.io/
  expect_blocked "$who: www.google.com" https://www.google.com/
  expect_blocked "$who: http://example.com" http://example.com/
  expect_blocked "$who: SNI spoof (ec2 name, example.com IP)" \
    --resolve "ec2.$region.amazonaws.com:443:$foreign" "https://ec2.$region.amazonaws.com/"
  expect_blocked "$who: Host spoof (ec2 Host, example.com IP)" -H 'Host: ec2.amazonaws.com' "http://$foreign/"
  # The access log must show the client SNI and Squid's action (README: spotting spoofing).
  grep -q " ec2.$region.amazonaws.com splice " /var/log/squid/access.log \
    && pass "$who: access.log shows SNI + splice for ec2" || fail "$who: access.log lacks SNI/splice for ec2"
  grep -q " quay.io terminate " /var/log/squid/access.log \
    && pass "$who: access.log shows SNI + terminate for quay.io" || fail "$who: access.log lacks SNI/terminate for quay.io"
  stop_squid
done
echo "failures: $failures"
[ "$failures" -eq 0 ]
RUN
chmod +x "$work/run.sh"

podman run --rm --cap-add NET_ADMIN,NET_RAW -v "$work:/work:Z" "$image" /work/run.sh "${boot_cases[@]}"
