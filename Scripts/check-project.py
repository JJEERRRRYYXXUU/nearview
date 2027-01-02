#!/usr/bin/env python3
"""Check generated Xcode membership, privacy declarations and SDK targets without launching any app."""

import json
import os
import pathlib
import plistlib
import re
import subprocess
import xml.etree.ElementTree as ET

P = pathlib.Path
os.chdir(P(__file__).resolve().parents[1])
p = P("Nearview.xcodeproj")
d = json.loads(subprocess.check_output(["plutil", "-convert", "json", "-o", "-", str(p / "project.pbxproj")]))
objects = d["objects"]
project = objects[d["rootObject"]]


def check(condition, context):
    if not condition:
        raise SystemExit(context)


apps = dict(NearviewHost="Host", NearviewMac="MacViewer", NearviewPhone="PhoneViewer")
shared = {"SharedProtocol", "InputCore", "MediaCore", "TransportCore", "ClientCore"}
service = re.search(
    r'public static let type = "([^"]+)"', P("Sources/TransportCore/Discovery.swift").read_text()
)[1]
check(service == "_nearview._udp", "Incorrect Bonjour type for a QUIC service")
check(
    len(project["targets"]) == 3 and {objects[t]["name"] for t in project["targets"]} == apps.keys(),
    "Missing application",
)
check(
    [objects[x]["relativePath"] for x in project["packageReferences"]] == ["."], "Expected one local package"
)
files = {}
for item in objects.values():
    if item.get("isa") == "PBXGroup" and "path" in item:
        for ref in item["children"]:
            path = P(item["path"]) / objects[ref]["path"]
            check(path.is_file(), str(path))
            files[ref] = path
for tid in project["targets"]:
    target = objects[tid]
    name = target["name"]
    root = P("Apps") / apps[name]
    ios = name == "NearviewPhone"
    host = name == "NearviewHost"
    scheme = ET.parse(p / "xcshareddata" / "xcschemes" / (name + ".xcscheme"))
    refs = scheme.findall(".//BuildableReference")
    check(
        refs
        and all(
            n.get("BlueprintIdentifier") == tid and n.get("BuildableName") == name + ".app" for n in refs
        ),
        name,
    )
    libs = {objects[r]["productName"] for r in target["packageProductDependencies"]}
    check(libs == shared | ({"HostCore"} if host else set()) | {"NativePeer"}, "Framework membership " + name)
    phases = {objects[t]["isa"]: objects[t]["files"] for t in target["buildPhases"]}
    sources = [files[objects[r]["fileRef"]] for r in phases["PBXSourcesBuildPhase"]]
    check(sorted(sources) == sorted(root.glob("*.swift")), "Wrong source membership " + name)
    check(sum(f.read_text().count("@main ") for f in sources) == 1, "Application entry point " + name)
    resources = [files[objects[r]["fileRef"]] for r in phases["PBXResourcesBuildPhase"]]
    check(resources == ([] if ios else [P("Core/Support.txt")]), "Unexpected copied resources for " + name)
    if ios:
        for file in [*sources, root / "Info.plist"]:
            check(not any(term in file.read_text().casefold() for term in
                          ("support nearview", "funding_setup", "github.com/sponsors", "ko-fi.com", "buymeacoffee.com")),
                  "External funding reference in the mobile target")
    check(
        {objects[r]["productRef"] for r in phases["PBXFrameworksBuildPhase"]}
        == set(target["packageProductDependencies"]),
        name,
    )
    configs = [objects[c] for c in objects[target["buildConfigurationList"]]["buildConfigurations"]]
    check({c["name"] for c in configs} == {"Release", "Debug"}, name)
    for config in configs:
        s = config["buildSettings"]
        check(
            s["SDKROOT"] == ("iphoneos" if ios else "macosx") and s["GENERATE_INFOPLIST_FILE"] == "YES", name
        )
        check(s.get("MARKETING_VERSION") == "0.5.0", "Unexpected version " + name)
        plist = root / "Info.plist"
        check(
            plist in files.values() and P(s["INFOPLIST_FILE"]) == plist,
            "Missing linked property list " + name,
        )
        info = plistlib.loads(plist.read_bytes())
        check(
            info["NSLocalNetworkUsageDescription"].strip() and info["NSBonjourServices"] == [service],
            name,
        )
        if ios:
            signing = root / "Signing.xcconfig"
            check(
                files.get(config.get("baseConfigurationReference")) == signing
                and s.get("CODE_SIGN_STYLE") == "Automatic"
                and not any(k.startswith(("PRODUCT_BUNDLE_IDENTIFIER", "DEVELOPMENT_TEAM")) for k in s),
                "iPhone signing must use the shared defaults with no embedded overrides",
            )
            rules = [line.split("//", 1)[0].strip() for line in signing.read_text().splitlines()]
            check(
                [rule for rule in rules if rule]
                == [
                    "PRODUCT_BUNDLE_IDENTIFIER = com.example.nearview.ios",
                    "DEVELOPMENT_TEAM =",
                ],
                "Supply device settings only at build time",
            )
            check(
                set(s["SUPPORTED_PLATFORMS"].split()) == {"iphoneos", "iphonesimulator"}
                and s["TARGETED_DEVICE_FAMILY"] == "1,2"
                and s["IPHONEOS_DEPLOYMENT_TARGET"] == "17.4"
                and s["SUPPORTS_MACCATALYST"] == "NO"
                and "EXCLUDED_ARCHS" not in s,
                "Universal iPhone and iPad platform",
            )
            check(
                info["CADisableMinimumFrameDurationOnPhone"] is True
                and info.get("UIRequiresFullScreen") is False
                and info.get("UIApplicationSupportsIndirectInputEvents") is True
                and set(info.get("UISupportedInterfaceOrientations~ipad", [])) == {
                    "UIInterfaceOrientation" + side
                    for side in ("Portrait", "PortraitUpsideDown", "LandscapeLeft", "LandscapeRight")
                }
                and info.get("NSCameraUsageDescription", "").strip()
                and "NSMicrophoneUsageDescription" not in info
                and info["UILaunchScreen"] == {}
                and info["UIApplicationSceneManifest"]["UIApplicationSupportsMultipleScenes"] is False
                and "UIBackgroundModes" not in info
                and "BGTaskSchedulerPermittedIdentifiers" not in info,
                "Unexpected phone lifecycle",
            )
            check(
                set(info["UISupportedInterfaceOrientations"])
                == {"UIInterfaceOrientation" + x for x in ("Portrait", "LandscapeLeft", "LandscapeRight")},
                "Phone orientation list",
            )
        else:
            check(s["ENABLE_APP_SANDBOX"] == "NO" and s["MACOSX_DEPLOYMENT_TARGET"] == "14.0", name)
decoder = " ".join(P("Sources/MediaCore/Codec.swift").read_text().split())
check(
    "#if os(iOS) && !targetEnvironment(simulator) guard hardwareRequired else { throw Fault.hardware } #endif" in decoder
    and "if hardwareRequired { options[kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder] = true }" in decoder
    and "decoderSpecification: options as CFDictionary" in decoder,
    "Device decoding must require hardware",
)
print(
    "Three schemes, six configurations, package links, source membership, iPhone signing and privacy verified"
)
