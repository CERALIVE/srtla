#!/usr/bin/env bash
# Isolated host commands for the real pair runner. No sockets or daemon.
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/tests/compat/srt-sink"
cp "$(dirname "$0")"/{matrix.yaml,run-matrix.sh} "$tmp/tests/compat/"
mkdir -p "$tmp/tests/compat/lib"
cp "$(dirname "$0")"/lib/udp-owner.sh "$tmp/tests/compat/lib/"
cd "$tmp"
REAL_PYTHON=$(command -v python3)
export REAL_PYTHON
export PATH="$tmp:/usr/bin:/bin" DOCKER_HOST=unix:///nonexistent/docker.sock
export state="$tmp/state" fault delivery

cat > stub <<'STUB'
#!/usr/bin/env bash
set -eu
tick() { echo "$(( $(<"$state/clock") + $1 ))" > "$state/clock"; }
interrupt() {
  if [[ $fault == "interrupt-$1" ]]; then
    kill -TERM "$(<"$state/runner.pid")"
  fi
}
case ${0##*/} in
  python3)
    if [[ $1 == -c && $2 == *monotonic* ]]; then cat "$state/clock"; exit; fi
    exec "$REAL_PYTHON" "$@" ;;
  sleep)
    if [[ $fault == interrupt && $1 == 0.5 && $PPID == "$(<"$state/runner.pid")" ]]; then
      kill -TERM "$PPID"
      exit 0
    fi
    if [[ $fault == unready || $fault == no-sender ]]; then tick 1000
    else tick "$(awk -v s="$1" 'BEGIN {print int(s*1000)}')"; fi
    exec /bin/sleep 0.01 ;;
  ss)
    port=${!#}; port=${port##*:}
    if [[ -f "$state/bound-$port" || $fault == stale || ($fault == busy-wrong && $port == 5102) ]]; then
      owner=''
      if [[ -s "$state/bound-$port" ]]; then
        pid=$(<"$state/bound-$port")
        [[ $fault != wrong-local || $port != 6101 ]] || pid=1
        owner="users:((\"endpoint\",pid=$pid,fd=5))"
      fi
      echo "UNCONN 0 0 0.0.0.0:$port 0.0.0.0:* $owner ino:$port sk:7"
      [[ $fault != competing || $port != 5101 ]] || echo "UNCONN 0 0 127.0.0.1:$port 0.0.0.0:* ino:77 sk:8"
    fi ;;
  srt-sink)
    echo "$$" > "$state/sink.pid"
    echo sink >> "$state/order"
    start=$(<"$state/clock")
    [[ $fault != sink-exit ]] || exit 1
    echo "$$" > "$state/bound-4101"
    echo "srt-sink: listening on 127.0.0.1:4101 (latency 200ms)" >&2
    finish() {
      first=$delivery bytes=1316 disc=0
      if [[ $fault == slow-start ]]; then first=$((delivery + $(<"$state/start-delay"))); fi
      [[ ! -e "$state/wrong" && $fault != empty ]] || { first=-1; bytes=0; }
      [[ $fault != disconnect ]] || disc=1
      [[ $fault != malformed ]] || { echo '{"bytes_received":1316}' > "$6"; exit 0; }
      accept=$((start+500))
      [[ $fault != slow-start ]] || accept=$((start+9500))
      end=$(<"$state/clock")
      [[ $fault != short ]] || end=$((end-1))
      printf '{"bytes_received":%d,"first_byte_ms":%d,"disconnects":%d,"duration_ms":%d,"start_ms":%d,"accept_ms":%d,"receive_end_ms":%d}\n' \
        "$bytes" "$first" "$disc" "$(( $(<"$state/clock") - start ))" "$start" "$accept" "$end" > "$6"
      exit 0
    }
    args=("$@")
    trap 'finish "${args[@]}"' TERM
    while :; do /bin/sleep 0.01; done ;;
  srtla_send)
    [[ $3 == 5101 ]] || touch "$state/wrong"
    echo "$$" > "$state/bound-6101"
    interrupt sender
    exec /bin/sleep 60 ;;
  srtla_rec)
    echo 'srtla_rec is now running'
    echo 'Group registered'
    echo "$$" > "$state/bound-5101"
    exec /bin/sleep 60 ;;
  ffmpeg)
    echo "$$" > "$state/feeder.pid"
    interrupt feeder
    [[ $fault != feeder-exit ]] || exit 1
    exec /bin/sleep 60 ;;
  docker)
    case $1 in
      image)
        [[ $fault != daemon ]] || { echo "daemon unavailable" >&2; exit 1; }
        case ${!#} in
          compat/ceralive-send-rs) printf 'sha256:%064d\n' 6 ;;
          *) printf 'sha256:%064d\n' 7 ;;
        esac ;;
      create)
        echo create >> "$state/order"
        [[ $fault != slow-setup ]] || tick 12000
        if [[ $* == *SRTLA_PORT=5101* ]]; then role=rx; else role=tx; fi
        [[ $* != *RECEIVER_PORT=5102* ]] || touch "$state/wrong"
        if [[ $role == rx ]]; then number=7; else number=6; fi
        [[ ${!#} == "$(printf 'sha256:%064d' "$number")" ]] || exit 2
        [[ $fault != absent ]] || exit 1
        id=$(printf '%064d' "$number")
        [[ $fault != phantom ]] || { echo "$id"; exit 0; }
        echo "$4" > "$state/compat-$id"
        interrupt create
        interrupt "$role-create"
        [[ $fault != create ]] || exit 1
        echo "$id" ;;
      start|run)
        echo start >> "$state/order"
        if [[ $1 == run ]]; then exit 0; fi
        [[ -f "$state/compat-$2" ]]
        role=tx
        [[ $2 != *7 ]] || role=rx
        interrupt start
        interrupt "$role-start"
        if [[ $role == rx ]]; then
          if [[ $fault == slow-start ]]; then tick 9000; echo 9000 > "$state/start-delay"; fi
          [[ $fault != start ]] || exit 1
          [[ $fault != unready ]] || exit 0
          port=5101 exe=srtla_rec
        else
          [[ $fault != no-sender ]] || exit 0
          port=6101 exe=srtla_send
          [[ $fault != ffmpeg-owner ]] || exe=ffmpeg
        fi
        proc="$state/$2/17"
        mkdir -p "$proc/fd"
        ln -s "/usr/local/bin/$exe" "$proc/exe"
        echo "17 ($exe) S 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1234" > "$proc/stat"
        [[ $fault != foreign ]] || port=7101
        ln -s "socket:[$port]" "$proc/fd/5"
        if [[ $role == rx ]]; then touch "$state/bound-5101"; else touch "$state/bound-6101"; fi ;;
      exec)
        [[ $2 == -i && $3 == -w && $4 == /proc ]]
        cd "$state/$5"
        shift 5
        if [[ $fault == replaced && -e checked ]]; then mv 17 18; fi
        touch checked
        exec "$@" ;;
      stop) interrupt stop; [[ $fault != stop ]] ;;
      inspect)
        [[ $fault != inspect ]] || exit 1
        [[ $fault != mismatch ]] || { printf 'exited 0 sha256:%064d\n' 8; exit 0; }
        [[ $fault != killed ]] || { printf 'exited 137 sha256:%064d\n' 7; exit 0; }
        [[ $fault != bad-state ]] || { echo 'running 0'; exit 0; }
        if [[ $* == *State.Status* ]]; then
          number=${!#}
          if [[ $fault == substitute && $number == *6 ]]; then number=7; fi
          printf 'exited 143 sha256:%064d\n' "$number"
        else echo 143; fi ;;
      ps)
        for file in "$state"/compat-*; do
          [[ -f $file ]] || continue
          if [[ $* == *"$(<"$file")"* || $* == *"${file##*compat-}"* ]]; then echo "${file##*compat-}"; fi
        done
        if [[ $fault == leftover && -e "$state/removed" ]]; then echo 'unexpected-container'; fi ;;
      rm)
        interrupt rm
        rm "$state/compat-${!#}"
        touch "$state/removed"
        [[ $fault != remove ]] ;;
      logs) echo 'Group registered' ;;
      *) exit 2 ;;
    esac ;;
  *) exit 2 ;;
