# Tailscale endpoint advertisement filter

This workstream evaluates an upstream, unmerged interface/address exclusion patch
for Linux Tailscale endpoint discovery. The stock daemon scans container bridges;
other peers may probe those unusable addresses. Retain the independent private WAN
egress guard: this patch removes configured candidates from an advertiser, not
unusable endpoints advertised by other peers.

`upstream-17762.patch` is a zero-context representation of the proposed upstream
change from <https://github.com/tailscale/tailscale/pull/17762>. Its checksum is
pinned. `build.sh` verifies the exact upstream source commit before applying it and builds a
static Linux/amd64 daemon on an approved builder using a pinned Go image. It
runs the upstream network-monitor tests plus `endpoint_filter_test.go`.

The canary installer is intentionally limited to the explicitly tested stock
releases 1.106.4, 1.104.7, 1.104.5, and 1.102.4. It refuses conflicting files, verifies the artifact hash, and arms a
five-minute local rollback before adding a systemd drop-in. An operator confirms
the canary only after independently checking peer endpoint advertisements,
Tailscale connectivity, the node's service paths, and the guard counters. A lost
session leaves the timer armed. `test-installer.sh` exercises the installer with
fake systemd in a disposable container and requires no host privileges.

The wrapper selects the patched daemon only when the vendor version and artifact
checksum match. If the package changes or the artifact fails verification, it
runs the vendor daemon instead. That preserves service availability but allows
unwanted discovery candidates to return; the existing WAN guard remains the
network safety boundary. The health timer emits a node-exporter textfile and the
Prometheus rules alert on an inactive or stale filter. The expected-runtime scrape job also alerts when a registered host has no filter metric, including a host that is unreachable or was never successfully scraped. Register each newly protected runtime in the managed monitoring inventory and verify the target; accidental removal of one target from that inventory still requires an independent inventory audit. A secondary alert remembers previously observed disappearing metrics for 24 hours. A new package version
requires a separately reviewed build, tests, and canary; this is not a promise of
automatic compatibility with future upstream updates.

Install only where the selected interface patterns are known to be container
bridges. The canary excludes `br-*`, `docker*`, and `veth*`, while leaving
physical and ordinary private LAN interfaces eligible. Review interface
ownership and version per node; do not exclude every private address or use a
single assumed interface mapping for the fleet.

The downstream sender filter also prevents discovery UDP packets to private,
carrier-grade NAT, or IPv4 link-local addresses unless the destination matches
an active directly connected subnet on an allowed interface. This retains
same-LAN discovery and avoids sending off-link private candidates to a public
default route. Public endpoints and DERP are not filtered. Private destinations
that are reachable only through a routed subnet may use public or relay paths;
verify any such deployment before enabling the filter. IPv6 is unchanged. The
interface snapshot is not a full policy-routing lookup, so the independent WAN
guard remains required.

For a host already running the previous reviewed binary, stage the new binary
and all scripts from the same reviewed commit, then use
`upgrade-canary.sh ARTIFACT SHA256 VERSION`. The script verifies the previous
build and its managed files, saves the previous binary, arms the existing local
rollback timer, and switches the daemon. Failure or a lost session restores the
previous verified filtered daemon; the WAN guard stays active. Confirm with `install-canary.sh commit`
only after checking off-link suppression, same-LAN discovery, Tailscale, the
node's service paths, and monitoring from an independent peer.

The sender-aware health script exports
`fleet_tailscale_endpoint_filter_sender_guard_active` only after verifying both
the patched daemon and its opt-in sender setting. The expected-host alert fires
if a registered node has no such metric or reports it inactive; during a staged
upgrade this correctly marks nodes still running the older advertisement-only
filter until they are upgraded.

## Tailscale 1.106.4

1.106.4 is a tested release (source commit `495fc46e0376ace00c2c941cafd9d43a7be01e73`, the commit behind tag
`v1.106.4`; `release-manifest.json` pins the artifact hash). What differs from 1.104.7:

- Upstream PR 17762 is still open and unmerged (checked 2026-12-07) and 1.106.4 ships no equivalent knob
  (`TS_AVOID_INTERFACES`, `TS_ONLY_INTERFACES` and `TS_AVOID_PREFIX` do not exist upstream). `upstream-17762.patch` applies
  unchanged: `net/netmon/state.go` is byte-identical to the file the patch was cut against.
