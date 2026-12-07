#!/bin/sh
# Run inside a disposable Linux container. No host systemd or network is touched.
# Usage: test-installer.sh [SOURCE_DIR] [RELEASE]   (defaults: /src, 1.104.7)
# The container keeps the installed fake filter afterwards: run each release in its own container.
set -eu
source_dir=${1:-/src}
release=${2:-1.104.7}
case "$release" in *[!0-9.]*|'') echo 'release must look like 1.106.4' >&2; exit 2;; esac
src=$(mktemp -d)
cp -R "$source_dir"/. "$src"/
bin=$(mktemp -d)
export PATH="$bin:$PATH"
mkdir -p /usr/sbin /var/lib/prometheus/node-exporter
cat > /usr/sbin/tailscaled <<STOCK
#!/bin/sh
if [ "\${1:-}" = --version ]; then echo $release; exit 0; fi
exec /bin/sleep 300
STOCK
chmod 755 /usr/sbin/tailscaled
cat > "$bin/systemd-run" <<'STUB'
#!/bin/sh
if [ -e /etc/systemd/system/tailscaled.service.d/90-endpoint-filter.conf ]; then
  [ -e /etc/tailscale-endpoint-filter/version ] && [ ! -e /etc/tailscale-endpoint-filter/pending ] || exit 1
fi
echo armed >> /tmp/filter-events
STUB
cat > "$bin/logger" <<'STUB'
#!/bin/sh
exit 0
STUB
cat > "$bin/systemctl" <<'STUB'
#!/bin/sh
case "$1" in
  restart)
    if [ -e /tmp/fail-next-restart ]; then rm /tmp/fail-next-restart; exit 1; fi
    if [ -s /tmp/filter-pid ]; then kill "$(cat /tmp/filter-pid)" 2>/dev/null || true; fi
    if [ -f /etc/systemd/system/tailscaled.service.d/90-endpoint-filter.conf ]; then
      /usr/local/libexec/tailscaled-endpoint-filter-wrapper 300 </dev/null >/dev/null 2>&1 9>&- &
    else
      /usr/sbin/tailscaled 300 </dev/null >/dev/null 2>&1 9>&- &
    fi
    echo "$!" > /tmp/filter-pid
    sleep 0.2
    ;;
  show) if [ "${2:-}" = prometheus-node-exporter ]; then cat /tmp/node-pid 2>/dev/null || echo 0; else cat /tmp/filter-pid; fi ;;
  is-active) test -s /tmp/filter-pid && kill -0 "$(cat /tmp/filter-pid)" ;;
  daemon-reload|enable|stop) : ;;
  *) exit 1 ;;
esac
STUB
chmod 755 "$bin/systemd-run" "$bin/systemctl" "$bin/logger"
cp "$bin/logger" "$bin/systemd-analyze"
cat > /tmp/filter-fake.go <<'GO'
package main
import ("fmt"; "os"; "time")
var buildMarker = "original"
var version = "unset"
func main() {
  if buildMarker == "impossible" { fmt.Println(buildMarker) }
  if len(os.Args) > 1 && os.Args[1] == "--version" { fmt.Println(version); return }
  time.Sleep(5 * time.Minute)
}
GO
CGO_ENABLED=0 go build -ldflags "-X main.version=$release" -o /tmp/tailscaled-candidate /tmp/filter-fake.go
sha=$(sha256sum /tmp/tailscaled-candidate | awk '{print $1}')
# The reviewed manifest must be internally consistent for every release it lists, and must not pin a placeholder.
python3 - "$src" <<'PYLINT'
import hashlib,json,os,re,sys
src=sys.argv[1]
def digest(name):
    with open(os.path.join(src,name),'rb') as f: return hashlib.sha256(f.read()).hexdigest()
with open(os.path.join(src,'release-manifest.json')) as f: d=json.load(f)
assert d['patch_sha256']==digest('upstream-17762.patch'), 'upstream patch checksum differs from the manifest'
assert d['sender_source_sha256']==digest('private_discovery_filter.go'), 'sender filter checksum differs from the manifest'
for rel,r in d['releases'].items():
    assert re.fullmatch(r'[0-9a-f]{40}',r['source_commit']), rel+': source_commit'
    for key in ('static_binary_sha256','previous_static_binary_sha256'):
        if key in r:
            assert re.fullmatch(r'[0-9a-f]{64}',r[key]) and set(r[key])!={'0'}, rel+': '+key+' is not a pinned hash'
    hook=r.get('sender_hook','sender-hook.patch')
    want=r.get('sender_hook_sha256',d['sender_hook_sha256'])
    assert digest(hook)==want, rel+': sender hook checksum differs from the manifest'
PYLINT
# The unmodified manifest pins the real build: a fake artifact and an unreviewed release must both be refused
# before anything on the node changes.
if "$src/install-canary.sh" apply /tmp/tailscaled-candidate "$sha" "$release"; then
  echo 'installer accepted an artifact that is not the pinned build' >&2
  exit 1
