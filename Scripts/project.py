#!/usr/bin/env python3
"""Generate a local-only Xcode app project around the root Swift package."""

import hashlib
import json
import os
import pathlib
import subprocess
from xml.etree.ElementTree import Element, SubElement, indent, tostring

P = pathlib.Path
os.chdir(P(__file__).resolve().parents[1])
project = P("Nearview.xcodeproj")
schemes = project / "xcshareddata/xcschemes"
schemes.mkdir(parents=True, exist_ok=True)
objects = {}


def ident(label):
    return hashlib.sha256(label.encode()).hexdigest()[:24].upper()


def add(key, isa, **values):
    token = ident(key)
    assert token not in objects
    objects[token] = dict(isa=isa, **values)
    return token


def serialize(v, level=0):
    if isinstance(v, list):
        return "(" + "".join(serialize(x, level + 1) + ", " for x in v) + ")"
    if isinstance(v, dict):
        return (
            "{\n"
            + "".join("\t" * (level + 1) + k + " = " + serialize(x, level + 1) + ";\n" for k, x in v.items())
            + "\t" * level
            + "}"
        )
    if isinstance(v, int) or v in objects or v.isalnum() and v.isascii():
        return str(v)
    return json.dumps(v, ensure_ascii=False)


def configurations(name, settings, base=None):
    refs = []
    for mode in ["Debug", "Release"]:
        values = dict(settings)
        if name == "Project":
            values.update(
                SWIFT_VERSION="5.0",
                CLANG_ENABLE_MODULES="YES",
                SWIFT_OPTIMIZATION_LEVEL="-Onone" if mode == "Debug" else "-O",
                SWIFT_ACTIVE_COMPILATION_CONDITIONS="DEBUG" if mode == "Debug" else "",
                DEBUG_INFORMATION_FORMAT="dwarf",
                # Keep absolute object paths and local debug maps out of release binaries.
                OTHER_LDFLAGS=["$(inherited)"] + (["-Wl,-S"] if mode == "Release" else []),
            )
        reference = {"baseConfigurationReference": base} if base else {}
        refs.append(add(name + mode, "XCBuildConfiguration", name=mode, buildSettings=values, **reference))
    return add(
        name + "Configurations",
        "XCConfigurationList",
        buildConfigurations=refs,
        defaultConfigurationIsVisible=0,
        defaultConfigurationName="Release",
    )


local = add("Local", "XCLocalSwiftPackageReference", relativePath=".")
libraries = ["SharedProtocol", "InputCore", "MediaCore", "TransportCore", "ClientCore"]
support = add("Support", "PBXFileReference", lastKnownFileType="text", path="Support.txt", sourceTree="<group>")
appgroups = [add("DesktopResources", "PBXGroup", name="Desktop Resources", path="Core",
                 sourceTree="<group>", children=[support])]
