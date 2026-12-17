"""Guard the bundled early-login LaunchAgent plist and release-payload checks."""

from pathlib import Path
import plistlib
import re
from string import Template
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
BUILD_SCRIPT = (ROOT / "build.sh").read_text()
PACKAGE_SCRIPT = (ROOT / "scripts/release/package-update.sh").read_text()
E2E_SCRIPT = (ROOT / "scripts/release/e2e-update-test.sh").read_text()
EARLY_LOGIN_SWIFT = (ROOT / "Sources/GeraldineControl/EarlyLoginAgent.swift").read_text()


def assignment(script, name):
    match = re.search(rf'^{name}="([^"\n]*)"$', script, re.MULTILINE)
    if match is None:
        raise AssertionError(f"missing assignment for {name}")
    return match.group(1)


def render_agent_plist(bundle_id):
    template = re.search(
        r'^cat > "\$CONTENTS/Library/LaunchAgents/\$EARLY_LOGIN_LABEL\.plist" <<AGENT_PLIST\n(.*?)^AGENT_PLIST$',
        BUILD_SCRIPT,
        re.MULTILINE | re.DOTALL,
    )
    if template is None:
        raise AssertionError("build.sh must write the early-login LaunchAgent plist")
    early_label = Template(assignment(BUILD_SCRIPT, "EARLY_LOGIN_LABEL")).substitute(BUNDLE_ID=bundle_id)
    early_arg = assignment(BUILD_SCRIPT, "EARLY_LOGIN_ARG")
    xml = Template(template.group(1)).substitute(
        EARLY_LOGIN_LABEL=early_label,
        EARLY_LOGIN_ARG=early_arg,
    )
    return plistlib.loads(xml.encode())


def package_validator_code():
    match = re.search(
        r'verify_early_login_plist\(\) \{.*?/usr/bin/python3 - "\$agent_plist" "\$BUNDLE_ID" <<\'PY\'.*?\n(.*?)^PY$',
        PACKAGE_SCRIPT,
        re.MULTILINE | re.DOTALL,
    )
    if match is None:
        raise AssertionError("package-update.sh must validate the early-login plist")
    return match.group(1)


class EarlyLoginPackagingTests(unittest.TestCase):
    def test_launch_agent_plist_derives_label_from_bundle_id_and_matches_contract(self):
        for bundle_id in ("com.vincent.geraldine", "com.example.geraldine-lane"):
            plist = render_agent_plist(bundle_id)
            self.assertEqual(plist["Label"], f"{bundle_id}.early-login")
            self.assertEqual(plist["BundleProgram"], "Contents/Helpers/geraldine")
            self.assertEqual(plist["ProgramArguments"], ["Contents/Helpers/geraldine", "--early-login-agent"])
            self.assertEqual(
                plist["LaunchEvents"],
                {
                    "com.apple.notifyd.matching": {
                        "desktopUp": {
                            "Notification": "com.apple.system.loginwindow.desktopUp",
                        }
                    }
                },
            )
            self.assertEqual(plist["ProcessType"], "Interactive")
            self.assertEqual(plist["LimitLoadToSessionType"], "Aqua")
            self.assertNotIn("RunAtLoad", plist)
            self.assertNotIn("KeepAlive", plist)

    def test_agent_plist_is_written_before_app_signing(self):
        write_pos = BUILD_SCRIPT.index('cat > "$CONTENTS/Library/LaunchAgents/$EARLY_LOGIN_LABEL.plist"')
        sign_pos = BUILD_SCRIPT.index('sign_and_verify "$APP"\nverify_bundle_provenance')
        self.assertLess(write_pos, sign_pos)

    def test_swift_constants_match_packaged_plist(self):
        plist = render_agent_plist("com.vincent.geraldine")
        self.assertIn(f'internalArgument = "{plist["ProgramArguments"][1]}"', EARLY_LOGIN_SWIFT)
        self.assertIn('labelSuffix = ".early-login"', EARLY_LOGIN_SWIFT)
        self.assertIn('eventStream = "com.apple.notifyd.matching"', EARLY_LOGIN_SWIFT)
        self.assertIn('eventName = "desktopUp"', EARLY_LOGIN_SWIFT)
        self.assertIn('desktopUpNotification = "com.apple.system.loginwindow.desktopUp"', EARLY_LOGIN_SWIFT)

    def test_package_update_validates_built_and_archived_plist(self):
        self.assertIn('verify_early_login_plist "$APP"', PACKAGE_SCRIPT)
        self.assertIn('verify_early_login_plist "$EXTRACTED"', PACKAGE_SCRIPT)
        self.assertIn('cmp -s "$APP/$EARLY_LOGIN_PLIST_REL" "$EXTRACTED/$EARLY_LOGIN_PLIST_REL"', PACKAGE_SCRIPT)

        validator = package_validator_code()
        good = render_agent_plist("com.vincent.geraldine")

        def run_validator(payload, bundle_id="com.vincent.geraldine"):
            with tempfile.TemporaryDirectory() as tmp:
                path = Path(tmp) / "agent.plist"
                path.write_bytes(plistlib.dumps(payload))
                return subprocess.run(
                    [sys.executable, "-c", validator, str(path), bundle_id],
                    capture_output=True,
                    text=True,
                )

        self.assertEqual(run_validator(good).returncode, 0)

        for label, mutated in [
            ("wrong label", {**good, "Label": "com.example.wrong"}),
            ("RunAtLoad present", {**good, "RunAtLoad": True}),
            ("KeepAlive present", {**good, "KeepAlive": True}),
            ("wrong arg", {**good, "ProgramArguments": ["Contents/Helpers/geraldine", "--wrong"]}),
            ("wrong ProcessType", {**good, "ProcessType": "Background"}),
        ]:
            result = run_validator(mutated)
            self.assertNotEqual(result.returncode, 0, f"validator must reject {label}")

    def test_e2e_update_lane_strips_launch_agents_when_relaning(self):
        self.assertIn('/bin/rm -rf "$destination/Contents/Library/LaunchAgents"', E2E_SCRIPT)


if __name__ == "__main__":
    unittest.main()
