import importlib.util
from pathlib import Path
import unittest

spec = importlib.util.spec_from_file_location(
    "verify_version", Path(__file__).resolve().parents[1] / "Scripts/verify-version.py"
)
versions = importlib.util.module_from_spec(spec)
spec.loader.exec_module(versions)


class VersionContractTests(unittest.TestCase):
    def test_two_and_three_part_versions_compare_numerically(self):
        for earlier, later in [("1.1.2", "1.1.3"), ("1.1.3", "1.2"), ("1.2", "1.2.1"), ("1.2.1", "1.3")]:
            before = versions.read_version(f'MARKETING_VERSION: "{earlier}"\nCURRENT_PROJECT_VERSION: "112"')
            after = versions.read_version(f'MARKETING_VERSION: "{later}"\nCURRENT_PROJECT_VERSION: "113"')
            versions.verify_increase(after, before)

    def test_reused_version_is_rejected_even_with_new_build(self):
        with self.assertRaises(ValueError):
            versions.verify_increase(((1, 1, 2), 113), ((1, 1, 2), 112))

    def test_reused_build_is_rejected_even_with_new_version(self):
        with self.assertRaises(ValueError):
            versions.verify_increase(((1, 1, 3), 112), ((1, 1, 2), 112))

    def test_backward_version_and_build_are_rejected(self):
        with self.assertRaises(ValueError):
            versions.verify_increase(((1, 1, 1), 111), ((1, 1, 2), 112))

    def test_missing_or_invalid_versions_fail_explicitly(self):
        for text in ['', 'MARKETING_VERSION: "latest"\nCURRENT_PROJECT_VERSION: "1"', 'MARKETING_VERSION: "1.2"']:
            with self.assertRaises(ValueError):
                versions.read_version(text)


if __name__ == "__main__":
    unittest.main()