esac
STUB
chmod +x stub
for name in ss python3 sleep srtla_rec srtla_send ffmpeg docker tests/compat/srt-sink/srt-sink; do
  ln -s "$tmp/stub" "$name"
done

check() {
  local sender=$1 expected=$4 scenario=stream rc=0 receiver=${5:-openirl-receiver}
  fault=$2 delivery=$3
  rm -rf "$state"
  mkdir "$state"
  echo 100000 > "$state/clock"
  [[ $fault != wrong && $fault != busy-wrong ]] || scenario=port-mismatch
  local pair="${sender}x${receiver}"
  local result="tests/compat/results/$pair/result.json"
  bash -c 'echo "$$" > "$state/runner.pid"; exec tests/compat/run-matrix.sh "$@"' runner \
    --pair "$pair" --scenario "$scenario" --duration 20 \
    --build-dir "$PWD" > "$state/log" 2>&1 || rc=$?
  echo "$pair $fault delivery=$delivery rc=$rc"
  if [[ $rc != "$expected" ]]; then cat "$state/log"; exit 1; fi
  ! compgen -G "$state/compat-*" >/dev/null || exit 1
  for file in sink.pid bound-5101 bound-6101 feeder.pid; do
    if [[ -s "$state/$file" ]] && kill -0 "$(<"$state/$file")" 2>/dev/null; then
      echo "$file not reaped" >&2
      exit 1
    fi
  done
  if [[ $fault == interrupt* ]]; then
    [[ ! -e "$result" ]]
    return
  fi
  jq -e --argjson rc "$expected" '.pass == ($rc == 0) and .skipped != true' "$result" >/dev/null
  if [[ $expected == 0 ]]; then
    jq -e --argjson first "$delivery" '
      .sink.first_byte_ms == $first and .handshake.max_ms == 10000 and
      .phases.sink_start_ms <= .phases.receiver_start_ms and
      .phases.receiver_start_ms <= .phases.receiver_ready_ms and
      .phases.receiver_ready_ms <= .phases.sender_start_ms and
      .phases.sender_start_ms <= .phases.sender_ready_ms and
      .phases.first_recv_ms == .phases.sink_start_ms + $first and
      .phases.monitor_end_ms - .phases.monitor_start_ms >= 20000 and
      .phases.receive_end_ms >= .phases.monitor_end_ms and
      .owners.receiver != null and .owners.sender != null and
      .criteria.monitor_ok and .cleanup_ok and (.endpoints.receiver | startswith("sha256:")) and
      (.endpoints.sender | startswith("sha256:"))
    ' "$result" >/dev/null
    if [[ $fault == slow-setup ]]; then
      jq -e '.phases.sink_start_ms - .phases.prepare_ms >= 12000' "$result" >/dev/null
      [[ $(head -1 "$state/order") == create ]]
      [[ $(tail -1 "$state/order") == start ]]
    fi
  fi
  case "$fault" in
    late) jq -e '.criteria.handshake_ok == false and .criteria.bytes_ok' "$result" >/dev/null ;;
    slow-start) jq -e '.sink.first_byte_ms == 11000 and .criteria.handshake_ok == false' "$result" >/dev/null ;;
    inspect|stop|remove|leftover|mismatch|killed|bad-state) jq -e '.criteria.teardown_ok == false' "$result" >/dev/null ;;
    wrong) [[ -e "$state/wrong" ]]; jq -e '.sink.first_byte_ms == -1' "$result" >/dev/null ;;
    unready) jq -e '.reason == "receiver not bound" and .cleanup_ok' "$result" >/dev/null ;;
    no-sender) jq -e '.reason == "sender not bound" and .cleanup_ok' "$result" >/dev/null ;;
    feeder-exit) jq -e '.criteria.monitor_ok == false' "$result" >/dev/null ;;
    short) jq -e '.criteria.monitor_ok == false and .criteria.handshake_ok and .criteria.bytes_ok and .criteria.teardown_ok' "$result" >/dev/null ;;
    substitute) jq -e '.criteria.teardown_ok == false and .endpoints.receiver != .endpoints.sender' "$result" >/dev/null ;;
    absent|phantom) jq -e '.reason == "receiver create" and .cleanup_ok' "$result" >/dev/null ;;
    busy-wrong) jq -e '.reason | contains("5102")' "$result" >/dev/null ;;
    replaced) jq -e '.criteria.monitor_ok == false' "$result" >/dev/null ;;
  esac
}

for sender in ceralive-send-rs ours; do
  check "$sender" inspect 2000 1
  check "$sender" slow-setup 10000 0
  check "$sender" slow-start 2000 1
  check "$sender" late 10001 1
  check "$sender" late 13292 1
  check "$sender" unready 2000 1
  check "$sender" wrong -1 1
  check "$sender" normal 2000 0
  check "$sender" wrong 2000 1
  check "$sender" busy-wrong 2000 1
  check "$sender" short 2000 1
  check "$sender" empty -1 1
done
for fault in no-sender stop disconnect stale create start daemon sink-exit malformed mismatch killed bad-state; do
  check ceralive-send-rs "$fault" 2000 1
done
check ours feeder-exit 2000 1
check ours normal 2000 0 ours
check ceralive-send-rs remove 2000 2
check ours leftover 2000 2
check ceralive-send-rs interrupt 2000 143
for fault in competing foreign ffmpeg-owner replaced substitute absent phantom; do
  check ceralive-send-rs "$fault" 2000 1
done
check ours wrong-local 2000 1
for stage in create start tx-create tx-start stop rm; do
  check ceralive-send-rs "interrupt-$stage" 2000 143
done
for stage in sender feeder stop rm; do
  check ours "interrupt-$stage" 2000 143
done
