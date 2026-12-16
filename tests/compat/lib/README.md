# compat harness libraries

Helpers shared by the SRTLA compat scenarios. `netem.sh` is a sourceable bash
library (`source` it, call its functions, let its EXIT trap clean up); the rest
are standalone executables.

Python helpers depend on the stdlib plus PyYAML and nothing else:

```bash
python3 -m pip install -r tests/compat/lib/requirements.txt
```

| Helper | Purpose |
|--------|---------|
| `netem.sh` | veth + netns + tc-netem shaping (documented below) |
| `ab-verdict.py` | Applies a pre-registered `rule:` to a campaign's `rows.json`. The only implementation of any A/B decision. `--selftest`, `--print-rule <yaml>`, or `<rows.json> <yaml>`. |
| `sender-log-metrics.py` | Extracts the D21 per-run metrics (`survival`, `rereg`, `ttr_ms`, `censored`, `valid`) from an `srtla_send` debug log. `--selftest` runs the committed fixtures. |
| `build-libsrt-matrix.sh` | Builds vanilla (Haivision `v1.5.7`) and patched (CERALIVE SRTLA option set) libsrt side by side so `srt-sink` can be pointed at either with `SINK_LD_LIBRARY_PATH`. |

## Offline dual-stack matrix

Run `python3 -B tests/compat/lib/test_dualstack_witness.py` without privileges
for the capture, receiver metrics and decoded-picture checks. The actual
matrix is **guest only**. Use `tests/compat/dualstack-guest.sh` as the job
in a disposable offline Linux microVM with two vCPUs, Python 3.11+, iproute2,
util-linux, veth and network namespaces. Do not run it as root on a host.
Supply a read-only Rock Ridge ISO labelled `CERALIVE_TEST` containing:

* `lib/dualstack_netns.py`, `lib/dualstack_archive.py`, `lib/dualstack_witness.py` and `pcap-replay/replay.py`
  from this directory's compat tree, preserving paths;
* `native/` with `srtla_rec`, the Rust `srtla_send` with receiver pair v1,
  `srt_server`, FFmpeg with SRT and libx264, tcpdump, curl, the x86_64
  `ld-linux-x86-64.so.2` and all their shared libraries under their SONAMEs;
* `server/libsrt.so.1.5` from the server's pinned fork, selected only for SLS.

The job runs each case once. Two sender interfaces route to one receiver on
port 5000. IPv4-only, IPv6-only and mixed start independently. Family change
starts on two IPv4 links, adds the IPv6 route to the first, publishes the
new bind map and sends SIGHUP without restarting the stream or player.
Each observation window requires DATA on both paths and 75 distinct decoded
pictures (above the 60-frame minimum). The signed handoff gap is first new
DATA minus last old DATA in milliseconds; negative means overlap.

Require a zero guest exit and all four case records. Exit 77 means the
isolated environment was missing. After cleanup each case writes one
`BOND_ARCHIVE <case> <sha256> <base64>` line to the guest log even on a
failed verdict. Decode the last field, verify the compressed bytes against
the digest and inspect the tar.gz. It contains the raw pcaps, frame hash
log, metrics, maps, stats, process logs and window events available at
failure or completion. Missing archives mean incomplete evidence. Check
export locally with `python3 -B tests/compat/lib/test_dualstack_archive.py`.
This is literal-pair transport
evidence only, not a DNS, NAT64, device, carrier or release verdict.

### Why the verdict lives in a script

A campaign's decision rule is frozen in its scenario document *before* the
campaign runs, and `ab-verdict.py` is the only thing that applies it. That makes
a verdict a recomputation anyone can repeat from the committed rows, rather than
a judgement call made after seeing the numbers. `--selftest` additionally checks
that every threshold in `decision:` is restated in the frozen `rule:` text, so
the two can never drift apart silently.

## `netem.sh` — veth + netns + tc-netem network shaping

Provides deterministic, single-leg network shaping for the latency suites
(jitter, delay, reorder, loss). It is the Wave-1 dependency under the latency
scenarios.

| Function | Purpose |
|----------|---------|
| `netem_require` | Capability gate. Returns `77` (SKIP-PRIVILEGED) if not privileged. Call it first. |
| `netem_setup <name> [netem args]` | Create `ns-srtla-<name>` + a veth pair, park the peer in the netns, shape the host end with `netem <args>` (no args = passthrough). Idempotent. |
| `netem_change <name> <netem args>` | Live-replace the netem discipline (phase transitions). |
| `netem_teardown <name>` | Drop qdisc + veth + netns. Idempotent — safe to call repeatedly. |
| `netem_teardown_all` | Reap every instance this process created. |
| `netem_selfcheck` | Measure the RTT delta under `delay 100ms`; PASS iff the delta lands in `[90,130]`. |

CLI form (selfcheck / probing / ad-hoc shaping):

```bash
sudo tests/compat/lib/netem.sh selfcheck      # exit 0 on PASS, 77 if unprivileged
sudo tests/compat/lib/netem.sh require
sudo tests/compat/lib/netem.sh setup    mylink delay 80ms 10ms
sudo tests/compat/lib/netem.sh teardown mylink
```

### Why veth + netns, not loopback

`netem` on `lo` shapes both legs of a round trip, so `delay 100ms` becomes a
~200ms RTT — a 2× artifact that quietly corrupts latency assertions. A veth pair
with its far end in a private netns crosses the shaped qdisc once per direction;
shaping a single end makes RTT delta ≈ the configured one-way delay.

### CI capability verdict

`netem.sh` needs `CAP_NET_ADMIN` (real root, or mapped-root in a user+net
namespace) plus `ip`, `tc`, `ping`. `netem_require` probes this functionally.

- **GitHub Actions `ubuntu-latest` — CAPABLE.** Runners provide passwordless
  `sudo` and full VM root; veth / `ip netns` / `tc netem` are all available (the
  `compat-matrix.yml` workflow already uses `sudo apt-get`). Latency scenarios
  must run their netem steps under `sudo` there.
- **Unprivileged shells — clean skip.** `netem_require` prints a
  `SKIP-PRIVILEGED:` line and returns `77`, mirroring `pcap-replay`'s exit-77
  SKIP semantics. No partial state is created.
- **Local dev without passwordless sudo.** Exercise the identical code path via
  a mapped-root namespace:

  ```bash
  unshare -rnm bash -c 'mount -t tmpfs none /run; mkdir -p /run/netns; \
                        exec bash tests/compat/lib/netem.sh selfcheck'
  ```

  The tmpfs `/run` shim only gives `ip netns` a writable directory; the library
  source is byte-identical to the real-root path.

### Trap contract

Sourcing (or executing) `netem.sh` arms an EXIT/INT/TERM trap that runs
`netem_teardown_all`, so no qdisc or veth ever leaks — including on a raw
SIGTERM. A scenario that installs its **own** master trap *after* sourcing
`netem.sh` overrides ours and **must** call `netem_teardown_all` from its own
cleanup handler (the same way `link-drop.sh`'s `cleanup` reaps its resources).