fi
if "$src/install-canary.sh" apply /tmp/tailscaled-candidate "$sha" 9.9.9; then
  echo 'installer accepted an unreviewed release' >&2
  exit 1
fi
[ ! -e /etc/tailscale-endpoint-filter ] && [ ! -e /etc/systemd/system/tailscaled.service.d/90-endpoint-filter.conf ]
python3 - "$src/release-manifest.json" "$sha" "$release" <<'PY'
import json,sys
p=sys.argv[1]
with open(p) as f: d=json.load(f)
d['releases'][sys.argv[3]]['static_binary_sha256']=sys.argv[2]
with open(p,'w') as f: json.dump(d,f)
PY
/usr/sbin/tailscaled 300 </dev/null >/dev/null 2>&1 &
echo "$!" >/tmp/filter-pid
"$src/install-canary.sh" apply /tmp/tailscaled-candidate "$sha" "$release"
grep -q '^armed$' /tmp/filter-events
grep -q '^fleet_tailscale_endpoint_filter_healthy 1$' /var/lib/prometheus/node-exporter/tailscale-endpoint-filter.prom
grep -q '^fleet_tailscale_endpoint_filter_sender_guard_active 1$' /var/lib/prometheus/node-exporter/tailscale-endpoint-filter.prom
"$src/install-canary.sh" rollback
[ ! -e /etc/systemd/system/tailscaled.service.d/90-endpoint-filter.conf ]
[ ! -e /etc/tailscale-endpoint-filter/pending ]
printf '%s\n' 'unrelated unit' > /etc/systemd/system/tailscaled.service.d/90-endpoint-filter.conf
if "$src/install-canary.sh" apply /tmp/tailscaled-candidate "$sha" "$release"; then
  echo 'installer overwrote an existing unit' >&2
  exit 1
fi
grep -qx 'unrelated unit' /etc/systemd/system/tailscaled.service.d/90-endpoint-filter.conf
rm /etc/systemd/system/tailscaled.service.d/90-endpoint-filter.conf
"$src/install-canary.sh" apply /tmp/tailscaled-candidate "$sha" "$release"
"$src/install-canary.sh" commit
[ -e /etc/systemd/system/tailscaled.service.d/90-endpoint-filter.conf ]
[ ! -e /etc/tailscale-endpoint-filter/pending ]
# Upgrade an existing confirmed candidate, then exercise the independent rollback.
CGO_ENABLED=0 go build -ldflags "-X main.buildMarker=upgraded -X main.version=$release" -o /tmp/tailscaled-upgraded /tmp/filter-fake.go
newsha=$(sha256sum /tmp/tailscaled-upgraded | awk '{print $1}')
[ "$newsha" != "$sha" ]
# A release whose manifest entry pins no previous reviewed build has no upgrade path: refuse before touching the node.
python3 - "$src/release-manifest.json" "$release" <<'PYNOPREV'
import json,sys
p=sys.argv[1]
with open(p) as f: d=json.load(f)
d['releases'][sys.argv[2]].pop('previous_static_binary_sha256',None)
with open(p,'w') as f: json.dump(d,f)
PYNOPREV
if "$src/upgrade-canary.sh" /tmp/tailscaled-upgraded "$newsha" "$release"; then
  echo 'upgrade accepted a release without a pinned previous build' >&2
  exit 1
fi
[ ! -e /etc/tailscale-endpoint-filter/pending ] && [ ! -e /etc/tailscale-endpoint-filter/pending-upgrade ]
python3 - "$src/release-manifest.json" "$sha" "$newsha" "$release" <<'PYMANIFEST'
import hashlib,json,sys
p,old,new,release=sys.argv[1:]
with open(p) as f: d=json.load(f)
d['releases'][release]['previous_static_binary_sha256']=old
d['releases'][release]['static_binary_sha256']=new
d['previous_installed_hashes']={}
for key,path in [('wrapper','/usr/local/libexec/tailscaled-endpoint-filter-wrapper'),('health','/usr/local/libexec/tailscale-endpoint-filter-health')]:
    with open(path,'rb') as f: d['previous_installed_hashes'][key]=[hashlib.sha256(f.read()).hexdigest()]
with open(p,'w') as f: json.dump(d,f)
PYMANIFEST
# Refuse to overwrite an independently changed wrapper.
cp /usr/local/libexec/tailscaled-endpoint-filter-wrapper /tmp/old-wrapper
printf '# independent edit\n' >> /usr/local/libexec/tailscaled-endpoint-filter-wrapper
if "$src/upgrade-canary.sh" /tmp/tailscaled-upgraded "$newsha" "$release"; then
  echo 'upgrade overwrote a changed wrapper' >&2
  exit 1
