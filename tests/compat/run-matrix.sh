#!/usr/bin/env bash
#
# run-matrix.sh — SRTLA compatibility integration harness.
#
# Drives a real end-to-end bonded-stream run for each (sender x receiver) pair
# and decides PASS/FAIL against objective criteria measured by the mock SRT
# endpoint (srt-sink) and the receiver's own log:
#
#     SENDER (srtla_send + MPEG-TS feed) --SRTLA--> RECEIVER (srtla_rec) --SRT--> srt-sink
#
#   "ours" sender/receiver  -> locally-built binaries from the CMake build dir
#                              (built with -DBUILD_COMPAT_TESTS=ON).
#   external sender/receiver -> the pinned Docker images from tests/compat/docker
#                               (compat/<name>), run on the host network.
#
# Pass criteria (per pair, scenario=stream):
#   1. first byte <= 10000 ms from sink start (+ local registration marker)
#   2. bytes_received >= 1000        (srt-sink)
#   3. disconnects == 0              (srt-sink, measurement window only)
#   4. clean teardown                (SIGTERM honoured, no SIGKILL/137, sink exit 0)
#
# Results are written to tests/compat/results/<pair>/result.json (gitignored).
#
# Usage:
#   run-matrix.sh --pair <sender>x<receiver> [options]
#   run-matrix.sh --sender <name> --receiver <name> [options]
#   run-matrix.sh --tier blocking|informational|all [options]
#
# Options:
#   --pair <s>x<r>     Run a single pair by harness token (e.g. belabox-senderxours,
#                      oursxours).
#   --sender <name>    With --receiver: run a single pair addressed by its
#   --receiver <name>  matrix.yaml names (e.g. --sender ceralive-srtla-send-rs
#                      --receiver ours). This is the CI-matrix fan-out entry point —
#                      the names map to harness tokens via the same table the --tier
#                      path uses, so no token aliasing has to leak into the workflow.
#                      Tier is resolved from matrix.yaml.
#   --tier <t>         Run every matrix.yaml pair of tier blocking|informational|all.
#   --validate-only    Validate the registry (matrix.yaml) and every committed A/B
#                      scenario document against the harness schema, then exit.
#                      Runs no stream, needs no docker/ffmpeg/build dir.
#   --scenario <name>  stream (default, healthy) | port-mismatch (negative/broken).
#   --duration <sec>   Measurement window length (default 20).
#   --keep-logs        Keep all per-run logs even on PASS (default: prune logs on PASS).
#   --build-dir <dir>  Directory holding the local srtla binaries + helpers.
#   -h, --help         This help.
#
# Environment:
#   SRTLA_BUILD_DIR    Same as --build-dir.
#
set -uo pipefail

# --------------------------------------------------------------------------- #
# Locations                                                                    #
# --------------------------------------------------------------------------- #
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/../.." >/dev/null 2>&1 && pwd)"
RESULTS_DIR="${SCRIPT_DIR}/results"
MATRIX_YAML="${SCRIPT_DIR}/matrix.yaml"

# Max end-to-end first-byte latency that still counts as a timely handshake.
# On localhost a real handshake is sub-second; the 3-5 s we observe is SRT
# warm-up. 10 s absorbs CI scheduling jitter (a loaded runner pushed go-srtla to
# 5.3 s) without masking a stalled handshake — bytes/disconnect checks catch that.
HANDSHAKE_MAX_MS=10000

log()  { printf '%s\n' "$*" >&2; }
die()  { printf 'run-matrix: %s\n' "$*" >&2; exit 2; }
now_ms() { python3 -c 'import time; print(time.monotonic_ns() // 1000000)'; }

# --------------------------------------------------------------------------- #
# Defaults / CLI                                                               #
# --------------------------------------------------------------------------- #
TIER=""
PAIR=""
SENDER_NAME=""
RECEIVER_NAME=""
SCENARIO="stream"
DURATION=20
KEEP_LOGS=0
BUILD_DIR="${SRTLA_BUILD_DIR:-}"

# --validate-only is answered before anything else so a schema check works on a
# bare checkout (no docker, no ffmpeg, no build dir) — the acceptance gate for
# the committed scenario documents runs in exactly that environment.
for _arg in "$@"; do
  if [[ "$_arg" == "--validate-only" ]]; then
    exec python3 "${SCRIPT_DIR}/validate-matrix.py"
  fi
done

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tier)      TIER="${2:?--tier needs a value}"; shift 2 ;;
    --pair)      PAIR="${2:?--pair needs a value}"; shift 2 ;;
    --sender)    SENDER_NAME="${2:?--sender needs a value}"; shift 2 ;;
    --receiver)  RECEIVER_NAME="${2:?--receiver needs a value}"; shift 2 ;;
    --scenario)  SCENARIO="${2:?--scenario needs a value}"; shift 2 ;;
    --duration)  DURATION="${2:?--duration needs a value}"; shift 2 ;;
    --keep-logs) KEEP_LOGS=1; shift ;;
    --build-dir) BUILD_DIR="${2:?--build-dir needs a value}"; shift 2 ;;
    -h|--help)   sed -n '2,50p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *)           die "unknown argument '$1' (try --help)" ;;
  esac
