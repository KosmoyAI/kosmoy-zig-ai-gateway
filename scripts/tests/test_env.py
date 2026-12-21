from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


class EnvironmentPermissions(unittest.TestCase):
    def test_existing_readable_file_is_private_before_new_secrets_are_added(self):
        scripts = Path(__file__).resolve().parents[1]
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            (directory / "scripts").mkdir()
            shutil.copy(scripts / "gen-env.sh", directory / "scripts/gen-env.sh")
            env = directory / ".env"
            env.write_text("# fixture\n")
            env.chmod(0o644)
            subprocess.run(["bash", str(directory / "scripts/gen-env.sh"), "--add-missing"],
                           check=True, stdout=subprocess.DEVNULL)
            self.assertEqual(env.stat().st_mode & 0o777, 0o600)
            self.assertIn("KOSMOY_GATEWAY_KEY_SECRET=", env.read_text())


if __name__ == "__main__":
    unittest.main()
