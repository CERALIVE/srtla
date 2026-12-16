"""Run python3 -B tests/compat/lib/test_dualstack_witness.py without privileges."""

import os
import socket
import struct
import unittest
from contextlib import ExitStack
from ipaddress import ip_address
from unittest.mock import patch

from dualstack_netns import baseline_peers, receiver_addresses
from dualstack_witness import InvalidEvidence, Window, frames, inspect_link, ipv4_bound, ipv4_inode, receiver


def datagram(body: bytes, reply: bool = False, port: int = 1234) -> bytes:
    a = ip_address("2001:db8:1::2").packed
    b = ip_address("2001:db8::1").packed
    src, dst = (b, a) if reply else (a, b)
    ports = (5000, port) if reply else (port, 5000)
    udp = struct.pack("!HHHH", *ports, 8 + len(body), 0) + body
    return struct.pack("!IHBB", 6 << 28, len(udp), 17, 64) + src + dst + udp


def pcap(*packets: bytes) -> bytes:
    header = struct.pack("<IHHIIII", 0xA1B2C3D4, 2, 4, 0, 0, 65535, 101)
    return header + b"".join(struct.pack("<IIII", i, 0, len(p), len(p)) + p
                            for i, p in enumerate(packets, 1))


def ipv4(body: bytes, reply: bool = False) -> bytes:
    a = ip_address("198.51.1.2").packed
    b = ip_address("192.0.2.1").packed
    src, dst = (b, a) if reply else (a, b)
    ports = (5000, 1234) if reply else (1234, 5000)
    udp = struct.pack("!HHHH", *ports, len(body) + 8, 0) + body
    return struct.pack("!BBHHHBBH", 0x45, 0, 20 + len(udp), 0, 0, 64, 17, 0) + src + dst + udp


