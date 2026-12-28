# Upstream provenance

- Original fork base: `b8359bc80ce99ac4fc8f603cfa455cdd0a0a4241`.
- Last merged `irlserver/srtla` commit: `877dc16e36d3fef421f9cffd345b54a526020732`,
  the second parent of CERALIVE merge `9f9546cd0aa6946e98d866baf5e018728d732f71`.
- Audited CERALIVE `main`: `c20849831f1303eaa035ed7c6a7e017d6f2cbed6` (PR #58).

## Source

At the audited SHA, nine `src/` paths differed from the original fork base. Seven matched the last merged
upstream commit byte for byte:

| Paths | Source of the difference from the fork base |
|---|---|
| `src/metrics/prometheus.cpp`, `src/metrics/prometheus.h`, `src/metrics/test_metrics.cpp` | Upstream #13 added the forward-drop counter and its coverage. |
| `src/protocol/forward_policy.h`, `src/protocol/test_forward_policy.cpp`, `src/protocol/srt_handler.h` | Upstream #13 added the forwarding policy and its tests and updated the handler interface. |
| `src/protocol/srt_handler.cpp` | Upstream #13 changed how the receiver handles transient forward-send failures; upstream #15 fixed the clock used to record authentication failures. |

Only these two files differed from the last merged upstream commit at that SHA:

| File | Inherited CERALIVE change |
|---|---|
| `src/sender.cpp` | `2dafdf2193d796d6d509c87cf0e801f1ce75dbe7` reads the clock outside `assert()` so the legacy C sender still reads it in Release builds. That binary is built but not installed. |
| `src/utils/nak_dedup.h` | `bf7e80b57e2aa65d869bf7b43ab92e569dd820f7` adds `<cstddef>` for `size_t`. |

To reproduce the audit, run `git diff --name-status <upstream-sha> <audited-sha> -- src/`
with each upstream SHA above. Recheck this record on an upstream sync.

### Approved fork exception: SRT server refusal

Relative to `95cf49ba42389833ed201ae0896ee65aee208f02`, only these files may
change for this fix. Non-sync changes must stay within the listed exceptions.

| Paths | Reason |
|---|---|
| `src/protocol/srt_handler.cpp`, `src/protocol/srt_handler.h`, `src/connection/connection_group.h` | Keep uplinks on refusal, handle the old server's queued packets before forgetting its session, tell its later packets apart by SRT session and packet number, limit warnings and tolerate transient reads. |
| `src/protocol/forward_policy.h`, `src/protocol/test_forward_policy.cpp` | Distinguish refusal from congestion and fatal errors. |
| `src/metrics/prometheus.h`, `src/metrics/prometheus.cpp` | One refusal counter covers sends and reads, separate from congestion and fatal sends. |

### Approved fork exception: receiver media (D1, 2026-12-26)

Relative to `8ca644f359be43eab9ad409a30f359bb5d223df6`:

| Paths | Reason |
|---|---|
| `src/connection/connection_group.h`, `src/utils/nak_dedup.h`, `src/utils/nak_dedup.cpp` | Keep bounded, byte-exact report keys rather than trusting a prefix hash. Retain the 100 ms interval and one repeat for remembered reports. |
| `src/protocol/srtla_handler.cpp` | Compare the entire incoming NAK, including its destination. Send the ACK without padding. |
| `src/protocol/srt_handler.cpp` | Preserve short SRT packets from the server instead of adding zeros. |
| `src/quality/quality_evaluator.cpp` | Convert packets in flight to the window's thousandths for scoring only. No threshold or scheduling changes. |

`tests/test_receiver_media.cpp` checks the receiver on two loopback links.
The units correction requires identical forwarded packets and ACKs on replay.

### Approved fork exception: registration retries (D1, 2026-12-26)

Relative to `099d1725e6698de7b6cfde1bee721eac4bda1b60`:

| Paths | Reason |
|---|---|
| `src/receiver_config.h` | Allow 10 seconds for the first link to join. |
| `src/connection/connection_group.h`, `src/connection/connection_group.cpp` | Remember the first join even if every link drops before media arrives. |
| `src/protocol/srtla_handler.cpp` | Replay the original REG2 before allocating a slot. Enforce the original deadline between cleanup runs. |

`tests/test_registration_handshake.cpp` and `tests/test_ghost_group_eviction.cpp`
cover lost replies, identity, capacity and expiry using logical time.

## Other upstream-owned files

At the audited SHA, only three existing non-source paths differed from the last
merged upstream commit: `.gitignore` adds fork build and test scratch exclusions,
`CMakeLists.txt` keeps the receiver-only install and fork test targets, and `README.md`
adds the CERALIVE layer without changing the upstream text. The Dockerfile and the
upstream design notes in `docs/` matched. The image workflow also matched at that SHA;
it now differs intentionally so the fork can require same-commit checks before publishing.