done

SELECT_BY_NAME=0
[[ -n "$SENDER_NAME" || -n "$RECEIVER_NAME" ]] && SELECT_BY_NAME=1
[[ "$SELECT_BY_NAME" -eq 0 || ( -n "$SENDER_NAME" && -n "$RECEIVER_NAME" ) ]] \
  || die "--sender and --receiver must be given together"
_modes=0
[[ -n "$PAIR" ]]            && _modes=$((_modes + 1))
[[ "$SELECT_BY_NAME" -eq 1 ]] && _modes=$((_modes + 1))
[[ -n "$TIER" ]]           && _modes=$((_modes + 1))
[[ "$_modes" -eq 1 ]] \
  || die "specify exactly one of: --pair <s>x<r>, --sender <name> --receiver <name>, or --tier <t>"
case "$SCENARIO" in stream|port-mismatch) ;; *) die "unknown --scenario '$SCENARIO'";; esac
[[ "$DURATION" =~ ^[0-9]+$ && "$DURATION" -ge 1 ]] || die "--duration must be a positive integer"

for tool in docker ffmpeg jq; do
  command -v "$tool" >/dev/null 2>&1 || die "required tool '$tool' not found in PATH"
done

# --------------------------------------------------------------------------- #
# Resolve the local build directory (ours binaries + helpers).                #
# --------------------------------------------------------------------------- #
resolve_build_dir() {
  local candidates=()
  [[ -n "$BUILD_DIR" ]] && candidates+=("$BUILD_DIR")
  candidates+=("${REPO_ROOT}/build" "/tmp/srtla-build")
  local d
  for d in "${candidates[@]}"; do
    if [[ -x "${d}/srtla_rec" && -x "${d}/srtla_send" \
       && -x "${d}/tests/compat/srt-sink/srt-sink" ]]; then
      printf '%s' "$d"; return 0
    fi
  done
  return 1
}

BUILD_DIR="$(resolve_build_dir)" || die \
  "no usable build dir (need srtla_rec, srtla_send, srt-sink). Build with:
   cmake -B build -DBUILD_COMPAT_TESTS=ON && cmake --build build -j
   then re-run, optionally with --build-dir <dir> or SRTLA_BUILD_DIR."

SRT_SINK="${BUILD_DIR}/tests/compat/srt-sink/srt-sink"
SRTLA_REC="${BUILD_DIR}/srtla_rec"
SRTLA_SEND="${BUILD_DIR}/srtla_send"
EXT_KA_PROBE="${BUILD_DIR}/tests/compat/ext-ka-probe/ext-ka-probe"

# --------------------------------------------------------------------------- #
# Token registry: token -> role / kind / docker image / matrix name / marker.  #
# "ours" is local (build dir); every external impl is a compat/* Docker image. #
# MARKER is the receiver-log line proving the SRTLA handshake completed.        #
# --------------------------------------------------------------------------- #
declare -A ROLE KIND IMAGE MATRIX MARKER

reg() { # token role kind image matrix marker
  ROLE["$1"]="$2"; KIND["$1"]="$3"; IMAGE["$1"]="$4"; MATRIX["$1"]="$5"; MARKER["$1"]="$6"
}
#    token              role      kind    image                      matrix-name           handshake marker
reg  ours               both      local   -                          ours                  "Group registered"
reg  belabox-sender     sender    docker  compat/belabox-sender      belabox-srtla-send    ""
reg  irlserver-send     sender    docker  compat/irlserver-send      irlserver-srtla-send  ""
reg  ceralive-send-rs   sender    docker  compat/ceralive-send-rs    ceralive-srtla-send-rs ""
reg  moblin-mock        sender    docker  compat/moblin-mock         moblin-mock           ""
reg  belabox-receiver   receiver  docker  compat/belabox-receiver    belabox-srtla-rec     "registered"
reg  openirl-receiver   receiver  docker  compat/openirl-receiver    openirl-receiver      "Group registered"
reg  go-srtla           receiver  docker  compat/go-srtla            go-srtla              ""
reg  go-irl             receiver  docker  compat/go-irl              go-irl                ""

# Map a matrix.yaml sender/receiver name onto a registry token.
matrix_to_token() {
  local name="$1" t
  for t in "${!MATRIX[@]}"; do
    [[ "${MATRIX[$t]}" == "$name" ]] && { printf '%s' "$t"; return 0; }
  done
  return 1
}

