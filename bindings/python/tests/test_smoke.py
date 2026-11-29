import json
import os
import queue
import subprocess
import tempfile
import threading
import unittest
from pathlib import Path

from zigniter import (
    AuthAccount,
    AuthProvider,
    Engine,
    ZigniterError,
    diagnose_crash,
    library_version,
    offline_uuid,
)


class SmokeTest(unittest.TestCase):
    def test_helpers_and_profiles(self) -> None:
        self.assertEqual(library_version(), "0.6.0")
        uuid = offline_uuid("Steve")
        self.assertEqual(len(uuid), 36)

        diag = diagnose_crash("java.lang.OutOfMemoryError: Java heap space", exit_code=1, ram_mb=2048)
        self.assertEqual(diag["category"], "out_of_memory")

        with tempfile.TemporaryDirectory() as tmp:
            with Engine(Path(tmp)) as eng:
                eng.save_instance({"name": "PyTest", "version_id": "1.21.1", "ram_mb": 4096})
                loaded = eng.load_instance("PyTest")
                self.assertEqual(loaded["version_id"], "1.21.1")
                self.assertEqual(len(eng.list_instances()), 1)
                self.assertEqual(eng.list_instance_mods("PyTest"), [])
                eng.delete_instance("PyTest")
                self.assertEqual(eng.list_instances(), [])

                eng.save_account(
                    "acc1",
                    AuthAccount(
                        provider=AuthProvider.OFFLINE,
                        username="Steve",
                        uuid=uuid,
                        access_token="0",
                    ),
                )
                self.assertEqual(eng.list_accounts(), ["acc1"])
                eng.delete_account("acc1")

                with self.assertRaises(ZigniterError):
                    eng.load_instance("Missing")

    def test_curseforge_abi(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            with Engine(Path(tmp)) as eng:
                with self.assertRaisesRegex(ZigniterError, "CurseForgeApiKeyRequired"):
                    eng.curseforge_search({"api_key": ""})
                with self.assertRaises(ZigniterError):
                    eng.curseforge_import({"archive_path": str(Path(tmp) / "missing.zip")})

    def test_curseforge_rpc_with_open_stdin(self) -> None:
        exe = Path(__file__).resolve().parents[3] / "zig-out" / "bin" / ("zigniter.exe" if os.name == "nt" else "zigniter")
        if not exe.is_file():
            self.skipTest("Zigniter CLI is unavailable")
        with tempfile.TemporaryDirectory() as tmp:
            with subprocess.Popen(
                [str(exe), "rpc", "--root", tmp],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                text=True,
            ) as rpc:
                assert rpc.stdin is not None and rpc.stdout is not None
                responses: queue.Queue[str] = queue.Queue()
                def read_responses() -> None:
                    for line in rpc.stdout:
                        responses.put(line)

                reader = threading.Thread(target=read_responses, daemon=True)
                reader.start()
                try:
                    for identity, method, params in (
                        (1, "version", {}),
                        (2, "curseforge.search", {"api_key": ""}),
                        (3, "shutdown", {}),
                    ):
                        rpc.stdin.write(json.dumps({"jsonrpc": "2.0", "id": identity, "method": method, "params": params}) + "\n")
                        rpc.stdin.flush()
                        response = json.loads(responses.get(timeout=10))
                        self.assertEqual(response["id"], identity)
                        if method == "version":
                            self.assertEqual(response["result"], "0.6.0")
                        elif method == "curseforge.search":
                            self.assertEqual(response["error"]["message"], "CurseForgeApiKeyRequired")
                        else:
                            self.assertEqual(response["result"], {"ok": True})
                    self.assertEqual(rpc.wait(timeout=10), 0)
                finally:
                    if rpc.poll() is None:
                        rpc.kill()
                    reader.join(timeout=10)


if __name__ == "__main__":
    unittest.main()