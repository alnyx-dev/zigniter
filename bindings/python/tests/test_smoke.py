import tempfile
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


if __name__ == "__main__":
    unittest.main()