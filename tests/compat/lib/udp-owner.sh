#!/bin/sh
# Sent on stdin to sh in the endpoint's private PID namespace, cwd /proc.
# The host sees every UDP socket but may not see root-owned descriptor links.
set -eu
inode=$1
expected=$2
owner=
for dir in [0-9]*; do
  exe=$(readlink "$dir/exe") || continue
  case "$expected" in
    moblin-mock)
      case "$exe" in */python3*) ;; *) continue ;; esac
      tr '\000' '\n' < "$dir/cmdline" | grep -Fxq /usr/local/bin/moblin_mock.py || continue ;;
    *) [ "$exe" = "/usr/local/bin/$expected" ] || continue ;;
  esac
  for fd in "$dir"/fd/*; do
    link=$(readlink "$fd") || continue
    [ "$link" = "socket:[$inode]" ] || continue
    start=$(awk '$3 != "Z" {print $22}' "$dir/stat")
    [ -n "$start" ] && [ -z "$owner" ] || exit 1
    owner="$dir:$start:$inode"
  done
done
[ -n "$owner" ] || exit 1
printf '%s\n' "$owner"