fi
[ ! -e /etc/tailscale-endpoint-filter/pending ]
cp /tmp/old-wrapper /usr/local/libexec/tailscaled-endpoint-filter-wrapper
# A failed restart must automatically restore the previous filtered daemon.
: > /tmp/fail-next-restart
if "$src/upgrade-canary.sh" /tmp/tailscaled-upgraded "$newsha" "$release"; then
  echo 'upgrade unexpectedly succeeded after injected restart failure' >&2
  exit 1
fi
[ -e /etc/systemd/system/tailscaled.service.d/90-endpoint-filter.conf ]
[ ! -e /etc/tailscale-endpoint-filter/pending ]
[ ! -e /etc/tailscale-endpoint-filter/pending-upgrade ]
[ "$(cat /etc/tailscale-endpoint-filter/sha256)" = "$sha" ]
[ "$(readlink "/proc/$(cat /tmp/filter-pid)/exe")" = /opt/tailscale-endpoint-filter/tailscaled-filtered ]
/usr/local/libexec/tailscale-endpoint-filter-health
# An explicitly rolled-back upgrade also restores the same previous filter.
"$src/upgrade-canary.sh" /tmp/tailscaled-upgraded "$newsha" "$release"
[ "$(cat /etc/tailscale-endpoint-filter/sha256)" = "$newsha" ]
grep -q '^fleet_tailscale_endpoint_filter_healthy 1$' /var/lib/prometheus/node-exporter/tailscale-endpoint-filter.prom
grep -q '^fleet_tailscale_endpoint_filter_sender_guard_active 1$' /var/lib/prometheus/node-exporter/tailscale-endpoint-filter.prom
"$src/install-canary.sh" rollback
[ -e /etc/systemd/system/tailscaled.service.d/90-endpoint-filter.conf ]
[ "$(cat /etc/tailscale-endpoint-filter/sha256)" = "$sha" ]
[ "$(sha256sum "/var/lib/tailscale-endpoint-filter/backups/$sha/tailscaled-filtered" | awk '{print $1}')" = "$sha" ]
/usr/local/libexec/tailscale-endpoint-filter-health
"$src/upgrade-canary.sh" /tmp/tailscaled-upgraded "$newsha" "$release"
# A timer racing confirmation must wait for the installer lock and recheck
# the pending marker after confirmation has cleared it.
exec 8>/run/lock/tailscale-endpoint-filter.lock
flock 8
/usr/local/libexec/tailscale-endpoint-filter-upgrade-rollback 8>&- &
rollback_pid=$!
sleep 0.3
kill -0 "$rollback_pid"
rm /etc/tailscale-endpoint-filter/pending-upgrade
flock -u 8
wait "$rollback_pid"
[ "$(cat /etc/tailscale-endpoint-filter/sha256)" = "$newsha" ]
"$src/install-canary.sh" commit
[ ! -e /etc/tailscale-endpoint-filter/pending-upgrade ]
mkdir -p /var/lib/prometheus/node-exporter/textfile
python3 -c 'import time; time.sleep(300)' --collector.textfile.directory=/var/lib/prometheus/node-exporter/textfile </dev/null >/dev/null 2>&1 &
node_pid=$!
echo "$node_pid" > /tmp/node-pid
/usr/local/libexec/tailscale-endpoint-filter-health
grep -q '^fleet_tailscale_endpoint_filter_healthy 1$' /var/lib/prometheus/node-exporter/textfile/tailscale-endpoint-filter.prom
kill "$node_pid" 2>/dev/null || true
mkdir -p /var/lib/prometheus-node-exporter/textfile
python3 -c 'import time; time.sleep(300)' --collector.textfile.directory=/var/lib/prometheus-node-exporter/textfile </dev/null >/dev/null 2>&1 &
node_pid=$!
echo "$node_pid" > /tmp/node-pid
/usr/local/libexec/tailscale-endpoint-filter-health
grep -q '^fleet_tailscale_endpoint_filter_sender_guard_active 1$' /var/lib/prometheus-node-exporter/textfile/tailscale-endpoint-filter.prom
kill "$node_pid" 2>/dev/null || true
rm /tmp/node-pid
sed -i "s/echo $release;/echo $release-drift;/" /usr/sbin/tailscaled
if /usr/local/libexec/tailscale-endpoint-filter-health; then
  echo 'health check missed upstream version drift' >&2
  exit 1
fi
grep -q '^fleet_tailscale_endpoint_filter_healthy 0$' /var/lib/prometheus/node-exporter/tailscale-endpoint-filter.prom
/usr/local/libexec/tailscaled-endpoint-filter-wrapper 300 </dev/null >/dev/null 2>&1 &
fallback=$!
sleep 0.2
[ "$(readlink "/proc/$fallback/exe")" != /opt/tailscale-endpoint-filter/tailscaled-filtered ]
kill "$fallback" 2>/dev/null || true
kill "$(cat /tmp/filter-pid)" 2>/dev/null || true
echo "isolated canary install, upgrade, rollback, commit and version-drift fallback passed for $release"
