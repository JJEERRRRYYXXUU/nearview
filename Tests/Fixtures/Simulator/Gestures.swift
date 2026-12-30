#if os(iOS) && targetEnvironment(simulator)
import XCTest

final class CompanionControls: XCTestCase {
    @MainActor func testDirectSetup() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let request = ProcessInfo.processInfo.environment["NEARVIEW_REQUEST"] ?? "mock"
        app.launchArguments = [request]
        if request.hasSuffix("-reduce") {
            print("Nearview motion check ready")
            fflush(stdout)
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 3))
        }
        app.launch()
        defer { XCUIDevice.shared.orientation = .portrait }
        func capture(_ stage: String, check: Bool = true) throws {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.6))
            let picture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            picture.name = stage
            picture.lifetime = .keepAlways
            add(picture)
            if check {
                continueAfterFailure = true
                defer { continueAfterFailure = false }
                try app.performAccessibilityAudit(for: [.contrast, .hitRegion, .sufficientElementDescription, .textClipped]) { issue in
                    print("Setup audit", stage, issue.element?.label ?? "unlabelled", issue.detailedDescription)
                    return false
                }
            }
        }
        func reveal(_ item: XCUIElement) {
            for _ in 0..<12 {
                if item.exists && item.isHittable { return }
                if item.exists && item.frame.midY < app.frame.midY {
                    app.swipeDown(velocity: .slow)
                } else {
                    app.swipeUp(velocity: .slow)
                }
            }
            XCTAssertTrue(item.isHittable)
        }
        // Keep the inspected item clear of the translucent navigation bar
        // and screen edge. Rotation can leave a focused row fully offscreen.
        func center(_ item: XCUIElement) {
            for _ in 0..<6 {
                guard item.exists else { return }
                let height = app.frame.height
                let offset = (item.frame.midY - app.frame.midY) / height
                if abs(offset) < 0.12 { return }
                let origin: CGFloat = offset > 0 ? 0.77 : 0.34
                let distance = max(-0.41, min(0.41, offset))
                let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.52, dy: origin))
                let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.52, dy: origin - distance))
                let before = item.frame
                start.press(forDuration: 0.06, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.35)
                if abs(before.midY - item.frame.midY) < 5 { return }
            }
        }
        let relay = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Relay policy'")).firstMatch
        XCTAssertTrue(relay.waitForExistence(timeout: 15))
        try capture("direct")
        reveal(relay)
        relay.tap()
        app.buttons["Custom Relays"].tap()
        let configure = app.buttons["Configure relays"]
        reveal(configure)
        configure.tap()
        let origin = app.descendants(matching: .any).matching(identifier: "HTTPS relay origin").firstMatch
        reveal(origin)
        origin.tap()
        origin.typeText("http://relay.invalid/path")
        app.buttons["Done"].tap()
        XCTAssertFalse(app.buttons["Save"].isEnabled)
        XCTAssertFalse(app.buttons["Test Relays"].isEnabled)
        try capture("custom-error")
        app.buttons["Cancel"].firstMatch.tap()
        reveal(relay)
        relay.tap()
        app.buttons["Direct only"].tap()
        let field = app.secureTextFields.firstMatch
        reveal(field)
        field.tap()
        field.typeText("nearview://pair/3/incomplete")
        app.buttons["Done"].tap()
        let review = app.buttons["Review"]
        reveal(review)
        review.tap()
        let failure = app.staticTexts["Invalid or expired code. Create a new code on the host."]
        reveal(failure)
        center(review)
        XCTAssertFalse(app.buttons["Request pairing"].exists)
        try capture("invalid-code")
        let renderer = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Renderer'")).firstMatch
        reveal(renderer)
        renderer.tap()
        app.buttons["AVFoundation"].tap()
        XCTAssertEqual(renderer.value as? String, "AVFoundation")
        renderer.tap()
        app.buttons["Metal"].tap()
        XCTAssertEqual(renderer.value as? String, "Metal")
        app.swipeUp()
        try capture("renderer")
        XCUIDevice.shared.orientation = .landscapeLeft
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.9))
        center(review)
        reveal(review)
        try capture("direct-landscape")
    }

    @MainActor func testMetalParity() throws {
        let app = XCUIApplication()
        let request = ProcessInfo.processInfo.environment["NEARVIEW_REQUEST"] ?? "mock"
        app.launchArguments = ["--precision", "--retina", request]
        if request.hasSuffix("-reduce") {
            print("Nearview motion check ready")
            fflush(stdout)
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 3))
        }
        app.launch()
        defer { XCUIDevice.shared.orientation = .portrait }
        let audit = app.staticTexts["Drawable audit"]
        func measure(_ step: String) -> String {
            XCTAssertTrue(audit.waitForExistence(timeout: 10))
            let value = audit.value as? String ?? "missing"
            print("Drawable", step, value)
            if step == "portrait trackpad" || step == "landscape trackpad" || step == "portrait locked" {
                let picture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                picture.name = step
                picture.lifetime = .keepAlways
                add(picture)
            }
            XCTAssertTrue(value.hasPrefix("Retina "), step + " " + value)
            return value
        }
        func tap(_ name: String) {
            let button = app.buttons[name]
            // A presented control can enter the accessibility tree before
            // it accepts touches. Wait for the target, then tap once.
            guard button.wait(for: \.isHittable, toEqual: true, timeout: 5) else {
                XCTFail("Unreachable \(name)")
                return
            }
            button.tap()
        }
        XCTAssertTrue(app.buttons["Grant mock input"].waitForExistence(timeout: 20))
        let portrait = measure("portrait locked")
        tap("Grant mock input")
        XCTAssertEqual(measure("portrait trackpad"), portrait)
        tap("Dev bar")
        XCTAssertEqual(measure("portrait developer keys"), portrait)
        tap("Dev bar")
        tap("Show Telemetry HUD")
        XCTAssertEqual(measure("portrait HUD"), portrait)
        tap("Hide Telemetry HUD")
        tap("Pointer mode")
        XCTAssertEqual(measure("portrait touch"), portrait)
        tap("Zoom in")
        tap("Zoom in")
        let enlarged = measure("portrait 3x")
        XCTAssertNotEqual(enlarged, portrait)
        tap("Dev bar")
        XCTAssertEqual(measure("portrait 3x developer keys"), enlarged)
        XCTAssertTrue(app.buttons["Manage macros"].isHittable)
        tap("Dev bar")
        tap("Interactive")
        XCTAssertEqual(measure("portrait 3x paused"), enlarged)
        tap("View Only")
        XCTAssertEqual(measure("portrait 3x resumed"), enlarged)
        tap("1×")
        XCTAssertEqual(measure("portrait reset"), portrait)
        tap("Drag")
        XCTAssertTrue(app.buttons["Drop"].isHittable)
        tap("Keyboard input")
        XCTAssertTrue(app.buttons["Client text"].wait(for: \.isHittable, toEqual: true, timeout: 5))
        if app.buttons["Cancel"].exists {
            tap("Cancel")
        } else {
            // A native popover exposes an outside-tap region instead of
            // an explicit Cancel action. Tap well above the choices.
            let outside = app.otherElements["PopoverDismissRegion"]
            XCTAssertTrue(outside.isHittable)
            outside.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.2)).tap()
        }
        XCTAssertTrue(app.buttons["Drag"].wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertFalse(app.buttons["Drop"].exists)
        tap("Keyboard input")
        tap("Client text")
        let local = app.textFields["Text for the host"]
        XCTAssertTrue(local.waitForExistence(timeout: 5) && local.isHittable)
        XCTAssertEqual(measure("portrait local text"), portrait)
        // Software keyboard changes the available letterbox. Keep focus
        // through that transition without a second tap or sending the draft.
        local.tap()
        local.typeText("near")
        XCTAssertEqual(local.value as? String, "near")
        tap("Keyboard input")
        tap("Host IME")
        XCTAssertEqual(measure("portrait keyboard closed"), portrait)
        tap("Interactive")
        XCTAssertEqual(measure("portrait paused"), portrait)
        XCUIDevice.shared.orientation = .landscapeLeft
        let landscape = measure("landscape paused")
        XCTAssertNotEqual(landscape, portrait)
        tap("View Only")
        XCTAssertEqual(measure("landscape touch"), landscape)
        tap("Pointer mode")
        XCTAssertEqual(measure("landscape trackpad"), landscape)
        let pointer = app.descendants(matching: .any).matching(identifier: "Remote pointer").firstMatch
        let center = pointer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.press(forDuration: 0.08, thenDragTo: center.withOffset(CGVector(dx: 45, dy: -12)))
        XCTAssertEqual(measure("landscape moved"), landscape)
        tap("Dev bar")
        XCTAssertEqual(measure("landscape developer keys"), landscape)
        tap("Dev bar")
        tap("Keyboard input")
        tap("Client text")
        let field = app.textFields["Text for the host"]
        XCTAssertTrue(field.waitForExistence(timeout: 5) && field.isHittable)
        XCTAssertEqual(measure("landscape local text"), landscape)
        tap("Keyboard input")
        tap("Host IME")
        tap("Zoom in")
        let zoomed = measure("landscape zoomed")
        XCTAssertNotEqual(zoomed, landscape)
        tap("Interactive")
        XCTAssertEqual(measure("landscape zoomed paused"), zoomed)
        tap("View Only")
        XCTAssertEqual(measure("landscape zoomed resumed"), zoomed)
        tap("1×")
        XCTAssertEqual(measure("landscape reset"), landscape)
        tap("Interactive")
        XCTAssertEqual(measure("landscape paused again"), landscape)
        XCUIDevice.shared.orientation = .portrait
        XCTAssertEqual(measure("portrait restored"), portrait)
        tap("Disconnect")
    }

    @MainActor func testPrecisionControls() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let request = ProcessInfo.processInfo.environment["NEARVIEW_REQUEST"] ?? "mock"
        app.launchArguments = ["--precision", request]
        if request.hasSuffix("-reduce") {
            print("Nearview motion check ready")
            fflush(stdout)
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 3))
        }
        app.launch()
        defer { XCUIDevice.shared.orientation = .portrait }
        func item(_ name: String) -> XCUIElement {
            let target = app.descendants(matching: .any).matching(identifier: name).firstMatch
            XCTAssertTrue(target.waitForExistence(timeout: 8) && target.isHittable, name)
            return target
        }
        func audit(_ title: String) throws {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.7))
            let picture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            picture.name = title
            picture.lifetime = .keepAlways
            add(picture)
            for name in ["Interactive", "Disconnect", "Switch display", "Pointer mode", "Zoom in", "Video quality"] {
                let target = item(name)
                XCTAssertGreaterThanOrEqual(target.frame.width, 43.9, name)
                XCTAssertGreaterThanOrEqual(target.frame.height, 43.9, name)
            }
            continueAfterFailure = true
            defer { continueAfterFailure = false }
            try app.performAccessibilityAudit(for: [.contrast, .hitRegion, .sufficientElementDescription, .textClipped]) { issue in
                print("Precision audit", title, String(describing: issue.element), issue.detailedDescription)
                return false
            }
        }
        XCTAssertTrue(app.buttons["Disconnect"].waitForExistence(timeout: 20))
        XCTAssertFalse(app.buttons["Pointer mode"].exists)
        let locked = app.buttons["View Only (Approve on Mac)"]
        XCTAssertTrue(locked.exists && !locked.isEnabled)
        item("Zoom in").tap()
        XCTAssertTrue(item("1×").isHittable)
        for preset in ["Data Saver", "Balanced", "Sharp Text"] {
            item("Video quality").tap()
            item(preset).tap()
            XCTAssertEqual(item("Video quality").value as? String, preset)
        }
        item("Show Telemetry HUD").tap()
        XCTAssertTrue(app.staticTexts["Sharp Text · Text refined"].waitForExistence(timeout: 3))
        item("Hide Telemetry HUD").tap()
        item("Switch display").tap()
        item("Display 2").tap()
        XCTAssertTrue(item("Fit").isHittable)
        item("Grant mock input").tap()
        let pointer = item("Remote pointer")
        XCTAssertEqual(item("Pointer mode").value as? String, "Trackpad")
        try audit("TrackpadPortrait")
        func cycle() {
            item("Drag").tap()
            XCTAssertTrue(item("Drop").isHittable)
            let pause = app.buttons["Interactive"]
            if !pause.isHittable {
                let screen = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                screen.name = "PausedTarget"
                screen.lifetime = .keepAlways
                add(screen)
                print("Mode button bounds", pause.frame, "enabled", pause.isEnabled, app.debugDescription)
            }
            XCTAssertTrue(pause.wait(for: \.isHittable, toEqual: true, timeout: 3))
            pause.tap()
            XCTAssertTrue(app.buttons["View Only"].waitForExistence(timeout: 3))
            XCTAssertFalse(app.buttons["Pointer mode"].exists)
            XCTAssertTrue(item("Zoom in").isHittable)
            app.buttons["View Only"].tap()
            XCTAssertTrue(item("Drag").isHittable)
        }
        for _ in 1...4 { cycle() }
        let center = pointer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.press(forDuration: 0.08, thenDragTo: center.withOffset(CGVector(dx: 45, dy: -12)))
        pointer.twoFingerTap()
        item("Pointer mode").tap()
        XCTAssertEqual(item("Pointer mode").value as? String, "Touch")
        pointer.pinch(withScale: 1.8, velocity: 2)
        item("1×").tap()
        center.tap()
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(item("Interactive").isHittable)
        cycle()
        try audit("TouchLandscape")
        item("Zoom in").tap()
        item("1×").tap()
        item("Drag").tap()
        XCTAssertTrue(item("Drop").isHittable)
        item("Disconnect").tap()
        XCTAssertTrue(app.staticTexts["Verified precision"].waitForExistence(timeout: 5), app.debugDescription)
    }

    @MainActor func testEditorAccessibility() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let request = ProcessInfo.processInfo.environment["NEARVIEW_REQUEST"] ?? "mock"
        app.launchArguments = ["--editor-audit", request]
        if request.hasSuffix("-reduce") {
            print("Nearview motion check ready")
            fflush(stdout)
            // Give the driver a chance to apply the disposable system setting.
            // The app checks UIKit's effective value before it displays any controls.
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 3))
        }
        app.launch()
        defer { XCUIDevice.shared.orientation = .portrait }
        let buttons = app.buttons
        let type: XCUIAccessibilityAuditType = [.contrast, .hitRegion, .sufficientElementDescription, .textClipped]
        func audit(_ stage: String, typing: Bool = false) throws {
            // AX frames jump to their destination before iOS finishes drawing
            // the sheet. Sample contrast only once the presentation has settled.
            // Keyboard transition geometry is checked separately without a delay.
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.8))
            let picture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            picture.name = stage
            picture.lifetime = .keepAlways
            add(picture)
            // Empty system prediction buttons have no names. Check descriptions
            // with the system keyboard dismissed, and the actual fields in both states.
            let checks = typing ? type.subtracting(.sufficientElementDescription) : type
            try app.performAccessibilityAudit(for: checks)
        }
        func tap(_ name: String) {
            let button = buttons.matching(identifier: name).firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 10) && button.isHittable, name)
            button.tap()
        }
        func target(_ name: String) {
            let element = buttons.matching(identifier: name).firstMatch
            XCTAssertTrue(element.isHittable, name)
            XCTAssertGreaterThanOrEqual(element.frame.width, 43.9, name)
            XCTAssertGreaterThanOrEqual(element.frame.height, 43.9, name)
        }
        XCTAssertTrue(buttons["Disconnect"].waitForExistence(timeout: 20))
        tap("Audio and clipboard")
        target("session-end")
        target("Done")
        try audit("Session")
        tap("Done")
        tap("Grant mock input")
        tap("Dev bar")
        for name in ["Dev bar", "Esc", "Enter", "Manage macros", "Disconnect", "Fit", "Zoom in"] {
            target(name)
        }
        try audit("DevPortrait")
        tap("Manage macros")
        target("macro-list-end")
        target("Edit")
        tap("Edit")
        tap("Finish")
        if !buttons["Add macro"].firstMatch.isHittable { app.swipeUp() }
        tap("Add macro")
        let name = app.textFields["macro-name"]
        name.tap()
        name.typeText("Inspect")
        tap("Snippet")
        let text = app.textFields["macro-snippet"].firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 3))
        text.tap()
        text.typeText("pw")
        let keyboard = app.keyboards.firstMatch
        func clearOfKeyboard(reserving anchor: CGFloat? = nil) {
            for name in ["macro-editor-end", "Cancel", "Save"] { target(name) }
            XCTAssertEqual(text.label, "Short command or text")
            XCTAssertEqual(name.label, "Macro name")
            XCTAssertTrue(text.isHittable)
            XCTAssertGreaterThanOrEqual(text.frame.minY, buttons["macro-editor-end"].firstMatch.frame.maxY)
            XCTAssertTrue(keyboard.exists, "Use the software keyboard for the editor audit")
            let viewport = app.frame
            let keys = keyboard.frame
            let strip: CGFloat = viewport.width > viewport.height ? 44 : 0
            // A hardware shortcut can temporarily move the reported keyboard
            // below the screen. Do not let the usable editor area expand.
            let limit = min(keys.minY, anchor ?? keys.minY) - strip
            let lowerEdge = max(name.frame.maxY, text.frame.maxY)
            print("Editor bottom \(lowerEdge), allowed \(limit), keyboard \(keys.minY)")
            XCTAssertLessThanOrEqual(lowerEdge, limit + 1)
        }
        clearOfKeyboard()
        text.typeText("\n")
        try audit("EditorPortraitDismissed")
        text.tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 3))
        clearOfKeyboard()
        // Rotate an already visible keyboard. A second tap can reopen the
        // selection menu and would also conceal a lost first responder.
        try audit("EditorPortrait", typing: true)
        XCUIDevice.shared.orientation = .landscapeLeft
        let viewport = app.frame
        XCTAssertGreaterThan(viewport.width, viewport.height)
        XCTAssertTrue(keyboard.exists)
        // Rotation changes the application bounds before the keyboard
        // finishes its transform. Measure the settled key rows once,
        // then check each keystroke immediately, without waiting for a fit.
        let deadline = Date(timeIntervalSinceNow: 3)
        var previous = CGRect.zero
        var visibleKeys = keyboard.frame
        func docked(_ keys: CGRect) -> Bool {
            // The landscape key rows are inset from both screen edges.
            keys == previous && keys.width > viewport.height && keys.height > 44
                && abs(keys.midX - viewport.midX) < 2 && keys.minY > viewport.minY
                && keys.maxY >= viewport.maxY - 44 && keys.maxY <= viewport.maxY + 1
        }
        while !docked(visibleKeys) && Date() < deadline {
            previous = visibleKeys
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
            visibleKeys = keyboard.frame
        }
        XCTAssertTrue(docked(visibleKeys), "Landscape keyboard \(visibleKeys) in \(viewport)")
        clearOfKeyboard(reserving: visibleKeys.minY)
        text.typeKey(.rightArrow, modifierFlags: .command)
        clearOfKeyboard(reserving: visibleKeys.minY)
        text.typeText("d")
        clearOfKeyboard(reserving: visibleKeys.minY)
        XCTAssertEqual(text.value as? String, "pwd")
        try audit("EditorLandscape", typing: true)
        text.typeText("\n")
        try audit("EditorLandscapeDismissed")
        tap("Save")
        tap("Done")
        try audit("DevLandscape")
        tap("Disconnect")
        XCTAssertTrue(app.staticTexts["Verified cleanup"].waitForExistence(timeout: 5))
    }

    @MainActor func testDevBar() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let buttons = app.buttons
        func tap(_ name: String) {
            let button = buttons.matching(identifier: name).firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 8), "Missing \(name)")
            XCTAssertTrue(button.isHittable, "Unreachable \(name)")
            button.tap()
        }
        let disconnect = buttons["Disconnect"]
        XCTAssertTrue(disconnect.waitForExistence(timeout: 20))
        XCTAssertFalse(buttons["Dev bar"].exists)
        tap("Audio and clipboard")
        let mute = app.switches["Mute audio"].firstMatch
        XCTAssertTrue(mute.waitForExistence(timeout: 5))
        let volume = app.sliders["Volume"]
        XCTAssertTrue(volume.isHittable)
        XCTAssertEqual(volume.normalizedSliderPosition, 1, accuracy: 0.02)
        XCTAssertEqual(mute.value as? String, "0")
        volume.adjust(toNormalizedSliderPosition: 0.4)
        XCTAssertEqual(volume.normalizedSliderPosition, 0.4, accuracy: 0.08)
        mute.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertEqual(mute.value as? String, "1")
        let clipboard = app.switches["Sync clipboard text"].firstMatch
        XCTAssertEqual(clipboard.value as? String, "0")
        clipboard.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertTrue(app.staticTexts["Waiting for the other device"].waitForExistence(timeout: 4))
        XCTAssertFalse(buttons["Send Clipboard"].exists)
        app.swipeUp()
        for line in [
            "WAN / Overlay · RTT 98.0 ms", "High RTT / Possible Relay", "Target 2800 kb/s",
            "Queue 14.0 ms · Jitter 8.4 ms", "Dropped for freshness 52",
            "Audio QUIC connected", "Non-silent capture 410 frames", "Opus 1 sent · 1 received",
            "PCM 480 decoded · 480 rendered", "Non-silent output 399 frames",
            "Engine running · Speaker 48000 Hz · Muted",
        ] {
            XCTAssertTrue(app.staticTexts[line].firstMatch.waitForExistence(timeout: 3), line)
        }
        XCTAssertTrue(buttons["session-end"].isHittable)
        tap("Done")
        tap("Grant mock input")
        tap("Dev bar")
        XCTAssertTrue(disconnect.isHittable)
        for name in ["Esc", "Tab", "Left arrow", "Right arrow", "Cmd", "Opt", "Shift", "Enter", "Fit"] {
            let key = buttons[name]
            XCTAssertTrue(key.isHittable, name)
            XCTAssertGreaterThanOrEqual(key.frame.width, 43.9, name)
            XCTAssertGreaterThanOrEqual(key.frame.height, 43.9, name)
        }
        XCTAssertTrue(buttons["Approve / Enter"].isHittable)
        XCTAssertLessThanOrEqual(buttons["Cmd+Tab"].frame.maxX, buttons["Approve / Enter"].frame.minX)
        tap("Ctrl")
        XCTAssertTrue(buttons["Ctrl"].isSelected)
        tap("Ctrl+C")
        XCTAssertTrue(buttons["Ctrl"].isSelected)
        tap("Ctrl")
        XCTAssertFalse(buttons["Ctrl"].isSelected)
        tap("Enter")
        tap("Manage macros")
        XCTAssertTrue(buttons["macro-list-end"].firstMatch.waitForExistence(timeout: 4))
        XCTAssertTrue(buttons["macro-list-end"].firstMatch.isHittable)
        tap("Add macro")
        let field = app.textFields["macro-name"]
        field.tap()
        field.typeText("Inspect")
        tap("Snippet")
        let text = app.descendants(matching: .any).matching(identifier: "macro-snippet").firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 5))
        text.tap()
        text.typeText("pw")
        let exitEditor = buttons["macro-editor-end"].firstMatch
        let keyboard = app.keyboards.firstMatch
        let hasKeyboard = keyboard.exists
        func checkEditorExit(landscape: Bool, typing: Bool = false) {
            // Device rotation can return before UIKit finishes moving the
            // sheet and keyboard. Require a usable control in the new layout.
            let deadline = Date(timeIntervalSinceNow: 3)
            repeat {
                let frame = app.frame
                // XCUITest can report the first key row, excluding the
                // suggestions strip above it. Leave a full row for that strip.
                let inset: CGFloat = landscape ? 44 : 0
                if (frame.width > frame.height) == landscape && exitEditor.isHittable
                    && (!typing || !hasKeyboard || keyboard.exists)
                    && (!keyboard.exists || exitEditor.frame.maxY <= keyboard.frame.minY + 1)
                    && (!typing
                        || (text.isHittable && text.frame.minY >= exitEditor.frame.maxY
                            && (!keyboard.exists || text.frame.maxY <= keyboard.frame.minY - inset + 1)))
                {
                    return
                }
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
            } while Date() < deadline
            XCTFail(
                "Editor layout: exit \(exitEditor.frame), snippet \(text.frame), keyboard \(keyboard.exists ? keyboard.frame : .zero)"
            )
        }
        checkEditorExit(landscape: false, typing: true)
        XCUIDevice.shared.orientation = .landscapeLeft
        checkEditorExit(landscape: true)
        XCTAssertEqual(text.value as? String, "pw")
        text.tap()
        // A tap after rotation can put the caret at either end.
        // Use a local end-of-line shortcut before appending.
        text.typeKey(.rightArrow, modifierFlags: .command)
        text.typeText("d")
        XCTAssertEqual(text.value as? String, "pwd")
        XCTAssertEqual(text.label, "Short command or text")
        checkEditorExit(landscape: true, typing: true)
        XCUIDevice.shared.orientation = .portrait
        checkEditorExit(landscape: false)
        tap("Save")
        tap("Done")
        tap("Dev bar")
        XCTAssertFalse(buttons["Manage macros"].exists)
        XCUIDevice.shared.orientation = .landscapeLeft
        tap("Audio and clipboard")
        XCTAssertTrue(mute.waitForExistence(timeout: 5))
        XCTAssertEqual(mute.value as? String, "1")
        XCTAssertTrue(buttons["session-end"].isHittable)
        tap("Done")
        tap("Dev bar")
        tap("Inspect")
        tap("Up arrow")
        tap("Cmd")
        XCTAssertTrue(buttons["Cmd"].isSelected)
        tap("Disconnect")
        XCTAssertTrue(app.staticTexts["Verified cleanup"].waitForExistence(timeout: 5))
        XCUIDevice.shared.orientation = .portrait
    }
}
#endif
