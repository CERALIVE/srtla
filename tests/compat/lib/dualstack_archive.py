"""Preserve the private test directory before the disposable guest goes away."""

import base64
import hashlib
import json
import subprocess as sp
from contextlib import contextmanager
from pathlib import Path
from typing import Iterator

from dualstack_witness import source


@contextmanager
def retain_case(directory: Path) -> Iterator[None]:
    """Export after the process stack has stopped and tcpdump has flushed."""
    try:
        yield
    finally:
        archive = sp.check_output(["tar", "-C", str(directory), "-czf", "-", "."], timeout=10)
        digest = hashlib.sha256(archive).hexdigest()
        print("BOND_ARCHIVE", directory.name, digest, base64.b64encode(archive).decode("ascii"),
              flush=True)


def publish(families: tuple[int, int], generation: int) -> None:
    rows = [{"ip": source(i, f), "iface": f"tx{i}", "link_id": f"modem-{i}"}
            for i, f in enumerate(families, 1)]
    ips = "".join(row["ip"] + "\n" for row in rows)
    sidecar = {"schema_version": 1, "generation": generation, "links": rows,
               "ips_file_sha256": hashlib.sha256(ips.encode()).hexdigest()}
    for name, text in (("ips", ips), ("map", json.dumps(sidecar))):
        pending = Path(f"{name}.{generation}")
        pending.write_text(text)
        Path(f"{name}.{generation}.saved").write_text(text)
        pending.replace(name)


def save_stats(label: str) -> str:
    raw = Path("stats").read_text()
    Path(f"{label}.json").write_text(raw)
    return raw


def save_last_stats() -> None:
    # The sender unlinks its own stats on normal termination.
    if Path("stats").exists():
        save_stats("last-stats")


def record(event: str, **fields: int | float | str | tuple[int, int]) -> None:
    with Path("events.jsonl").open("a") as out:
        print(json.dumps({"event": event, **fields}), file=out)
