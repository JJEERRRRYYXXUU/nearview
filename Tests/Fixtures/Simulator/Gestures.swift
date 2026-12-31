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
        func capture(_ stage: String, check: Bool = true, verify: () -> Void = {}) throws {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.6))
            // The platform audit may change the scroll position. Check the
            // same geometry the user sees at the time of the screenshot.
            verify()
            let picture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            picture.name = stage
            picture.lifetime = .keepAlways
            add(picture)
            if check {
                continueAfterFailure = true
                defer { continueAfterFailure = false }
                try app.performAccessibilityAudit(for: [.contrast, .hitRegion, .sufficientElementDescription, .textClipped]) { issue in
                    print("Setup audit", stage, issue.element?.label ?? "unlabelled",
                          issue.element?.frame ?? .null, "in", app.frame, issue.detailedDescription)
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
        let settings = app.buttons["Settings and relays"]
        XCTAssertTrue(settings.waitForExistence(timeout: 15))
        try capture("first-run") {
            let paste = app.secureTextFields.firstMatch
            let review = app.buttons["Review"]
            XCTAssertTrue(paste.isHittable)
            XCTAssertTrue(review.isHittable)
            XCTAssertLessThanOrEqual(review.frame.maxY, app.frame.maxY - 34)
        }
        settings.tap()
        XCTAssertTrue(relay.waitForExistence(timeout: 10))
        try capture("direct")
        reveal(relay)
        relay.tap()
        app.buttons["Custom Relays"].tap()
        let configure = app.buttons["Configure relays"]
        reveal(configure)
        configure.tap()
        let origin = app.descendants(matching: .any).matching(identifier: "HTTPS relay origin").firstMatch
        reveal(origin)
        try capture("custom-editor")
        for name in ["Cancel", "Save"] {
            let control = app.buttons[name].firstMatch
            XCTAssertGreaterThanOrEqual(control.frame.width, 43.9)
            XCTAssertGreaterThanOrEqual(control.frame.height, 43.9)
        }
        origin.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 6))
        let finish = app.buttons["Done"].firstMatch
        XCTAssertTrue(finish.isHittable)
        XCTAssertGreaterThanOrEqual(finish.frame.height, 43.9)
        XCTAssertLessThanOrEqual(origin.frame.maxY, finish.frame.minY + 1)
        try capture("relay-focused", check: false)
        origin.typeText("http://relay.invalid/path")
        app.buttons["Done"].tap()
        XCTAssertFalse(app.buttons["Save"].isEnabled)
        XCTAssertFalse(app.buttons["Test Relays"].isEnabled)
        let invalid = app.staticTexts["Use distinct HTTPS origins without paths or credentials. Shorten the list if needed."]
        reveal(invalid)
        XCTAssertEqual(origin.value as? String, "http://relay.invalid/path")
        let addRelay = app.buttons["Add relay"].firstMatch
        reveal(addRelay)
        XCTAssertGreaterThanOrEqual(addRelay.frame.height, 43.9)
        addRelay.tap()
        let second = app.descendants(matching: .any).matching(identifier: "HTTPS relay origin 2").firstMatch
        XCTAssertTrue(second.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(finish.wait(for: \.isHittable, toEqual: true, timeout: 4))
        XCTAssertLessThanOrEqual(second.frame.maxY, finish.frame.minY + 1)
        try capture("second-relay-focused", check: false)
        XCTAssertEqual(origin.value as? String, "http://relay.invalid/path")
        second.typeText("https://two.invalid")
        XCTAssertEqual(second.value as? String, "https://two.invalid")
        XCTAssertFalse(app.buttons["Save"].isEnabled)
        finish.tap()
        let removeSecond = app.buttons["Remove relay 2"]
        reveal(removeSecond)
        XCTAssertGreaterThanOrEqual(removeSecond.frame.height, 43.9)
        removeSecond.tap()
        XCTAssertTrue(second.waitForNonExistence(timeout: 4))
        XCTAssertFalse(app.buttons["Save"].isEnabled)
        XCTAssertEqual(origin.value as? String, "http://relay.invalid/path")
        reveal(invalid)
        // The platform audit can clear the text field as it checks the
        // placeholder. Check the actual draft first and cancel after the audit.
        try capture("custom-error")
        app.buttons["Cancel"].firstMatch.tap()

        // Only save to this disposable pairing draft. Never contact a relay.
        reveal(configure)
        configure.tap()
        reveal(origin)
        origin.tap()
        origin.typeText("https://one.invalid")
        finish.tap()
        reveal(addRelay)
        addRelay.tap()
        XCTAssertTrue(second.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(finish.wait(for: \.isHittable, toEqual: true, timeout: 4))
        second.typeText("https://two.invalid")
        finish.tap()
        XCTAssertTrue(app.buttons["Save"].isEnabled)
        XCTAssertTrue(app.buttons["Test Relays"].isEnabled)
        app.buttons["Save"].tap()
        let edit = app.buttons["Edit and test relays"]
        reveal(edit)
        edit.tap()
        reveal(origin)
        XCTAssertEqual(origin.value as? String, "https://one.invalid")
        XCTAssertEqual(second.value as? String, "https://two.invalid")
        try capture("saved-relays", check: false)
        let removeFirst = app.buttons["Remove relay 1"]
        reveal(removeFirst)
        removeFirst.tap()
        XCTAssertTrue(second.waitForNonExistence(timeout: 4))
        XCTAssertEqual(origin.value as? String, "https://two.invalid")
        XCTAssertTrue(app.buttons["Save"].isEnabled)
        app.buttons["Cancel"].firstMatch.tap()
        reveal(relay)
        relay.tap()
        app.buttons["Direct only"].tap()
        app.buttons["Close settings"].tap()
        let field = app.secureTextFields.firstMatch
        reveal(field)
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 6))
        XCTAssertTrue(finish.wait(for: \.isHittable, toEqual: true, timeout: 4))
        XCTAssertGreaterThanOrEqual(finish.frame.height, 43.9)
        XCTAssertLessThanOrEqual(field.frame.maxY, finish.frame.minY + 1)
        XCTAssertLessThanOrEqual(finish.frame.maxY, app.keyboards.firstMatch.frame.minY + 1)
        try capture("pairing-focused", check: false)
        field.typeText("nearview://pair/3/incomplete")
        app.buttons["Done"].tap()
        let review = app.buttons["Review"]
        reveal(review)
        review.tap()
        let failure = app.staticTexts["Invalid or expired code. Try a new one."]
        XCTAssertTrue(failure.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertGreaterThanOrEqual(review.frame.height, 43.9)
        XCTAssertGreaterThanOrEqual(review.frame.width, 43.9)
        XCTAssertFalse(app.buttons["Request pairing"].exists)
        XCTAssertTrue(review.isHittable)
        XCTAssertLessThanOrEqual(failure.frame.maxY, app.frame.maxY - 8)
        try capture("invalid-code")
        let steps = app.buttons["Pairing steps"].firstMatch
        reveal(steps)
        XCTAssertGreaterThanOrEqual(steps.frame.height, 43.9)
        steps.tap()
        let stepCopy = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Compare codes'")).firstMatch
        // Verify automatic reveal after disclosure layout, without swiping.
        XCTAssertTrue(stepCopy.wait(for: \.isHittable, toEqual: true, timeout: 5))
        try capture("expanded-instructions") {
            XCTAssertLessThanOrEqual(stepCopy.frame.maxY, app.frame.maxY - 34)
            XCTAssertTrue(steps.isHittable)
        }
        reveal(steps)
        steps.tap()
        reveal(settings)
        settings.tap()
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
        app.buttons["Close settings"].tap()
        XCUIDevice.shared.orientation = .landscapeLeft
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.9))
        center(review)
        reveal(review)
        try capture("direct-landscape")
        XCUIDevice.shared.orientation = .portrait
        app.terminate()
        app.launchArguments = [request, "--saved-mac"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Saved Macs"].waitForExistence(timeout: 12))
        let connect = app.buttons["Connect"]
        reveal(connect)
        XCTAssertGreaterThanOrEqual(connect.frame.height, 43.9)
        XCTAssertTrue(app.staticTexts["Study Mac"].exists)
        try capture("saved")
        let anotherMac = app.buttons["Pair another Mac"]
        reveal(anotherMac)
        XCTAssertFalse(field.exists)
        anotherMac.tap()
        reveal(field)
        XCTAssertTrue(field.isHittable)
        reveal(anotherMac)
        anotherMac.tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 4))
        let manage = app.buttons["Manage Study Mac"]
        reveal(manage)
        manage.tap()
        let remove = app.buttons["Remove device"].firstMatch
        reveal(remove)
        remove.tap()
        let prompt = app.alerts.firstMatch
        XCTAssertTrue(prompt.waitForExistence(timeout: 4))
        prompt.buttons["Cancel"].tap()
        app.buttons["Close settings"].tap()
        XCTAssertTrue(app.staticTexts["Study Mac"].waitForExistence(timeout: 5))
    }

    @MainActor func testMetalParity() throws {
        continueAfterFailure = false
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
        func capture(_ title: String) {
            let picture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            picture.name = title
            picture.lifetime = .keepAlways
            add(picture)
        }
        @discardableResult func measure(_ step: String, _ expected: String? = nil, captureImage: Bool = false) -> String {
            XCTAssertTrue(audit.waitForExistence(timeout: 10))
            let value = audit.value as? String ?? "missing"
            print("Drawable", step, value)
            if captureImage || !value.hasPrefix("Retina ") { capture(step) }
            XCTAssertTrue(value.hasPrefix("Retina "), step + " " + value)
            if let expected { XCTAssertEqual(value, expected, step) }
            return value
        }
        func tap(_ name: String) {
            let button = app.buttons[name].firstMatch
            guard button.isHittable || button.wait(for: \.isHittable, toEqual: true, timeout: 5) else {
                capture("Missing " + name)
                XCTFail("Unreachable \(name) \(app.debugDescription)")
                return
            }
            XCTAssertGreaterThanOrEqual(button.frame.width, 43.9, name)
            XCTAssertGreaterThanOrEqual(button.frame.height, 43.9, name)
            button.tap()
        }
        func checkMode(_ name: String) {
            XCTAssertEqual(app.buttons["Viewport mode"].value as? String, name)
        }
        func keyboard(_ title: String) {
            let keyboard = app.keyboards.firstMatch
            XCTAssertTrue(keyboard.waitForExistence(timeout: 6))
            // New Simulators can cover QuickPath with a one-time iOS tip.
            let tutorial = app.buttons["Continue"].firstMatch
            if tutorial.exists && tutorial.isHittable { tutorial.tap() }
            capture(title + " keyboard")
            let key = app.buttons["Dismiss keyboard"].firstMatch
            XCTAssertTrue(key.wait(for: \.isHittable, toEqual: true, timeout: 4), app.debugDescription)
            XCTAssertLessThanOrEqual(key.frame.maxY, keyboard.frame.minY + 2)
            let draft = app.textViews["Text for the Mac"].firstMatch
            if draft.exists {
                XCTAssertLessThanOrEqual(draft.frame.maxY, key.frame.minY + 1)
                XCTAssertGreaterThanOrEqual(draft.frame.minY, app.frame.minY)
                XCTAssertGreaterThanOrEqual(draft.frame.height, 43.9)
                let toggle = app.buttons["Collapse draft"].firstMatch
                let resize = toggle.exists ? toggle : app.buttons["Expand draft"].firstMatch
                for field in [resize, draft, app.buttons["Send"].firstMatch] {
                    XCTAssertTrue(field.isHittable, field.label)
                    for name in ["Interactive", "Disconnect", "Audio and clipboard"] {
                        let top = app.buttons[name].firstMatch
                        XCTAssertTrue(top.isHittable, name)
                        XCTAssertFalse(field.frame.intersects(top.frame), "\(field.label) covered \(name)")
                    }
                }
            }
            print("Keyboard clearance", title, key.frame, keyboard.frame)
        }
        XCTAssertTrue(app.buttons["Grant mock input"].waitForExistence(timeout: 20))
        let portrait = measure("portrait locked", captureImage: true)
        checkMode("Readable")
        tap("Grant mock input")
        measure("portrait trackpad", portrait, captureImage: true)
        tap("More controls")
        measure("portrait tools", portrait, captureImage: true)
        tap("Dev bar")
        measure("portrait developer keys", portrait, captureImage: true)
        tap("Dev bar")
        tap("Show Telemetry HUD")
        measure("portrait HUD", portrait, captureImage: true)
        tap("Hide Telemetry HUD")
        tap("Pointer mode")
        measure("portrait touch", portrait)
        tap("Viewport mode")
        checkMode("Actual, one to one")
        measure("portrait actual", portrait)
        tap("Viewport mode")
        checkMode("Fit")
        measure("portrait fit", portrait)
        tap("Zoom in")
        tap("Zoom in")
        measure("portrait 3x", portrait)
        tap("Interactive")
        measure("portrait 3x paused", portrait)
        tap("View Only")
        measure("portrait 3x resumed", portrait)
        tap("Viewport mode")
        tap("Viewport mode")
        checkMode("Readable")
        tap("Collapse toolbar")
        measure("portrait folded", portrait, captureImage: true)
        tap("Show toolbar")
        let surface = app.buttons["Remote pointer"]
        surface.tap(withNumberOfTaps: 2, numberOfTouches: 2)
        measure("portrait gesture folded", portrait)
        XCTAssertTrue(app.buttons["Show toolbar"].waitForExistence(timeout: 4))
        surface.tap(withNumberOfTaps: 2, numberOfTouches: 2)
        XCTAssertTrue(app.buttons["More controls"].waitForExistence(timeout: 4))
        tap("More controls")
        tap("Drag")
        XCTAssertTrue(app.buttons["Drop"].isHittable)
        tap("Keyboard")
        keyboard("portrait live")
        measure("portrait live", portrait, captureImage: true)
        for name in ["Command", "Control", "Option", "Shift", "Escape", "Tab", "Dismiss keyboard"] {
            let button = app.buttons[name].firstMatch
            XCTAssertTrue(button.isHittable, name)
            XCTAssertGreaterThanOrEqual(button.frame.width, 43.9, name)
            XCTAssertGreaterThanOrEqual(button.frame.height, 43.9, name)
        }
        XCTAssertLessThanOrEqual(app.buttons["Tab"].firstMatch.frame.maxX,
                                 app.buttons["Dismiss keyboard"].firstMatch.frame.minX)
        app.buttons["Escape"].firstMatch.press(forDuration: 0.72)
        tap("Command")
        XCTAssertTrue(app.buttons["Copy"].waitForExistence(timeout: 3))
        measure("portrait shorts", portrait, captureImage: true)
        let chips = ["Copy", "Paste", "Cut"].map { app.buttons[$0].firstMatch.frame }
        for chip in chips {
            XCTAssertGreaterThanOrEqual(chip.width, 43.9)
            XCTAssertGreaterThanOrEqual(chip.height, 43.9)
            XCTAssertTrue(app.frame.contains(chip))
        }
        for (left, right) in zip(chips, chips.dropFirst()) {
            XCTAssertGreaterThanOrEqual(right.minX - left.maxX, -0.5)
            XCTAssertLessThanOrEqual(right.minX - left.maxX, 6)
        }
        let c = app.keyboards.keys["c"].firstMatch
        XCTAssertTrue(c.isHittable)
        c.tap()
        XCTAssertTrue(app.buttons["Copy"].waitForNonExistence(timeout: 3))
        tap("Control")
        tap("Ctrl+C")
        tap("Compose / Dictate")
        let editor = app.textViews["Text for the Mac"].firstMatch
        XCTAssertTrue(editor.wait(for: \.isHittable, toEqual: true, timeout: 5))
        editor.typeText("near\nview")
        XCTAssertEqual(editor.value as? String, "near\nview")
        tap("Expand draft")
        keyboard("portrait compose")
        measure("portrait compose", portrait, captureImage: true)
        // Rotate with the IME up while following the device. The same
        // editor must keep the draft and accept another key without a tap.
        XCUIDevice.shared.orientation = .landscapeRight
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.7))
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
        keyboard("rotated draft")
        let wideDraft = measure("landscape rotated draft", captureImage: true)
        XCTAssertEqual(editor.value as? String, "near\nview")
        app.typeText("x")
        XCTAssertEqual(editor.value as? String, "near\nviewx")
        XCUIDevice.shared.orientation = .portrait
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.7))
        keyboard("restored draft")
        measure("portrait restored draft", portrait)
        app.typeText(XCUIKeyboardKey.delete.rawValue)
        XCTAssertEqual(editor.value as? String, "near\nview")
        tap("Send")
        XCTAssertTrue((editor.value as? String ?? "").isEmpty)
        tap("Live typing")
        let cmd = app.buttons["Command"].firstMatch
        XCTAssertTrue(cmd.wait(for: \.isHittable, toEqual: true, timeout: 5), app.debugDescription)
        cmd.doubleTap()
        XCTAssertEqual(cmd.value as? String, "Locked")
        tap("Dismiss keyboard")
        measure("portrait dismissed", portrait)
        tap("Interactive")
        measure("portrait paused", portrait)
        tap("Rotate")
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.6))
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
        let landscape = measure("landscape paused", captureImage: true)
        XCTAssertEqual(landscape, wideDraft)
        XCTAssertNotEqual(landscape, portrait)
        checkMode("Fit")
        tap("View Only")
        measure("landscape touch", landscape)
        tap("Pointer mode")
        measure("landscape trackpad", landscape, captureImage: true)
        let pointer = app.buttons["Remote pointer"]
        let center = pointer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.press(forDuration: 0.08, thenDragTo: center.withOffset(CGVector(dx: 45, dy: -12)))
        measure("landscape moved", landscape)
        tap("More controls")
        tap("Dev bar")
        measure("landscape developer keys", landscape)
        tap("Dev bar")
        tap("Keyboard")
        keyboard("landscape live")
        measure("landscape keyboard", landscape, captureImage: true)
        let fn = app.buttons["Fn"].firstMatch
        XCTAssertLessThanOrEqual(fn.frame.maxX, app.buttons["Dismiss keyboard"].firstMatch.frame.minX)
        tap("Fn")
        let f2 = app.buttons["F2"].firstMatch
        XCTAssertTrue(f2.wait(for: \.isHittable, toEqual: true, timeout: 5))
        f2.tap()
        XCTAssertTrue(f2.waitForNonExistence(timeout: 4))
        tap("Compose / Dictate")
        XCTAssertTrue(editor.wait(for: \.isHittable, toEqual: true, timeout: 4))
        editor.typeText("a")
        keyboard("landscape compose")
        measure("landscape compose", landscape, captureImage: true)
        editor.typeText("\nb")
        tap("Expand draft")
        XCTAssertTrue(app.staticTexts["Return or Tab can run commands or move focus."].waitForExistence(timeout: 4))
        keyboard("landscape expanded")
        measure("landscape expanded", landscape, captureImage: true)
        tap("Collapse draft")
        tap("Dismiss keyboard")
        tap("Viewport mode")
        measure("landscape readable", landscape)
        tap("Interactive")
        measure("landscape zoomed paused", landscape)
        tap("View Only")
        measure("landscape zoomed resumed", landscape)
        tap("Rotate")
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.6))
        checkMode("Readable")
        measure("portrait restored", portrait)
        tap("Keyboard")
        tap("Command")
        tap("Disconnect")
        XCTAssertTrue(app.staticTexts["Verified keyboard cleanup"].waitForExistence(timeout: 5), app.debugDescription)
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
        XCTAssertEqual(item("Viewport mode").value as? String, "Readable")
        item("More controls").tap()
        item("Zoom in").tap()
        XCTAssertEqual(item("Viewport mode").value as? String, "3.0 times Fit")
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
        XCTAssertEqual(item("Viewport mode").value as? String, "Fit")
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
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.45))
        item("Pointer mode").tap()
        XCTAssertEqual(item("Pointer mode").value as? String, "Touch")
        pointer.pinch(withScale: 1.8, velocity: 2)
        item("Viewport mode").tap()
        XCTAssertEqual(item("Viewport mode").value as? String, "Fit")
        center.tap()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.45))
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(item("Interactive").isHittable)
        cycle()
        try audit("TouchLandscape")
        item("Zoom in").tap()
        item("Viewport mode").tap()
        XCTAssertEqual(item("Viewport mode").value as? String, "Fit")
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
            continueAfterFailure = true
            defer { continueAfterFailure = false }
            try app.performAccessibilityAudit(for: checks) { issue in
                print("Editor audit", stage, issue.element?.label ?? "unlabelled", issue.element?.frame ?? .null,
                      issue.detailedDescription)
                return false
            }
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
        tap("More controls")
        tap("Dev bar")
        for name in ["Dev bar", "Esc", "Enter", "Manage macros", "Disconnect", "Viewport mode", "Zoom in"] {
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
        tap("More controls")
        tap("Dev bar")
        XCTAssertTrue(disconnect.isHittable)
        for name in ["Esc", "Tab", "Left arrow", "Right arrow", "Cmd", "Opt", "Shift", "Enter", "Viewport mode"] {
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

extension CompanionControls {
    @MainActor func testPanProbe() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let request = ProcessInfo.processInfo.environment["NEARVIEW_REQUEST"] ?? "mock"
        app.launchArguments = ["--precision", "--retina", "--pan-probe", request]
        if request.hasSuffix("-reduce") {
            print("Nearview motion check ready")
            fflush(stdout)
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 3))
        }
        app.launch()
        func tap(_ name: String) {
            let button = app.buttons[name].firstMatch
            XCTAssertTrue(button.wait(for: \.isHittable, toEqual: true, timeout: 8), name)
            button.tap()
        }
        let audit = app.staticTexts["Pan audit"]
        func read() -> String { audit.value as? String ?? "missing" }
        func field(_ name: String, in text: String) throws -> Double {
            let value = try XCTUnwrap(text.split(separator: " ").first { $0.hasPrefix(name + "=") })
            return try XCTUnwrap(Double(value.dropFirst(name.count + 1)))
        }
        func snapshot(_ stage: String) -> String {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.55))
            let state = read()
            let picture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            picture.name = stage
            picture.lifetime = .keepAlways
            add(picture)
            print("Pan audit", stage, state)
            return state
        }
        XCTAssertTrue(app.buttons["Grant mock input"].waitForExistence(timeout: 20))
        tap("Grant mock input")
        XCTAssertTrue(audit.waitForExistence(timeout: 8))
        // Keep first-load work and any QuickPath tutorial out of the measured interval.
        tap("Keyboard")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 6))
        let tutorial = app.buttons["Continue"].firstMatch
        if tutorial.exists && tutorial.isHittable { tutorial.tap() }
        tap("Dismiss keyboard")
        let deadline = Date(timeIntervalSinceNow: 35)
        while read().hasPrefix("pending") && Date() < deadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.5))
        }
        let start = snapshot("Restored")
        XCTAssertTrue(start.hasPrefix("pass reduced=\(request.hasSuffix("-reduce"))"), start)
        XCTAssertTrue(start.hasSuffix("focus=pad"), start)

        // Native Trackpad drags must move the zoomed desktop in both directions.
        let a = app.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.5))
        let b = app.coordinate(withNormalizedOffset: CGVector(dx: 0.88, dy: 0.5))
        func drag(_ start: XCUICoordinate, _ end: XCUICoordinate) {
            // Two strokes reach the outer band even at minimum acceleration.
            for _ in 0..<2 {
                start.press(forDuration: 0.04, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0.05)
            }
        }
        drag(a, b)
        let rightState = snapshot("Right edge")
        XCTAssertTrue(rightState.contains("marker=true"), rightState)
        let right = try field("x", in: rightState)
        XCTAssertLessThan(right, -10)
        drag(b, a)
        let leftState = snapshot("Reverse drag")
        XCTAssertTrue(leftState.contains("marker=true"), leftState)
        let left = try field("x", in: leftState)
        XCTAssertGreaterThan(left, right + 10)

        tap("Keyboard")
        tap("Command")
        tap("Copy")
        tap("Compose / Dictate")
        let editor = app.textViews["Text for the Mac"].firstMatch
        XCTAssertTrue(editor.wait(for: \.isHittable, toEqual: true, timeout: 4))
        editor.typeText("near\nview")
        tap("Expand draft")
        let compose = snapshot("Expanded draft")
        XCTAssertTrue(compose.contains(" drag=") && !compose.contains("drag=none"), compose)
        XCTAssertLessThan(try field("y", in: compose), -10)
        XCTAssertTrue(compose.hasSuffix("focus=other"))
        tap("Send")
        tap("Dismiss keyboard")
        let after = snapshot("Restore after pan")
        XCTAssertEqual(try field("x", in: after), left, accuracy: 0.01)
        XCTAssertEqual(try field("y", in: after), 0, accuracy: 0.01)
        XCTAssertTrue(after.hasSuffix("focus=pad"))

        tap("Pointer mode")
        XCTAssertEqual(app.buttons["Pointer mode"].value as? String, "Touch")
        let center = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.doubleTap()
        XCTAssertEqual(try field("zoom", in: snapshot("Touch fit")), 1)
        center.doubleTap()
        XCTAssertEqual(try field("zoom", in: snapshot("Touch zoom")), 2)
        app.buttons["Remote pointer"].pinch(withScale: 1.5, velocity: 2)
        XCTAssertGreaterThan(try field("zoom", in: snapshot("Touch pinch")), 2)
        tap("Keyboard")
        tap("Control")
        tap("Interactive")
        XCTAssertTrue(app.buttons["View Only"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        tap("View Only")
        XCTAssertTrue(snapshot("Resume").hasSuffix("focus=pad"))
        tap("Disconnect")
        XCTAssertTrue(app.staticTexts["Verified keyboard cleanup"].waitForExistence(timeout: 5))
    }
}
#endif
