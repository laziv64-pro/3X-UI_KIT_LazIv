"""Static guardrails for VLESS/REALITY transport secret handling."""
import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "laziv" / "cascade-xray.sh"
SOURCE = SCRIPT.read_text(encoding="utf-8")


class CascadeSecretHandlingTests(unittest.TestCase):
    def test_uuid_and_reality_private_key_are_loaded_from_root_only_files(self):
        self.assertIn('CLEANUP_PATH=$server_tmp', SOURCE)
        self.assertIn('chmod 700 "$server_tmp"', SOURCE)
        self.assertIn('chmod 600 "$auth_file"', SOURCE)
        self.assertIn('--slurpfile auth "$auth_file"', SOURCE)
        self.assertIn('api_post_file inbounds/add "$body_file"', SOURCE)
        self.assertIn("api_post_empty xray/", SOURCE)
        self.assertNotIn('--data-binary "$body"', SOURCE)

    def test_secrets_are_not_passed_as_jq_command_arguments(self):
        self.assertNotIn('--arg id "$user_id"', SOURCE)
        self.assertNotIn('--arg private "$private_key"', SOURCE)
        self.assertNotIn('--arg uuid "$user_id"', SOURCE)

    def test_api_token_is_passed_through_a_file_descriptor(self):
        self.assertIn("-H @<(printf 'Authorization: Bearer %s\\n' \"$XUI_API_TOKEN\")", SOURCE)
        self.assertNotIn('-H "Authorization: Bearer $XUI_API_TOKEN"', SOURCE)

    def test_large_xray_json_payloads_are_read_from_files(self):
        self.assertIn('-F "xraySetting=<$template_file"', SOURCE)
        self.assertIn('-F "outbounds=<$tmp/outbounds.json"', SOURCE)
        self.assertNotIn('-F "xraySetting=$template"', SOURCE)
        self.assertNotIn('outbounds=$(cat "$tmp/outbounds.json")', SOURCE)

    def test_temporary_peer_file_is_removed_on_failure(self):
        self.assertIn('CLEANUP_FILE=$peer_tmp', SOURCE)
        self.assertIn('CLEANUP_FILE=""', SOURCE)
        self.assertIn('rm -f -- "$CLEANUP_FILE"', SOURCE)


if __name__ == "__main__":
    unittest.main()
