"""Check lossless export on both verdicts without a guest or packet capture."""

import base64
import hashlib
import io
import json
import tarfile
import tempfile
import unittest
from contextlib import chdir, redirect_stdout
from pathlib import Path

from dualstack_archive import publish, record, retain_case, save_last_stats, save_stats
from dualstack_witness import InvalidEvidence


class Archive(unittest.TestCase):
    def test_case_inputs_survive_success_and_failure(self) -> None:
        for fail in (False, True):
            with self.subTest(fail=fail), tempfile.TemporaryDirectory() as temp, chdir(temp):
                log = io.StringIO()
                raw = bytes(range(256)) * 12
                with redirect_stdout(log):
                    try:
                        with retain_case(Path.cwd()):
                            Path("rx1.pcap").write_bytes(raw)
                            Path("rx2.pcap").write_bytes(raw[::-1])
                            publish((4, 4), 1)
                            publish((6, 4), 2)
                            record("start", epoch=1, families=(4, 4), at=12.3)
                            Path("stats").write_text('{"bytes_sent_total":456}')
                            save_stats("stats1")
                            save_last_stats()
                            Path("stats").unlink()
                            if fail:
                                raise InvalidEvidence("case failed")
                    except InvalidEvidence:
                        if not fail:
                            raise
                    else:
                        self.assertFalse(fail, "archive swallowed the failure")
                tag, case, digest, encoded = log.getvalue().split()
                self.assertEqual((tag, case), ("BOND_ARCHIVE", Path.cwd().name))
                blob = base64.b64decode(encoded, validate=True)
                self.assertEqual(hashlib.sha256(blob).hexdigest(), digest)
                with tarfile.open(fileobj=io.BytesIO(blob), mode="r:gz") as archive:
                    self.assertEqual(archive.extractfile("./rx1.pcap").read(), raw)
                    self.assertEqual(archive.extractfile("./rx2.pcap").read(), raw[::-1])
                    for n in (1, 2):
                        ips = archive.extractfile(f"./ips.{n}.saved").read()
                        sidecar = json.load(archive.extractfile(f"./map.{n}.saved"))
                        self.assertEqual(sidecar["generation"], n)
                        self.assertEqual(sidecar["ips_file_sha256"], hashlib.sha256(ips).hexdigest())
                    self.assertEqual(json.load(archive.extractfile("./events.jsonl"))["at"], 12.3)
                    for label in ("stats1", "last-stats"):
                        self.assertEqual(json.load(archive.extractfile(f"./{label}.json")),
                                         {"bytes_sent_total": 456})


if __name__ == "__main__":
    unittest.main()
