# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
# How to run: in an offline disposable guest, python3 -B dualstack_netns.py OUT
"""Run one finite four-case matrix against PATH binaries, not mocks."""

import hashlib
import json
import os
import signal
import subprocess as sp
import sys
import time
from contextlib import ExitStack
from dataclasses import asdict
from pathlib import Path
from typing import Callable

from dualstack_witness import PAIR, PORT, InvalidEvidence, Window, frames, inspect_link, receiver, source

CASES = {
    "ipv4-only": [(4, 4)],
    "ipv6-only": [(6, 6)],
    "mixed": [(4, 6)],
    "family-change": [(4, 4), (6, 4)],
}
NS = f"bond-{os.getpid()}"
TX = ["ip", "netns", "exec", NS]
VIDEO = ["ffmpeg", "-nostdin", "-loglevel", "error", "-threads", "1"]
CONFIG = """srt {
 worker_threads 1;
 worker_connections 100;
 http_bind_addr 127.0.0.1;
 http_port 8181;
 log_file /dev/null;
 log_level info;
 pidfile /tmp/dualstack-sls.pid;
 server {
  listen_publisher_srtla 4001;
  listen_player 4000;
  latency_min 200;
  latency_max 5000;
  idle_streams_timeout 30;
  backlog 16;
  domain_player play;
  domain_publisher publish;
  app {
   app_player live;
   app_publisher live;
   allow publish 127.0.0.1;
   deny publish all;
   allow play 127.0.0.1;
   deny play all;
  }
 }
}
"""


def ip(*args: str) -> None:
    sp.run(["ip", *args], check=True, timeout=5)


def configure(link: int, family: int) -> None:
    """Both uplinks reach the same receiver loopback, via separate next hops."""
    addr = source(link, family)
    gateway = addr[:-1] + "1"
    suffix = "/24" if family == 4 else "/64"
    extra = [] if family == 4 else ["nodad"]
    dev = f"tx{link}"
    ip("addr", "add", gateway + suffix, "dev", f"rx{link}", *extra)
    # The receiver's wildcard socket must reply from the pinned address.
    ip("route", "add", addr, "dev", f"rx{link}", "src", PAIR[family])
    ip("-n", NS, "addr", "add", addr + suffix, "dev", dev, *extra)
    route = ["default", "via", gateway, "dev", dev]
    ip("-n", NS, f"-{family}", "route", "add", *route, "metric", str(link))
    ip("-n", NS, f"-{family}", "route", "add", *route, "table", str(100 + link))
    ip("-n", NS, f"-{family}", "rule", "add", "from", addr, "table", str(100 + link))


def publish(families: tuple[int, int], generation: int) -> None:
    rows = [{"ip": source(i, f), "iface": f"tx{i}", "link_id": f"modem-{i}"}
            for i, f in enumerate(families, 1)]
    ips = "".join(row["ip"] + "\n" for row in rows)
    sidecar = {"schema_version": 1, "generation": generation, "links": rows,
               "ips_file_sha256": hashlib.sha256(ips.encode()).hexdigest()}
    for name, text in (("ips", ips), ("map", json.dumps(sidecar))):
        pending = Path(f"{name}.{generation}")
        pending.write_text(text)
        pending.replace(name)


def stop(proc: sp.Popen[bytes], name: str) -> None:
    if proc.poll() is None:
        proc.send_signal(signal.SIGINT if name.startswith("rx") else signal.SIGTERM)
    try:
        proc.wait(timeout=4)
    except sp.TimeoutExpired:
        proc.kill()
        proc.wait(timeout=2)
        raise
    finally:
        print(name, "exit", proc.returncode)


def launch(stack: ExitStack, name: str, argv: list[str]) -> sp.Popen[bytes]:
    log = stack.enter_context(Path(name + ".log").open("xb"))
    proc = sp.Popen(argv, stdout=log, stderr=sp.STDOUT, stdin=sp.DEVNULL)
    stack.callback(stop, proc, name)
    return proc


def until(label: str, ready: Callable[[], bool]) -> None:
    deadline = time.monotonic() + 12
    while not ready():
        if time.monotonic() >= deadline:
            raise TimeoutError(label)
        time.sleep(0.05)


