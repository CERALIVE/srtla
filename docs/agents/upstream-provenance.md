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
change for this fix. Other non-sync PRs still require an empty `src/` diff.

| Paths | Reason |
|---|---|
| `src/protocol/srt_handler.cpp`, `src/protocol/srt_handler.h`, `src/connection/connection_group.h` | Keep uplinks on refusal, handle the old server's queued packets before forgetting its session, tell its later packets apart by SRT session and packet number, limit warnings and tolerate transient reads. |
| `src/protocol/forward_policy.h`, `src/protocol/test_forward_policy.cpp` | Distinguish refusal from congestion and fatal errors. |
| `src/metrics/prometheus.h`, `src/metrics/prometheus.cpp` | One refusal counter covers sends and reads, separate from congestion and fatal sends. |

## Other upstream-owned files

At the audited SHA, only three existing non-source paths differed from the last
merged upstream commit: `.gitignore` adds fork build and test scratch exclusions,
`CMakeLists.txt` keeps the receiver-only install and fork test targets, and `README.md`
adds the CERALIVE layer without changing the upstream text. The Dockerfile and the
upstream design notes in `docs/` matched. The image workflow also matched at that SHA;
it now differs intentionally so the fork can require same-commit checks before publishing.
