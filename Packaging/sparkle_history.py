# SPDX-License-Identifier: GPL-3.0-only
"""Read current and legacy Sparkle RSS items and validate EdDSA signatures/metadata."""

from __future__ import annotations

import base64
import binascii
import json
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
DISALLOWED_XML_RE = re.compile(r"<!(?:DOCTYPE|ENTITY)\b", flags=re.IGNORECASE)
ED25519_SIGNATURE_RE = re.compile(r"^[A-Za-z0-9+/]{86}==$")
ED25519_SIGNATURE_BYTES = 64


def validate_ed25519_signature(signature: object) -> str:
    """Strictly validate a base64-encoded 64-byte Sparkle Ed25519 signature (88 chars ending in '==')."""
    if not isinstance(signature, str):
        raise ValueError("EdDSA signature must be a string")
    if not ED25519_SIGNATURE_RE.fullmatch(signature):
        raise ValueError(
            f"Malformed or truncated EdDSA signature (expected 88 base64 chars ending in '==', got len={len(signature)})"
        )
    try:
        decoded = base64.b64decode(signature, validate=True)
    except (ValueError, binascii.Error) as exc:
        raise ValueError(f"Invalid base64 EdDSA signature: {exc}") from exc
    if len(decoded) != ED25519_SIGNATURE_BYTES:
        raise ValueError(f"Decoded EdDSA signature must be {ED25519_SIGNATURE_BYTES} bytes (got {len(decoded)})")
    return signature


def item_value(item: ET.Element, name: str) -> str:
    key = f"{{{SPARKLE_NS}}}{name}"
    value = (item.findtext(key) or "").strip()
    enclosure = item.find("enclosure")
    if not value and enclosure is not None:
        value = enclosure.get(key, "").strip()
    return value


def previous_items(path: str | Path) -> list[ET.Element]:
    try:
        xml = Path(path).read_text(encoding="utf-8")
        if DISALLOWED_XML_RE.search(xml):
            raise ValueError("disallowed XML declaration")
        items = ET.fromstring(xml).findall("./channel/item")
        if not items or any(not re.fullmatch(r"[0-9]+", item_value(item, "version")) for item in items):
            raise ValueError("expected a nonempty channel with numeric build numbers")
        return items
    except (OSError, ValueError, ET.ParseError) as error:
        raise SystemExit(f"Invalid previous appcast {path}: {error}") from error


def max_build_version(path: str | Path) -> int:
    return max(int(item_value(item, "version")) for item in previous_items(path))


def read_appcast_metadata(path: str | Path) -> dict[str, object]:
    raw = json.loads(Path(path).read_text(encoding="utf-8"))
    if not isinstance(raw, dict):
        raise ValueError("appcast metadata JSON must be an object")
    ed_sig = validate_ed25519_signature(raw.get("ed_signature"))
    pkg_len = raw.get("pkg_length")
    if isinstance(pkg_len, bool) or not isinstance(pkg_len, int) or pkg_len <= 0:
        raise ValueError(f"Invalid pkg_length in appcast metadata: {pkg_len!r}")
    appcast_path = raw.get("appcast_path")
    if not isinstance(appcast_path, str) or not appcast_path.strip():
        raise ValueError("Missing appcast_path in appcast metadata")
    return {
        "appcast_path": appcast_path,
        "pkg_length": pkg_len,
        "ed_signature": ed_sig,
    }


def _main(argv: list[str]) -> int:
    if len(argv) == 3 and argv[1] == "max-build":
        print(max_build_version(argv[2]))
        return 0
    if len(argv) == 4 and argv[1] == "read-metadata":
        meta = read_appcast_metadata(argv[2])
        field = argv[3]
        if field not in meta:
            raise SystemExit(f"Unknown metadata field: {field}")
        print(meta[field])
        return 0
    if len(argv) == 3 and argv[1] == "validate-signature":
        print(validate_ed25519_signature(argv[2]))
        return 0
    raise SystemExit(
        "Usage: sparkle_history.py <max-build XML | read-metadata JSON FIELD | validate-signature SIG>"
    )


if __name__ == "__main__":
    raise SystemExit(_main(sys.argv))
