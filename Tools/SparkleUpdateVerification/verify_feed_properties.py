# SPDX-License-Identifier: GPL-3.0-only
"""Property & contract tests for Sparkle feed verification, EdDSA signatures, duplicates & same-version overrides."""

from __future__ import annotations

import base64
import json
import os
import re
import subprocess
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Packaging"))
import sparkle_history  # noqa: E402

template_path = Path(sys.argv[1])
directory = Path(sys.argv[2])
sign_update = sys.argv[3] if len(sys.argv) > 3 and sys.argv[3] else ""
ed_key_file = sys.argv[4] if len(sys.argv) > 4 and sys.argv[4] else ""
expected_pub_key = sys.argv[5] if len(sys.argv) > 5 and sys.argv[5] else ""

template = template_path.read_text(encoding="utf-8")
verifier = ROOT / "Packaging/verify_sparkle_appcast.py"
generator = ROOT / "Packaging/generate_sparkle_appcast.sh"
feed = directory / "property-test.xml"
missing = directory / "absent.xml"


def verify(path: Path, version: str, channel: str, previous: Path | None = None,
           expected_version: str = "202612090754", expected_sig: str = "") -> subprocess.CompletedProcess[str]:
    args = [
        sys.executable, "-B", str(verifier),
        "--appcast", str(path),
        "--expected-version", expected_version,
        "--expected-short-version", version,
        "--expected-channel", channel,
    ]
    if previous is not None:
        args.extend(["--previous-appcast", str(previous)])
    if expected_sig:
        args.extend(["--expected-signature", expected_sig])
    return subprocess.run(args, capture_output=True, text=True)


def expect(result: subprocess.CompletedProcess[str], valid: bool) -> None:
    if (result.returncode == 0) != valid:
        raise AssertionError(f"{result.args}: status {result.returncode}, {result.stderr}")


# 1. Exhaustive 24 channel/version combinations + missing/empty history fail-closed checks.
for base in ["0.9", "1.5.0", "10.12.16"]:
    for suffix in ["", "-beta.1", "-beta.12", "-rc.1"]:
        version = base + suffix
        for channel in ["stable", "beta"]:
            tag = f"<sparkle:shortVersionString>{version}</sparkle:shortVersionString>"
            if channel == "beta":
                tag += "<sparkle:channel>beta</sparkle:channel>"
            feed.write_text(
                template.replace("<sparkle:shortVersionString>1.5.0</sparkle:shortVersionString>", tag),
                encoding="utf-8",
            )
            expect(
                verify(feed, version, channel),
                (not suffix and channel == "stable") or (suffix.startswith("-beta.") and channel == "beta"),
            )

for previous in [missing, directory / "invalid-history.xml"]:
    if previous != missing:
        previous.write_text("<rss><channel/></rss>", encoding="utf-8")
    expect(verify(template_path, "1.5.0", "stable", previous), False)
expect(verify(missing, "1.5.0", "stable"), False)

# 2. EdDSA signature truncation & format contract test (regression lock for trailing `==` strip).
valid_sig = base64.b64encode(bytes(range(64))).decode("ascii")
assert len(valid_sig) == 88 and valid_sig.endswith("==")
assert sparkle_history.validate_ed25519_signature(valid_sig) == valid_sig

malformed_signatures = [
    "",
    valid_sig[:-2],                        # 86 chars: trailing '==' stripped (exact awk -F= bug!)
    valid_sig[:-1],                        # 87 chars: single '=' stripped
    valid_sig[:-3],                        # 85 chars: truncated payload
    valid_sig + "=",                       # 89 chars: extra '='
    " " + valid_sig,                       # leading whitespace
    valid_sig + "\n",                      # trailing newline
    valid_sig[:10] + "!" + valid_sig[11:], # invalid base64 char
    base64.b64encode(b"x" * 63).decode("ascii"),  # 63 bytes (84 chars)
    base64.b64encode(b"x" * 65).decode("ascii"),  # 65 bytes (88 chars, no '==')
    "SPARKLE_ED_SIGNATURE=" + valid_sig,   # unstripped key= prefix
]

sig_match = re.search(r'sparkle:edSignature="([^"]+)"', template)
assert sig_match is not None
orig_sig = sig_match.group(1)
assert sparkle_history.validate_ed25519_signature(orig_sig) == orig_sig

