#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export GITHUB_OUTPUT="$tmp/output" DOCKER_HOST=unix:///nonexistent/docker.sock
export TIER=blocking DRIFT=false

# Exercise the workflow shell with only local stand-ins for the remote and image store.
git() {
  if [[ $DRIFT == true && $1 == ls-remote && $3 == HEAD ]]; then
    printf '%s\tHEAD\n' cccccccccccccccccccccccccccccccccccccccc
    return
  fi
  [[ $* == 'ls-remote --exit-code https://github.com/CERALIVE/srtla-send-rs refs/heads/main' ]] || return 2
  printf '%s\trefs/heads/main\n' "$remote"
}
docker() {
  [[ $1 == build || $1 == save || $1 == load ]] || return 2
  echo "$*"
}
export -f git docker
python3 - "$tmp" <<'PY'
from pathlib import Path
import sys
import yaml

tmp = Path(sys.argv[1])
jobs = yaml.safe_load(Path(".github/workflows/compat-matrix.yml").read_text())["jobs"]
gen = jobs["generate-matrix"]
for tier in ("blocking", "informational"):
    steps = jobs["compat-" + tier]["steps"]
    cache = next(s["with"] for s in steps if s.get("with", {}).get("path") == "/tmp/compat-images")
    build = next(s["with"] for s in steps if s.get("uses") == "./.github/actions/compat-build")
    assert build["tier"] == tier
    sha = "${{ needs.generate-matrix.outputs.sender_sha }}"
    if sha not in cache["key"] or cache.get("restore-keys") or build.get("sender_sha") != sha:
        sys.exit(f"{tier}: cache and build must use the same resolved sender SHA")
weekly = next(s["with"] for s in jobs["upstream-drift"]["steps"]
              if s.get("uses") == "./.github/actions/compat-build")
assert weekly["tier"] == "informational" and weekly["drift"] == "true"
assert gen["outputs"]["sender_sha"] == "${{ steps.sender.outputs.sha }}"
resolver = next(s["run"] for s in gen["steps"] if s.get("id") == "sender")
(tmp / "resolve").write_text(resolver)
action = yaml.safe_load(Path(".github/actions/compat-build/action.yml").read_text())
step = next(s for s in action["runs"]["steps"] if s["name"] == "Build external Docker images")
assert step["env"]["SENDER_SHA"] == "${{ inputs.sender_sha }}"
(tmp / "build").write_text(step["run"].replace("/tmp/compat-images", "$FIXTURE_CACHE"))
PY

# A sender or receiver may be needed in more than its own implementation tier.
for tier in blocking informational all; do
  pairs=$(tests/compat/gen-ci-matrix.sh --pairs --tier "$tier")
  tests/compat/gen-ci-matrix.sh --images --tier "$tier" | jq -e --argjson pairs "$pairs" '
    (map(.name) | sort) == ([$pairs.include[] | .sender, .receiver | select(. != "ours")] | unique)
  '
done

# The compatibility image checks out the forwarder, not the management stack.
openirl_sha=e9ba6a36ffaf179e92e06c7e3967637959fff363
tests/compat/gen-ci-matrix.sh --images --tier blocking | jq -e --arg sha "$openirl_sha" '
  [.[] | select(.name == "openirl-receiver") | {repo, pin, build_arg}] ==
  [{repo: "https://github.com/OpenIRL/srtla", pin: $sha, build_arg: "OPENIRL_SRTLA_REF"}]
'

export remote SENDER_SHA FIXTURE_CACHE="$tmp/cache"
mkdir "$FIXTURE_CACHE"
touch "$FIXTURE_CACHE/compat_ceralive-send-rs.tar"
for remote in aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb; do
  : > "$GITHUB_OUTPUT"
  bash -eo pipefail "$tmp/resolve"
  [[ $(<"$GITHUB_OUTPUT") == "sha=$remote" ]]
  SENDER_SHA=$remote
  bash -eo pipefail "$tmp/build" > "$tmp/log"
  grep -F -- "--build-arg REF=$remote -t compat/ceralive-send-rs " "$tmp/log"
  grep -F -- "--build-arg OPENIRL_SRTLA_REF=$openirl_sha -t compat/openirl-receiver " "$tmp/log"
  grep -F -- '=6f3925eb85b0ce75d3b28e65b12e88baed222f71 -t compat/belabox-sender ' "$tmp/log"
  tar="$FIXTURE_CACHE/compat_ceralive-send-rs-$remote.tar"
  touch "$tar"
  bash -eo pipefail "$tmp/build" > "$tmp/log"
  grep -Fx "load -i $tar" "$tmp/log"
done
TIER=informational
FIXTURE_CACHE="$tmp/info"
bash -eo pipefail "$tmp/build" > "$tmp/log"
grep -F -- "--build-arg REF=$remote -t compat/ceralive-send-rs " "$tmp/log"
tar="$FIXTURE_CACHE/compat_ceralive-send-rs-$remote.tar"
touch "$tar"
bash -eo pipefail "$tmp/build" > "$tmp/log"
grep -Fx "load -i $tar" "$tmp/log"
DRIFT=true SENDER_SHA='' bash -eo pipefail "$tmp/build" > "$tmp/log"
grep -F -- '--build-arg REF=cccccccccccccccccccccccccccccccccccccccc -t compat/ceralive-send-rs ' "$tmp/log"
if grep -E '^(load|save) ' "$tmp/log"; then exit 1; fi
TIER=blocking
FIXTURE_CACHE="$tmp/cache"
SENDER_SHA=main
if bash -eo pipefail "$tmp/build" > "$tmp/log"; then exit 1; fi
for remote in '' main deadbeef "$remote"$'\nextra'; do
  : > "$GITHUB_OUTPUT"
  if bash -eo pipefail "$tmp/resolve"; then exit 1; fi
  [[ ! -s $GITHUB_OUTPUT ]]
done
