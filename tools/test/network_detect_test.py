"""Deterministic tests for scripts/laziv/network-detect.sh; no network access is used."""
import json
import os
import pathlib
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "laziv" / "network-detect.sh"

FAKE_CURL = r'''#!/usr/bin/env bash
exit 1
'''

FAKE_IP = r'''#!/usr/bin/env bash
set -eu
if [[ "$1" == "-o" && "$2" == "-4" ]]; then
  [[ -z ${FAKE_V4_ADDR:-} ]] || printf '2: eth0 inet %s/24 scope global eth0\n' "$FAKE_V4_ADDR"
elif [[ "$1" == "-o" && "$2" == "-6" ]]; then
  [[ -z ${FAKE_V6_ADDR:-} ]] || printf '2: eth0 inet6 %s/64 scope global\n' "$FAKE_V6_ADDR"
elif [[ "$1" == "-4" && "$2" == "route" && "$3" == "show" ]]; then
  [[ -z ${FAKE_V4_ROUTE_SRC:-} ]] || printf 'default via 10.0.0.1 dev eth0 proto static\n'
elif [[ "$1" == "-6" && "$2" == "route" && "$3" == "show" ]]; then
  [[ -z ${FAKE_V6_ROUTE_SRC:-} ]] || printf 'default via fe80::1 dev eth0 proto ra\n'
elif [[ "$1" == "-4" && "$2" == "route" && "$3" == "get" ]]; then
  [[ -z ${FAKE_V4_ROUTE_SRC:-} ]] || printf '1.1.1.1 via 10.0.0.1 dev eth0 src %s uid 0\n' "$FAKE_V4_ROUTE_SRC"
elif [[ "$1" == "-6" && "$2" == "route" && "$3" == "get" ]]; then
  [[ -z ${FAKE_V6_ROUTE_SRC:-} ]] || printf '2606:4700:4700::1111 dev eth0 src %s metric 100\n' "$FAKE_V6_ROUTE_SRC"
fi
'''


class NetworkDetect(unittest.TestCase):
    def run_report(self, *args, **extra):
        with tempfile.TemporaryDirectory() as temp:
            bin_dir = pathlib.Path(temp) / "bin"
            bin_dir.mkdir()
            fake_ip = bin_dir / "ip"
            fake_ip.write_text(FAKE_IP, encoding="utf-8")
            fake_ip.chmod(0o755)
            fake_curl = bin_dir / "curl"
            fake_curl.write_text(FAKE_CURL, encoding="utf-8")
            fake_curl.chmod(0o755)
            env = os.environ.copy()
            env.update({
                "PATH": str(bin_dir) + os.pathsep + env["PATH"],
                "FAKE_V4_ADDR": "",
                "FAKE_V6_ADDR": "",
                "FAKE_V4_ROUTE_SRC": "",
                "FAKE_V6_ROUTE_SRC": "",
            })
            env.update(extra)
            proc = subprocess.run(
                ["bash", str(SCRIPT), "--json", "--role", "ru-entry", *args],
                env=env, capture_output=True, text=True, check=False,
            )
            return proc

    def test_direct_public_addresses_match_interfaces(self):
        result = self.run_report(
            FAKE_V4_ADDR="203.0.113.10",
            FAKE_V4_ROUTE_SRC="203.0.113.10",
            FAKE_V6_ADDR="2001:db8::10",
            FAKE_V6_ROUTE_SRC="2001:db8::10",
            KIT_NET_PUBLIC_IPV4="203.0.113.10",
            KIT_NET_PUBLIC_IPV6="2001:db8::10",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads(result.stdout)
        self.assertEqual(report["role_label"], "ru-entry")
        self.assertTrue(report["ipv4"]["default_route_observed"])
        self.assertTrue(report["ipv4"]["route_to_probe_observed"])
        self.assertEqual(report["nat_assessment"], "public_address_matches_local_interface")
        self.assertFalse(report["ipv4"]["address_translation_suspected"])
        self.assertFalse(report["ipv6"]["address_translation_suspected"])
        self.assertFalse(report["configuration_changed"])

    def test_private_source_and_different_public_ipv4_suggest_nat(self):
        result = self.run_report(
            FAKE_V4_ADDR="10.20.0.4",
            FAKE_V4_ROUTE_SRC="10.20.0.4",
            KIT_NET_PUBLIC_IPV4="198.51.100.25",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads(result.stdout)
        self.assertEqual(report["ipv4"]["assessment"], "private_network_nat_suspected")
        self.assertEqual(report["nat_assessment"], "address_translation_likely")

    def test_cgnat_range_is_reported_separately(self):
        result = self.run_report(
            FAKE_V4_ADDR="100.64.12.5",
            FAKE_V4_ROUTE_SRC="100.64.12.5",
            KIT_NET_PUBLIC_IPV4="198.51.100.25",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads(result.stdout)
        self.assertEqual(report["ipv4"]["assessment"], "cgnat_or_provider_nat_suspected")
        self.assertTrue(report["ipv4"]["source_is_cgnat_range"])

    def test_no_public_check_marks_nat_assessment_not_assessed(self):
        result = self.run_report("--no-public-check")
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads(result.stdout)
        self.assertEqual(report["nat_assessment"], "not_assessed")
        self.assertEqual(report["ipv4"]["probe"], "skipped")

    def test_invalid_role_is_rejected(self):
        result = subprocess.run(
            ["bash", str(SCRIPT), "--role", "gateway"],
            capture_output=True, text=True, check=False,
        )
        self.assertEqual(result.returncode, 2)


if __name__ == "__main__":
    unittest.main()
