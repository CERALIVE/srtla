"""Evidence from a fresh, isolated two-veth SRTLA test, never a release gate."""

import hashlib
import re
import socket
import struct
import subprocess as sp
import sys
from dataclasses import dataclass
from ipaddress import ip_address
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "pcap-replay"))
import replay

PAIR = {4: "192.0.2.1", 6: "2001:db8::1"}
PORT = 5000
REG_NGP = 0x9211


def source(link: int, family: int) -> str:
    return f"198.51.{link}.2" if family == 4 else f"2001:db8:{link}::2"


class InvalidEvidence(RuntimeError):
    """An expected packet, counter or frame was missing or contradictory."""


def ipv4_inode(pid: int, addr: str, port: int) -> str:
    """bind_observation.inode identifies the interface, not the socket."""
    local = f"{int.from_bytes(socket.inet_aton(addr), sys.byteorder):08X}:{port:04X}"
    rows = Path(f"/proc/{pid}/net/udp").read_text().splitlines()[1:]
    matches = [row.split()[9] for row in rows if row.split()[1] == local]
    if len(matches) != 1 or matches[0] == "0":
        raise InvalidEvidence(f"expected one bound UDP socket for {addr}:{port}")
    return matches[0]


def ipv4_bound(pid: int, inode: str) -> bool:
    """The receiver can retain an idle peer long after the sender socket closes."""
    rows = Path(f"/proc/{pid}/net/udp").read_text().splitlines()[1:]
    return any(row.split()[9] == inode for row in rows)


def pictures() -> int:
    path = Path("frames")
    if not path.exists():
        return 0
    return frames(path.read_text().rpartition("\n")[0])


def frames(text: str) -> int:
    """Count distinct decoded pictures, not duplicate output or stale timestamps."""
    hashes = set()
    previous = None
    for line in text.splitlines():
        if line.startswith("#"):
            continue
        stream, _, pts, _, size, digest = map(str.strip, line.split(","))
        if stream != "0" or int(size) <= 0 or not re.fullmatch("[0-9a-f]{32}", digest):
            raise InvalidEvidence(line)
        if previous is not None and int(pts) <= previous:
            raise InvalidEvidence("decoded timestamps did not advance")
        previous = int(pts)
        hashes.add(digest)
    return len(hashes)


@dataclass(frozen=True, slots=True)
class Window:
    families: tuple[int, int]
    start: float
    end: float


@dataclass(frozen=True, slots=True)
class Traffic:
    group: str
    port: int
    packets: int
    first: float
    last: float


def inspect_link(link: int, capture: bytes, windows: list[Window]) -> dict[str, Traffic]:
    """Require a full REG2/REG3 exchange on each endpoint before counting DATA."""
    allowed = {source(link, w.families[link - 1]) for w in windows}
    groups: dict[str, str] = {}
    ports: dict[str, int] = {}
    granted = set()
    samples: dict[str, list[float]] = {addr: [] for addr in allowed}
    consumed = 24
    for stamp, kind, packet in replay._iter_records(capture):
        consumed += 16 + len(packet)
        ip = replay._strip_link(kind, packet)
        if not ip or not (udp := replay._udp_from_ip(ip)):
            raise InvalidEvidence("expected unfragmented UDP")
        dst_port, body = udp
        family = ip[0] >> 4
        offset = (ip[0] & 15) * 4 if family == 4 else 40
        src_port, _, length = struct.unpack_from("!HHH", ip, offset)
        if length != len(body) + 8 or offset + length > len(ip):
            raise InvalidEvidence("truncated UDP")
        a, b = (ip[12:16], ip[16:20]) if family == 4 else (ip[8:24], ip[24:40])
        outgoing = dst_port == PORT
        client, server = (a, b) if outgoing else (b, a)
        addr = str(ip_address(client))
        if addr not in allowed or str(ip_address(server)) != PAIR[family]:
            raise InvalidEvidence(f"unexpected path on veth {link}: {addr} {ip_address(server)}")
        port = src_port if outgoing else dst_port
        if ports.setdefault(addr, port) != port or (not outgoing and src_port != PORT):
            raise InvalidEvidence(f"socket changed for {addr}")
        control = replay._srtla_type(body)
        if outgoing and control == replay.SRTLA_TYPE_REG2:
            digest = hashlib.sha256(body[2:]).hexdigest()
            if len(body) != replay.SRTLA_TYPE_REG2_LEN or groups.setdefault(addr, digest) != digest:
                raise InvalidEvidence(f"invalid or changed REG2 for {addr}")
        if not outgoing and control == REG_NGP:
            # Startup probes use a random REG2 ID. Only a matching no-group
            # reply before the first grant can discard that pending ID.
            if addr in granted or addr not in groups:
                raise InvalidEvidence(f"unexpected REG_NGP for {addr}")
            del groups[addr]
        if not outgoing and control == replay.SRTLA_TYPE_REG3 and addr in groups:
            granted.add(addr)
        if outgoing and len(body) > 16 and not body[0] & 0x80:
            if addr not in granted:
                raise InvalidEvidence(f"DATA before grant for {addr}")
            samples[addr].append(stamp)
    if consumed != len(capture):
        raise InvalidEvidence("incomplete capture")
    for window in windows:
        expected = source(link, window.families[link - 1])
        active = {addr for addr, times in samples.items()
                  if any(window.start <= t <= window.end for t in times)}
        if active != {expected}:
            raise InvalidEvidence(f"expected DATA from {expected}, got {active}")
    return {addr: Traffic(groups[addr], ports[addr], len(times), times[0], times[-1])
            for addr, times in samples.items()}


def snapshot(label: str) -> str:
    text = sp.check_output(["curl", "-fsS", "--noproxy", "*", "http://127.0.0.1:9090/metrics"],
                           timeout=2, text=True)
    Path(label + ".metrics").write_text(text)
    return text


def receiver(text: str) -> dict[str, tuple[int, int]]:
    """Read native IPv6 or normalized mapped IPv4 using the final colon."""
    for gauge in ("groups", "groups_established", "group_registrations_total"):
        if re.findall(rf"^srtla_{gauge} (\d+)$", text, re.M) != ["1"]:
            raise InvalidEvidence(f"expected one receiver {gauge}")
    peers = {}
    groups = set()
    for group, remote, count in re.findall(
        r'^srtla_conn_bytes_received_total\{group="(\d+)",remote="([^"]+)"\} (\d+)$',
        text, re.M,
    ):
        addr, port = remote.rsplit(":", 1)
        addr = str(ip_address(addr))
        if addr in peers or not int(group):
            raise InvalidEvidence(remote)
        groups.add(group)
        peers[addr] = (int(port), int(count))
    if len(groups) != 1:
        raise InvalidEvidence("expected one downstream socket")
    return peers
