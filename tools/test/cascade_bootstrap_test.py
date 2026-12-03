"""Regression tests for the Debian 13 cascade bootstrap and Xray health check."""
import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = (ROOT / "scripts" / "laziv" / "cascade-xray.sh").read_text(encoding="utf-8")


class CascadeBootstrapTests(unittest.TestCase):
    def test_bootstrap_is_explicitly_debian_13_only(self):
        self.assertIn('os_id == debian && $os_version == 13', SCRIPT)
        self.assertIn('dpkg --print-architecture', SCRIPT)
        self.assertIn('$arch == amd64 || $arch == arm64', SCRIPT)

    def test_bootstrap_has_no_silent_install_without_confirmation(self):
        self.assertIn('bootstrap_confirm', SCRIPT)
        self.assertIn('bootstrap --yes', SCRIPT)
        self.assertIn('bootstrap) cmd_bootstrap "$@" ;;', SCRIPT)

    def test_existing_or_partial_panel_is_not_overwritten(self):
        self.assertIn('systemctl is-active --quiet x-ui', SCRIPT)
        self.assertIn('частичная или сторонняя установка 3X-UI', SCRIPT)

    def test_delegates_to_existing_installer_without_enabling_ufw(self):
        self.assertIn('bash "$installer" --protocols minimal --no-ufw -y', SCRIPT)
        self.assertNotIn('ufw enable', SCRIPT)

    def test_bootstrap_does_not_configure_cascade_routes(self):
        start = SCRIPT.index('cmd_bootstrap() {')
        end = SCRIPT.index('\nload_panel() {', start)
        bootstrap = SCRIPT[start:end]
        self.assertNotIn('cmd_server', bootstrap)
        self.assertNotIn('cmd_client', bootstrap)
        self.assertNotIn('xray/update', bootstrap)

    def test_bootstrap_verifies_xray_for_new_and_existing_installs(self):
        self.assertGreaterEqual(SCRIPT.count('verify_xray_core'), 3)
        self.assertIn('load_panel\n    verify_xray_core', SCRIPT)
        self.assertIn('load_panel\n  verify_xray_core', SCRIPT)

    def test_xray_check_uses_panel_managed_binary_and_child_process(self):
        self.assertIn('/usr/local/x-ui/bin/xray-linux-*', SCRIPT)
        self.assertIn('systemctl show -p MainPID --value x-ui', SCRIPT)
        self.assertIn('pgrep -P "$main_pid"', SCRIPT)
        self.assertIn('verify-xray) require_root; load_panel; verify_xray_core ;;', SCRIPT)

    def test_xray_check_reports_logs_on_failure(self):
        self.assertIn('journalctl -u x-ui', SCRIPT)
        self.assertIn('/var/log/x-ui/3xui.log', SCRIPT)


if __name__ == "__main__":
    unittest.main()
