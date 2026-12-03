"""Unit tests for the VLESS/REALITY RU->EU Xray config builder."""
import importlib.util
import pathlib
import unittest
from copy import deepcopy

ROOT = pathlib.Path(__file__).resolve().parents[2]
MODULE_PATH = ROOT / "scripts" / "laziv" / "xray-cascade-config.py"
SPEC = importlib.util.spec_from_file_location("xray_cascade_config", MODULE_PATH)
MODULE = importlib.util.module_from_spec(SPEC)
assert SPEC and SPEC.loader
SPEC.loader.exec_module(MODULE)

UUID = "80c6f4d5-32e0-4e0e-8e3f-54e0b37e5a2b"
PUBLIC_KEY = "83Ze49cjQqKd5tihKPACggEnrLLjfKSToGEYDNW_qE4"
BASE_PEER = {
    "schema_version": 1,
    "transport": "vless-reality",
    "role": "eu-exit",
    "endpoints": {"ipv6": "2606:4700:4700::1111", "ipv4": "8.8.8.8"},
    "port": 24443,
    "uuid": UUID,
    "public_key": PUBLIC_KEY,
    "short_id": "0123456789abcdef",
    "server_name": "eu.example.net",
    "flow": "xtls-rprx-vision",
}
BASE_TEMPLATE = {
    "log": {"loglevel": "warning"},
    "outbounds": [{"tag": "direct", "protocol": "freedom"}],
    "routing": {
        "domainStrategy": "IPIfNonMatch",
        "rules": [{"type": "field", "ip": ["geoip:private"], "outboundTag": "direct"}],
        "balancers": [{"tag": "existing", "selector": ["node-"]}],
    },
}


