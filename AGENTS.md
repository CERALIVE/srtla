# srtla (C receiver)

Parent: https://github.com/CERALIVE/ceralive/blob/master/AGENTS.md

<!-- workspace-hard-rules:begin -->
## Workspace hard rules (identical in every CeraLive AGENTS.md)
- Commits and PRs carry the human author only: no Co-authored-by, no AI attribution.
- Start from the updated canonical branch; rebase to update; never `reset --hard` or discard others' work.
- One focused PR per repo, opened against CERALIVE/<repo>; the root policy PR merges first.
- A repo is self-contained: no path above its root; consume @ceralive packages from the registry, never link:/file:.
- Never delete, skip or weaken a test; every behavior change ships with a test.
- A user-visible change updates docs.ceralive.tv in English and Spanish (es-419), and any ceralive.tv claim it touches, in the same release.
- AGENTS.md holds rules and routing only, within budget; contracts and history live in docs/agents/.
- Full canon: https://github.com/CERALIVE/ceralive/blob/master/AGENTS.md
<!-- workspace-hard-rules:end -->

## ROLE IN THE GROUP

CERALIVE's **hard fork** of [`irlserver/srtla`](https://github.com/irlserver/srtla), the
C++ SRTLA bonding **receiver** (`srtla_rec`). It accepts a sender's bonded uplinks,
reassembles the SRT stream and forwards it to a downstream SRT listener (in our stack,
`irl-srt-server`). The device-side sender is **not** this repo: it is the Rust
[`srtla-send-rs`](https://github.com/CERALIVE/srtla-send-rs). This repo is
**receiver-only and release-free.**

The CERALIVE layer:

- `CMakeLists.txt`: receiver-only install, `SRTLA_BUILD_TESTS` and `BUILD_COMPAT_TESTS`.
- `tests/`: the GTest handler harness and the compat/A-B harness (`tests/compat/`).
- `.github/`: CI checks, the gated image publisher, and the `compat-build` exception.
- `docs/`: receiver docs and the historical ADR-002; `.clang-tidy`.

## UPSTREAM RELATIONSHIP

Keep `src/` unchanged outside syncs and the exceptions in
[provenance](docs/agents/upstream-provenance.md).

Only one permanent remote, `origin` (`CERALIVE/srtla`). Upstream is a **transient**
remote named `irlserver`: add, fetch with an explicit refspec, pin-verify the SHA, merge
with a true merge commit, remove the remote before any push or PR. Merges are **manual
and deliberate**; no auto-sync, no bots, no scheduled update PRs. `compat-matrix.yml`'s
weekly `upstream-drift` job only *reports* new upstream commits; it changes nothing.

Exceptions: preserve bonds on server refusal; D1 (2026-12-26) permits exact NAK
matching (`src/connection/connection_group.h`, `src/utils/nak_dedup.{h,cpp}`),
unaltered SRT and ACKs (`src/protocol/{srt,srtla}_handler.cpp`) and window units
(`src/quality/quality_evaluator.cpp`) with packet and ACK parity. D1: REG1 retries
(`src/receiver_config.h`, `src/connection/connection_group.{h,cpp}`, same SRTLA
handler). Others go upstream first or in `tests/compat/patches/` for measurement.
The D21 keepalive-cadence patch is the model: `git apply --check` passes forward and
fails in reverse. CI checks forward application only.

## BUILD / GATE

```bash
git submodule update --init                       # deps/argparse
cmake -B build && cmake --build build
ctest --test-dir build --output-on-failure        # GTest harness + upstream's 2 assert() programs
cmake --install build --prefix /tmp/p && ls /tmp/p/bin   # must print: srtla_rec
bash tests/workflow-contracts.sh && bash tests/workflow-contracts-negative.sh
bash tests/compat/run-matrix.sh --validate-only
python3 tests/compat/lib/ab-verdict.py --selftest
```

`-DSRTLA_BUILD_TESTS=OFF` is what the clang-tidy lane uses. `-DBUILD_COMPAT_TESTS=ON`
builds `srt-sink` and `ext-ka-probe` for the compat scenarios. The receiver sources are
CRLF; generate patches against them with byte I/O or you get a whole-file diff.

Tests compile against the checked-in `src/`. Drop tests needing fork-only seams
(fake clock injection, identity hooks, C sender decision logic, sender telemetry).
The final comment block in `tests/CMakeLists.txt` lists each drop and why.
Do not add those seams to `src/`.

Dual-stack registration: `tests/test_dualstack_registration.cpp`.

## CI

| Workflow | Jobs | Notes |
|---|---|---|
| `build-check.yml` | AMD64 + ARM64 build, `ctest`, `Verify receiver-only install` | bounded ccache, revision-keyed |
| `static-analysis.yml` | `clang-tidy` (runs both contract scripts first), `test` | `-DSRTLA_BUILD_TESTS=OFF` for tidy |
| `compat-matrix.yml` | `harness-selftest`, `hosted-jitter`, `generate-matrix`, `compat-blocking` + gate, `compat-informational` + gate, `pcap-replay`, `upstream-drift` | matrix generated from `matrix.yaml` |
| `build-and-push.yml` | main push or manual dispatch | requires green Build Check, Static Analysis and Blocking tier on a `main` push of the exact SHA |

The canonical and default branch is `main`; the former canonical history is retained
on `legacy`. The gate workflows filter pushes and PRs to `main`.
`tests/workflow-contracts.sh` asserts
the workflow shapes (ccache bound and keys, permissions, job graph, the hosted-jitter
provenance pins); the negative script mutates each assertion and requires it to fail.
Do not weaken a job to get green, and do not add a workflow that publishes anything.

## COMPAT HARNESS (`tests/compat/`)

- `matrix.yaml` is the **single registry**: senders, receivers, pairs, scenarios,
  `ab_campaigns`, `invariants`. Every entry is addressed by exactly one of `pin:`
  (40-hex, third-party, immutable) or `ref:` (a CERALIVE canonical branch or published
  release tag). `validate-matrix.py` enforces the rule and the declared pair
  counts; `gen-ci-matrix.sh` marks each build `immutable: true|false`.
  Select images by pair endpoints, not implementation tier.
- A skipped blocking pair fails the gate. Informational image skips stay nonblocking.
- Resolve the CERALIVE sender branch once per matrix and use that commit for
  both the image cache and the **source build**. This repo consumes no
  sender release artifact and no `.deb`; if a sender ref resolution fails in CI the fix
  is the ref in `matrix.yaml`, never a skipped job.
- The sender registry and Dockerfile default use `CERALIVE/srtla-send-rs` `main`;
  the libsrt registry and build-helper default use `srt-v1.5.7+ceralive.2`.
  Completed A/B scenario documents and evidence retain their original branch names,
  SHAs and frozen rules as historical provenance, not current build defaults.
  The hosted-jitter lane's exact legacy SHA pins are likewise unchanged.
- Two **pre-registered A/B campaigns** live in `scenarios/ab-periodic-nak.yaml` (D10:
  `SRTO_PERIODICNAKGATE=1` filter vs `=2` suppress on the receiver-side libsrt) and
  `scenarios/ab-keepalive-cadence.yaml` (D21: upstream recovery-keepalive cadence vs the
  legacy patch). Each carries a frozen `rule:`; `lib/ab-verdict.py` is the **only**
  implementation of the decision, `--selftest` checks the code's thresholds against the
  prose, and `--print-rule` exists so the rule can be diffed against its source. They
  are not run by CI: one campaign at a time, on a quiesced bench host, with the disk
  floor checked first. Never edit a `rule:` after data exists.
- `lib/sender-log-metrics.py` extracts the D21 metrics from a sender debug log;
  `lib/build-libsrt-matrix.sh` builds vanilla and CERALIVE libsrt side by side for
  `srt-sink`'s `SINK_LD_LIBRARY_PATH`. `srt-sink` addresses the CERALIVE options by
  **numeric id** (118/119/120) so it compiles against stock libsrt headers and reports
  `unsupported` at runtime. Gate a `REORDERFREEZE` arm on the *readback*, not the banner.
- Privileged scenarios (`netem`) exit 77 to self-skip without `CAP_NET_ADMIN`.
- H1/G5 (v1/v2 frozen; v3 remote link plans): `docs/BENCHMARK-HARNESSES.md`.
  Run both `capacity-probe.sh --selftest` and `sender-dns.sh --selftest` in the
  compat scenarios directory. Real modes require explicit config; missing
  prerequisites exit 77 with a named reason. Keep one sender across uplinks;
  observe CeraUI at its application/cache boundary. Miami remains owner-gated.

## DOCS

| File | Content |
|---|---|
| `docs/HOW_IT_WORKS.md` | protocol, registration handshake, extended keepalive, quality model, timeouts |
| `docs/NETWORK_SETUP.md` | source routing and the ips file on the **sender** host |
| `docs/TROUBLESHOOTING.md` | failure modes, diagnostics, metrics |
| `docs/COMPATIBILITY.md` | ecosystem table, wire consensus, known issues, guarantees |
| `docs/adr/ADR-002-srt-patch-necessity.md` | historical srt-patch A/B; banner points at D10 |
| `docs/keepalive-improvements.md`, `docs/connection-info-comparison.md` | upstream design notes, untouched |

Rule A: a behaviour or structure change updates `AGENTS.md` and `README.md` in the
same PR. `README.md` is upstream's text plus one appended `CERALIVE layer` section; edit
only that section except for the server-refusal metrics correction.

## ANTI-PATTERNS

- **No other fork-local edits to `src/`.** Follow the upstream rule above.
- **No releases.** No `v*` tags, no GitHub releases, no `.deb`, no tarballs, no
  checksum files, no `publish-*` workflow. Consumers build from a git ref. Do not bump
  `project(srtla_rec VERSION …)`; there is nothing to version.
- **No C sender packaging.** The `srtla_send` target builds because upstream builds it;
  it is never installed, never packaged, never given a systemd unit. The sender is
  `srtla-send-rs`.
- **No TypeScript (or any other language) wrapper package** in this repo, and no npm
  publish. The sender's helper layer lives with the sender's consumer, not here.
- **No sender telemetry, sd_notify, structured lifecycle log markers, or identity
  hooks.** Upstream ships Prometheus (`--metrics_port`); use that.
- **No auto-sync with upstream**, and never leave the `irlserver` remote attached at
  push or PR time.
- **No scheduler or quality-evaluator tuning** (RTT tiers, jitter scoring, cadence
  changes) outside a pre-registered A/B on the harness. D1 changes no thresholds.
- **No CalVer, no version bumps of any kind** on this repo.
- **No path above the repo root in any tracked file.** CI runs this repo standalone.
- `.omo/` and the `build*` directories are untracked scratch; stage with explicit
  `git add <path>`, never `git add -A`.
