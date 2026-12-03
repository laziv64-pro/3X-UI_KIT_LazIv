#!/usr/bin/env python3
"""Build a safe VLESS/REALITY RU->EU transport fragment for the 3X-UI Xray template.

The builder only adds outbound, balancer and observatory objects. It deliberately
does not add routing rules, so installing the transport does not move user traffic.
"""
from __future__ import annotations

import argparse
import base64
import ipaddress
import json
import os
import re
import sys
import tempfile
import uuid as uuidlib
from pathlib import Path
from typing import Any

TRANSPORT_TAG = "laziv-eu-transport"
V6_TAG = "laziv-eu-v6"
V4_TAG = "laziv-eu-v4"
BLOCK_TAG = "laziv-eu-blocked"
RESERVED_OUTBOUND_TAGS = {V6_TAG, V4_TAG, BLOCK_TAG}
DEFAULT_PROBE_URL = "https://www.google.com/generate_204"
DEFAULT_PROBE_INTERVAL = "30s"
FLOW = "xtls-rprx-vision"


class ConfigError(ValueError):
    """Invalid peer bundle or Xray template."""


def _read_json(path: str) -> Any:
    try:
        if path == "-":
            return json.load(sys.stdin)
        with open(path, "r", encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, json.JSONDecodeError) as exc:
        raise ConfigError(f"cannot read JSON from {path}: {exc}") from exc


