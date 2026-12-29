#!/usr/bin/env python3
"""Local UIKit diagnostic bundle for systems without an iOS Simulator. Never used for device deployment."""

import os
import plistlib
import shutil
import subprocess
from pathlib import Path

os.chdir(Path(__file__).resolve().parents[1])
app = Path(".build/catalyst-fixtures/NearviewPhone.app")
contents = app / "Contents"
(contents / "MacOS").mkdir(exist_ok=True, parents=True)
shutil.copy2(".build/catalyst-fixtures/NearviewPhone", contents / "MacOS/NearviewPhone")
info = dict(
    CFBundleIdentifier="local.nearview.uikitpreview",
    CFBundleName="Nearview Preview",
    CFBundleDisplayName="Nearview Preview",
    CFBundleVersion="1",
    CFBundleShortVersionString="0.2.0",
    CFBundleExecutable="NearviewPhone",
    CFBundlePackageType="APPL",
    CFBundleSupportedPlatforms=["MacOSX"],
    UIDeviceFamily=[2],
    LSMinimumSystemVersion="14.4",
    NSPrincipalClass="NSApplication",
    UIApplicationSceneManifest={"UIApplicationSupportsMultipleScenes": False},
)
info.update(plistlib.loads(Path("Apps/PhoneViewer/Info.plist").read_bytes()))
(contents / "Info.plist").write_bytes(plistlib.dumps(info))
subprocess.run(["codesign", "--force", "--sign", "-", "--timestamp=none", str(app)], check=True)
