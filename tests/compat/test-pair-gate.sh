#!/usr/bin/env bash
set -euo pipefail

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/tests/compat/"{srt-sink,scenarios}
cp "$(dirname "$0")"/{matrix.yaml,run-matrix.sh,gen-ci-matrix.sh,validate-matrix.py} "$tmp/tests/compat/"
cp "$(dirname "$0")"/scenarios/ab-*.yaml "$tmp/tests/compat/scenarios/"
cd "$tmp"
export PATH="$PWD:$PATH" DOCKER_HOST=unix:///nonexistent/docker.sock
for stub in docker ffmpeg srtla_send srtla_rec tests/compat/srt-sink/srt-sink; do
  ln -s /bin/false "$stub"
done

check_skip() {
  local expected=$1 pair=$2 rc=0
  shift 2
  rm -f "tests/compat/results/$pair/result.json"
  tests/compat/run-matrix.sh --build-dir "$PWD" "$@" || rc=$?
  jq -e --arg pair "$pair" '.pair == $pair and .skipped == true and .pass != true' \
    "tests/compat/results/$pair/result.json"
  [[ $rc == "$expected" ]] || { echo "$pair: expected $expected, got $rc" >&2; exit 1; }
}

check_skip 1 ceralive-send-rsxours --sender ceralive-srtla-send-rs --receiver ours
check_skip 1 oursxbelabox-receiver --pair oursxbelabox-receiver
check_skip 0 oursxgo-irl --pair oursxgo-irl
check_skip 0 oursxgo-srtla --sender ours --receiver go-srtla
check_skip 0 oursxgo-srtla --pair oursxgo-srtla

# Change only the pair's tier, not the implementation's tier.
python3 - <<'PY'
from pathlib import Path
import yaml

path = Path("tests/compat/matrix.yaml")
matrix = yaml.safe_load(path.read_text())
pair, = (p for p in matrix["pairs"] if (p["sender"], p["receiver"]) == ("ours", "go-srtla"))
pair["tier"] = "blocking"
matrix["invariants"]["blocking_pairs"] += 1
matrix["invariants"]["informational_pairs"] -= 1
path.write_text(yaml.safe_dump(matrix))
PY
tests/compat/run-matrix.sh --validate-only
tests/compat/gen-ci-matrix.sh --tier blocking | jq -e '
  .include[] | select(.sender == "ours" and .receiver == "go-srtla" and .tier == "blocking")'
check_skip 1 oursxgo-srtla --sender ours --receiver go-srtla
check_skip 1 oursxgo-srtla --pair oursxgo-srtla
check_skip 0 oursxgo-irl --sender ours --receiver go-irl

printf '%s\n' 'pairs:' \
  '  - {sender: ours, receiver: go-irl, tier: informational}' \
  '  - {sender: ours, receiver: belabox-srtla-rec, tier: blocking}' > tests/compat/matrix.yaml
check_skip 1 oursxbelabox-receiver --tier all
check_invalid_selection() {
  local rc=0
  tests/compat/run-matrix.sh --build-dir "$PWD" --pair oursxgo-srtla || rc=$?
  [[ $rc == 2 ]]
}
check_invalid_selection
printf '  - {sender: ours, receiver: go-srtla, tier: %s}\n' blocking informational >> tests/compat/matrix.yaml
check_invalid_selection
for bad in 'sender: unknown, receiver: ours' 'sender: ours'; do
  printf 'pairs:\n  - {sender: ours, receiver: go-irl, tier: informational}\n  - {%s, tier: blocking}\n' \
    "$bad" > tests/compat/matrix.yaml
  rc=0
  tests/compat/run-matrix.sh --build-dir "$PWD" --tier all || rc=$?
  [[ $rc == 2 ]]
done
