import importlib.util
from pathlib import Path
import unittest


SPEC = importlib.util.spec_from_file_location(
    "rgo_doctor", Path(__file__).with_name("rgo-doctor.py")
)
assert SPEC and SPEC.loader
doctor = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(doctor)


class RgoDoctorTests(unittest.TestCase):
    def test_parse_etime(self):
        self.assertEqual(doctor.parse_etime("02:15"), 135)
        self.assertEqual(doctor.parse_etime("01:02:03"), 3723)
        self.assertEqual(doctor.parse_etime("3-04:05:06"), 3 * 86400 + 4 * 3600 + 306)

    def test_mask_redacts_host_user_tailnet_ip_and_secrets(self):
        sample = {
            "name": "rgo-desktop",
            "hostname": "rgo-desktop",
            "user": "rgo",
            "os": "Linux 7.2",
            "checks": {
                "boot.tailscale": {
                    "status": "ok",
                    "detail": "rgo-desktop.example.ts.net at 100.69.139.47",
                },
                "limits.disk": {
                    "status": "WARN",
                    "detail": "/home/rgo/dev/secret-proj token ghp_1234567890abcdef",
                },
            },
        }
        redacted = doctor.mask(sample, 1)
        self.assertEqual(redacted["name"], "box1")
        ts_detail = redacted["checks"]["boot.tailscale"]["detail"]
        self.assertNotIn("rgo-desktop", ts_detail)
        self.assertNotIn("100.69.139.47", ts_detail)
        self.assertIn("box1.TAILNET", ts_detail)
        disk_detail = redacted["checks"]["limits.disk"]["detail"]
        self.assertNotIn("secret-proj", disk_detail)
        self.assertNotIn("ghp_1234567890abcdef", disk_detail)
        self.assertNotIn("/home/rgo", disk_detail)

    def test_render_summarizes_groups_and_details(self):
        hosts = [
            {
                "name": "rgo-desktop",
                "checks": {
                    "boot.clock": {"status": "ok", "detail": "+0.1s"},
                    "limits.disk": {"status": "FAIL", "detail": "/ 98% used"},
                    "tools.core": {"status": "WARN", "detail": "missing rg"},
                },
            }
        ]
        output = doctor.render(hosts, color=False)
        self.assertIn("rgo-desktop", output)
        self.assertIn("FAIL", output)
        self.assertIn("limits.disk", output)
        self.assertIn("tools.core", output)
        self.assertNotIn("boot.clock", output)


if __name__ == "__main__":
    unittest.main()