def _write_json(path: str, value: Any) -> None:
    serialized = json.dumps(value, ensure_ascii=False, indent=2) + "\n"
    if path == "-":
        sys.stdout.write(serialized)
        return
    destination = Path(path)
    destination.parent.mkdir(parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix=f".{destination.name}.", dir=str(destination.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(serialized)
            handle.flush()
            os.fsync(handle.fileno())
        os.chmod(temporary, 0o600)
        os.replace(temporary, destination)
    except Exception:
        try:
            os.unlink(temporary)
        except OSError:
            pass
        raise


def _validate_server_name(value: Any) -> str:
    if not isinstance(value, str) or not value or len(value) > 253:
        raise ConfigError("server_name must be a valid DNS name")
    value = value.rstrip(".")
    labels = value.split(".")
    if len(labels) < 2 or any(
        not re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?", label)
        for label in labels
    ):
        raise ConfigError("server_name must be a valid DNS name (no wildcard or IP literal)")
    return value


def _validate_peer(peer: Any) -> dict[str, Any]:
    if not isinstance(peer, dict):
        raise ConfigError("peer bundle must be a JSON object")
    if peer.get("schema_version") != 1:
        raise ConfigError("unsupported peer bundle schema_version")
    if peer.get("transport") != "vless-reality":
        raise ConfigError("peer bundle transport must be vless-reality")

    try:
        user_id = str(uuidlib.UUID(str(peer.get("uuid", ""))))
    except (ValueError, AttributeError) as exc:
        raise ConfigError("peer bundle uuid must be a valid UUID") from exc

    public_key = peer.get("public_key")
    if not isinstance(public_key, str) or not re.fullmatch(r"[A-Za-z0-9_-]{43}", public_key):
        raise ConfigError("peer bundle public_key must be a 32-byte base64url X25519 key")
    try:
        decoded_public_key = base64.b64decode(
            public_key + "=" * ((4 - len(public_key) % 4) % 4),
            altchars=b"-_",
            validate=True,
        )
    except (ValueError, base64.binascii.Error) as exc:
        raise ConfigError("peer bundle public_key is not valid base64url") from exc
    if len(decoded_public_key) != 32:
        raise ConfigError("peer bundle public_key must decode to 32 bytes")

    short_id = peer.get("short_id")
    if not isinstance(short_id, str) or not re.fullmatch(r"(?:[0-9a-fA-F]{2}){1,8}", short_id):
        raise ConfigError("short_id must contain 2..16 even-length hexadecimal characters")

    server_name = _validate_server_name(peer.get("server_name"))
    try:
        port = int(peer.get("port"))
    except (TypeError, ValueError) as exc:
        raise ConfigError("port must be an integer from 1 to 65535") from exc
    if not 1 <= port <= 65535:
        raise ConfigError("port must be an integer from 1 to 65535")

    endpoints = peer.get("endpoints")
    if not isinstance(endpoints, dict):
        raise ConfigError("peer bundle endpoints must be an object")
    validated_endpoints: dict[str, str] = {}
    for key, version in (("ipv6", 6), ("ipv4", 4)):
        value = endpoints.get(key)
        if value in (None, ""):
            continue
        try:
            address = ipaddress.ip_address(str(value))
        except ValueError as exc:
            raise ConfigError(f"endpoints.{key} is not a valid IP address") from exc
        if address.version != version:
            raise ConfigError(f"endpoints.{key} has the wrong address family")
        if not address.is_global:
            raise ConfigError(f"endpoints.{key} must be globally routable; use the NAT's public address")
        validated_endpoints[key] = str(address)

    if not validated_endpoints:
        raise ConfigError("peer bundle must contain at least one global IPv4 or IPv6 endpoint")

    flow = peer.get("flow", FLOW)
    if flow != FLOW:
        raise ConfigError(f"unsupported flow: expected {FLOW}")

    return {
        "uuid": user_id,
        "public_key": public_key,
        "short_id": short_id.lower(),
        "server_name": server_name,
        "port": port,
        "flow": flow,
        "endpoints": validated_endpoints,
    }


def _vless_outbound(tag: str, address: str, peer: dict[str, Any]) -> dict[str, Any]:
    return {
        "tag": tag,
        "protocol": "vless",
        "settings": {
            "vnext": [{
                "address": address,
                "port": peer["port"],
                "users": [{
                    "id": peer["uuid"],
                    "encryption": "none",
                    "flow": peer["flow"],
                }],
            }],
        },
        "streamSettings": {
            "network": "raw",
            "security": "reality",
            "realitySettings": {
                "serverName": peer["server_name"],
                "fingerprint": "chrome",
                "publicKey": peer["public_key"],
                "shortId": peer["short_id"],
                "spiderX": "/",
            },
        },
    }


def build_client_config(
    template: Any,
    peer_bundle: Any,
    probe_url: str | None = None,
    probe_interval: str | None = None,
) -> tuple[dict[str, Any], list[dict[str, Any]]]:
    """Merge the RU->EU transport objects into a 3X-UI Xray template."""
    if not isinstance(template, dict):
        raise ConfigError("Xray template must be a JSON object")
    if probe_url is not None and (
        not isinstance(probe_url, str)
        or not re.fullmatch(r"https://[A-Za-z0-9.-]+(?::[0-9]{1,5})?/[A-Za-z0-9._~/%-]*", probe_url)
    ):
        raise ConfigError("probe_url must be an HTTPS URL without credentials or query")
    if probe_interval is not None and (
        not isinstance(probe_interval, str)
        or not re.fullmatch(r"(?:[1-9][0-9]*)(?:s|m)", probe_interval)
    ):
        raise ConfigError("probe_interval must be an integer number of seconds or minutes")

    peer = _validate_peer(peer_bundle)
    endpoints = peer["endpoints"]
    transport_outbounds: list[dict[str, Any]] = []
    observed_tags: list[str] = []

    if "ipv6" in endpoints:
        transport_outbounds.append(_vless_outbound(V6_TAG, endpoints["ipv6"], peer))
        observed_tags.append(V6_TAG)
    if "ipv4" in endpoints:
        transport_outbounds.append(_vless_outbound(V4_TAG, endpoints["ipv4"], peer))
        if "ipv6" not in endpoints:
            observed_tags.append(V4_TAG)

    fallback_tag = V4_TAG if "ipv6" in endpoints and "ipv4" in endpoints else BLOCK_TAG
    transport_outbounds.append({
        "tag": BLOCK_TAG,
        "protocol": "blackhole",
        "settings": {},
    })

    outbounds = template.get("outbounds", [])
    if not isinstance(outbounds, list) or any(not isinstance(item, dict) for item in outbounds):
        raise ConfigError("Xray template outbounds must be an array of objects")
    template["outbounds"] = [
        item for item in outbounds
        if item.get("tag") not in RESERVED_OUTBOUND_TAGS
    ] + transport_outbounds

    routing = template.setdefault("routing", {})
    if not isinstance(routing, dict):
        raise ConfigError("Xray template routing must be an object")
    balancers = routing.setdefault("balancers", [])
    if not isinstance(balancers, list) or any(not isinstance(item, dict) for item in balancers):
        raise ConfigError("Xray template routing.balancers must be an array of objects")
    routing["balancers"] = [
        item for item in balancers if item.get("tag") != TRANSPORT_TAG
    ] + [{
        "tag": TRANSPORT_TAG,
        "selector": observed_tags,
        "fallbackTag": fallback_tag,
        "strategy": {"type": "roundRobin"},
    }]

    # Keep existing observatory settings and add only our own outbound selector.
    observatory = template.setdefault("observatory", {})
    if not isinstance(observatory, dict):
        raise ConfigError("Xray template observatory must be an object")
    subjects = observatory.setdefault("subjectSelector", [])
    if not isinstance(subjects, list) or any(not isinstance(item, str) for item in subjects):
        raise ConfigError("Xray template observatory.subjectSelector must be an array of strings")
    observatory["subjectSelector"] = sorted(set(subjects + observed_tags))
    if "probeURL" not in observatory and "probeUrl" in observatory:
        observatory["probeURL"] = observatory.pop("probeUrl")
    if probe_url is not None:
        observatory["probeURL"] = probe_url
    else:
        observatory.setdefault("probeURL", DEFAULT_PROBE_URL)
    if probe_interval is not None:
        observatory["probeInterval"] = probe_interval
    else:
        observatory.setdefault("probeInterval", DEFAULT_PROBE_INTERVAL)
    observatory.setdefault("enableConcurrency", True)

    # No routing rule is created here. User traffic stays on its current route
    # until the later RU Direct / Foreign via EU routing stage is explicitly enabled.
    # The preflight test endpoint should test only dialable peer outbounds, not the blackhole sink.
    test_outbounds = [item for item in transport_outbounds if item.get("protocol") == "vless"]
    return template, test_outbounds


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    build = sub.add_parser("build-client", help="merge transport objects into a Xray template")
    build.add_argument("--peer", required=True, help="EU peer pairing JSON")
    build.add_argument("--template", required=True, help="current Xray template JSON")
    build.add_argument("--output", required=True, help="output Xray template JSON or - for stdout")
    build.add_argument("--outbounds-output", help="write only the generated transport outbounds")
    build.add_argument("--probe-url", default=None, help="HTTPS URL reachable through the EU exit (overrides template observatory probeURL)")
    build.add_argument("--probe-interval", default=None, help="Xray observatory probe interval, e.g. 30s or 1m")

    args = parser.parse_args()
    try:
        peer = _read_json(args.peer)
        template = _read_json(args.template)
        config, outbounds = build_client_config(template, peer, args.probe_url, args.probe_interval)
        _write_json(args.output, config)
        if args.outbounds_output:
            _write_json(args.outbounds_output, outbounds)
    except ConfigError as exc:
        print(f"Ошибка: {exc}", file=sys.stderr)
        return 2
    except OSError as exc:
        print(f"Ошибка записи: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