class XrayCascadeConfigTests(unittest.TestCase):
    def build(self, peer=None, template=None):
        return MODULE.build_client_config(
            deepcopy(BASE_TEMPLATE if template is None else template),
            deepcopy(BASE_PEER if peer is None else peer),
        )

    def test_dual_stack_prefers_ipv6_and_uses_ipv4_fallback(self):
        config, generated = self.build()
        outbounds = {item["tag"]: item for item in config["outbounds"]}
        balancer = next(x for x in config["routing"]["balancers"]
                        if x["tag"] == MODULE.TRANSPORT_TAG)

        self.assertIn(MODULE.V6_TAG, outbounds)
        self.assertIn(MODULE.V4_TAG, outbounds)
        self.assertEqual(balancer["selector"], [MODULE.V6_TAG])
        self.assertEqual(balancer["fallbackTag"], MODULE.V4_TAG)
        self.assertEqual(outbounds[MODULE.V6_TAG]["settings"]["vnext"][0]["address"], "2606:4700:4700::1111")
        self.assertEqual(outbounds[MODULE.V4_TAG]["settings"]["vnext"][0]["address"], "8.8.8.8")
        self.assertEqual(outbounds[MODULE.V6_TAG]["protocol"], "vless")
        self.assertEqual(outbounds[MODULE.V6_TAG]["settings"]["vnext"][0]["users"][0]["flow"], "xtls-rprx-vision")
        self.assertEqual(outbounds[MODULE.V6_TAG]["streamSettings"]["security"], "reality")
        self.assertEqual(outbounds[MODULE.V6_TAG]["streamSettings"]["network"], "raw")
        self.assertIn(MODULE.BLOCK_TAG, outbounds)
        self.assertIn(MODULE.V6_TAG, config["observatory"]["subjectSelector"])
        self.assertEqual(generated[0]["tag"], MODULE.V6_TAG)
        self.assertEqual([item["tag"] for item in generated], [MODULE.V6_TAG, MODULE.V4_TAG])
        self.assertNotIn(MODULE.BLOCK_TAG, [item["tag"] for item in generated])

    def test_ipv6_only_falls_back_to_blackhole(self):
        peer = deepcopy(BASE_PEER)
        peer["endpoints"] = {"ipv6": BASE_PEER["endpoints"]["ipv6"]}
        config, _ = self.build(peer=peer)
        balancer = next(x for x in config["routing"]["balancers"]
                        if x["tag"] == MODULE.TRANSPORT_TAG)
        self.assertEqual(balancer["selector"], [MODULE.V6_TAG])
        self.assertEqual(balancer["fallbackTag"], MODULE.BLOCK_TAG)
        self.assertNotIn(MODULE.V4_TAG, [x["tag"] for x in config["outbounds"]])

    def test_ipv4_only_uses_ipv4_and_blackhole_fallback(self):
        peer = deepcopy(BASE_PEER)
        peer["endpoints"] = {"ipv4": BASE_PEER["endpoints"]["ipv4"]}
        config, _ = self.build(peer=peer)
        balancer = next(x for x in config["routing"]["balancers"]
                        if x["tag"] == MODULE.TRANSPORT_TAG)
        self.assertEqual(balancer["selector"], [MODULE.V4_TAG])
        self.assertEqual(balancer["fallbackTag"], MODULE.BLOCK_TAG)
        self.assertIn(MODULE.V4_TAG, config["observatory"]["subjectSelector"])

    def test_existing_routing_rules_and_user_outbounds_are_untouched(self):
        template = deepcopy(BASE_TEMPLATE)
        old_rules = deepcopy(template["routing"]["rules"])
        config, _ = self.build(template=template)
        self.assertEqual(config["routing"]["rules"], old_rules)
        self.assertTrue(any(x["tag"] == "direct" for x in config["outbounds"]))
        self.assertNotIn("final", config["routing"])

    def test_existing_observatory_settings_are_preserved(self):
        template = deepcopy(BASE_TEMPLATE)
        template["observatory"] = {
            "subjectSelector": ["other-node"],
            "probeUrl": "https://example.org/ping",
            "probeInterval": "15s",
            "enableConcurrency": False,
        }
        config, _ = self.build(template=template)
        self.assertEqual(config["observatory"]["probeURL"], "https://example.org/ping")
        self.assertNotIn("probeUrl", config["observatory"])
        self.assertEqual(config["observatory"]["probeInterval"], "15s")
        self.assertFalse(config["observatory"]["enableConcurrency"])
        self.assertIn("other-node", config["observatory"]["subjectSelector"])
        self.assertIn(MODULE.V6_TAG, config["observatory"]["subjectSelector"])

    def test_build_is_idempotent(self):
        first, _ = self.build()
        second, _ = MODULE.build_client_config(first, deepcopy(BASE_PEER))
        tags = [x["tag"] for x in second["outbounds"]]
        self.assertEqual(tags.count(MODULE.V6_TAG), 1)
        self.assertEqual(tags.count(MODULE.V4_TAG), 1)
        self.assertEqual(tags.count(MODULE.BLOCK_TAG), 1)
        self.assertEqual(
            sum(x["tag"] == MODULE.TRANSPORT_TAG for x in second["routing"]["balancers"]), 1
        )

    def test_private_ipv4_is_rejected(self):
        peer = deepcopy(BASE_PEER)
        peer["endpoints"]["ipv4"] = "192.168.1.20"
        with self.assertRaises(MODULE.ConfigError):
            self.build(peer=peer)

    def test_wrong_address_family_is_rejected(self):
        peer = deepcopy(BASE_PEER)
        peer["endpoints"]["ipv6"] = "8.8.8.8"
        with self.assertRaises(MODULE.ConfigError):
            self.build(peer=peer)

    def test_invalid_identity_key_or_short_id_is_rejected(self):
        for field, value in (("uuid", "not-a-uuid"), ("public_key", "not-a-key"), ("short_id", "xyz")):
            peer = deepcopy(BASE_PEER)
            peer[field] = value
            with self.subTest(field=field), self.assertRaises(MODULE.ConfigError):
                self.build(peer=peer)

    def test_invalid_sni_or_flow_is_rejected(self):
        for field, value in (("server_name", "*.example.org"), ("flow", "xtls-rprx-vision-test")):
            peer = deepcopy(BASE_PEER)
            peer[field] = value
            with self.subTest(field=field), self.assertRaises(MODULE.ConfigError):
                self.build(peer=peer)

    def test_custom_probe_url_and_interval_override_existing_values(self):
        template = deepcopy(BASE_TEMPLATE)
        template["observatory"] = {
            "subjectSelector": ["existing"],
            "probeURL": "https://old.example.net/ping",
            "probeInterval": "60s",
        }
        config, _ = MODULE.build_client_config(
            template, deepcopy(BASE_PEER),
            probe_url="https://eu.example.net/health",
            probe_interval="45s",
        )
        self.assertEqual(config["observatory"]["probeURL"], "https://eu.example.net/health")
        self.assertEqual(config["observatory"]["probeInterval"], "45s")

    def test_probe_url_must_be_https_without_query(self):
        with self.assertRaises(MODULE.ConfigError):
            MODULE.build_client_config(deepcopy(BASE_TEMPLATE), deepcopy(BASE_PEER),
                                       probe_url="http://example.org/test")


if __name__ == "__main__":
    unittest.main()
