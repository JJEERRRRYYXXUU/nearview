#!/usr/bin/env python3
"""Build a one-use XCUITest runner for the separately signed Nearview Checks app."""

import argparse
import os
import plistlib
import runpy
import secrets
import shutil
import subprocess
import tempfile
import uuid
from pathlib import Path
from xml.etree import ElementTree as XML

from device import BUILD, REPORTS, Device, check, signing, stage

TARGET = "NearviewGestures"


def make_project(folder, team, bundle, request, simulator=False, direct=False):
    """Generate both test targets in a disposable tree. Never edit the real scheme."""
    stage(folder, generate=False)
    if simulator:
        if direct or (Path(__file__).resolve().parents[1] / ".build/apple/NearviewCoreFFI.xcframework").is_dir():
            apple = Path(__file__).resolve().parents[1] / ".build/apple"
            check((apple / "NearviewCoreFFI.xcframework").is_dir(), "Build the Apple core first")
            shutil.copytree(apple, folder / ".build/apple")
        entry = "PeerSetup.swift" if direct else "Interaction.swift"
        shutil.copyfile(folder / "Tests/Fixtures/Simulator" / entry, folder / "Apps/PhoneViewer/Application.swift")
        if not direct:
            for fixture in ("PanProbe.swift", "RapidKeyboardProbe.swift"):
                shutil.copyfile(folder / "Tests/Fixtures/Simulator" / fixture, folder / "Apps/PhoneViewer" / fixture)
    previous = Path.cwd()
    try:
        base = runpy.run_path(str(folder / "Scripts/project.py"))
    finally:
        os.chdir(previous)
    add, configs = base["add"], base["configurations"]
    objects, ident = base["objects"], base["ident"]
    app = ident("NearviewPhone")
    for mode in ("Debug", "Release"):
        app_config = objects[ident("NearviewPhone" + mode)]["buildSettings"]
        app_config.update(
            PRODUCT_BUNDLE_IDENTIFIER=bundle,
            DEVELOPMENT_TEAM=team,
            INFOPLIST_KEY_CFBundleDisplayName="Nearview Checks",
        )
    source = add(
        "touch",
        "PBXFileReference",
        lastKnownFileType="sourcecode.swift",
        path=f"Tests/Fixtures/{'Simulator' if simulator else 'Device'}/Gestures.swift",
        sourceTree="SOURCE_ROOT",
    )
    objects[base["root"]]["children"].append(source)
    file = add("touch-file", "PBXBuildFile", fileRef=source)
    sources = add(
        "touch-sources",
        "PBXSourcesBuildPhase",
        files=[file],
        buildActionMask=2147483647,
        runOnlyForDeploymentPostprocessing=0,
    )
    product = add(
        "touch-bundle",
        "PBXFileReference",
        explicitFileType="wrapper.cfbundle",
        includeInIndex=0,
        path=TARGET + ".xctest",
        sourceTree="BUILT_PRODUCTS_DIR",
    )
    objects[base["output"]]["children"].append(product)
    config = dict(
        PRODUCT_NAME=TARGET,
        PRODUCT_BUNDLE_IDENTIFIER=bundle + ".gestures",
        SDKROOT="iphoneos",
        DEPLOYMENT_POSTPROCESSING="NO",
        GENERATE_INFOPLIST_FILE="YES",
        DEVELOPMENT_TEAM=team,
        CODE_SIGN_STYLE="Automatic",
        IPHONEOS_DEPLOYMENT_TARGET="17.4",
        TARGETED_DEVICE_FAMILY="1,2",
        TEST_TARGET_NAME="NearviewPhone",
        SUPPORTED_PLATFORMS="iphonesimulator" if simulator else "iphoneos",
        LD_RUNPATH_SEARCH_PATHS=["$(inherited)", "@executable_path/Frameworks", "@loader_path/Frameworks"],
    )
    dep = add("touch-target", "PBXTargetDependency", target=app)
    tests = add(
        TARGET,
        "PBXNativeTarget",
        name=TARGET,
        productName=TARGET,
        productReference=product,
        productType="com.apple.product-type.bundle.ui-testing",
        buildPhases=[sources],
        buildConfigurationList=configs(TARGET, config),
        buildRules=[],
        dependencies=[dep],
    )
    objects[base["proj"]]["targets"].append(tests)
    path = folder / "Nearview.xcodeproj"
    (path / "project.pbxproj").write_text("// !$*UTF8*$!\n" + base["serialize"](base["doc"]) + "\n")
    scheme = path / "xcshareddata/xcschemes/NearviewPhone.xcscheme"
    doc = XML.parse(scheme)
    entry = XML.SubElement(
        doc.find("./BuildAction/BuildActionEntries"),
        "BuildActionEntry",
        buildForTesting="YES",
        buildForRunning="NO",
        buildForProfiling="NO",
        buildForArchiving="NO",
        buildForAnalyzing="NO",
    )
    action = doc.find("./TestAction")
    action.attrib.update(
        buildConfiguration="Release",
        shouldUseLaunchSchemeArgsEnv="NO",
        systemAttachmentLifetime="deleteOnSuccess",
        userAttachmentLifetime="keepAlways" if simulator else "deleteOnSuccess",
    )
    chosen = XML.SubElement(
        XML.SubElement(action, "Testables"), "TestableReference", skipped="NO", parallelizable="NO"
    )
    for node in (entry, chosen):
        XML.SubElement(
            node,
            "BuildableReference",
            BuildableIdentifier="primary",
            BlueprintIdentifier=tests,
            BuildableName=TARGET + ".xctest",
            BlueprintName=TARGET,
            ReferencedContainer="container:Nearview.xcodeproj",
        )
    XML.SubElement(
        XML.SubElement(action, "EnvironmentVariables"),
        "EnvironmentVariable",
        key="NEARVIEW_REQUEST",
        value=request,
        isEnabled="YES",
    )
    doc.write(scheme, encoding="utf-8", xml_declaration=True)


