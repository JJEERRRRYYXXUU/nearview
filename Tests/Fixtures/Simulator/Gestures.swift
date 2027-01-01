#if os(iOS) && targetEnvironment(simulator)
import XCTest

final class CompanionControls: XCTestCase {
    @MainActor private func launchTablet(_ options: String...) -> XCUIApplication {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        let request = ProcessInfo.processInfo.environment["NEARVIEW_REQUEST"] ?? "mock"
        app.launchArguments = options + [request]
        if request.hasSuffix("-reduce") {
            print("Nearview motion check ready")
            fflush(stdout)
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 3))
        }
        app.launch()
        return app
    }

    @MainActor private func picture(_ name: String) {
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }

    @MainActor private func tabletTap(_ label: String, in app: XCUIApplication) {
        let button = app.buttons[label].firstMatch
        XCTAssertTrue(button.wait(for: \.isHittable, toEqual: true, timeout: 7), label)
        XCTAssertGreaterThanOrEqual(button.frame.height, 43.9, label)
        button.tap()
    }

    // Use iPadOS windowing itself. AX reports buttons in screen space
    // while the application's own frame is relative to the window origin.
    @MainActor private func narrowWindow(_ app: XCUIApplication, deferredEdges: Bool = false) {
        let window = app.windows.firstMatch
        let old = window.frame
        let handle = window.coordinate(withNormalizedOffset: .init(dx: 1, dy: 1)).withOffset(.init(dx: -6, dy: -6))
        let target = window.coordinate(withNormalizedOffset: .init(dx: 0.44, dy: 0.81))
        // A session defers system edges. Reveal the temporary resize handle
        // with a short stroke, then grab it before iPadOS hides it again.
        if deferredEdges {
            let reveal = handle.withOffset(.init(dx: -42, dy: -30))
            handle.press(forDuration: 0.05, thenDragTo: reveal, withVelocity: .fast, thenHoldForDuration: 0)
        }
        handle.press(forDuration: 0.25, thenDragTo: target, withVelocity: .slow, thenHoldForDuration: 0.25)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 1.25))
        XCTAssertEqual(app.state, .runningForeground)
        print("Tablet resize", old.size, window.frame.size)
        XCTAssertLessThan(window.frame.width, 600)
        XCTAssertLessThan(window.frame.width, old.width - 50)
    }

    @MainActor private func visiblePixels(_ element: XCUIElement) throws -> [UInt8] {
        let image = try XCTUnwrap(element.screenshot().image.cgImage)
        let width = image.width, height = image.height
        let color = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        try pixels.withUnsafeMutableBytes { data in
            let paint = try XCTUnwrap(CGContext(
                data: data.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: color, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            paint.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return pixels
    }

    /// Use actual foreground and background samples from these flat
    /// fixture labels. Percentiles exclude single-pixel highlights.
    @MainActor private func checkTextContrast(_ element: XCUIElement) throws {
        XCTAssertTrue(element.isHittable)
        let pixels = try visiblePixels(element)
        let linear = (0...255).map { channel -> Double in
            let v = Double(channel) / 255
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        let values = stride(from: 0, to: pixels.count, by: 4).map { i -> Double in
            let red = linear[Int(pixels[i])], green = linear[Int(pixels[i + 1])], blue = linear[Int(pixels[i + 2])]
            return 0.2126 * red + 0.7152 * green + 0.0722 * blue
        }.sorted()
        let ratio = (values[values.count * 99 / 100] + 0.05) / (values[values.count / 100] + 0.05)
        print("Visible contrast", element.label, ratio)
        XCTAssertGreaterThanOrEqual(ratio, 4.5, element.label)
    }

    /// The system can report an unobstructed button under a stale keyboard
    /// inset. Check a crop of the displayed label in this synthetic form.
    @MainActor private func checkRemoval(_ app: XCUIApplication) throws {
        let button = app.buttons["Remove device"].firstMatch
        XCTAssertTrue(button.wait(for: \.isHittable, toEqual: true, timeout: 4))
        XCTAssertGreaterThanOrEqual(button.frame.height, 43.9)
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        let pixels = try visiblePixels(button)
        let ink = stride(from: 0, to: pixels.count, by: 4).filter { i in
            Int(pixels[i]) - Int(max(pixels[i + 1], pixels[i + 2])) > 50
        }
        XCTAssertGreaterThan(ink.count, 40, "Remove must be visible after closing the software keyboard and rotating")
    }

    @MainActor func testTabletHome() throws {
        let app = launchTablet("--computers")
        defer { XCUIDevice.shared.orientation = .portrait }
        let saved = app.staticTexts["Saved Computers"].firstMatch
        let nearby = app.staticTexts["Nearby Computers"].firstMatch
        let large = app.launchArguments.contains { $0.contains("ax5") }
        func columns(_ label: String) {
            XCTAssertTrue(saved.waitForExistence(timeout: 14))
            XCTAssertTrue(app.staticTexts["Windows PC"].exists && app.staticTexts["Linux PC"].exists)
            XCTAssertEqual(app.buttons.matching(identifier: "Connect").count, 2)
            if !large {
                XCTAssertTrue(nearby.waitForExistence(timeout: 5))
                XCTAssertGreaterThan(nearby.frame.minX, saved.frame.maxX)
                XCTAssertEqual(nearby.frame.minY, saved.frame.minY, accuracy: 1)
                XCTAssertTrue(app.buttons["Search Wi-Fi"].isHittable)
                XCTAssertGreaterThanOrEqual(app.frame.width, 600)
                XCTAssertLessThanOrEqual(app.buttons["Connect"].firstMatch.frame.width, 530)
            }
            picture(label)
            print("Tablet home", label, app.frame.size, "accessibility", large)
        }
        columns("Saved and nearby")
        if large {
            XCTAssertTrue(app.buttons["Settings"].isHittable)
            tabletTap("Settings", in: app)
            tabletTap("Close settings", in: app)
            return
        }
        tabletTap("Scan QR", in: app)
        XCTAssertTrue(app.staticTexts["Camera unavailable. Paste the code instead."].waitForExistence(timeout: 5))
        let field = app.secureTextFields.firstMatch
        XCTAssertTrue(field.isHittable)
        picture("Camera fallback")
        tabletTap("Close pairing", in: app)
        tabletTap("Paste Code", in: app)
        XCTAssertTrue(field.wait(for: \.isHittable, toEqual: true, timeout: 4))
        field.tap()
        field.typeText("nearview://pair/3/incomplete")
        if app.buttons["Done"].firstMatch.isHittable { app.buttons["Done"].firstMatch.tap() }
        tabletTap("Review", in: app)
        XCTAssertTrue(app.staticTexts["Invalid or expired code. Try a new one."].waitForExistence(timeout: 4))
        XCUIDevice.shared.orientation = .landscapeLeft
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.8))
        XCTAssertTrue(field.exists)
        XCTAssertLessThan(field.frame.width, app.frame.width * 0.80)
        picture("Landscape form")
        tabletTap("Close pairing", in: app)
        columns("Landscape computers")
        tabletTap("Settings", in: app)
        XCTAssertTrue(app.buttons["Close settings"].wait(for: \.isHittable, toEqual: true, timeout: 4))
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.55))
        picture("Tablet settings")
        try checkRemoval(app)
        tabletTap("Remove device", in: app)
        let confirmation = app.alerts.firstMatch
        XCTAssertTrue(confirmation.waitForExistence(timeout: 4))
        confirmation.buttons["Cancel"].tap()
        tabletTap("Close settings", in: app)
        tabletTap("Verify ID", in: app)
        XCTAssertTrue(app.buttons["Remove device"].waitForExistence(timeout: 4))
        picture("Tablet verification")
        try checkRemoval(app)
        tabletTap("Close verification", in: app)
        XCTAssertEqual(app.buttons.matching(identifier: "Connect").count, 2)
        XCUIDevice.shared.orientation = .portrait
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.95))
        tabletTap("Paste Code", in: app)
        XCTAssertTrue(field.wait(for: \.isHittable, toEqual: true, timeout: 4))
        field.tap()
        field.typeText("nearview://pair/3/incomplete")
        tabletTap("Done", in: app)
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 4))
        narrowWindow(app)
        // The non-empty draft must survive switching from two columns to
        // one. An empty draft would take a different local validation path.
        XCTAssertTrue(field.wait(for: \.isHittable, toEqual: true, timeout: 4))
        tabletTap("Review", in: app)
        XCTAssertTrue(app.staticTexts["Invalid or expired code. Try a new one."].waitForExistence(timeout: 4))
        picture("Narrow form")
        tabletTap("Close pairing", in: app)
        XCTAssertTrue(saved.waitForExistence(timeout: 4))
        XCTAssertTrue(nearby.waitForExistence(timeout: 4))
        XCTAssertGreaterThan(nearby.frame.minY, saved.frame.maxY)
        XCTAssertEqual(nearby.frame.minX, saved.frame.minX, accuracy: 2)
        XCTAssertEqual(app.buttons.matching(identifier: "Connect").count, 2)
        let heading = app.staticTexts["Nearview"].firstMatch
        XCTAssertTrue(heading.exists && app.buttons["Settings"].isHittable)
        // Keep the 40 pt emblem and its 10 pt gap clear of the window buttons.
        let leading = heading.frame.minX - app.windows.firstMatch.frame.minX - 50
        print("Home mark leading inset", leading)
        XCTAssertGreaterThanOrEqual(leading, 54)
        XCTAssertLessThanOrEqual(heading.frame.maxX, app.buttons["Settings"].frame.minX)
        picture("Narrow computers")
    }

    @MainActor func testTabletPeer() throws {
        let app = launchTablet()
        print("Tablet peer launched")
        fflush(stdout)
        func awaitStep(_ name: String) {
            XCTAssertTrue(app.staticTexts[name].waitForExistence(timeout: 42), name)
        }
        for cycle in 0...5 {
            if cycle == 0 || cycle == 5 {
                awaitStep("landscape \(cycle)")
                XCUIDevice.shared.orientation = .landscapeLeft
                awaitStep("portrait \(cycle)")
                XCUIDevice.shared.orientation = .portrait
            }
            if cycle == 5 {
                awaitStep("resize 5")
                narrowWindow(app, deferredEdges: true)
            } else {
                awaitStep("background \(cycle)")
                XCUIDevice.shared.press(.home)
                XCTAssertTrue(app.wait(for: .runningBackground, timeout: 8)
                    || app.state == .runningBackgroundSuspended)
                app.activate()
            }
        }
        awaitStep("stopped")
    }

    @MainActor func testTabletSession() throws {
        let app = launchTablet("--tablet", "--retina")
        defer { XCUIDevice.shared.orientation = .portrait }
        let audit = app.staticTexts["Drawable audit"]
        let viewport = app.buttons["Viewport mode"].firstMatch
        func check(_ step: String, mode: String = "Fit") {
            XCTAssertTrue(audit.waitForExistence(timeout: 12))
            let reading = audit.value as? String ?? "missing"
            print("Tablet drawable", step, app.frame.size, reading)
            XCTAssertTrue(reading.hasPrefix("Retina "), reading)
            XCTAssertEqual(viewport.value as? String, mode)
            let names = ["Control", "Pointer mode", "Keyboard", "Viewport mode", "Rotate", "More controls"]
            let dock = names.map { app.buttons[$0].firstMatch }
            for button in dock {
                XCTAssertTrue(button.isHittable, button.label)
                XCTAssertGreaterThanOrEqual(button.frame.width, 43.9)
                XCTAssertGreaterThanOrEqual(button.frame.height, 43.9)
            }
            let bounds = dock.dropFirst().reduce(dock[0].frame) { $0.union($1.frame) }
            XCTAssertLessThanOrEqual(bounds.width, 561)
            XCTAssertEqual(bounds.midX, app.windows.firstMatch.frame.midX, accuracy: 2)
            picture(step)
        }
        XCTAssertTrue(app.buttons["Grant mock input"].waitForExistence(timeout: 12))
        tabletTap("Grant mock input", in: app)
        check("Tablet portrait")
        tabletTap("Check hardware input", in: app)
        XCTAssertTrue(app.buttons["Hardware verified"].waitForExistence(timeout: 5), app.debugDescription)
        app.typeKey(.rightArrow, modifierFlags: .shift)
        tabletTap("Hardware verified", in: app)
        XCTAssertTrue(app.staticTexts["External key delivered"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        tabletTap("Viewport mode", in: app)
        XCTAssertEqual(viewport.value as? String, "Actual, one to one")
        tabletTap("Viewport mode", in: app)
        XCTAssertEqual(viewport.value as? String, "Readable")
        tabletTap("Viewport mode", in: app)
        for orientation: UIDeviceOrientation in [.landscapeLeft, .portraitUpsideDown, .landscapeRight, .portrait] {
            XCUIDevice.shared.orientation = orientation
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.85))
            XCTAssertEqual(app.frame.width > app.frame.height, orientation.isLandscape)
            check("Orientation \(orientation.rawValue)")
        }
        tabletTap("Keyboard", in: app)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 6))
        let tutorial = app.buttons["Continue"].firstMatch
        if tutorial.wait(for: \.isHittable, toEqual: true, timeout: 3) { tutorial.tap() }
        XCTAssertTrue((audit.value as? String ?? "").hasPrefix("Retina "))
        picture("Tablet typing")
        tabletTap("Dismiss keyboard", in: app)
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        check("After dismiss")
        tabletTap("Control", in: app)
        XCTAssertTrue(app.buttons["View Only"].waitForExistence(timeout: 4))
        tabletTap("View Only", in: app)
        check("After resume")
        let previousDrawable = try XCTUnwrap(audit.value as? String)
        narrowWindow(app, deferredEdges: true)
        // An app switcher thumbnail is also narrower. Only a real resizable
        // window keeps focus and changes the full-window Metal drawable.
        XCTAssertNotEqual(audit.value as? String, previousDrawable)
        check("Resized")
        let stats = app.buttons["Show Telemetry HUD"].firstMatch
        XCTAssertTrue(stats.isHittable)
        let leading = stats.frame.minX - app.windows.firstMatch.frame.minX
        print("Status leading inset", leading)
        XCTAssertGreaterThanOrEqual(leading, 54)
        tabletTap("Show Telemetry HUD", in: app)
        tabletTap("Hide Telemetry HUD", in: app)
        tabletTap("Keyboard", in: app)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 6))
        XCTAssertTrue((audit.value as? String ?? "").hasPrefix("Retina "))
        picture("Resized typing")
        tabletTap("Dismiss keyboard", in: app)
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        check("Resized after typing")
    }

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
        let relay = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Relay policy'")).firstMatch
        let settings = app.buttons["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 15))
        let scan = app.buttons["Scan QR"]
        let paste = app.buttons["Paste Code"]
        let closePairing = app.buttons["Close pairing"]
        func cleanHome() {
            let text = app.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " ")
            for token in ["n0", "endpoint", "https://", "32 hexadecimal", "RTT", "URI"] {
                XCTAssertFalse(text.contains(token), token)
            }
            XCTAssertNil(text.range(of: #"(?:[0-9A-Fa-f]{4} ){7}[0-9A-Fa-f]{4}"#, options: .regularExpression))
            XCTAssertFalse(app.secureTextFields.firstMatch.exists)
            for control in [scan, paste, settings] {
                XCTAssertGreaterThanOrEqual(control.frame.height, 43.9, control.label)
                XCTAssertGreaterThanOrEqual(control.frame.width, 43.9, control.label)
            }
        }
        try capture("first-run") {
            cleanHome()
            XCTAssertTrue(scan.isHittable && paste.isHittable)
            if app.frame.height >= 800 { XCTAssertLessThan(paste.frame.maxY, app.frame.maxY - 32) }
            if !request.contains("ax5") { XCTAssertEqual(scan.frame.midY, paste.frame.midY, accuracy: 1) }
        }
        scan.tap()
        let unavailable = app.staticTexts["Camera unavailable. Paste the code instead."].firstMatch
        XCTAssertTrue(unavailable.waitForExistence(timeout: 5))
        XCTAssertTrue(app.secureTextFields.firstMatch.isHittable)
        XCTAssertTrue(app.buttons["Review"].isHittable)
        XCTAssertTrue(closePairing.isHittable)
        XCTAssertGreaterThanOrEqual(closePairing.frame.width, 43.9)
        XCTAssertGreaterThanOrEqual(closePairing.frame.height, 43.9)
        try capture("scanner-unavailable")
        closePairing.tap()
        reveal(settings)
        settings.tap()
        let closeSettings = app.buttons["Close settings"]
        XCTAssertTrue(closeSettings.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertGreaterThanOrEqual(closeSettings.frame.height, 43.9)
        XCTAssertGreaterThanOrEqual(closeSettings.frame.width, 43.9)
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
        closeSettings.tap()
        reveal(paste)
        paste.tap()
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
        closePairing.tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 4))
        reveal(settings)
        settings.tap()
        XCTAssertTrue(closeSettings.wait(for: \.isHittable, toEqual: true, timeout: 5))
        let renderer = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Renderer'")).firstMatch
        reveal(renderer)
        renderer.tap()
        app.buttons["AVFoundation"].tap()
        XCTAssertEqual(renderer.value as? String, "AVFoundation")
        renderer.tap()
        app.buttons["Metal"].tap()
        XCTAssertEqual(renderer.value as? String, "Metal")
        // At standard type sizes, the renderer and first Trackpad
        // control are already visible together. AX5 needs a second screen.
        let headerBottom = closeSettings.frame.maxY + 5
        let originPoint = app.coordinate(withNormalizedOffset: .zero)
        func align(_ item: XCUIElement, top: CGFloat) {
            reveal(item)
            for _ in 0..<4 {
                let remaining = item.frame.minY - top
                guard abs(remaining) > 5 else { break }
                // The first ten points of a press-drag establish a pan.
                let shift = remaining + (remaining > 0 ? 10 : -10)
                let startY = shift > 0 ? app.frame.height - 90 : headerBottom + 40
                let endY = min(app.frame.height - 90, max(headerBottom + 40, startY - shift))
                let before = item.frame
                originPoint.withOffset(CGVector(dx: 10, dy: startY)).press(
                    forDuration: 0.1, thenDragTo: originPoint.withOffset(CGVector(dx: 10, dy: endY)),
                    withVelocity: .slow, thenHoldForDuration: 0.3)
                if abs(item.frame.minY - before.minY) < 2 { break }
            }
        }
        let traceToggle = app.switches["Save local trace"].firstMatch
        let natural = app.switches["Natural Scrolling"].firstMatch
        func visible(_ item: XCUIElement) {
            XCTAssertTrue(item.isHittable, item.label)
            XCTAssertGreaterThanOrEqual(item.frame.minY, headerBottom, item.label)
            XCTAssertLessThanOrEqual(item.frame.maxY, app.frame.maxY - 8, item.label)
        }
        let enlarged = request.contains("ax5")
        try capture("renderer") {
            visible(renderer)
            visible(traceToggle)
            if !enlarged { visible(natural) }
        }
        if enlarged {
            // Leave space for the wrapping Trackpad Gestures heading.
            align(natural, top: headerBottom + app.frame.height / 6)
            try checkTextContrast(natural)
            let pinch = app.buttons["2-Finger Pinch"].firstMatch
            try checkTextContrast(pinch)
            try capture("trackpad-settings") {
                visible(natural)
                visible(pinch)
            }
        }
        XCTAssertEqual(natural.value as? String, "1")
        for value in ["0", "1"] {
            natural.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
            XCTAssertEqual(natural.value as? String, value)
        }
        closeSettings.tap()
        XCUIDevice.shared.orientation = .landscapeLeft
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.9))
        try capture("direct-landscape") {
            cleanHome()
            for button in [scan, paste, settings] {
                XCTAssertTrue(button.isHittable && app.frame.contains(button.frame), button.label)
            }
            XCTAssertEqual(scan.frame.midY, paste.frame.midY, accuracy: 1)
        }
        XCUIDevice.shared.orientation = .portrait
        app.terminate()
        app.launchArguments = [request, "--saved-mac"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Saved Computers"].waitForExistence(timeout: 12))
        let connect = app.buttons["Connect"]
        reveal(connect)
        XCTAssertGreaterThanOrEqual(connect.frame.height, 43.9)
        XCTAssertTrue(app.staticTexts["Study Mac"].exists)
        try capture("saved") { cleanHome() }
        reveal(paste)
        paste.tap()
        reveal(field)
        XCTAssertTrue(field.isHittable)
        closePairing.tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 4))
        let manage = app.buttons["Verify ID"].firstMatch
        reveal(manage)
        manage.tap()
        let saveName = app.buttons["Save name"]
        let remove = app.buttons["Remove device"].firstMatch
        let rename = app.buttons["Rename"]
        let name = app.textFields["mac-name"].firstMatch
        XCTAssertTrue(rename.wait(for: \.isHittable, toEqual: true, timeout: 4))
        XCTAssertTrue(remove.isHittable)
        for action in [rename, remove, app.buttons["Close verification"]] {
            XCTAssertGreaterThanOrEqual(action.frame.height, 43.9)
            XCTAssertGreaterThanOrEqual(action.frame.width, 43.9)
        }
        let rows = request.contains("ax5") ? 8 : 2
        let verificationTop = app.buttons["Close verification"].frame.maxY
        let verificationBottom = remove.frame.minY
        func fullyVisible(_ line: XCUIElement) -> Bool {
            let frame = line.frame
            return app.frame.contains(frame) && frame.minY >= verificationTop && frame.maxY <= verificationBottom
        }
        try capture("verify-id") {
            XCTAssertFalse(name.exists)
            for device in ["mac", "phone"] {
                var codes = [String]()
                for i in 0..<rows {
                    let line = app.staticTexts["verify-\(device)-\(i)"]
                    XCTAssertTrue(line.exists)
                    if device == "mac" { XCTAssertTrue(fullyVisible(line), "Mac row \(i) is obscured") }
                    codes.append(contentsOf: line.label.split(separator: " ").map(String.init))
                }
                XCTAssertEqual(codes.count, 8)
                XCTAssertTrue(codes.allSatisfy { $0.count == 4 && $0.allSatisfy(\.isHexDigit) })
            }
        }
        // Both IDs must fit at once even on the short phone. Scrolling
        // to read the comparison hint must leave the actions reachable.
        let lastRow = app.staticTexts["verify-phone-\(rows - 1)"]
        XCTAssertTrue(fullyVisible(lastRow))
        try capture("verify-phone") {
            for i in 0..<rows {
                XCTAssertTrue(fullyVisible(app.staticTexts["verify-phone-\(i)"]), "Phone row \(i) is obscured")
            }
            XCTAssertTrue(remove.isHittable && rename.isHittable)
        }
        let comparison = app.staticTexts["verification-hint"]
        XCTAssertTrue(comparison.label.contains("Study Mac"))
        if !fullyVisible(comparison) { app.swipeUp(velocity: .slow) }
        try capture("verify-hint") {
            XCTAssertTrue(fullyVisible(comparison))
            XCTAssertTrue(remove.isHittable && rename.isHittable)
        }
        remove.tap()
        let prompt = app.alerts.firstMatch
        XCTAssertTrue(prompt.waitForExistence(timeout: 4))
        prompt.buttons["Cancel"].tap()
        app.buttons["Close verification"].tap()
        XCTAssertTrue(app.staticTexts["Study Mac"].waitForExistence(timeout: 5))
        // Renaming is a separate local draft. Closing it must preserve both IDs.
        reveal(manage)
        manage.tap()
        reveal(rename)
        rename.tap()
        XCTAssertTrue(name.wait(for: \.isHittable, toEqual: true, timeout: 4))
        XCTAssertEqual(name.value as? String, "Study Mac")
        XCTAssertGreaterThanOrEqual(name.frame.height, 43.9)
        XCTAssertFalse(saveName.exists, "An unchanged computer name must have no pending save")
        try capture("verify-name")
        name.tap()
        name.typeText("2")
        let edited = try XCTUnwrap(name.value as? String)
        XCTAssertNotEqual(edited, "Study Mac")
        XCTAssertTrue(finish.wait(for: \.isHittable, toEqual: true, timeout: 4))
        finish.tap()
        reveal(saveName)
        XCTAssertGreaterThanOrEqual(saveName.frame.height, 43.9)
        app.buttons["Close verification"].tap()
        reveal(manage)
        manage.tap()
        reveal(rename)
        rename.tap()
        reveal(name)
        XCTAssertEqual(name.value as? String, "Study Mac")
        XCTAssertFalse(saveName.exists)
        name.tap()
        name.typeText("2")
        XCTAssertEqual(name.value as? String, edited)
        XCTAssertTrue(finish.wait(for: \.isHittable, toEqual: true, timeout: 4))
        finish.tap()
        reveal(saveName)
        try capture("rename")
        reveal(saveName)
        saveName.tap()
        XCTAssertTrue(app.staticTexts[edited].waitForExistence(timeout: 6))
        // Only the isolated in-memory enrollment may be removed in this run.
        reveal(manage)
        manage.tap()
        reveal(remove)
        remove.tap()
        XCTAssertTrue(prompt.waitForExistence(timeout: 4))
        prompt.buttons["Remove device"].tap()
        XCTAssertTrue(connect.waitForNonExistence(timeout: 5))
        XCTAssertTrue(scan.waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts[edited].exists)

        app.terminate()
        app.launchArguments = [request, "--computers"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Saved Computers"].waitForExistence(timeout: 12))
        XCTAssertTrue(app.staticTexts["Linux PC"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Windows PC"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Nearby Computers"].exists)
        XCTAssertEqual(app.buttons.matching(identifier: "Connect").count, 2)
        XCTAssertEqual(app.buttons.matching(identifier: "Verify ID").count, 2)
        if request.contains("ax5") {
            for label in ["Linux PC", "Windows PC"] {
                try checkTextContrast(app.staticTexts[label].firstMatch)
            }
        }
        try capture("saved-computers")
        if request.contains("ax5") {
            let action = app.buttons["Nearby Computers"].firstMatch
            reveal(action)
            if action.frame.maxY > app.frame.maxY - 8 { app.swipeUp(velocity: .slow) }
            XCTAssertTrue(action.isHittable && app.frame.contains(action.frame))
            XCTAssertGreaterThanOrEqual(action.frame.height, 43.9)
            picture("search-action")
            try checkTextContrast(action)
            for button in [scan, paste] {
                XCTAssertTrue(app.frame.contains(button.frame) && button.isHittable)
                try checkTextContrast(button)
            }
            // The whole-page audit scrolls to the header while sampling
            // offscreen labels. Measure the visible footer first, then
            // return to a stable top position for a second full audit.
            app.swipeDown(velocity: .slow)
            try capture("saved-return") {
                let title = app.staticTexts["Saved Computers"].firstMatch
                XCTAssertTrue(title.isHittable && title.frame.minY >= settings.frame.maxY)
            }
        }
        reveal(settings)
        settings.tap()
        let nearby = app.staticTexts.matching(NSPredicate(format: "label ==[c] 'Nearby Computers'")).firstMatch
        reveal(nearby)
        XCTAssertTrue(nearby.isHittable)
        try capture("nearby-computers", check: false)
        closeSettings.tap()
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
            if tutorial.wait(for: \.isHittable, toEqual: true, timeout: 4) { tutorial.tap() }
            capture(title + " keyboard")
            let key = app.buttons["Dismiss keyboard"].firstMatch
            XCTAssertTrue(key.wait(for: \.isHittable, toEqual: true, timeout: 4), app.debugDescription)
            XCTAssertLessThanOrEqual(key.frame.maxY, keyboard.frame.minY + 2)
            let draft = app.textViews["Text for the computer"].firstMatch
            if draft.exists {
                XCTAssertLessThanOrEqual(draft.frame.maxY, key.frame.minY + 1)
                XCTAssertGreaterThanOrEqual(draft.frame.minY, app.frame.minY)
                XCTAssertGreaterThanOrEqual(draft.frame.height, 43.9)
                let toggle = app.buttons["Collapse draft"].firstMatch
                let resize = toggle.exists ? toggle : app.buttons["Expand draft"].firstMatch
                for field in [resize, draft, app.buttons["Send"].firstMatch] {
                    XCTAssertTrue(field.isHittable, field.label)
                    for name in ["Pause control", "Disconnect", "Show Telemetry HUD"] {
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
        checkMode("Fit")
        measure("portrait fit", portrait)
        tap("Viewport mode")
        checkMode("Actual, one to one")
        measure("portrait actual", portrait)
        tap("Viewport mode")
        tap("Viewport mode")
        tap("More controls")
        tap("Zoom in")
        tap("Zoom in")
        measure("portrait 3x", portrait)
        tap("Control")
        measure("portrait 3x paused", portrait)
        tap("View Only")
        measure("portrait 3x resumed", portrait)
        tap("Fewer controls")
        tap("Viewport mode")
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
        XCTAssertTrue(app.buttons["Pointer mode"].firstMatch.isHittable)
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
        let chips = ["Copy", "Paste", "Undo"].map { app.buttons[$0].firstMatch.frame }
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
        tap("^C")
        tap("Type / Dictate")
        let editor = app.textViews["Text for the computer"].firstMatch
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
        tap("Control")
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
        tap("Type / Dictate")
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
        checkMode("Actual, one to one")
        measure("landscape actual", landscape)
        tap("Viewport mode")
        checkMode("Readable")
        measure("landscape readable", landscape)
        tap("Control")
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

    @MainActor func testNegotiatedTrackpad() throws {
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = launchTablet("--trackpad", "--retina")
        tabletTap("Grant mock input", in: app)
        let canvas = app.staticTexts["Drawable audit"]
        XCTAssertTrue(canvas.waitForExistence(timeout: 10))
        let drawable = try XCTUnwrap(canvas.value as? String)
        XCTAssertTrue(drawable.hasPrefix("Retina "))
        let pointer = app.descendants(matching: .any).matching(identifier: "Remote pointer").firstMatch
        XCTAssertTrue(pointer.waitForExistence(timeout: 5))
        pointer.twoFingerTap()
        pointer.pinch(withScale: 1.7, velocity: 1.5)
        picture("Remote pinch")
        let audit = app.staticTexts["Trackpad audit"]
        let result = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "right true zoom true held 0"),
                                               object: audit)
        XCTAssertEqual(XCTWaiter.wait(for: [result], timeout: 4), .completed, String(describing: audit.value))
        XCTAssertEqual(canvas.value as? String, drawable)
        tabletTap("More controls", in: app)
        tabletTap("Gestures", in: app)
        XCTAssertTrue(app.staticTexts["Trackpad Gestures"].waitForExistence(timeout: 5))
        picture("Mac guide")
        func revealSetting(_ item: XCUIElement) -> XCUIElement {
            for _ in 0..<12 {
                if item.exists && item.isHittable { break }
                app.swipeUp(velocity: .slow)
            }
            XCTAssertTrue(item.isHittable, item.label)
            return item
        }
        func menu(_ name: String) -> XCUIElement {
            let item = revealSetting(app.buttons[name].firstMatch)
            XCTAssertGreaterThanOrEqual(item.frame.height, 43.9, name)
            return item
        }
        let zoom = menu("2-Finger Pinch")
        XCTAssertEqual(zoom.value as? String, "Zoom Remote App")
        picture("Gesture preferences")
        zoom.tap()
        let local = UIDevice.current.userInterfaceIdiom == .pad ? "Zoom iPad Screen" : "Zoom Phone Screen"
        let option = app.buttons[local].firstMatch
        XCTAssertTrue(option.wait(for: \.isHittable, toEqual: true, timeout: 4))
        option.tap()
        XCTAssertEqual(zoom.value as? String, local)
        let tap = menu("3-Finger Tap")
        XCTAssertEqual(tap.value as? String, "Middle Click")
        tap.tap()
        let search = app.buttons["Search"].firstMatch
        XCTAssertTrue(search.wait(for: \.isHittable, toEqual: true, timeout: 4))
        search.tap()
        XCTAssertEqual(tap.value as? String, "Search")
        XCTAssertEqual(menu("3-Finger Swipe Left/Right").value as? String, "Automatic · Switch Spaces")
        let speed = revealSetting(app.sliders["Trackpad Speed"].firstMatch)
        let initial = try XCTUnwrap(speed.value as? String)
        speed.adjust(toNormalizedSliderPosition: 0.8)
        let changed = try XCTUnwrap(speed.value as? String)
        XCTAssertNotEqual(changed, initial)
        picture("Trackpad speed")
        tabletTap("Close gestures", in: app)
        XCTAssertEqual(canvas.value as? String, drawable)
        app.terminate()
        app.launchArguments.append("--windows")
        app.launch()
        tabletTap("Grant mock input", in: app)
        tabletTap("More controls", in: app)
        tabletTap("Gestures", in: app)
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "Windows PC").firstMatch.waitForExistence(timeout: 4))
        picture("Windows guide")
        XCTAssertEqual(menu("2-Finger Pinch").value as? String, local)
        XCTAssertEqual(menu("3-Finger Tap").value as? String, "Search")
        XCTAssertEqual(menu("3-Finger Swipe Left/Right").value as? String, "Automatic · Switch Windows")
        XCTAssertEqual(revealSetting(app.sliders["Trackpad Speed"].firstMatch).value as? String, changed)
        tabletTap("Close gestures", in: app)
        tabletTap("Keyboard", in: app)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 6))
        let tutorial = app.buttons["Continue"].firstMatch
        if tutorial.wait(for: \.isHittable, toEqual: true, timeout: 3) { tutorial.tap() }
        for name in ["Win", "Alt", "Ctrl", "Snap Left", "Snap Right", "Task View", "Copy", "Paste", "Undo"] {
            XCTAssertTrue(app.buttons[name].firstMatch.waitForExistence(timeout: 5), name)
        }
        XCTAssertTrue(app.buttons["Dismiss keyboard"].firstMatch.wait(for: \.isHittable, toEqual: true, timeout: 5))
        picture("Windows keyboard")
        tabletTap("Dismiss keyboard", in: app)
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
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
            for name in ["Control", "Disconnect", "Switch display", "Pointer mode", "Zoom in", "Video quality"] {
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
        XCTAssertTrue(app.buttons["Pointer mode"].exists && !app.buttons["Pointer mode"].isEnabled)
        let locked = app.buttons["View Only (Approve on Host)"]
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
        item("More controls").tap()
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
            let pause = app.buttons["Control"]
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
            XCTAssertTrue(app.buttons["Pointer mode"].exists && !app.buttons["Pointer mode"].isEnabled)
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
        XCTAssertTrue(item("Control").isHittable)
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
        tap("More controls")
        for action in ["Audio", "Clipboard", "Report"] {
            if action == "Report" { tap("Stats") }
            target(action)
            tap(action)
            try audit(action)
            target("session-end")
            target("Done")
            tap("Done")
        }
        tap("Hide Telemetry HUD")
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
        tap("More controls")
        tap("Audio")
        let mute = app.switches["Mute audio"].firstMatch
        XCTAssertTrue(mute.waitForExistence(timeout: 5))
        let volume = app.sliders["Volume"]
        XCTAssertTrue(volume.isHittable)
        let output = app.descendants(matching: .any).matching(identifier: "audio-output").firstMatch
        XCTAssertTrue(output.waitForExistence(timeout: 4))
        XCTAssertEqual(output.value as? String, "Speaker")
        XCTAssertEqual(volume.normalizedSliderPosition, 1, accuracy: 0.02)
        XCTAssertEqual(mute.value as? String, "0")
        volume.adjust(toNormalizedSliderPosition: 0.4)
        XCTAssertEqual(volume.normalizedSliderPosition, 0.4, accuracy: 0.08)
        mute.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertEqual(mute.value as? String, "1")
        XCTAssertFalse(app.switches["Sync clipboard text"].firstMatch.exists)
        XCTAssertFalse(app.staticTexts["Audio QUIC connected"].exists)
        XCTAssertTrue(buttons["session-end"].isHittable)
        tap("Done")
        tap("Clipboard")
        XCTAssertFalse(mute.exists)
        let clipboard = app.switches["Sync clipboard text"].firstMatch
        XCTAssertEqual(clipboard.value as? String, "0")
        clipboard.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertTrue(app.staticTexts["Waiting for the other device"].waitForExistence(timeout: 4))
        XCTAssertFalse(buttons["Send Clipboard"].exists)
        XCTAssertTrue(buttons["session-end"].isHittable)
        tap("Done")
        tap("Stats")
        XCTAssertTrue(app.staticTexts["HW · WAN · 98.0 ms RTT"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.staticTexts["WAN / Overlay · RTT 98.0 ms"].exists)
        tap("Report")
        for line in [
            "WAN / Overlay · RTT 98.0 ms", "High RTT / Possible Relay", "Target 2800 kb/s",
            "Queue 14.0 ms · Jitter 8.4 ms", "Dropped for freshness 52",
            "Audio QUIC connected", "Non-silent capture 410 frames", "Opus 1 sent · 1 received",
            "PCM 480 decoded · 480 rendered", "Non-silent output 399 frames",
            "Engine running · Speaker 48000 Hz · Muted",
        ] {
            XCTAssertTrue(app.staticTexts[line].firstMatch.waitForExistence(timeout: 3), line)
        }
        XCTAssertEqual(app.staticTexts.matching(identifier: "WAN / Overlay · RTT 98.0 ms").count, 1)
        XCTAssertTrue(buttons["session-end"].isHittable)
        tap("Done")
        tap("Hide Telemetry HUD")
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
        tap("Audio")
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
        if tutorial.wait(for: \.isHittable, toEqual: true, timeout: 4) { tutorial.tap() }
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
        tap("Type / Dictate")
        let editor = app.textViews["Text for the computer"].firstMatch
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
        tap("Pause control")
        XCTAssertTrue(app.buttons["View Only"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        tap("View Only")
        XCTAssertTrue(snapshot("Resume").hasSuffix("focus=pad"))
        tap("Disconnect")
        XCTAssertTrue(app.staticTexts["Verified keyboard cleanup"].waitForExistence(timeout: 5))
    }
}

extension CompanionControls {
    @MainActor func testDockProximity() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let request = ProcessInfo.processInfo.environment["NEARVIEW_REQUEST"] ?? "mock"
        app.launchArguments = ["--precision", "--retina", "--dock", request]
        if request.hasSuffix("-reduce") {
            print("Nearview motion check ready")
            fflush(stdout)
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 3))
        }
        app.launch()
        defer { XCUIDevice.shared.orientation = .portrait }
        let probe = app.staticTexts["Drawable audit"]
        func measure(_ title: String, matches: String? = nil) -> String {
            let value = probe.value as? String ?? "missing"
            print("Drawable", title, value)
            let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            image.name = title
            image.lifetime = .keepAlways
            add(image)
            XCTAssertTrue(value.hasPrefix("Retina "), value)
            if let matches { XCTAssertEqual(value, matches) }
            return value
        }
        func tap(_ name: String) {
            let element = app.buttons[name].firstMatch
            XCTAssertTrue(element.wait(for: \.isHittable, toEqual: true, timeout: 6), name)
            XCTAssertGreaterThanOrEqual(element.frame.width, 43.9, name)
            XCTAssertGreaterThanOrEqual(element.frame.height, 43.9, name)
            element.tap()
        }
        let wait = app.buttons["Grant mock input"]
        XCTAssertTrue(wait.waitForExistence(timeout: 20))
        let portrait = measure("View")
        let key = app.buttons["Keyboard"].firstMatch
        XCTAssertTrue(key.exists && !key.isEnabled)
        tap("Grant mock input")
        let primary = ["Control", "Pointer mode", "Keyboard", "Viewport mode", "Rotate", "More controls"]
        var bounds = [CGRect]()
        for label in primary {
            let action = app.buttons[label].firstMatch
            XCTAssertTrue(action.isHittable && app.frame.contains(action.frame), label)
            XCTAssertGreaterThanOrEqual(action.frame.width, 43.9, label)
            XCTAssertGreaterThanOrEqual(action.frame.height, 43.9, label)
            XCTAssertFalse(bounds.contains(where: { $0.insetBy(dx: 1, dy: 1).intersects(action.frame) }), label)
            bounds.append(action.frame)
        }
        _ = measure("Control", matches: portrait)
        app.buttons["Remote pointer"].tap(withNumberOfTaps: 1, numberOfTouches: 3)
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 6))
        let tutorial = app.buttons["Continue"].firstMatch
        if tutorial.wait(for: \.isHittable, toEqual: true, timeout: 4) { tutorial.tap() }
        XCTAssertTrue(key.wait(for: \.isHittable, toEqual: true, timeout: 4))
        XCTAssertLessThanOrEqual(key.frame.maxY, app.buttons["Dismiss keyboard"].firstMatch.frame.minY)
        _ = measure("Keyboard shortcut", matches: portrait)
        tap("Command")
        tap("Keyboard")
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
        tap("Rotate")
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.5))
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
        let landscape = measure("Trackpad")
        XCTAssertNotEqual(portrait, landscape)
        let target = key.frame
        let cursor = app.buttons["Position cursor"]
        func move(_ dim: Bool) {
            tap("Position cursor")
            let value = dim ? "Dimmed" : "Visible"
            let state = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: cursor)
            XCTAssertEqual(XCTWaiter.wait(for: [state], timeout: 4), .completed)
        }
        move(true)
        _ = measure("Dimmed", matches: landscape)
        let origin = app.coordinate(withNormalizedOffset: .zero)
        origin.withOffset(CGVector(dx: target.midX - app.frame.minX, dy: target.midY - app.frame.minY)).tap()
        XCTAssertFalse(keyboard.exists)
        tap("Restore toolbar")
        XCTAssertTrue(key.wait(for: \.isHittable, toEqual: true, timeout: 4))
        _ = measure("Edge restore", matches: landscape)
        move(false)
        move(true)
        move(false)
        XCTAssertTrue(key.isHittable)
        _ = measure("Pointer exit", matches: landscape)
        tap("Disconnect")
        XCTAssertTrue(app.staticTexts["Verified dock"].waitForExistence(timeout: 5), app.debugDescription)
    }

    /// Exercise the system keyboard on every presentation. XCTest waits for
    /// quiescence between taps, so the immediate reversals have a separate probe.
    @MainActor func testKeyboardCycles() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let request = ProcessInfo.processInfo.environment["NEARVIEW_REQUEST"] ?? "mock"
        app.launchArguments = ["--retina", "--keyboard-cycles", request]
        if request.hasSuffix("-reduce") {
            print("Nearview motion check ready")
            fflush(stdout)
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 3))
        }
        app.launch()
        func tap(_ label: String) {
            let button = app.buttons[label].firstMatch
            XCTAssertTrue(button.wait(for: \.isHittable, toEqual: true, timeout: 8), label)
            button.tap()
        }
        tap("Grant mock input")
        let drawable = app.staticTexts["Drawable audit"].firstMatch
        let portrait = try XCTUnwrap(drawable.value as? String)
        XCTAssertTrue(portrait.hasPrefix("Retina "), portrait)
        let keyboard = app.keyboards.firstMatch
        let command = app.buttons["Command"].firstMatch
        let c = app.keyboards.keys["c"].firstMatch
        for cycle in 1...10 {
            if cycle.isMultiple(of: 2) {
                app.buttons["Remote pointer"].tap(withNumberOfTaps: 1, numberOfTouches: 3)
            } else {
                tap("Keyboard")
            }
            XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
            if cycle == 1 {
                let tutorial = app.buttons["Continue"].firstMatch
                if tutorial.wait(for: \.isHittable, toEqual: true, timeout: 4) { tutorial.tap() }
            }
            XCTAssertTrue(c.wait(for: \.isHittable, toEqual: true, timeout: 5))
            XCTAssertEqual(command.value as? String, "Released")
            c.tap()
            command.doubleTap()
            XCTAssertEqual(command.value as? String, "Locked")
            XCTAssertEqual(drawable.value as? String, portrait)
            tap(cycle.isMultiple(of: 2) ? "Keyboard" : "Dismiss keyboard")
            XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
            XCTAssertEqual(drawable.value as? String, portrait)
            print("Keyboard cycle", cycle, portrait)
        }
        tap("Disconnect")
        XCTAssertTrue(app.staticTexts["Verified keyboard cycles"].waitForExistence(timeout: 5), app.debugDescription)
    }

    @MainActor func testRapidKeyboard() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let request = ProcessInfo.processInfo.environment["NEARVIEW_REQUEST"] ?? "mock"
        app.launchArguments = ["--precision", "--retina", "--rapid", request]
        if request.hasSuffix("-reduce") {
            print("Nearview motion check ready")
            fflush(stdout)
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 3))
        }
        app.launch()
        func tap(_ label: String) {
            let b = app.buttons[label].firstMatch
            XCTAssertTrue(b.wait(for: \.isHittable, toEqual: true, timeout: 12), label)
            b.tap()
        }
        func key() {
            let c = app.keyboards.keys["c"].firstMatch
            XCTAssertTrue(c.wait(for: \.isHittable, toEqual: true, timeout: 8))
            c.tap()
        }
        tap("Grant mock input")
        let probe = app.staticTexts["Rapid keyboard audit"].firstMatch
        XCTAssertTrue(probe.waitForExistence(timeout: 8))
        tap("Keyboard")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 6))
        let tutorial = app.buttons["Continue"].firstMatch
        if tutorial.wait(for: \.isHittable, toEqual: true, timeout: 4) { tutorial.tap() }
        key()
        tap("Dismiss keyboard")
        let deadline = Date(timeIntervalSinceNow: 40)
        while (probe.value as? String ?? "pending").hasPrefix("pending") && Date() < deadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.4))
        }
        let report = probe.value as? String ?? "missing"
        print("Rapid keyboard audit", report)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "Rapid keyboard"
        shot.lifetime = .keepAlways
        add(shot)
        XCTAssertTrue(report.hasPrefix("pass cycles=20 "), report)
        tap("Keyboard")
        key()
        tap("Dismiss keyboard")
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        if !app.buttons["Disconnect"].firstMatch.isHittable { tap("More controls") }
        tap("Disconnect")
        XCTAssertTrue(app.staticTexts["Verified rapid cleanup"].waitForExistence(timeout: 5))
    }
}
#endif