def snapshot(label: str) -> str:
    text = sp.check_output(["curl", "-fsS", "--noproxy", "*", "http://127.0.0.1:9090/metrics"],
                           timeout=2, text=True)
    Path(label + ".metrics").write_text(text)
    return text


def pictures() -> int:
    path = Path("frames")
    if not path.exists():
        return 0
    return frames(path.read_text().rpartition("\n")[0])


def baseline_peers(label: str, families: tuple[int, int]) -> dict[str, tuple[int, int]]:
    expected = {source(i, family) for i, family in enumerate(families, 1)}
    peers = {}

    def ready() -> bool:
        nonlocal peers
        peers = receiver(snapshot(label))
        return expected <= peers.keys()

    until(f"{label}: receiver peers {expected}", ready)
    return peers


def ipv4_bound(pid: int, inode: str) -> bool:
    """The receiver can retain an idle peer long after the sender socket closes."""
    rows = Path(f"/proc/{pid}/net/udp").read_text().splitlines()[1:]
    return any(row.split()[9] == inode for row in rows)


def run_case(epochs: list[tuple[int, int]]) -> None:
    windows = []
    counts = []
    captures = []
    with ExitStack() as stack:
        ip("netns", "add", NS)
        stack.callback(ip, "netns", "del", NS)
        ip("-n", NS, "link", "set", "lo", "up")
        for family in set(epochs[0]):
            literal = PAIR[family] + ("/32" if family == 4 else "/128")
            ip("addr", "add", literal, "dev", "lo", *([] if family == 4 else ["nodad"]))
            stack.callback(ip, "addr", "del", literal, "dev", "lo")
        for i, family in enumerate(epochs[0], 1):
            dev = f"rx{i}"
            ip("link", "add", dev, "type", "veth", "peer", "name", f"tx{i}", "netns", NS)
            stack.callback(ip, "link", "del", dev)
            ip("link", "set", dev, "up")
            ip("-n", NS, "link", "set", f"tx{i}", "up")
            configure(i, family)
            captures.append(launch(stack, dev, [
                "tcpdump", "-Z", "root", "-i", dev, "-U", "-s", "0", "-w", dev + ".pcap",
                "udp", "port", str(PORT),
            ]))
        until("capture", lambda: all("listening on" in p.read_text()
                                     for p in (Path("rx1.log"), Path("rx2.log"))))
        Path("sls.conf").write_text(CONFIG)
        sls = launch(stack, "sls", ["srt_server", "-c", "sls.conf"])
        rec = launch(stack, "rec", ["srtla_rec", "--metrics_port", "9090", "--metrics_detail"])
        until("listeners", lambda: all(f":{port:04X} " in Path("/proc/net/udp6").read_text()
                                       for port in (4000, 4001, PORT)))
        publish(epochs[0], 1)
        sender = launch(stack, "sender", TX + [
            "srtla_send", "6000", PAIR[4], str(PORT), "ips", "--receiver-ipv6", PAIR[6],
            "--bind-map", "map", "--stats-file", "stats", "--stats-file-interval", "100",
            "--listen-addr", "127.0.0.1", "--mode", "classic",
        ])
        until("both registrations", lambda: "srtla_connections 2\n" in snapshot("startup"))
        encoder = launch(stack, "publisher", TX + VIDEO + [
            "-re", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25", "-t", "40",
            "-c:v", "libx264", "-threads", "1", "-preset", "ultrafast", "-tune", "zerolatency",
            "-g", "12", "-b:v", "1M", "-f", "mpegts", "-flush_packets", "1",
            "srt://127.0.0.1:6000?mode=caller&streamid=publish/live/bond&pkt_size=1316",
        ])
        until("publisher", lambda: "srtla_groups_established 1\n" in snapshot("established"))
        decoder = launch(stack, "player", VIDEO + [
            "-analyzeduration", "500000", "-probesize", "100000",
            "-i", "srt://127.0.0.1:4000?mode=caller&streamid=play/live/bond",
            "-map", "0:v:0", "-threads", "1", "-fps_mode", "passthrough",
            "-flush_packets", "1", "-f", "framemd5", "frames",
        ])
        previous = None
        for n, families in enumerate(epochs, 1):
            if previous is not None:
                ip("addr", "add", PAIR[6] + "/128", "dev", "lo", "nodad")
                stack.callback(ip, "addr", "del", PAIR[6] + "/128", "dev", "lo")
                configure(1, 6)
                old_socket = previous["connections"][0]["bind_observation"]
                if not ipv4_bound(sender.pid, old_socket["inode"]):
                    raise InvalidEvidence("old IPv4 socket missing before handoff")
                publish(families, n)
                sender.send_signal(signal.SIGHUP)
                until("replacement", lambda: json.loads(Path("stats").read_text())[
                    "connections"][0].get("bind_observation", old_socket) != old_socket)
                until("IPv4 retirement", lambda: not ipv4_bound(sender.pid, old_socket["inode"]))
            before = baseline_peers(f"before{n}", families)
            start = time.time()
            baseline = pictures()
            until("fresh decoded frames", lambda: pictures() >= baseline + 75)
            end = time.time()
            counts.append(pictures() - baseline)
            windows.append(Window(families, start, end))
            after = receiver(snapshot(f"after{n}"))
            print("receiver", before, after)
            for i, family in enumerate(families, 1):
                addr = source(i, family)
                port, total = after[addr]
                if before[addr][0] != port or total <= before[addr][1]:
                    raise InvalidEvidence(f"receiver did not advance for {addr}")
            stats = json.loads(Path("stats").read_text())
            print("stats", json.dumps(stats))
            links = stats["connections"]
            if stats["bind_map_status"]["state"] != "active" or [
                (row["link_id"], row["iface"]) for row in links
            ] != [("modem-1", "tx1"), ("modem-2", "tx2")]:
                raise InvalidEvidence("unexpected link identity")
            if previous:
                old = previous["connections"]
                if (links[1]["bind_observation"] != old[1]["bind_observation"]
                        or links[0]["bind_observation"] == old[0]["bind_observation"]
                        or stats["bytes_sent_total"] <= previous["bytes_sent_total"]
                        or links[1]["bytes_sent_total"] <= old[1]["bytes_sent_total"]):
                    raise InvalidEvidence("socket or counter discontinuity")
            previous = stats
            if any(p.poll() is not None for p in (sls, rec, sender, encoder, decoder, *captures)):
                raise InvalidEvidence("early process exit")
    traffic = {}
    for i, capture in enumerate(captures, 1):
        if capture.returncode or "0 packets dropped by kernel" not in Path(f"rx{i}.log").read_text().splitlines():
            raise InvalidEvidence("capture failed")
        data = Path(f"rx{i}.pcap").read_bytes()
        print(f"rx{i}.pcap", len(data), hashlib.sha256(data).hexdigest())
        traffic.update(inspect_link(i, data, windows))
    if len({row.group for row in traffic.values()}) != 1:
        raise InvalidEvidence("split bond")
    for n, window in enumerate(windows, 1):
        peers = receiver(Path(f"after{n}.metrics").read_text())
        for i, family in enumerate(window.families, 1):
            addr = source(i, family)
            if peers[addr][0] != traffic[addr].port:
                raise InvalidEvidence("capture differs from receiver")
    gap = None
    if len(epochs) == 2:
        gap = (traffic[source(1, 6)].first - traffic[source(1, 4)].last) * 1000
    print(json.dumps({"case": Path.cwd().name, "frames": counts, "handoff_gap_ms": gap,
                      "frame_log_sha256": hashlib.sha256(Path("frames").read_bytes()).hexdigest(),
                      "traffic": {k: asdict(v) for k, v in traffic.items()}, "qualified": False}))


if __name__ == "__main__":
    if os.geteuid() or set(os.listdir("/sys/class/net")) != {"lo"}:
        sys.exit(77)
    out = Path(sys.argv[1]).resolve()
    out.mkdir()
    ip("link", "set", "lo", "up")
    failures = []
    for case, plan in CASES.items():
        (out / case).mkdir()
        os.chdir(out / case)
        print("START", case)
        try:
            run_case(plan)
        except (InvalidEvidence, TimeoutError, KeyError, sp.SubprocessError) as error:
            print("FAIL", case, repr(error))
            failures.append(case)
            if Path("sls.log").exists():
                print(Path("sls.log").read_text(errors="replace")[-9000:])
        finally:
            for log in sorted(Path.cwd().glob("*.log")):
                print(log.name, log.read_text(errors="replace")[-1200:])
    if failures:
        sys.exit(f"dual-stack matrix failed: {failures}")