def execute(device):
    team, _ = signing()
    ip = device.address()
    request = str(uuid.uuid4()).upper()
    result = REPORTS / ("wifi-h264-gestures-" + secrets.token_hex(4))
    print("View-only gesture verification", result.name, flush=True)
    # Keep Xcode's diagnostic attachments in this temporary directory only.
    with tempfile.TemporaryDirectory(dir=BUILD) as tmp, (BUILD / "gestures-build.log").open("w") as log:
        folder = Path(tmp)
        make_project(folder, team, device.bundle, request)
        data = folder / "Derived"
        args = [
            "xcodebuild",
            "-project",
            "Nearview.xcodeproj",
            "-scheme",
            "NearviewPhone",
            "-sdk",
            "iphoneos",
            "-configuration",
            "Release",
            "-destination",
            f"id={device.device}",
            "-derivedDataPath",
            data,
            "-disableAutomaticPackageResolution",
            "-parallel-testing-enabled",
            "NO",
            "-collect-test-diagnostics",
            "never",
            "CODE_SIGN_IDENTITY=Apple Development",
        ]
        opts = dict(cwd=folder, stdout=log, stderr=subprocess.STDOUT)
        subprocess.run(
            [*args, "-allowProvisioningUpdates", "build-for-testing"], timeout=300, check=True, **opts
        )
        products = data / "Build/Products/Release-iphoneos"
        apps = [products / "NearviewPhone.app", products / (TARGET + "-Runner.app")]
        expected = [device.bundle, device.bundle + ".gestures.xctrunner"]
        for app, identifier in zip(apps, expected):
            info = plistlib.loads((app / "Info.plist").read_bytes())
            check(
                info["CFBundleIdentifier"] == identifier and info["DTPlatformName"] == "iphoneos",
                "XCTest must target only disposable physical applications",
            )
            subprocess.run(["codesign", "--verify", "--strict", app], check=True)
        print("Running pinch, drag and Fit on the iPhone", flush=True)
        with subprocess.Popen([*args, "test-without-building"], **opts) as runner:
            device.runner = runner
            try:
                device.stream("check", "h264_realtime", f"Documents/{request}/trial", result / "trial", ip)
                check(runner.wait(timeout=90) == 0, "XCTest failed")
                check(
                    b'"gestures":true' in (result / "trial/phone.json").read_bytes(),
                    "Missing viewport checks",
                )
            finally:
                if runner.poll() is None:
                    runner.terminate()
                    runner.wait(timeout=30)
                device.call("uninstall", "app", expected[1], optional=True)
        print("Device gesture test passed", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", required=True)
    parser.add_argument("--interface", default="en0")
    options = parser.parse_args()
    os.umask(0o077)
    BUILD.mkdir(parents=True, exist_ok=True)
    execute(Device(options.device, options.interface))