for bad_sig in malformed_signatures:
    failed_validator = False
    try:
        sparkle_history.validate_ed25519_signature(bad_sig)
    except ValueError:
        failed_validator = True
    assert failed_validator, f"validate_ed25519_signature unexpectedly accepted {bad_sig!r}"

    # Metadata JSON reader must also fail closed on malformed/truncated signature.
    bad_meta = directory / "bad-meta.json"
    bad_meta.write_text(
        json.dumps({"appcast_path": str(template_path), "pkg_length": 123, "ed_signature": bad_sig}),
        encoding="utf-8",
    )
    failed_meta = False
    try:
        sparkle_history.read_appcast_metadata(bad_meta)
    except ValueError:
        failed_meta = True
    assert failed_meta, f"read_appcast_metadata unexpectedly accepted {bad_sig!r}"

    # Appcast verifier must reject malformed signature in XML enclosure AND in --expected-signature.
    bad_xml = template.replace(f'sparkle:edSignature="{orig_sig}"', f'sparkle:edSignature="{bad_sig}"', 1)
    feed.write_text(bad_xml, encoding="utf-8")
    expect(verify(feed, "1.5.0", "stable"), False)
    if bad_sig:
        expect(verify(template_path, "1.5.0", "stable", expected_sig=bad_sig), False)

# 3. Duplicate sparkle:version detection (child element, legacy enclosure attribute, and mixed).
ns = sparkle_history.SPARKLE_NS
dup_items = [
    f"""    <item>
      <title>RecognizeMe 1.5.0</title>
      <sparkle:version>202612090754</sparkle:version>
      <sparkle:shortVersionString>1.5.0</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion>
      <enclosure url="https://github.com/RyouDYFZ/RecognizeMe/releases/download/v1.5.0/dup1.pkg" length="100" type="application/octet-stream" sparkle:installationType="package" sparkle:edSignature="{valid_sig}" />
    </item>""",
    f"""    <item>
      <title>RecognizeMe 1.5.0 legacy</title>
      <enclosure url="https://github.com/RyouDYFZ/RecognizeMe/releases/download/v1.5.0/dup2.pkg" length="101" type="application/octet-stream" sparkle:version="202612090754" sparkle:shortVersionString="1.5.0" sparkle:minimumSystemVersion="15.0" sparkle:installationType="package" sparkle:edSignature="{valid_sig}" />
    </item>""",
]
for dup_snippet in dup_items:
    dup_feed = template.replace("</channel>", dup_snippet + "\n  </channel>", 1)
    feed.write_text(dup_feed, encoding="utf-8")
    expect(verify(feed, "1.5.0", "stable"), False)

# Legacy enclosure-attribute single item must parse cleanly in verify_sparkle_appcast.py & max_build_version.
legacy_single = f"""<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="{ns}">
  <channel>
    <title>RecognizeMe Updates</title>
    <item>
      <title>RecognizeMe 1.5.0</title>
      <enclosure url="https://github.com/RyouDYFZ/RecognizeMe/releases/download/v1.5.0/RecognizeMe-1.5.0.pkg" length="101" type="application/octet-stream" sparkle:version="202612090754" sparkle:shortVersionString="1.5.0" sparkle:minimumSystemVersion="15.0" sparkle:installationType="package" sparkle:edSignature="{valid_sig}" />
    </item>
  </channel>
</rss>
<!-- sparkle-signatures: dummy -->
"""
feed.write_text(legacy_single, encoding="utf-8")
expect(verify(feed, "1.5.0", "stable"), True)
assert sparkle_history.max_build_version(feed) == 202612090754

