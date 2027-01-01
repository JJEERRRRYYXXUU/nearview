#if os(macOS)
import ClientCore
import Foundation
import InputCore
import MediaCore
import Network
import SharedProtocol
import TransportCore

public enum ReadinessChecks {
    /// A source-boundary check, independent of either GUI or the login keychain.
    /// Scripts/check-products.py also checks the actual linked executables.
    public static func productionWiring() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let forbidden = [
            "MockInputInjector", "SyntheticFrameSource", "importVerification", "--fixture",
            "TransientRecords", "PhonePreview", "ThemePreview", ".inMemory()", "127.0.0.1", "FaultInjector",
            "SimulatorProbe", "nv-host", "nv-viewer", "phone-source",
            "DeviceProbe", "WiFiSource", "nearview-check", "wifi-source",
            ".ephemeral()", "ImpairedLink", "FixturePairing", "MissingIdentityCheck",
        ]
        func read(_ relative: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8).filter { !$0.isWhitespace }
        }
        for folder in [
            "Apps/Host", "Apps/MacViewer", "Apps/PhoneViewer", "Sources/SharedProtocol",
            "Sources/ClientCore", "Sources/MediaCore", "Sources/InputCore", "Sources/TransportCore",
            "Sources/HostCore", "Sources/NativePeer",
        ] {
            let files = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(folder).path)
                .filter { $0.hasSuffix(".swift") }
            try require(!files.isEmpty, "no Swift sources for \(folder)")
            for file in files {
                let code = try read(folder + "/" + file)
                for token in forbidden { try require(!code.contains(token), "lab code in \(folder)/\(file)") }
            }
        }
        func expect(_ file: String, _ tokens: [String]) throws {
            let code = try read(file)
            for token in tokens { try require(code.contains(token), "expected \(token) in \(file)") }
        }
        for (folder, role) in [("Host", "host"), ("MacViewer", "mac"), ("PhoneViewer", "phone")] {
            var injected = ",engine:NativePeers.engine,preferences:.standard"
            if role == "phone" { injected += ",tablet:UIDevice.current.userInterfaceIdiom==.pad" }
            try expect("Apps/\(folder)/Application.swift", ["@main", "Pairing(.\(role)\(injected))"])
        }
        try expect(
            "Sources/NativePeer/NativePeers.swift",
            [
                "PeerKey.restore(seed:data)", "key.host(policy:policy,allowed:target.record)",
                "node.dial(saved:target.record)", "node?.notifyNetworkChange()", "node.stopAdmission()",
            ])
        try expect(
            "Apps/Host/NearviewHost.swift",
            [
                "ScreenCaptureKitSource(", "Publisher(", "HostControl(", "ArmedHost(direct:listener)",
                "enableFromLocalAction(remember:keepInteractive)", "KeepControlonReconnect",
                "control?.revoke(.local)", "showIndicator()", "ArmedHost(", "arm.start{", "old?.stop()",
                "Label(\"Stop\",systemImage:\"stop.fill\")", "HostStudioLayout(", "SourcePreview.snapshot(",
                "clearPreview()", "model.openPairing(pairing)",
            ])
        try expect(
            "Sources/HostCore/Capture.swift",
            [
                "SCStream(", "startCapture()", "stopCapture()", "config.capturesAudio=audio",
                "config.sampleRate=48_000", "config.channelCount=2", "config.excludesCurrentProcessAudio=true",
                "addStreamOutput(self,type:.audio,sampleHandlerQueue:audioQueue)",
            ])
        try expect(
            "Sources/HostCore/ArmedHost.swift",
            [
                ".idleSystemSleepDisabled", "beginActivity(", "endActivity(", "next.onDrained=", "old?.endSharing()",
                "approval=InteractiveApproval()", "approval.finish()",
            ])
        try expect(
            "Sources/ClientCore/AudioPlayback.swift",
            [
                "trysession.setCategory(.playback,mode:.default)",
                "trysession.setActive(true)", "AVAudioSession.interruptionNotification",
                "AVAudioSession.routeChangeNotification", "AVAudioSession.mediaServicesWereResetNotification",
                "player.connect(node,to:player.mainMixerNode,format:format)", "AVAudioSourceNode(format:format)",
            ])
        try expect(
            "Sources/HostCore/MacInput.swift",
            [
                "AXIsProcessTrusted()", "CGPreflightPostEventAccess()",
                "publisher.approval?.remember(", "publisher.keepsInteractive", "revoke(.geometry)",
                "event.post(tap:.cghidEventTap)", "SessionGuard.onConsole", "NSApp.currentEvent",
            ])
        try expect("Sources/HostCore/Publisher.swift", ["VideoEncoder(", "QUICHost(", "self.source.start("])
        try expect("Sources/TransportCore/Identity.swift", ["KeychainRecords(", "SecItemAdd(", "SecItemCopyMatching("])
        try expect(
            "Sources/TransportCore/QUIC.swift",
            [
                "NWProtocolQUIC.Options(", "peer.matches(leaf)",
                "sec_protocol_options_set_peer_authentication_required(tls,true)",
            ])
        for file in ["Apps/MacViewer/NearviewMac.swift", "Apps/PhoneViewer/NearviewPhone.swift"] {
            try expect(file, ["Receiver(", "VideoSurface(", "RenderPath.allCases", "stream.start()",
                              "QualitySwitcher(", "stream.onQuality=", "returning.suspend()", "returning.resume()"])
        }
        try expect(
            "Sources/ClientCore/Receiver.swift",
            [
                "QUICLink.client(", "VideoDecoder(", "mailbox.submit(", "send(.pictureReady,", "send(.selectQuality,",
                "#iftargetEnvironment(simulator)decoder=tryVideoDecoder(config,hardwareRequired:false)"
                    + "#elsedecoder=tryVideoDecoder(config)#endif",
            ])
        try expect(
            "Sources/MediaCore/Codec.swift",
            [
                "init(_config:VideoConfig,hardwareRequired:Bool=true)",
                "#ifos(iOS)&&!targetEnvironment(simulator)guardhardwareRequiredelse{throwFault.hardware}#endif",
                "ifhardwareRequired{options[kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder]=true}",
            ])
        try expect(
            "Apps/PhoneViewer/NearviewPhone.swift",
            [
                "!route.loopback", "NWPathMonitor()", "path.usesInterfaceType(.wifi)",
                "path.usesInterfaceType(.cellular)", "stream.notifyNetworkChange()", "direct:channel,offersInput:true",
                "returning.suspend()", "returning.resume()", "returning.cancel()", "ReconnectingPhone(model:model)",
                "tryprepare(stream)", "PrivacyEvents(model:model)", "window.addSubview(mask)", "disconnect()",
                "tryawaitVideoCanvas.preparePhoneMetal()", "!model.rendererReady", "model.viewport.zoomIn()",
                "scene.requestGeometryUpdate(", ".ignoresSafeArea(.keyboard)",
                "horizontalSize==.regular&&bounds.size.width>=600", ".frame(maxWidth:tablet?560:610)",
                "model.viewport.resize(in:view,density:density,tablet:tablet,manual:manualViewport)",
                "toggleChrome:fold", "input.toggleKeyboard", "PhoneInvitation(", "pairing.otherMac()",
                "FloatingDock(dock:input.dock", ".allowsHitTesting(!dim)", ".opacity(dim?0.2:1)",
                "MobileToolLabel(\"More\"", "showVideoHUD.toggle()", "PhoneDockLayout(",
            ])
        try expect("Apps/PhoneViewer/NearviewPhone.swift", ["NearbyComputers", "SavedComputers",
            "ApproveonHost", "platform.symbol", "pairing.savedPlatform"])
        try expect("Sources/ClientCore/QR.swift", [
            "AVCaptureSession()", "AVCaptureMetadataOutput()", "output.metadataObjectTypes=[.qr]",
            "setMetadataObjectsDelegate(self,queue:queue)", "session.startRunning()", "session.stopRunning()",
            "requestAccess(for:.video)", "UIApplication.openSettingsURLString", "notificationOccurred(.success)",
        ])
        try expect("Apps/Host/NearviewHost.swift", ["Nodevicespaired", "requestRemoval(viewer)",
            "pairing.removeViewer(record)", "arm.setViewers(", "listener.peer", "excluding:"])
        try expect("Apps/PhoneViewer/TypingDock.swift", [
            "editor.inputAccessoryView=accessory", "pad.keyboardLayoutGuide.topAnchor", "session.releaseModifiers()",
            "session.sendDraft(", "editor.markedTextRange==nil", "session.close()", "timer?.invalidate()",
        ])
        try expect("Apps/PhoneViewer/TouchControls.swift", [
            "cursor.marker(", "viewport.following(", "base.avoidingKeyboard(", "viewport.advancing(",
            "UIAccessibility.isReduceMotionEnabled", "input.lease==lease", "case.toggleKeyboard:",
            "waitingForHide?.cancel()", "dock.resume(session)", "UIResponder.keyboardDidHideNotification",
            "UIHoverGestureRecognizer(", "scroll.allowedScrollTypesMask=.all", "event?.buttonMask.rawValue",
            "touch.type==.pencil", "UIWindow.didResignKeyNotification", "input.key(press,down:true)",
        ])
        try expect("Sources/InputCore/Viewport.swift", [
            "frameForMode(", "followCursor(", "keyboardFrame(", "stepPan(",
            "select(.initial(for:view.size,tablet:tablet)", "initialViewportMode(width:size.width,height:size.height,tablet:tablet)",
        ])
        try expect(
            "Sources/ClientCore/Render.swift",
            [
                "AVSampleBufferDisplayLayer()", "CVMetalTextureCacheCreate(",
                ".r8Unorm", ".rg8Unorm", "command.present(drawable)", "presented.presentedTime",
                "encoder.setScissorRect(", "encoder.setViewport(",
            ])
        try expect("Sources/ClientCore/Surface.swift", ["PresentationPump(", "metal.draw(", "control.enqueue("])
        try expect("Sources/Verification/InputChecks.swift", ["classMockInputInjector"])
        try expect("Apps/MacViewer/NearviewMac.swift", ["TelemetryHUD(", "ReportButton(", "DisplaySyncPreference("])
        try expect("Apps/MacViewer/SessionHUD.swift", ["ReportMenuItem(", "CommandMenu(", "latency(.source)"])
        try expect("Apps/Host/NearviewHost.swift", ["ReportButton(", "reports.finish("])
        try expect("Apps/Host/Application.swift", ["HostSessionMenu(owner:owner,pairing:pairing)", "defaultSize(width:806,height:632)", "owner.dashboardAppeared()"])
        try expect("Apps/MacViewer/Application.swift", ["defaultSize(width:700,height:470)"])
        try expect("Apps/MacViewer/MacCard.swift", ["MacEmblem(", "VerifyID", "Connect", "desktop.label"])
        try expect("Sources/HostCore/SourcePreview.swift", [
            "CGPreflightScreenCaptureAccess()", "SCScreenshotManager.captureImage(", "revision==generation",
            "selected==source", "configuration.capturesAudio=false",
        ])
        for surface in ["Apps/Host/NearviewHost.swift", "Apps/MacViewer/MacCard.swift", "Apps/MacViewer/NearviewMac.swift"] {
            let primary = try read(surface)
            for label in ["n0publishes", "Text(pin.display)", "Text(pairing.code)", "Text(pairing.customRelay)"] {
                try require(!primary.contains(label), "technical detail on the primary desktop surface")
            }
        }
        try expect("Apps/Host/HostStatusItem.swift", [
            "NSStatusBar.system.statusItem(", "OpenHost", "ViewOnly", "PairDevice", "StopSharing",
            "owner?.viewOnly()", "owner?.stop()",
            "ReportMenuItem(owner.reports)", "owner.openPairing(pairing)", ".disabled(!state.canRevoke)",
        ])
        try expect("Apps/MacViewer/NearviewMac.swift", [
            "pairing.preparePeer()", "direct:channel", "coded:dimensions", "MacInputSurface(",
            "DesktopChrome.idleMS", "accessibilityReduceMotion", "actions?.invalidate()", "SavedDesktopCard(",
            "shouldReveal(atTopDistance:", "DesktopToolLabel(", "PairComputer", "SavedComputers", "Stats", "Disconnect",
        ])
        try expect("Apps/MacViewer/MacInputSurface.swift", [
            "NSWindow.didResignKeyNotification", "input.release()", "window?.firstResponder===self",
            "DesktopProjection(", "MacKeyboard.isLocal(",
        ])
        try expect(
            "Sources/ClientCore/Surface.swift",
            [
                "view.setDisplaySync(", "pump?.setDisplaySync(", "phonePipeline=tryawaitTask.detached",
                "MetalRenderer(prepared:prepared)", "contentScaleFactor=scale", "layer.drawableSize=layout.pixels",
            ]
        )
        try expect("Sources/ClientCore/PresentationPump.swift", ["layer.displaySyncEnabled=value", "queue.async"])
        try expect("Sources/ClientCore/ReportControls.swift", ["SessionReport.save(", "Task.detached("])
        try expect("Sources/Verification/InteractiveLab.swift", ["MockInputInjector()", "Fidelity.verifiedEvent"])
    }

    public static func discovery() throws {
        try require(Discovery.type == "_nearview._udp" && Discovery.domain == "local.", "service type")
        let off = try Discovery.service(on: .loopbackOnly, port: QUICLink.port, enabled: false)
        try require(off == nil, "unexpected Bonjour registration")
        try mustReject("loopback announcement") {
            _ = try Discovery.service(on: .loopbackOnly, port: QUICLink.port, enabled: true)
        }
        // Synthetic hosts in the three RFC 1918 blocks. Discovery only serializes these values.
        let testHosts = [[10, 9, 0, 5], [192, 168, 2, 5], [172, 16, 20, 12]].map { octets in
            octets.map(String.init).joined(separator: ".")
        }
        for address in testHosts {
            let value = try Discovery.record(address: address)
            try require(
                value.dictionary == ["ip": address, "v": "1"] && Discovery.address(in: value) == address,
                "Bonjour payload must contain only version and address")
        }
        for address in ["127.0.0.1", "203.0.113.8", "::1", testHosts[0] + ":49514", "s.example", testHosts[1] + " "] {
            try mustReject("disallowed Bonjour suggestion") { _ = try Discovery.record(address: address) }
            let forged = NWTXTRecord(["v": "1", "ip": address])
            try require(Discovery.address(in: forged) == nil, "untrusted service address")
        }
        for fields in [["ip": testHosts[0], "v": "2"], ["ip": testHosts[0], "v": "1", "pin": "x"]] {
            try require(Discovery.address(in: NWTXTRecord(fields)) == nil, "service version or extra identity field")
        }
    }

    public static func phoneLifecycle() throws {
        var state = MobilePolicy()
        for event: MobilePolicy.Transition in [
            .inactive, .background, .network(wifi: true, cellular: true, available: true),
            .network(wifi: true, cellular: false, available: false),
        ] {
            state.apply(.foreground)
            state.apply(.connected)
            state.apply(.localGrant)
            try require(state.interactive && !state.masked, "foreground grant")
            try require(state.apply(event) == [.mask, .release, .disconnect], "mask before release and disconnect")
            try require(state.apply(.background) == [.mask, .disconnect], "duplicate cutoff emitted a second release")
            state.apply(.localGrant)
            try require(
                state.apply(.connected) == [.disconnect] && !state.interactive && state.masked,
                "late connection after suspension")
            state.apply(.foreground)
            state.apply(.localGrant)
            try require(!state.connected && !state.interactive, "activation resurrected the old lease")
        }
        for (screen, expected): (Int, Float) in [(0, 30), (60, 60), (90, 90), (120, 120), (144, 120)] {
            try require(PresentationSettings.preferredRate(maximum: screen) == expected, "ProMotion bounds")
        }
    }

    public static func phoneGeometry() throws {
        let old = try Geometry(1, width: 1920, height: 1080)
        let new = try Geometry(2, width: 1080, height: 1080)
        for size in [
            CGSize(width: 393, height: 670), CGSize(width: 852, height: 219),
            CGSize(width: 320, height: 128), CGSize(width: 430, height: 779),
        ] {
            for turn in Turn.allCases {
                let view = try Viewport(size: size, geometry: old, rotation: turn)
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                let anchor = try view.content(at: center)
                try require(abs(anchor.x - 0.5) < 0.00001 && abs(anchor.y - 0.5) < 0.00001, "phone center drift")
                try mustReject("touch in a letterbox") { _ = try view.content(at: .zero) }
                let next = try Viewport(size: size, geometry: new)
                try mustReject("rotated stale generation") { _ = try next.local(anchor) }
                let moved = try view.adjusted(factor: 10, focus: center, translation: CGSize(width: -1e6, height: 1e6))
                try require(moved.zoom == 4 && moved.frame.intersects(CGRect(origin: .zero, size: size)), "zoom clamp")
                try mustReject("touch past phone bounds") {
                    _ = try moved.content(at: CGPoint(x: -1, y: center.y))
                }
            }
        }
        for size in [CGSize.zero, CGSize(width: CGFloat.nan, height: 1), CGSize(width: 393, height: -1)] {
            try mustReject("invalid transient size") { _ = try Viewport(size: size, geometry: old) }
        }
    }

    public static func decoderLatency() throws {
        let trace = try traceForTests()
        let lab = try InteractiveLab(trace: trace)
        try lab.exercise(events: 101)
        var starts = [UInt64: UInt64]()
        var durations = [UInt64: UInt64]()
        for row in trace.samples {
            guard let id = row.event, id <= 101 else { continue }
            if row.stage == .i1 { starts[id] = row.ns }
            if row.stage == .f9, let start = starts[id], row.ns >= start {
                durations[id] = min(durations[id] ?? .max, row.ns - start)
            }
        }
        let sorted = durations.values.sorted()
        try require(sorted.count == 101 && trace.total(.f11) == 0, "headless latency population")
        print("101 matched inputs to F9, p50 \(Double(sorted[50])/1e6) ms, p95 \(Double(sorted[95])/1e6) ms")
        // A broad catch for queued frames under Debug or moderate contention.
        // Only the actual visible-window benchmark can qualify the F11 target.
        try require(sorted[50] <= 40_000_000 && sorted[95] <= 75_000_000, "I1 to decode regression")
        let flags = try lab.finalEncoderReadback()
        try require(
            flags.hardwareProperty == true && flags.realTime == true && flags.reordering == false
                && lab.client.hardware == true, "video hardware or temporal configuration")
    }
}
#endif
