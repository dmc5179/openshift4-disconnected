#!/bin/bash
# Optional offline check (needs podman and network access to the UBI 9 repositories): render the
# disconnected VPC simulator's NAT user data the way CloudFormation would, then run its Squid part
# (allow-lists, squid.conf, TLS key, squid -k parse) in a UBI 9 container, start Squid, and check
# that it stays up and denies a non-allowed host through the localhost explicit-proxy port.
# Covers CreateMirrorHosts true and false and several regions. Not run by static.sh.
# Usage: simulator-squid-container.sh [region ...]   (default: us-east-1 us-east-2 us-gov-west-1)
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
template=$here/../../disconnected_vpc/disconnected_vpc.yaml
image=${UBI_IMAGE:-registry.access.redhat.com/ubi9/ubi}
regions=("$@")
[ ${#regions[@]} -gt 0 ] || regions=(us-east-1 us-east-2 us-gov-west-1)

for tool in podman yq; do
  command -v "$tool" >/dev/null || { echo "missing $tool" >&2; exit 2; }
done

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
yq -r '.Resources.NatInstance.Properties.UserData."Fn::Base64"."Fn::Sub"[0]' "$template" > "$work/nat-raw.sh"

cases=()
for region in "${regions[@]}"; do
  for mirror in true false; do
    if [ "$mirror" = true ]; then cidr=10.0.96.0/20; else cidr=127.0.0.255/32; fi
    name=$region-$mirror
    sed -e "s/\${AWS::Region}/$region/g" -e 's/\${AllowedDomainsCsv}//' -e 's/\${ClusterBaseDomain}//' \
      -e "s/\${MirrorHostsEnabled}/$mirror/" -e "s#\${MirrorSubnetCidr}#$cidr#" "$work/nat-raw.sh" | \
      sed -n '/^install -d -m 750 -o squid -g squid \/etc\/squid\/ssl/,/^\/usr\/sbin\/squid -k parse/p' \
      > "$work/squid-$name.sh"
    [ -s "$work/squid-$name.sh" ] || { echo "could not extract the Squid segment" >&2; exit 2; }
    cases+=("$name")
  done
done

cat > "$work/run.sh" <<'RUN'
#!/bin/bash
set -uo pipefail
dnf -q -y install squid openssl >/dev/null 2>&1 || { echo "FAIL: dnf install squid"; exit 3; }
echo "squid: $(rpm -q squid)"
failures=0
for name in "$@"; do
  rm -rf /etc/squid/ssl /var/spool/squid/ssl_db
  if ! bash -e "/work/squid-$name.sh" > "/tmp/seg-$name.log" 2>&1; then
    echo "FAIL $name: segment or squid -k parse"; grep -E 'ERROR|FATAL' "/tmp/seg-$name.log" | head -5
    failures=$((failures + 1)); continue
  fi
  /usr/sbin/squid -f /etc/squid/squid.conf -N -d1 > "/tmp/run-$name.log" 2>&1 &
  pid=$!
  sleep 5
  if ! kill -0 "$pid" 2>/dev/null; then
    echo "FAIL $name: squid exited"; grep -E 'ERROR|FATAL' "/tmp/run-$name.log" | head -5
    failures=$((failures + 1)); continue
  fi
  code=$(curl -s -o /dev/null -w '%{http_code}' -x http://127.0.0.1:3128 http://quay.io/ || true)
  kill "$pid"; wait "$pid" 2>/dev/null
  if [ "$code" = 403 ]; then
    echo "PASS $name: squid starts; quay.io through the proxy -> 403"
  else
    echo "FAIL $name: quay.io through the proxy -> $code (want 403)"; failures=$((failures + 1))
  fi
done
echo "failures: $failures"
[ "$failures" -eq 0 ]
RUN
chmod +x "$work/run.sh"

podman run --rm -v "$work:/work:Z" "$image" /work/run.sh "${cases[@]}"
