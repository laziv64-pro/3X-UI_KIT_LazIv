#!/usr/bin/env python3
"""Guard the pinned Xray installation path against unsafe panel API updates."""
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
installer = (ROOT / "scripts/3x-ui.sh").read_text()
kit = (ROOT / "scripts/kit.sh").read_text()
cascade = (ROOT / "scripts/laziv/cascade-xray.sh").read_text()

assert 'XRAY_CORE="v26.6.27"' in installer
assert 'XRAY_PIN="v26.6.27"' in kit
assert 'XRAY_PIN="v26.6.27"' in cascade
for name, source in (("installer", installer), ("kit", kit), ("cascade", cascade)):
    assert "XTLS/Xray-core/releases/download/" in source, f"{name}: no official Xray release download"
    assert "sha256sum" in source, f"{name}: no SHA256 verification"
    assert "run -test -c /usr/local/x-ui/bin/config.json" in source, f"{name}: no config test"
    assert "server/installXray/" not in source, f"{name}: unsafe 3X-UI installXray API call remains"
    assert "xray.before" in source, f"{name}: no rollback copy"
print("Xray pinning: verified download, config test, rollback, no panel install API")