products = []
targets = []
for name, folder, bid in [
    ("NearviewHost", "Host", "host"),
    ("NearviewMac", "MacViewer", "viewer"),
    ("NearviewPhone", "PhoneViewer", "phone"),
]:
    ios = bid == "phone"
    app = P("Apps") / folder
    files = []
    sources = []
    for path in sorted(app.glob("*.swift")):
        ref = add(
            str(path),
            "PBXFileReference",
            lastKnownFileType="sourcecode.swift",
            path=path.name,
            sourceTree="<group>",
        )
        files.append(ref)
        sources.append(add(str(path) + "build", "PBXBuildFile", fileRef=ref))
    assert files
    info = app / "Info.plist"
    if info.is_file():
        files.append(
            add(
                str(info),
                "PBXFileReference",
                lastKnownFileType="text.plist.xml",
                path=info.name,
                sourceTree="<group>",
            )
        )
    base = None
    if ios:
        base = add(
            str(app / "Signing.xcconfig"),
            "PBXFileReference",
            lastKnownFileType="text.xcconfig",
            path="Signing.xcconfig",
            sourceTree="<group>",
        )
        files.append(base)
    appgroups.append(add(folder, "PBXGroup", name=name, path=str(app), sourceTree="<group>", children=files))
    product = add(
        name + "app",
        "PBXFileReference",
        explicitFileType="wrapper.application",
        includeInIndex=0,
        path=name + ".app",
        sourceTree="BUILT_PRODUCTS_DIR",
    )
    products.append(product)
    deps = []
    frameworks = []
    for lib in libraries + (["HostCore"] if bid == "host" else []) + ["NativePeer"]:
        token = add(name + lib, "XCSwiftPackageProductDependency", package=local, productName=lib)
        deps.append(token)
        frameworks.append(add(name + lib + "link", "PBXBuildFile", productRef=token))
    resources = [] if ios else [add(name + "Support", "PBXBuildFile", fileRef=support)]
    phases = [
        add(
            name + x,
            "PBX" + x + "BuildPhase",
            buildActionMask=2147483647,
            files=f,
            runOnlyForDeploymentPostprocessing=0,
        )
        for x, f in [("Sources", sources), ("Frameworks", frameworks), ("Resources", resources)]
    ]
    settings = dict(
        PRODUCT_NAME=name,
        PRODUCT_MODULE_NAME=name + "Application",
        PRODUCT_BUNDLE_IDENTIFIER="local.nearview." + bid,
        GENERATE_INFOPLIST_FILE="YES",
        INFOPLIST_KEY_CFBundleDisplayName="Nearview"
        if ios
        else ("Nearview Host" if bid == "host" else "Nearview Viewer"),
        INFOPLIST_KEY_NSLocalNetworkUsageDescription="Connect to one paired device on your LAN or private VPN.",
        MARKETING_VERSION="0.5.0",
        CURRENT_PROJECT_VERSION="2",
        CODE_SIGN_STYLE="Automatic",
        ENABLE_PREVIEWS="YES",
    )
    if info.is_file():
        settings["INFOPLIST_FILE"] = str(info)
        del settings["INFOPLIST_KEY_NSLocalNetworkUsageDescription"]
    if ios:
        # Signing.xcconfig contains only the default ID and a blank team.
        del settings["PRODUCT_BUNDLE_IDENTIFIER"]
        settings.update(
            SDKROOT="iphoneos",
            SUPPORTED_PLATFORMS="iphoneos iphonesimulator",
            IPHONEOS_DEPLOYMENT_TARGET="17.4",
            TARGETED_DEVICE_FAMILY="1,2",
            SUPPORTS_MACCATALYST="NO",
            SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD="NO",
        )
    else:
        settings.update(
            SDKROOT="macosx",
            SUPPORTED_PLATFORMS="macosx",
            MACOSX_DEPLOYMENT_TARGET="14.0",
            ENABLE_APP_SANDBOX="NO",
            ENABLE_HARDENED_RUNTIME="NO",
            CODE_SIGN_IDENTITY="-",
        )
    target = add(
        name,
        "PBXNativeTarget",
        name=name,
        productName=name,
        productReference=product,
        productType="com.apple.product-type.application",
        buildPhases=phases,
        buildRules=[],
        dependencies=[],
        buildConfigurationList=configurations(name, settings, base),
        packageProductDependencies=deps,
    )
    targets.append(target)
    scheme = Element("Scheme", LastUpgradeVersion="1600", version="1.7")
    action = SubElement(scheme, "BuildAction", parallelizeBuildables="YES", buildImplicitDependencies="YES")
    entry = SubElement(
        SubElement(action, "BuildActionEntries"),
        "BuildActionEntry",
        buildForTesting="YES",
        buildForRunning="YES",
        buildForProfiling="YES",
        buildForArchiving="NO",
        buildForAnalyzing="YES",
    )

    def reference(parent):
        SubElement(
            parent,
            "BuildableReference",
            BuildableIdentifier="primary",
            BlueprintIdentifier=target,
            BuildableName=name + ".app",
            BlueprintName=name,
            ReferencedContainer="container:Nearview.xcodeproj",
        )

    reference(entry)
    SubElement(scheme, "TestAction", buildConfiguration="Debug", shouldUseLaunchSchemeArgsEnv="YES")
    for tag, conf in [("LaunchAction", "Debug"), ("ProfileAction", "Release")]:
        action = SubElement(
            scheme,
            tag,
            buildConfiguration=conf,
            launchStyle="0",
            useCustomWorkingDirectory="NO",
            selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB",
            selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB",
        )
        reference(SubElement(action, "BuildableProductRunnable", runnableDebuggingMode="0"))
    SubElement(scheme, "AnalyzeAction", buildConfiguration="Debug")
    indent(scheme, space="  ")
    (schemes / (name + ".xcscheme")).write_bytes(tostring(scheme, xml_declaration=True, encoding="utf-8"))
output = add("products", "PBXGroup", name="Products", children=products, sourceTree="<group>")
root = add("Root", "PBXGroup", children=appgroups + [output], sourceTree="<group>")
proj = add(
    "Nearview",
    "PBXProject",
    buildConfigurationList=configurations("Project", {}),
    compatibilityVersion="Xcode 14.0",
    developmentRegion="en",
    knownRegions=["en", "Base"],
    mainGroup=root,
    productRefGroup=output,
    projectDirPath="",
    projectRoot="",
    packageReferences=[local],
    targets=targets,
    attributes=dict(BuildIndependentTargetsInParallel="YES", LastSwiftUpdateCheck="1600"),
)
doc = dict(archiveVersion=1, classes={}, objectVersion=56, objects=objects, rootObject=proj)
file = project / "project.pbxproj"
file.write_text("// !$*UTF8*$!\n" + serialize(doc) + "\n")
subprocess.run(["plutil", "-lint", str(file)], check=True)