# Split a "<sender>x<receiver>" token on the 'x' that yields a valid
# sender-token + receiver-token (handles hyphens and the 'x' inside "belabox").
split_pair() {
  local p="$1" i left right
  for (( i=1; i<${#p}-1; i++ )); do
    [[ "${p:i:1}" == "x" ]] || continue
    left="${p:0:i}"; right="${p:i+1}"
    if [[ -n "${ROLE[$left]:-}" && "${ROLE[$left]}" =~ ^(sender|both)$ \
       && -n "${ROLE[$right]:-}" && "${ROLE[$right]}" =~ ^(receiver|both)$ ]]; then
      printf '%s %s\n' "$left" "$right"; return 0
    fi
  done
  return 1
}

# --------------------------------------------------------------------------- #
# Per-run process / container tracking + cleanup.                              #
# --------------------------------------------------------------------------- #
declare -A RUN_PIDS=() RUN_CONTAINERS=()
launching=0
pending_signal=0

# A trap can run between '&' and saving $!. Defer exit until we own the PID.
launch() {
  local -n child=$1
  shift
  launching=1
  "$@" &
  child=$!
  RUN_PIDS[$child]=1
  launching=0
  if (( pending_signal )); then exit "$pending_signal"; fi
}

interrupted() {
  if (( launching )); then pending_signal=$1; else exit "$1"; fi
}

# One monotonic domain with srt-sink. Wall time is for the report date only.
phase() {
  local ms
  ms="$(now_ms)" && [[ "$ms" =~ ^[0-9]+$ ]] || return 1
  printf '{"%s_ms":%s}\n' "$1" "$ms" >> "$phase_log" || return 1
  log "    $1 monotonic_ms=$ms"
}

engine() { timeout -k 2 30 docker "$@"; }

# Create a stopped container only. No entrypoint or endpoint runs here.
prepare_container() {
  local -n container=$1
  local role=$2 identity=$3 uuid id created
  shift 3
  read -r uuid < /proc/sys/kernel/random/uuid || return 1
  container="compat-$role-$uuid"
  # Track the unique name even when create is interrupted before returning an ID.
  RUN_CONTAINERS[$container]=pending
  id="$(engine create --init --name "$container" --pull=never --network host "$@" "$identity")" || return 1
  [[ $id =~ ^[0-9a-f]{64}$ ]] || return 1
  created="$(engine ps -aq --no-trunc --filter "name=^/${container}$")" || return 1
  [[ $created == "$id" ]] || return 1
  RUN_CONTAINERS[$container]=$id
  container=$id
}

# Return 1 only for an empty port. Ambiguous/foreign ownership is a hard error.
socket_owner() {
  local port=$1 pid=$2 container=$3 token=$4 sockets inode owner start binary
  sockets="$(timeout -k 1 2 ss -HuanepO "sport = :$port")" || return 2
  [[ -n "$sockets" ]] || return 1
  [[ "$sockets" != *$'\n'* && $sockets =~ :${port}[[:space:]] &&
     $sockets =~ [[:space:]]ino:([1-9][0-9]*)[[:space:]] ]] || return 2
  inode=${BASH_REMATCH[1]}
  if [[ -n $pid ]]; then
    kill -0 "$pid" 2>/dev/null || return 2
    [[ $sockets == *"pid=$pid,"* && ${sockets#*pid=} != *pid=* ]] || return 2
    start="$(awk '$3 != "Z" {print $22}' "/proc/$pid/stat")" || return 2
    owner="$pid:$start:$inode"
  else
    case "$token" in
      go-irl|go-srtla|moblin-mock) binary=$token ;;
      *) if [[ $port == "$SRTLA_PORT" ]]; then binary=srtla_rec; else binary=srtla_send; fi ;;
    esac
    owner="$(engine exec -i -w /proc "$container" sh -s -- "$inode" "$binary" \
      < "$SCRIPT_DIR/lib/udp-owner.sh")" || return 2
  fi
  [[ $owner =~ ^[1-9][0-9]*:[0-9]+:$inode$ ]] || return 2
  if [[ -n ${owners[$port]:-} ]]; then
    [[ ${owners[$port]} == "$owner" ]] || return 2
  else
    owners[$port]=$owner
    log "    UDP $port $token pid:start_ticks:inode=$owner"
  fi
}

wait_ready() {
  local port=$1 pid=$2 deadline now
  now="$(now_ms)" || return 1
  deadline=$((now + HANDSHAKE_MAX_MS))
  while (( now < deadline )); do
    if [[ -n "$pid" ]] && ! kill -0 "$pid" 2>/dev/null; then return 1; fi
    if [[ $port != "$SINK_PORT" ]] || grep -qF "srt-sink: listening on 127.0.0.1:$port " "$sink_log"; then
      if socket_owner "$@"; then return 0; elif [[ $? == 2 ]]; then return 1; fi
    fi
    sleep 0.05
    now="$(now_ms)" || return 1
  done
  return 1
}

kill_pid() { # pid  -> SIGTERM, return its exit code (143 on SIGTERM)
  local pid="$1" code
  kill -TERM "$pid" 2>/dev/null
  if ! timeout -k 1 6 tail --pid="$pid" -s 0.05 -f /dev/null; then
    kill -KILL "$pid" 2>/dev/null
    cleanup_ok=false
  fi
  wait "$pid" 2>/dev/null; code=$?
  unset 'RUN_PIDS[$pid]'
  return "$code"
}

stop_container() {
  local name=$1 identity=$2 logfile=$3 state
  local code=-1
  engine stop -t 5 "$name" >/dev/null || cleanup_ok=false
  if state="$(engine inspect -f '{{.State.Status}} {{.State.ExitCode}} {{.Image}}' "$name")" &&
     [[ $state =~ ^exited\ (0|[1-9][0-9]{0,2})\ (sha256:[0-9a-f]{64})$ ]] &&
     [[ ${BASH_REMATCH[2]} == "$identity" && ${BASH_REMATCH[1]} -le 255 ]]; then
    code=${BASH_REMATCH[1]}
  else
    log "    invalid final inspection: $name"
    cleanup_ok=false
  fi
  printf -v "$4" '%s' "$code"
  engine logs "$name" >"$logfile" 2>&1 || cleanup_ok=false
}

cleanup_all() {
  local p c remaining id
  for p in "${!RUN_PIDS[@]}"; do kill_pid "$p"; done
  for c in "${!RUN_CONTAINERS[@]}"; do
    id=${RUN_CONTAINERS[$c]}
    if [[ $id == pending ]]; then
      if ! id="$(engine ps -aq --no-trunc --filter "name=^/${c}$")"; then
        cleanup_ok=false
        continue
      fi
      if [[ -z $id ]]; then unset 'RUN_CONTAINERS[$c]'; continue; fi
      [[ $id =~ ^[0-9a-f]{64}$ ]] || { cleanup_ok=false; continue; }
    fi
    # A signal can land after removal but before the shell clears the ledger.
    RUN_CONTAINERS[$c]=pending
    if engine rm -f "$id" >/dev/null &&
       remaining="$(engine ps -aq --filter "name=^/${c}$")" && [[ -z "$remaining" ]]; then
      unset 'RUN_CONTAINERS[$c]'
    else
      log "    failed to remove $c"
      cleanup_ok=false
    fi
  done
}
trap 'trap "" HUP INT TERM; cleanup_all' EXIT
trap 'interrupted 130' INT
trap 'interrupted 143' TERM
trap 'interrupted 129' HUP

startup_failed() {
  log "    FAIL $pair: $1"
  cleanup_all
  phase cleanup_end || die "phase log"
  jq -n --arg pair "$pair" --arg reason "$1" --argjson cleanup "$cleanup_ok" \
    --arg sender "$sender" --arg receiver "$receiver" --arg tier "$tier" --arg scenario "$SCENARIO" \
    --arg tx "$tx_id" --arg rx "$rx_id" --slurpfile phases "$phase_log" \
    '{pair:$pair,sender:$sender,receiver:$receiver,tier:$tier,scenario:$scenario,
      pass:false,reason:$reason,cleanup_ok:$cleanup,
      endpoints:{sender:$tx,receiver:$rx},phases:($phases|add)}' > "$outdir/result.json"
  [[ "$cleanup_ok" == true ]] || die "cleanup failed for $pair"
}

# Only SIGKILL (137 = ignored SIGTERM past docker stop's grace) fails teardown.
# Other non-zero codes are expected here: ffmpeg yields 1/255 because sink-first
# teardown removes its downstream mid-stream. Real failures fail bytes/handshake.
is_clean_exit() {
  local c="$1"
  [[ "$c" =~ ^[0-9]+$ ]] || return 1
  [[ "$c" -ne 137 ]]
}

# --------------------------------------------------------------------------- #
# Run one pair. Echoes PASS/FAIL; returns 0 on PASS, 1 on FAIL, 3 on skip.     #
# --------------------------------------------------------------------------- #
run_pair() {
  local sender="$1" receiver="$2" tier="$3"
  local pair="${sender}x${receiver}"
  local outdir="${RESULTS_DIR}/${pair}"
  rm -rf "$outdir" || die "cannot reset $outdir"
  mkdir -p "$outdir" || die "cannot create $outdir"
  local phase_log="$outdir/phases.jsonl" cleanup_ok=true
  local -A owners=()
  local tx_id="" rx_id="" rx_cname="" tx_cname=""
  phase prepare || die "cannot start phase log"

  # Distinct ports per role; UDP/SRT so re-use across sequential pairs is safe.
  local SINK_PORT=4101 SRTLA_PORT=5101 LOCAL_SRT_PORT=6101
  local target_srtla_port="$SRTLA_PORT"
  [[ "$SCENARIO" == "port-mismatch" ]] && target_srtla_port=$((SRTLA_PORT + 1))

  # Verify required Docker images exist up-front (skip with a clear message).
  local tok identity path status
  for tok in "$sender" "$receiver"; do
    if [[ "${KIND[$tok]}" == "docker" ]]; then
      identity="$(engine image inspect --format '{{.Id}}' "${IMAGE[$tok]}" 2>"$outdir/image.err")"
      status=$?
      if [[ $status != 0 ]]; then
        local diagnostic
        diagnostic=$(<"$outdir/image.err")
        if [[ $status != 1 || -n $identity ||
              ( $diagnostic != "Error response from daemon: No such image: ${IMAGE[$tok]}" &&
                $diagnostic != "Error: No such image: ${IMAGE[$tok]}" &&
                $diagnostic != "Error: No such object: ${IMAGE[$tok]}" ) ]]; then
          startup_failed "image inspection failed: $tok"
          return 1
        fi
        log "SKIP ${pair}: docker image '${IMAGE[$tok]}' not built"
        printf '{"pair":"%s","skipped":true,"reason":"image %s not built"}\n' \
          "$pair" "${IMAGE[$tok]}" > "${outdir}/result.json" || return 1
        return 3
      fi
    else
      path=$SRTLA_SEND
      [[ -n "$tx_id" ]] && path=$SRTLA_REC
      identity="$(timeout -k 2 30 sha256sum "$path")" || { startup_failed "binary hash"; return 1; }
      identity="sha256:${identity%% *}"
    fi
    [[ $identity =~ ^sha256:[0-9a-f]{64}$ ]] || { startup_failed "invalid endpoint identity"; return 1; }
    if [[ -z "$tx_id" ]]; then tx_id=$identity; else rx_id=$identity; fi
  done
  log "    $pair sender=$tx_id receiver=$rx_id"
  local port sockets
  local ports=("$SINK_PORT" "$SRTLA_PORT" "$LOCAL_SRT_PORT")
  [[ $SCENARIO == port-mismatch ]] && ports+=("$target_srtla_port")
  for port in "${ports[@]}"; do
    if ! sockets="$(timeout -k 1 2 ss -HuanepO "sport = :$port")" || [[ -n $sockets ]]; then
      startup_failed "UDP port $port busy or unreadable"
      return 1
    fi
  done
  if [[ "${KIND[$receiver]}" == docker ]]; then
    prepare_container rx_cname rx "$rx_id" \
      -e SRTLA_PORT="$SRTLA_PORT" -e SRT_TARGET_HOST=127.0.0.1 \
      -e SRT_TARGET_PORT="$SINK_PORT" || { startup_failed "receiver create"; return 1; }
  fi
  if [[ "${KIND[$sender]}" == docker ]]; then
    prepare_container tx_cname tx "$tx_id" \
      -e RECEIVER_HOST=127.0.0.1 -e RECEIVER_PORT="$target_srtla_port" \
      -e LOCAL_SRT_PORT="$LOCAL_SRT_PORT" -e IPS=127.0.0.1 || { startup_failed "sender create"; return 1; }
  else
    printf '127.0.0.1\n' > "${outdir}/ips.txt" || { startup_failed "sender input"; return 1; }
  fi

  local sink_log="${outdir}/sink.log"  sink_json="${outdir}/sink.json"
  local rx_log="${outdir}/receiver.log" tx_log="${outdir}/sender.log"
  local ff_log="${outdir}/ffmpeg.log"  probe_log="${outdir}/probe.log"
  local rx_marker="${MARKER[$receiver]}"

  log "==> ${pair}  (tier=${tier} scenario=${SCENARIO} duration=${DURATION}s)"

  # 1) srt-sink — start first; self-times-out well after the window as a guard.
  phase sink_launch || die "phase log"
  local sink_pid
  launch sink_pid "$SRT_SINK" --port "$SINK_PORT" --host 127.0.0.1 --result "$sink_json" \
              --duration $((DURATION + 20)) >"$sink_log" 2>&1
  wait_ready "$SINK_PORT" "$sink_pid" "" sink || { startup_failed "sink not listening"; return 1; }
  phase sink_ready || die "phase log"

  # 2) receiver
  local rx_pid=""
  phase receiver_start || die "phase log"
  if [[ "${KIND[$receiver]}" == "local" ]]; then
    launch rx_pid "$SRTLA_REC" --srtla_port "$SRTLA_PORT" --srt_hostname 127.0.0.1 \
                 --srt_port "$SINK_PORT" --log_level trace >"$rx_log" 2>&1
  else
    engine start "$rx_cname" >/dev/null || { startup_failed "receiver start"; return 1; }
  fi
  phase receiver_launched || die "phase log"
  wait_ready "$SRTLA_PORT" "$rx_pid" "$rx_cname" "$receiver" || { startup_failed "receiver not bound"; return 1; }
  phase receiver_ready || die "phase log"

  # 3) sender — record the moment we start it for handshake timing.
  phase sender_start || die "phase log"
  local t_send_ms; t_send_ms="$(now_ms)" || die "clock"
  local tx_pid="" ff_pid=""
  if [[ "${KIND[$sender]}" == "local" ]]; then
    launch tx_pid "$SRTLA_SEND" "$LOCAL_SRT_PORT" 127.0.0.1 "$target_srtla_port" \
                  "${outdir}/ips.txt" >"$tx_log" 2>&1
  else
    engine start "$tx_cname" >/dev/null || { startup_failed "sender start"; return 1; }
  fi
  phase sender_launched || die "phase log"
  wait_ready "$LOCAL_SRT_PORT" "$tx_pid" "$tx_cname" "$sender" || { startup_failed "sender not bound"; return 1; }
  phase sender_ready || die "phase log"
  if [[ "${KIND[$sender]}" == "local" ]]; then
    launch ff_pid ffmpeg -hide_banner -loglevel warning -re \
      -f lavfi -i testsrc2=size=320x240:rate=25 \
      -c:v mpeg2video -b:v 1M -f mpegts \
      "srt://127.0.0.1:${LOCAL_SRT_PORT}?mode=caller&transtype=live" \
      >"$ff_log" 2>&1
  fi

  # 3b) ours x ours: drive the receiver's *extended* keepalive path with a real
  # extended keepalive (our srtla_send only emits the bare 2-byte variant). Runs
  # in the background so it does not delay handshake-marker timing.
  local ext_ka_attempted=0

  # 4) Monitor the window; record the first handshake-marker sighting.
  local handshake_ms=-1 end_ms now probe_at
  phase monitor_start || die "phase log"
  now="$(now_ms)" || die "clock"
  end_ms=$((now + DURATION * 1000))
  probe_at=$((now + 2000))
  while (( now < end_ms )); do
    if [[ $ext_ka_attempted == 0 && $now -ge $probe_at && "$SCENARIO" == stream &&
          "$sender" == ours && "$receiver" == ours && -x "$EXT_KA_PROBE" ]]; then
      ext_ka_attempted=1
      local probe_pid
      launch probe_pid "$EXT_KA_PROBE" --host 127.0.0.1 --port "$SRTLA_PORT" --count 5 >"$probe_log" 2>&1
      log "    extended keepalive probe pid=$probe_pid"
    fi
    if [[ "$handshake_ms" -lt 0 && -n "$rx_marker" ]] \
       && grep -q -- "$rx_marker" "$rx_log" 2>/dev/null; then
      handshake_ms=$((now - t_send_ms))
    fi
    sleep 0.5
    now="$(now_ms)" || die "clock"
  done
  phase monitor_end || die "phase log"
  local monitor_ok=true pid
  for pid in "$sink_pid" "$rx_pid" "$tx_pid" "$ff_pid"; do
    if [[ -n "$pid" ]] && ! kill -0 "$pid" 2>/dev/null; then monitor_ok=false; fi
  done
  socket_owner "$SINK_PORT" "$sink_pid" "" sink || monitor_ok=false
  socket_owner "$SRTLA_PORT" "$rx_pid" "$rx_cname" "$receiver" || monitor_ok=false
  socket_owner "$LOCAL_SRT_PORT" "$tx_pid" "$tx_cname" "$sender" || monitor_ok=false

  # 5) Teardown — SINK FIRST so an intentional sender stop is not miscounted
  #    as a mid-stream disconnect, then sender, then receiver.
  local sink_code; kill_pid "$sink_pid"; sink_code=$?

  local sender_code=-1 receiver_code=-1
  if [[ "${KIND[$sender]}" == "local" ]]; then
    kill_pid "$ff_pid"
    kill_pid "$tx_pid"; sender_code=$?
  else
    stop_container "$tx_cname" "$tx_id" "$tx_log" sender_code
  fi

  if [[ "${KIND[$receiver]}" == "local" ]]; then
    kill_pid "$rx_pid"; receiver_code=$?
  else
    stop_container "$rx_cname" "$rx_id" "$rx_log" receiver_code
  fi
  cleanup_all
  phase cleanup_end || die "phase log"

  # 6) Gather metrics from the sink result + receiver log.
  local bytes first_byte disc sdur metrics
  if metrics="$(jq -ser '
      select(length == 1) | .[0] |
      [.bytes_received,.first_byte_ms,.disconnects,.duration_ms,.start_ms,.accept_ms,.receive_end_ms] |
      select(all(.[]; type == "number" and floor == . and . >= -1 and . < 9007199254740992)) |
      @tsv' "$sink_json")"; then
    local start accept receive_end
    read -r bytes first_byte disc sdur start accept receive_end <<< "$metrics"
    jq -cn --argjson start "$start" --argjson accept "$accept" --argjson first "$first_byte" \
      --argjson end_ms "$receive_end" \
      '{sink_start_ms:$start,srt_accept_ms:$accept,receive_end_ms:$end_ms,
        first_recv_ms:(if $first < 0 then null else $start+$first end)}' >> "$phase_log" || die "phase log"
    jq -se --argjson duration "$sdur" --argjson window "$DURATION" 'add |
      .monitor_end_ms - .monitor_start_ms >= $window * 1000 and
      .monitor_end_ms <= .receive_end_ms and .receive_end_ms <= .sink_start_ms + $duration and
      .sink_start_ms + $duration <= .cleanup_end_ms' "$phase_log" >/dev/null || monitor_ok=false
  else
    bytes=0 first_byte=-1 disc=-1 sdur=0
    monitor_ok=false
  fi

  local marker_found=false
  [[ -n "$rx_marker" ]] && grep -q -- "$rx_marker" "$rx_log" 2>/dev/null && marker_found=true

  local ext_ka=false
  grep -q "Per-connection keepalive" "$rx_log" 2>/dev/null && ext_ka=true

  # ---- criteria ----
  local handshake_ok=false bytes_ok=false disc_ok=false teardown_ok=false
  # handshake proof = end-to-end first byte within 10s: data cannot cross
  # srtla_rec without a completed REG1/REG2/REG3 registration. For our OWN
  # receiver we additionally require the registration log marker (we own that
  # line). We do NOT gate on an external impl's exact log wording — that tests
  # their logging, not interop; marker_found is still recorded for visibility.
  # Falsifiability is preserved: --scenario port-mismatch yields no first byte.
  if [[ "$first_byte" -ge 0 && "$first_byte" -le "$HANDSHAKE_MAX_MS" &&
        "$first_byte" -le "$sdur" ]] &&
     jq -se 'add | .sink_launch_ms <= .sink_start_ms and .sink_start_ms <= .sink_ready_ms and
       .sender_start_ms <= .srt_accept_ms and .srt_accept_ms <= .first_recv_ms and
       .first_recv_ms <= .monitor_end_ms' "$phase_log" >/dev/null; then
    if [[ "${KIND[$receiver]}" == "local" ]]; then
      [[ -z "$rx_marker" || "$marker_found" == true ]] && handshake_ok=true
    else
      handshake_ok=true
    fi
  fi
  [[ "$bytes" -ge 1000 ]] && bytes_ok=true
  [[ "$disc" -eq 0 ]] && disc_ok=true
  if [[ "$cleanup_ok" == true && "$sink_code" -eq 0 ]] && is_clean_exit "$sender_code" \
     && is_clean_exit "$receiver_code"; then teardown_ok=true; fi

  local pass=false
  [[ "$monitor_ok" == true && "$handshake_ok" == true && "$bytes_ok" == true \
     && "$disc_ok" == true && "$teardown_ok" == true ]] && pass=true

  # 7) Compose the per-pair result.json.
  jq -n \
    --arg pair "$pair" --arg sender "$sender" --arg receiver "$receiver" \
    --arg tier "$tier" --arg scenario "$SCENARIO" \
    --slurpfile phases "$phase_log" --arg tx "$tx_id" --arg rx "$rx_id" \
    --argjson cleanup "$cleanup_ok" --argjson monitored "$monitor_ok" \
    --arg so "${owners[$SINK_PORT]}" --arg ro "${owners[$SRTLA_PORT]}" --arg to "${owners[$LOCAL_SRT_PORT]}" \
    --argjson pass "$pass" \
    --argjson handshake_ok "$handshake_ok" --argjson bytes_ok "$bytes_ok" \
    --argjson disc_ok "$disc_ok" --argjson teardown_ok "$teardown_ok" \
    --arg marker "$rx_marker" --argjson marker_found "$marker_found" \
    --argjson handshake_ms "$handshake_ms" --argjson hmax "$HANDSHAKE_MAX_MS" \
     --argjson bytes "$bytes" --argjson first_byte "$first_byte" \
    --argjson disc "$disc" --argjson sdur "$sdur" \
    --argjson ext_ka "$ext_ka" --argjson ext_ka_attempted "$ext_ka_attempted" \
    --argjson sink_code "$sink_code" --argjson sender_code "$sender_code" \
    --argjson receiver_code "$receiver_code" \
    --argjson duration "$DURATION" \
    --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{
      pair:$pair, sender:$sender, receiver:$receiver, tier:$tier,
      scenario:$scenario, pass:$pass,
      endpoints:{sender:$tx,receiver:$rx},phases:($phases|add),cleanup_ok:$cleanup,
      owners:{sink:$so,receiver:$ro,sender:$to},
      criteria:{monitor_ok:$monitored,handshake_ok:$handshake_ok, bytes_ok:$bytes_ok,
                disconnects_ok:$disc_ok, teardown_ok:$teardown_ok},
      handshake:{marker:$marker, marker_found:$marker_found,
                 handshake_ms:$handshake_ms, max_ms:$hmax},
      sink:{bytes_received:$bytes, first_byte_ms:$first_byte,
            disconnects:$disc, duration_ms:$sdur},
      extended_ka_detected:$ext_ka, extended_ka_probe_run:($ext_ka_attempted==1),
      exit_codes:{sink:$sink_code, sender:$sender_code, receiver:$receiver_code},
      duration_sec:$duration, timestamp:$ts
    }' > "${outdir}/result.json" || die "could not write pair result"
  jq -c '{phases,endpoints,exit_codes,cleanup_ok}' "${outdir}/result.json" >&2
  [[ ${#RUN_CONTAINERS[@]} == 0 ]] || die "container removal failed for $pair"

  # 8) Prune logs on PASS unless --keep-logs.
  if [[ "$pass" == true && "$KEEP_LOGS" -eq 0 ]]; then
    rm -f "$sink_log" "$rx_log" "$tx_log" "$ff_log" "$probe_log" "${outdir}/ips.txt"
  fi

  if [[ "$pass" == true ]]; then
    log "    PASS  bytes=${bytes} first_byte_ms=${first_byte} disc=${disc} ext_ka=${ext_ka}"
    return 0
  else
    log "    FAIL  bytes=${bytes} first_byte_ms=${first_byte} disc=${disc}" \
        "handshake_ok=${handshake_ok} bytes_ok=${bytes_ok} disc_ok=${disc_ok} teardown_ok=${teardown_ok} monitor_ok=${monitor_ok}" \
        "(exit sink=${sink_code} sender=${sender_code} receiver=${receiver_code})"
    return 1
  fi
}

# --------------------------------------------------------------------------- #
# Build the list of (sender,receiver,tier) triples to run.                     #
# --------------------------------------------------------------------------- #
JOBS=()
if [[ -n "$PAIR" ]]; then
  read -r s r < <(split_pair "$PAIR") \
    || die "could not parse --pair '$PAIR' into known sender x receiver tokens"
  SENDER_NAME="${MATRIX[$s]}"
  RECEIVER_NAME="${MATRIX[$r]}"
fi
case "$TIER" in ""|all|blocking|informational) ;; *) die "unknown --tier '$TIER'";; esac

# CI and local tokens must use the same pair tier, even after a registry edit.
[[ -f "$MATRIX_YAML" ]] || die "matrix.yaml not found at $MATRIX_YAML"
command -v python3 >/dev/null 2>&1 || die "matrix.yaml requires python3"
pairs="$(python3 - "$MATRIX_YAML" <<'PY'
import sys, yaml
with open(sys.argv[1]) as f:
    m = yaml.safe_load(f)
for p in (m.get("pairs") or []):
    if p.get("tier") not in ("blocking", "informational"):
        sys.exit("invalid pair tier")
    if not all(isinstance(p.get(k), str) and p[k].split() == [p[k]]
               for k in ("sender", "receiver")):
        sys.exit("invalid pair")
    print("\t".join([p["sender"], p["receiver"], p["tier"]]))
PY
)" || die "could not read matrix pairs"
while IFS=$'\t' read -r ms mr mt; do
  [[ -n "$mt" ]] || die "incomplete matrix pair"
  if [[ -z "$TIER" ]]; then
    [[ "$ms" == "$SENDER_NAME" && "$mr" == "$RECEIVER_NAME" ]] || continue
    [[ ${#JOBS[@]} -eq 0 ]] || die "duplicate matrix pair '$ms' x '$mr'"
  elif [[ "$TIER" != all && "$mt" != "$TIER" ]]; then
    continue
  fi
  if ! st="$(matrix_to_token "$ms")" || ! rt="$(matrix_to_token "$mr")"; then
    [[ "$mt" == informational ]] || die "unknown blocking pair '$ms' x '$mr'"
    log "SKIP: unknown informational pair '$ms' x '$mr'"
    continue
  fi
  JOBS+=("$st|$rt|$mt")
done <<< "$pairs"

[[ -n "$TIER" || ${#JOBS[@]} -gt 0 ]] || die "no matrix pair '$SENDER_NAME' x '$RECEIVER_NAME'"
[[ ${#JOBS[@]} -gt 0 ]] || die "no pairs to run"

mkdir -p "$RESULTS_DIR"

# --------------------------------------------------------------------------- #
# Execute jobs sequentially; aggregate verdict.                                #
# --------------------------------------------------------------------------- #
total=0; passed=0; failed=0; skipped=0; fail_pairs=()
for job in "${JOBS[@]}"; do
  IFS='|' read -r s r t <<<"$job"
  total=$((total + 1))
  run_pair "$s" "$r" "$t"
  case $? in
    0) passed=$((passed + 1)) ;;
    3) skipped=$((skipped + 1))
       if [[ "$t" == blocking ]]; then fail_pairs+=("${s}x${r}"); fi ;;
    *) failed=$((failed + 1)); fail_pairs+=("${s}x${r}") ;;
  esac
done

log ""
log "================ compat matrix summary ================"
log "  total=${total}  passed=${passed}  failed=${failed}  skipped=${skipped}"
[[ ${#fail_pairs[@]} -gt 0 ]] && log "  failures (including blocking skips): ${fail_pairs[*]}"
log "  results: ${RESULTS_DIR}/<pair>/result.json"
log "======================================================="

[[ ${#fail_pairs[@]} -eq 0 ]] && exit 0 || exit 1
