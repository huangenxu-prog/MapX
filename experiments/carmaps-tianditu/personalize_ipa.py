#!/usr/bin/env python3
"""Create a private, unsigned IPA with a bundled key. Run before signing."""
import argparse
import getpass
import os
import plistlib
import tempfile
import zipfile
from pathlib import Path

p = argparse.ArgumentParser(description=__doc__)
p.add_argument("input_ipa", type=Path)
p.add_argument("output_ipa", type=Path)
a = p.parse_args()
if a.input_ipa.resolve() == a.output_ipa.resolve() or a.output_ipa.exists():
    p.error("output must be a new file")
key = getpass.getpass("Tianditu Key (hidden): ").strip()
if not key or not key.isascii() or not key.isalnum():
    p.error("invalid key format")
tmp = None
try:
    with zipfile.ZipFile(a.input_ipa) as src:
        infos = src.infolist()
        matches = [i for i in infos if i.filename.count("/") == 2 and
                   i.filename.startswith("Payload/") and
                   i.filename.endswith(".app/Info.plist")]
        if len(matches) != 1:
            p.error("expected one main application Info.plist")
        item = matches[0]
        data = plistlib.loads(src.read(item))
        if data.get("CFBundleIdentifier") != "com.huangenxu.carmapstianditu.CarMaps":
            p.error("not the MapX Tianditu app")
        data["MapXTiandituKey"] = key
        with tempfile.NamedTemporaryFile(dir=a.output_ipa.parent, delete=False) as f:
            tmp = Path(f.name)
        with zipfile.ZipFile(tmp, "w") as dst:
            for info in infos:
                content = plistlib.dumps(data, fmt=plistlib.FMT_BINARY) if info is item else src.read(info)
                dst.writestr(info, content)
        with zipfile.ZipFile(tmp) as check:
            if check.testzip() is not None:
                raise RuntimeError("IPA archive integrity check failed")
            assert plistlib.loads(check.read(item.filename))["MapXTiandituKey"] == key
        # Never overwrite another user's file, even if created during packaging.
        os.link(tmp, a.output_ipa)
    print("Private unsigned IPA created; sign it before installing.")
finally:
    if tmp is not None:
        tmp.unlink(missing_ok=True)