class Witness(unittest.TestCase):
    def test_late_ipv6_address_survives_until_capture_stops(self) -> None:
        live = set()
        at_stop = []

        def address(_kind: str, action: str, literal: str, *args: str) -> None:
            (live.add if action == "add" else live.remove)(literal)

        with patch("dualstack_netns.ip", side_effect=address), ExitStack() as stack:
            pin = receiver_addresses(stack)
            pin(4)
            stack.callback(lambda: at_stop.append(live.copy()))
            pin(6)
        self.assertEqual(at_stop, [{"192.0.2.1/32", "2001:db8::1/128"}])
        self.assertEqual(live, set())

    def test_rejected_rtt_probe_is_not_the_granted_group(self) -> None:
        probe = datagram(b"\x92\x01" + b"p" * 256)
        rejected = datagram(b"\x92\x11" + bytes(30), True)
        join = datagram(b"\x92\x01" + bytes(256))
        grant = datagram(b"\x92\x02", True)
        data = datagram(bytes(32))
        windows = [Window((6, 4), 1, 8)]
        normal = inspect_link(1, pcap(join, grant, data), windows)
        probed = inspect_link(1, pcap(probe, rejected, join, grant, data), windows)
        self.assertEqual(probed["2001:db8:1::2"].group, normal["2001:db8:1::2"].group)
        for bad in (pcap(probe, join, grant, data), pcap(probe, rejected, grant, data),
                    pcap(join, grant, rejected, probe, grant, data)):
            with self.assertRaises(InvalidEvidence):
                inspect_link(1, bad, windows)

    def test_retirement_refuses_two_sockets_sharing_one_endpoint(self) -> None:
        with (socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as first,
              socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as second):
            for sock in (first, second):
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
            first.bind(("127.0.0.1", 0))
            endpoint = first.getsockname()
            second.bind(endpoint)
            with self.assertRaisesRegex(InvalidEvidence, "expected one bound UDP socket"):
                ipv4_inode(os.getpid(), *endpoint)

    def test_retirement_tracks_the_bound_socket_not_a_different_uplink(self) -> None:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as survivor:
            survivor.bind(("127.0.0.1", 0))
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as old:
                old.bind(("127.0.0.1", 0))
                inode = str(os.fstat(old.fileno()).st_ino)
                endpoint = old.getsockname()
                self.assertEqual(ipv4_inode(os.getpid(), *endpoint), inode)
                self.assertTrue(ipv4_bound(os.getpid(), inode))
            with self.assertRaises(InvalidEvidence):
                ipv4_inode(os.getpid(), *endpoint)
            self.assertFalse(ipv4_bound(os.getpid(), inode))
            self.assertTrue(ipv4_bound(os.getpid(), str(os.fstat(survivor.fileno()).st_ino)))

    def test_baseline_waits_for_replacement_and_uses_that_same_snapshot(self) -> None:
        initial = ('srtla_groups 1\nsrtla_groups_established 1\nsrtla_group_registrations_total 1\n'
                   'srtla_conn_bytes_received_total{group="73",remote="198.51.2.2:42"} 70\n')
        joined = initial + 'srtla_conn_bytes_received_total{group="73",remote="2001:db8:1::2:43"} 80\n'
        with patch("dualstack_netns.snapshot", side_effect=[initial, joined]):
            self.assertEqual(baseline_peers("before2", (6, 4)),
                             {"198.51.2.2": (42, 70), "2001:db8:1::2": (43, 80)})

    def test_handoff_requires_new_family_data_in_the_second_window(self) -> None:
        windows = [Window((4, 4), 3, 3.5), Window((6, 4), 6, 7)]
        join, grant, data = b"\x92\x01" + bytes(256), b"\x92\x02", bytes(32)
        start = [ipv4(join), ipv4(grant, True), ipv4(data),
                 datagram(join), datagram(grant, True)]
        traffic = inspect_link(1, pcap(*start, datagram(data)), windows)
        self.assertEqual(set(traffic), {"198.51.1.2", "2001:db8:1::2"})
        with self.assertRaises(InvalidEvidence):
            inspect_link(1, pcap(*start, ipv4(data)), windows)
        with self.assertRaises(InvalidEvidence):
            inspect_link(1, pcap(*start, datagram(data), ipv4(data)), windows)

    def test_only_data_after_a_matching_grant_counts(self) -> None:
        windows = [Window((6, 4), 2.5, 4)]
        request = datagram(b"\x92\x01" + bytes(256))
        grant = datagram(b"\x92\x02", reply=True)
        data = datagram(bytes(32))
        valid = pcap(request, grant, data)
        self.assertEqual(inspect_link(1, valid, windows)["2001:db8:1::2"].packets, 1)
        with self.assertRaisesRegex(InvalidEvidence, "DATA before grant"):
            inspect_link(1, pcap(request, data, grant), [Window((6, 4), 1, 4)])
        with self.assertRaisesRegex(InvalidEvidence, "DATA before grant"):
            inspect_link(1, pcap(request, data, grant, data), windows)
        with self.assertRaisesRegex(InvalidEvidence, "incomplete capture"):
            inspect_link(1, pcap(request, grant, data, data)[:-1], windows)
        for bad in (pcap(request, data, grant), pcap(request, grant, datagram(bytes(32), port=2)),
                    pcap(request, grant, datagram(b"\x90\x00" + bytes(30))), valid[:-1],
                    pcap(request, grant, data, datagram(b"\x92\x01" + bytes(255) + b"x"))):
            with self.assertRaises(InvalidEvidence):
                inspect_link(1, bad, windows)
        with self.assertRaises(InvalidEvidence):
            inspect_link(1, valid, [*windows, Window((6, 4), 5, 6)])

    def test_receiver_keeps_native_v6_port_and_refuses_restart(self) -> None:
        text = ('srtla_groups 1\nsrtla_groups_established 1\nsrtla_group_registrations_total 1\n'
                'srtla_conn_bytes_received_total{group="73",remote="2001:db8::2:1234"} 8080\n')
        self.assertEqual(receiver(text), {"2001:db8::2": (1234, 8080)})
        with self.assertRaises(InvalidEvidence):
            receiver(text.replace("total 1", "total 2"))
        with self.assertRaises(InvalidEvidence):
            receiver(text + 'srtla_conn_bytes_received_total{group="74",remote="192.0.2.1:42"} 100\n')

    def test_replayed_frames_do_not_count(self) -> None:
        first = "0,0,0,1,32," + "a" * 32
        self.assertEqual(frames(first + "\n" + first.replace(",0,0,", ",1,1,")), 1)
        with self.assertRaises(InvalidEvidence):
            frames(first + "\n" + first)


if __name__ == "__main__":
    unittest.main()