# 4. Same-version historical override property matrix (stable/beta x element/legacy-attr stale items)
#    using real generate_sparkle_appcast.sh --metadata-json + sparkle_history.read_appcast_metadata!
live_override_count = 0
if sign_update and Path(sign_update).is_file():
    target_build = "202612150101"
    for target_channel, target_short in [("stable", "1.7.0"), ("beta", "1.7.0-beta.2")]:
        for stale_style in ["element", "legacy_attr"]:
            for stale_channel, stale_short in [("stable", "1.7.0"), ("beta", "1.7.0-beta.1")]:
                case_id = f"{target_channel}-{stale_style}-{stale_channel}"
                pkg = directory / f"prop-{case_id}.pkg"
                pkg.write_bytes(f"payload-{case_id}-{live_override_count}\n".encode("utf-8"))

                stale_chan_xml = f"<sparkle:channel>{stale_channel}</sparkle:channel>" if stale_channel == "beta" else ""
                if stale_style == "element":
                    stale_item = f"""    <item>
      <title>Stale {stale_short}</title>
      <sparkle:version>{target_build}</sparkle:version>
      <sparkle:shortVersionString>{stale_short}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion>
      {stale_chan_xml}
      <enclosure url="https://github.com/RyouDYFZ/RecognizeMe/releases/download/v0/stale.pkg" length="777" type="application/octet-stream" sparkle:installationType="package" sparkle:edSignature="{valid_sig}" />
    </item>"""
                else:
                    stale_item = f"""    <item>
      <title>Stale {stale_short}</title>
      {stale_chan_xml}
      <enclosure url="https://github.com/RyouDYFZ/RecognizeMe/releases/download/v0/stale.pkg" length="777" type="application/octet-stream" sparkle:version="{target_build}" sparkle:shortVersionString="{stale_short}" sparkle:minimumSystemVersion="15.0" sparkle:installationType="package" sparkle:edSignature="{valid_sig}" />
    </item>"""

                prev_xml = directory / f"prev-{case_id}.xml"
                prev_xml.write_text(template.replace("</channel>", stale_item + "\n  </channel>", 1), encoding="utf-8")
                out_xml = directory / f"out-{case_id}.xml"
                meta_json = directory / f"meta-{case_id}.json"
                dl_url = f"https://github.com/RyouDYFZ/RecognizeMe/releases/download/v{target_short}/RecognizeMe-{target_short}.pkg"

                cmd = [
                    "bash", str(generator),
                    "--sparkle-bin-dir", str(Path(sign_update).parent),
                    "--pkg", str(pkg),
                    "--download-url", dl_url,
                    "--version", target_build,
                    "--short-version", target_short,
                    "--channel", target_channel,
                    "--min-os", "15.0",
                    "--previous-appcast", str(prev_xml),
                    "--output", str(out_xml),
                    "--metadata-json", str(meta_json),
                ]
                if ed_key_file:
                    cmd.extend(["--ed-key-file", ed_key_file])
                if expected_pub_key:
                    cmd.extend(["--expected-public-key", expected_pub_key])
                gen_res = subprocess.run(cmd, capture_output=True, text=True)
                assert gen_res.returncode == 0, f"generate failed for {case_id}: {gen_res.stderr}"

                # Validate structured metadata JSON round-trip (exact 88-char '==' Ed25519 signature).
                meta = sparkle_history.read_appcast_metadata(meta_json)
                assert meta["pkg_length"] == pkg.stat().st_size
                assert str(meta["ed_signature"]).endswith("==") and len(str(meta["ed_signature"])) == 88

                # Verify generated XML has strictly 1 item for target_build and carries NEW enclosure/sig.
                out_root = ET.fromstring(re.sub(r"<!--\s*sparkle-signatures:[^>]+-->", "", out_xml.read_text(encoding="utf-8")))
                items = out_root.findall("./channel/item")
                versions = [sparkle_history.item_value(it, "version") for it in items]
                assert len(versions) == len(set(versions)), f"duplicate versions in {case_id}: {versions}"
                matching = [it for it in items if sparkle_history.item_value(it, "version") == target_build]
                assert len(matching) == 1
                enc = matching[0].find("enclosure")
                assert enc is not None
                assert enc.get("length") == str(meta["pkg_length"]) and enc.get("length") != "777"
                assert enc.get(f"{{{ns}}}edSignature") == meta["ed_signature"]

                # Strict verifier with sign_update + expected_sig must pass.
                v_cmd = [
                    sys.executable, "-B", str(verifier),
                    "--appcast", str(out_xml),
                    "--expected-version", target_build,
                    "--expected-short-version", target_short,
                    "--expected-channel", target_channel,
                    "--expected-download-url", dl_url,
                    "--expected-length", str(meta["pkg_length"]),
                    "--expected-signature", str(meta["ed_signature"]),
                    "--sign-update", sign_update,
                ]
                if ed_key_file:
                    v_cmd.extend(["--ed-key-file", ed_key_file])
                expect(subprocess.run(v_cmd, capture_output=True, text=True), True)
                live_override_count += 1

print(
    f"[PASS] 24 channel/version cases, {len(malformed_signatures)} malformed/truncated EdDSA signatures, "
    f"duplicate element/legacy-attr detection, and {live_override_count} live same-version override runs verified."
)
