#!/usr/bin/env python3
"""Wrap local Mac executables and ad-hoc sign only the two generated bundles."""

import os
import plistlib
import shutil
import subprocess
import sys
from pathlib import Path

os.chdir(Path(__file__).resolve().parents[1])
binary_dir = Path(sys.argv[1] if len(sys.argv) > 1 else ".build/native")
for product, role in (("NearviewHost", "Host"), ("NearviewMac", "Viewer")):
    app = Path(".build/apps") / (product + ".app")
    contents = app / "Contents"
    executable = contents / "MacOS" / product
    executable.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(binary_dir / product, executable)
    (contents / "Resources").mkdir(exist_ok=True)
    shutil.copy2("Core/Support.txt", contents / "Resources/Support.txt")
    info = dict(
        CFBundleName="Nearview " + role,
        CFBundleDisplayName="Nearview " + role,
        CFBundleExecutable=product,
        CFBundleIdentifier="local.nearview." + role.lower(),
        CFBundlePackageType="APPL",
        CFBundleVersion="2",
        CFBundleShortVersionString="0.5.0",
        LSMinimumSystemVersion="14.0",
        NSHighResolutionCapable=True,
        NSPrincipalClass="NSApplication",
    )
    source = "Host" if product == "NearviewHost" else "MacViewer"
    info.update(plistlib.loads((Path("Apps") / source / "Info.plist").read_bytes()))
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))
    subprocess.run(["codesign", "--force", "--sign", "-", "--timestamp=none", str(app)], check=True)
    subprocess.run(["codesign", "--verify", "--strict", str(app)], check=True)
    print(app)