- `sender-hook.patch` must not be used on 1.106.x. It carries no context lines, so `git apply --unidiff-zero` accepts it
  and inserts it at its old line number, which is inside `SendTo`, after `return nil`: the result does not compile.
  `sender-hook-1.106.patch` has the same four lines with context, at the same place as before (the first statement of
  `sendUDP`). `build.sh` refuses any hook that is not the first statement of `sendUDP`.
- `sendUDP` in 1.106.4 starts with `if !hasUDPTransport` where 1.102 had a `runtime.GOOS == "js"` check; the hook stays
  ahead of it. Every discovery packet still funnels through `sendAddr` and `sendUDP`; WireGuard data and netcheck use other
  writers, as before. `netmon.LocalAddresses` is still the only endpoint gatherer of magicsock (and of the peer-relay server).
- The pinned Go image is unchanged: the `go.mod` of the tag asks for 1.27.4 and the image is go1.27.4. The vendor
  `tailscaled.service` and `tailscaled.defaults` of the package are unchanged since 1.104.7, so the drop-in's `ExecStart` still matches.
- The 1.106.4 entry has no `previous_static_binary_sha256`: it is the first reviewed 1.106.4 build, so there is no
  earlier one to upgrade from, and `upgrade-canary.sh` refuses the release until a second reviewed build is added (the
  previous build's hash then goes into that field). The 1.102.4 entry is the same.
- There is no reviewed path from a node that already runs a filtered 1.104.x to 1.106.4: the package upgrade makes the wrapper
  fall back to the stock daemon (the version differs from `/etc/tailscale-endpoint-filter/version`), the health timer reports 0
  and the `TailscaleEndpointFilterDegraded` alert fires, and `install-canary.sh apply` refuses while the drop-in exists.
  Install 1.106.4 on nodes that run the stock 1.106.4 package.

Build and test each release on an approved builder (`build.sh /absolute/new-dir 1.106.4`); run the installer test once
per release, each in its own container (`test-installer.sh SOURCE_DIR 1.106.4`, as `.woodpecker.yml` does).
A release is pinned only after two independent builds (different directories, ideally different hosts) give the
same sha256. For 1.106.4 the first build learned the hash with a placeholder pin; the second ran against the real pin.
`tailscaled-wrapper.sh` and `health.sh` need no change per release: they compare the vendor version and the artifact hash
with `/etc/tailscale-endpoint-filter/{version,sha256}`, which `install-canary.sh` writes from the manifest.

### Installing 1.106.4 on a node

Pre-checks on the node (read-only): `/usr/sbin/tailscaled --version | head -1` prints `1.106.4`; no
`/etc/systemd/system/tailscaled.service.d/90-endpoint-filter.conf` and no `/etc/tailscale-endpoint-filter`; `systemctl cat
tailscaled` shows the vendor `ExecStart=/usr/sbin/tailscaled --state=... --socket=... --port=${PORT} $FLAGS` and no other
drop-in that changes `ExecStart`; `ip -br addr` shows which interfaces carry `br-*`, `docker*` and `veth*` addresses and which
private LAN interface must stay eligible; the private WAN egress guard is active; restarting tailscaled is acceptable now
(it restarts the daemon, which drops anything that depends on the tailnet for a moment).

Install, as root, from a checkout of this directory at the reviewed commit with the artifact beside it (the artifact lives
in a private release, never in this repository):

```sh
sha256sum tailscaled-filtered   # must print 063e2538d99bec9e05030945dee7b7b39f834f4c6bf6e450e992e4273d4f94d5
./install-canary.sh apply "$PWD/tailscaled-filtered" 063e2538d99bec9e05030945dee7b7b39f834f4c6bf6e450e992e4273d4f94d5 1.106.4
# within five minutes, independently of the node: peers see no br-/docker/veth address of the node, Tailscale connectivity
# and the node's service paths work, `cat <node-exporter textfile dir>/tailscale-endpoint-filter.prom` shows
# healthy 1 and sender_guard_active 1; then:
./install-canary.sh commit
# not confirmed in time, or a check fails: ./install-canary.sh rollback   (the timer does the same after five minutes)
```
