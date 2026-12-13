@main @MainActor enum AutomationScreenshotTests {
    static func frame(width: Int, height: Int) -> CGImage {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
        )!
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 1, y: 0, width: 1, height: height))
        return context.makeImage()!
    }

    static func jpegData(for image: CGImage) -> Data {
        NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.5])!
    }

    static func pixels(_ image: CGImage) -> Data {
        let context = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
        )!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Data(bytes: context.data!, count: image.width * image.height * 4)
    }

    static func decodeImage(_ data: Data) -> (image: CGImage, type: String) {
        let source = CGImageSourceCreateWithData(data as CFData, nil)!
        let type = CGImageSourceGetType(source)! as String
        return (CGImageSourceCreateImageAtIndex(source, 0, nil)!, type)
    }

    static func decodeFile(_ path: String) -> (image: CGImage, type: String) {
        let data = try! Data(contentsOf: URL(fileURLWithPath: path))
        return decodeImage(data)
    }

    static func decodePreview(_ reply: [String: Any]) -> (width: Int, height: Int, type: String) {
        let encoded = reply["image"] as! String
        let decoded = decodeImage(Data(base64Encoded: encoded)!)
        return (decoded.image.width, decoded.image.height, decoded.type)
    }

    static func verifyCoordinateContract(
        reply: [String: Any],
        expectedWidth: Int,
        expectedHeight: Int,
        expectedDisplayID: Int?,
        expectedPointScale: Int?,
        savedPath: String?,
        expectedFileType: String?,
    ) {
        precondition(reply["ok"] as? Bool == true)
        let result = reply["result"] as! [String: Any]
        let screen = result["screen"] as! [String: Any]
        let width = screen["width"] as! Int
        let height = screen["height"] as! Int
        let scale = screen["scale"] as! Int
        precondition(width == expectedWidth && height == expectedHeight)
        precondition(scale == FixtureServer.compactScale)
        precondition(screen["display_id"] as? Int == expectedDisplayID)
        precondition(screen["point_scale"] as? Int == expectedPointScale)

        let preview = decodePreview(reply)
        precondition(preview.type == "public.jpeg")
        precondition(preview.width == width / scale && preview.height == height / scale)

        if let savedPath {
            precondition(reply["path"] as? String == savedPath)
            let saved = decodeFile(savedPath)
            precondition(saved.image.width == width && saved.image.height == height)
            if let expectedFileType {
                precondition(saved.type == expectedFileType)
            }
        } else {
            precondition(reply["path"] == nil)
        }
    }

    static func makeMetrics(
        displayID: Int,
        pointScale: Int,
        panelWidth: Int,
        panelHeight: Int,
        displayedWidth: Int,
        displayedHeight: Int,
    ) -> [String: Any] {
        let reference: [String: Any] = [
            "x": 0, "y": 0,
            "width": panelWidth / pointScale, "height": panelHeight / pointScale,
        ]
        let bounds: [String: Any] = [
            "x": 0, "y": 0,
            "width": displayedWidth / pointScale, "height": displayedHeight / pointScale,
        ]
        return [
            "available": true,
            "source": "frontboard_default_main",
            "display_id": displayID,
            "point_scale": pointScale,
            "bounds": bounds,
            "reference_bounds": reference,
        ]
    }

    static func makeActiveMode(
        displayID: Int,
        pointScale: Int,
        panelWidth: Int,
        panelHeight: Int,
        orientation: String = "rot0",
    ) -> [String: Any] {
        [
            "displayId": displayID,
            "displayType": 0,
            "pointScale": pointScale,
            "isExternal": false,
            "isCloning": false,
            "isCloned": false,
            "currentOrientation": orientation,
            "bounds": "NSRect: {{0, 0}, {\(panelWidth), \(panelHeight)}}",
            "current_mode": ["width": panelWidth, "height": panelHeight],
        ]
    }

    static func main() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }

        let original = frame(width: 1290, height: 2796)
        let server = FixtureServer(frame: original, directory: dir)
        let control = server.control!

        func response(_ request: [String: Any]) async -> [String: Any] {
            let data = await server.handle(request)
            precondition(data.last == 0x0A)
            return try! JSONSerialization.jsonObject(with: data) as! [String: Any]
        }

        let dormant: [String: Any] = ["displayId": 9, "displayType": 2, "bounds": "CGRect: {{0, 0}, {0, 0}}"]
        func inventory(_ displays: [[String: Any]]) -> [String: Any] { ["available": true, "displays": displays] }

        let metrics = makeMetrics(
            displayID: 23, pointScale: 3,
            panelWidth: 1290, panelHeight: 2796,
            displayedWidth: 1290, displayedHeight: 2796,
        )
        let active = makeActiveMode(displayID: 23, pointScale: 3, panelWidth: 1290, panelHeight: 2796)
        let modes = inventory([dormant, active])
        control.metrics = metrics
        control.modes = modes

        // 1. Default screenshot preserves JPEG save to default path + returns result.screen.
        let defaultReply = await response(["t": "screenshot"])
        verifyCoordinateContract(
            reply: defaultReply,
            expectedWidth: 1290, expectedHeight: 2796,
            expectedDisplayID: 23, expectedPointScale: 3,
            savedPath: dir.appendingPathComponent("default.jpg").path,
            expectedFileType: "public.jpeg",
        )
        precondition((defaultReply["result"] as! [String: Any])["lossless"] == nil)

        // 2. save:false skips writing to disk while returning preview and result.screen.
        let skippedPath = dir.appendingPathComponent("skipped.png").path
        let noSaveReply = await response(["t": "screenshot", "save": false, "path": skippedPath])
        verifyCoordinateContract(
            reply: noSaveReply,
            expectedWidth: 1290, expectedHeight: 2796,
            expectedDisplayID: 23, expectedPointScale: 3,
            savedPath: nil, expectedFileType: nil,
        )
        precondition(!FileManager.default.fileExists(atPath: skippedPath))

        // 3. Lossless PNG via explicit .png path preserves exact framebuffer pixels.
        let pngURL = dir.appendingPathComponent("lossless.png")
        let pngRequest: [String: Any] = ["t": "screenshot", "path": pngURL.path]
        let losslessReply = await response(pngRequest)
        verifyCoordinateContract(
            reply: losslessReply,
            expectedWidth: 1290, expectedHeight: 2796,
            expectedDisplayID: 23, expectedPointScale: 3,
            savedPath: pngURL.path, expectedFileType: "public.png",
        )
        precondition((losslessReply["result"] as! [String: Any])["lossless"] as? Bool == true)
        precondition(pixels(decodeFile(pngURL.path).image) == pixels(original))

        // 4. Lossless PNG via format:"png" without path saves default.png.
        let formatPNGReply = await response(["t": "screenshot", "format": "png"])
        let defaultPNG = dir.appendingPathComponent("default.png").path
        verifyCoordinateContract(
            reply: formatPNGReply,
            expectedWidth: 1290, expectedHeight: 2796,
            expectedDisplayID: 23, expectedPointScale: 3,
            savedPath: defaultPNG, expectedFileType: "public.png",
        )
        precondition((formatPNGReply["result"] as! [String: Any])["lossless"] as? Bool == true)
        precondition(pixels(decodeFile(defaultPNG).image) == pixels(original))

        // 5. Landscape (90° and 270°) JPEG & PNG fallback report upright landscape geometry and bound display_id.
        let panelSize = CGSize(width: original.width, height: original.height)
        let landscapeImage = frame(width: 2796, height: 1290)
        let landscapeJPEG = jpegData(for: landscapeImage)
        let landscapeMetrics = makeMetrics(
            displayID: 23, pointScale: 3,
            panelWidth: 1290, panelHeight: 2796,
            displayedWidth: 2796, displayedHeight: 1290,
        )
        for (orientation, caOrientation) in [
            (VPhoneDisplayOrientation.landscapeLeft, "rot90"),
            (VPhoneDisplayOrientation.landscapeRight, "rot270"),
        ] {
            control.orientation = orientation
            control.jpegData = landscapeJPEG
            control.metrics = landscapeMetrics
            control.modes = inventory([dormant, makeActiveMode(
                displayID: 23, pointScale: 3, panelWidth: 1290, panelHeight: 2796, orientation: caOrientation,
            )])

            let landscapeNoSave = await response(["t": "screenshot", "save": false])
            verifyCoordinateContract(
                reply: landscapeNoSave,
                expectedWidth: 2796, expectedHeight: 1290,
                expectedDisplayID: 23, expectedPointScale: 3,
                savedPath: nil, expectedFileType: nil,
            )

            let landscapePNG = dir.appendingPathComponent("landscape-\(orientation.rawValue).png").path
            let landscapePNGReply = await response(["t": "screenshot", "path": landscapePNG])
            verifyCoordinateContract(
                reply: landscapePNGReply,
                expectedWidth: 2796, expectedHeight: 1290,
                expectedDisplayID: 23, expectedPointScale: 3,
                savedPath: landscapePNG, expectedFileType: "public.png",
            )
            // Landscape cannot use raw portrait VZ display capture, so lossless is omitted.
            precondition((landscapePNGReply["result"] as! [String: Any])["lossless"] == nil)
        }

        // Restore portrait 3x state.
        control.orientation = .portrait
        control.jpegData = jpegData(for: original)
        control.metrics = metrics
        control.modes = modes

        // 6. Distinct guest point_scale (2x SE 3: 750x1334) vs host preview compactScale (3):
        //    preview must be 250x444 (width/3, height/3), never conflated with point_scale=2.
        let se3Image = frame(width: 750, height: 1334)
        let se3Server = FixtureServer(frame: se3Image, directory: dir)
        se3Server.control!.metrics = makeMetrics(
            displayID: 1, pointScale: 2,
            panelWidth: 750, panelHeight: 1334,
            displayedWidth: 750, displayedHeight: 1334,
        )
        se3Server.control!.modes = inventory([makeActiveMode(
            displayID: 1, pointScale: 2, panelWidth: 750, panelHeight: 1334,
        )])
        let se3PNG = dir.appendingPathComponent("se3.png").path
        let se3Data = await se3Server.handle(["t": "screenshot", "path": se3PNG])
        let se3Reply = try JSONSerialization.jsonObject(with: se3Data) as! [String: Any]
        verifyCoordinateContract(
            reply: se3Reply,
            expectedWidth: 750, expectedHeight: 1334,
            expectedDisplayID: 1, expectedPointScale: 2,
            savedPath: se3PNG, expectedFileType: "public.png",
        )
        let se3Screen = (se3Reply["result"] as! [String: Any])["screen"] as! [String: Any]
        precondition(se3Screen["scale"] as! Int == 3)
        precondition(se3Screen["point_scale"] as! Int == 2)
        // Guest point space is 375x667, distinct from compact preview 250x444.
        precondition(750 / (se3Screen["point_scale"] as! Int) == 375)
        precondition(1334 / (se3Screen["point_scale"] as! Int) == 667)

        // 7. Unbound display metadata: screenshot still succeeds with width/height/scale,
        //    and omits display_id and point_scale.
        func requireUnboundPNG() async {
            let reply = await response(pngRequest)
            verifyCoordinateContract(
                reply: reply,
                expectedWidth: 1290, expectedHeight: 2796,
                expectedDisplayID: nil, expectedPointScale: nil,
                savedPath: pngURL.path, expectedFileType: "public.png",
            )
            precondition((reply["result"] as! [String: Any])["lossless"] as? Bool == true)
        }

        for change: [String: Any] in [
            ["display_id": 7], ["display_id": true], ["display_id": NSNull()],
            ["point_scale": 2], ["source": "unknown"], ["reference_bounds": ["width": 430]],
        ] {
            control.metrics = metrics.merging(change) { _, new in new }
            await requireUnboundPNG()
        }
        control.metrics = metrics

        for rows in [
            [dormant, active, active],
            [active, active.merging(["displayId": 7]) { _, n in n }],
            [active, dormant.merging(["displayType": 0]) { _, n in n }],
            [active, dormant.merging(["bounds": "unreadable"]) { _, n in n }],
            [active, dormant.merging(["bounds": "{{0, 0}, {0, 0}} trailing"]) { _, n in n }],
            [active.merging(["displayType": 3]) { _, n in n }],
            [active.merging(["displayType": 0.5]) { _, n in n }],
            [active.merging(["isExternal": true]) { _, n in n }],
            [active.merging(["isCloned": "unknown"]) { _, n in n }],
            [active.filter { $0.key != "isCloning" }],
            [active.merging(["current_mode": ["width": 430, "height": 932]]) { _, n in n }],
            [active.merging(["currentOrientation": "rot180"]) { _, n in n }],
            [active.merging(["currentOrientation": "rot90"]) { _, n in n }],
            [active.merging(["bounds": "{{0, 0}, {430, 932}}"]) { _, n in n }],
            Array(repeating: dormant, count: 15) + [active],
        ] {
            control.modes = inventory(rows)
            await requireUnboundPNG()
        }
        control.modes = modes

        let display = server.screenshotDisplay!
        let other = FixtureDisplay(original)
        for inventory in [[other, display], [other]] {
            server.graphicsDisplays = inventory
            display.onCapture = { preconditionFailure("ambiguous host display was captured") }
            var usedGuest = false
            control.onScreenshotJPEG = { usedGuest = true }
            let fallback = await response(pngRequest)
            precondition(usedGuest && fallback["ok"] as? Bool == true)
            precondition((fallback["result"] as! [String: Any])["lossless"] == nil)
            precondition(decodeFile(pngURL.path).type == "public.png")
        }
        display.onCapture = nil
        control.onScreenshotJPEG = nil
        server.graphicsDisplays = [display]

        // 8. Mid-capture display or orientation changes MUST fail closed on both PNG and JPEG paths.
        func requireRejected(_ request: [String: Any]) async {
            let reply = await response(request)
            precondition(reply["ok"] as? Bool == false)
            precondition((reply["error"] as? String)?.contains("geometry") == true)
        }

        // 8a. PNG path: host display list changes mid-capture.
        display.onCapture = { server.graphicsDisplays = [display, other] }
        await requireRejected(pngRequest)
        server.graphicsDisplays = [display]

        // Display inventory must remain unique even without guest metadata.
        control.metrics = [:]
        await requireRejected(pngRequest)
        control.metrics = metrics
        server.graphicsDisplays = [display]

        // 8b. PNG path: host display switches mid-capture.
        display.onCapture = {
            server.graphicsDisplays = [other]
            server.screenshotDisplay = other
        }
        await requireRejected(pngRequest)
        server.graphicsDisplays = [display]
        server.screenshotDisplay = display

        // 8c. PNG path: orientation rotates mid-capture.
        display.onCapture = {
            control.orientation = .landscapeLeft
        }
        await requireRejected(pngRequest)
        control.orientation = .portrait

        // 8d. PNG path: guest display_id changes mid-capture.
        display.onCapture = {
            control.metrics["display_id"] = 7
            control.modes = inventory([active.merging(["displayId": 7]) { _, n in n }])
        }
        await requireRejected(pngRequest)
        control.metrics = metrics
        control.modes = modes

        // 8e. PNG path: guest uniqueId changes mid-capture.
        display.onCapture = {
            control.modes = inventory([active.merging(["uniqueId": "replaced-panel"]) { _, n in n }])
        }
        await requireRejected(pngRequest)
        control.modes = modes
        display.onCapture = nil

        // 8f. JPEG path: orientation rotates mid-capture.
        control.onScreenshotJPEG = {
            control.orientation = .landscapeLeft
        }
        await requireRejected(["t": "screenshot", "save": false])
        control.orientation = .portrait

        // 8g. JPEG path: guest display_id changes mid-capture.
        control.onScreenshotJPEG = {
            control.metrics["display_id"] = 7
            control.modes = inventory([active.merging(["displayId": 7]) { _, n in n }])
        }
        await requireRejected(["t": "screenshot", "save": false])
        control.metrics = metrics
        control.modes = modes

        // 8h. JPEG path: guest currentOrientation changes mid-capture.
        control.onScreenshotJPEG = {
            control.modes = inventory([dormant, active.merging(["currentOrientation": "rot90"]) { _, n in n }])
        }
        await requireRejected(["t": "screenshot", "save": false])
        control.modes = modes

        // 8i. JPEG path: guest returns frame whose pixel dimensions disagree with verified viewport.
        control.onScreenshotJPEG = nil
        control.jpegData = landscapeJPEG
        await requireRejected(["t": "screenshot", "save": false])
        control.jpegData = jpegData(for: original)

        let transitions: [(FixtureDisplay?, FixtureDisplay?)] = [(display, other), (display, nil), (nil, display)]
        for (before, after) in transitions {
            server.screenshotDisplay = before
            control.onScreenshotJPEG = { server.screenshotDisplay = after }
            await requireRejected(["t": "screenshot", "save": false])
        }
        server.screenshotDisplay = display
        control.onScreenshotJPEG = nil

        // 9. Cropped active viewport reports cropped geometry and omits display_id.
        let croppedSize = CGSize(width: 900, height: 1800)
        let view = FixtureView()
        server.windowedView = view
        view.activePanelPixels = croppedSize
        let croppedReply = await response(["t": "screenshot", "save": false])
        verifyCoordinateContract(
            reply: croppedReply,
            expectedWidth: 900, expectedHeight: 1800,
            expectedDisplayID: nil, expectedPointScale: nil,
            savedPath: nil, expectedFileType: nil,
        )

        let extensionless = dir.appendingPathComponent("cropped").path
        let croppedPNG = await response(["t": "screenshot", "format": "png", "path": extensionless])
        verifyCoordinateContract(
            reply: croppedPNG,
            expectedWidth: 900, expectedHeight: 1800,
            expectedDisplayID: nil, expectedPointScale: nil,
            savedPath: extensionless, expectedFileType: "public.png",
        )
        precondition((croppedPNG["result"] as! [String: Any])["lossless"] == nil)
        control.onScreenshotJPEG = { view.activePanelPixels = panelSize }
        await requireRejected(["t": "screenshot", "save": false])
        control.onScreenshotJPEG = nil
        display.onCapture = { view.activePanelPixels = croppedSize }
        await requireRejected(pngRequest)
        display.onCapture = nil

        // Tap and swipe use cropped screenshot pixels. The view receives
        // their fixed-panel positions and the full panel size for HID scaling.
        view.activePanelPixels = croppedSize
        control.jpegData = landscapeJPEG
        for (orientation, start, end) in [
            (VPhoneDisplayOrientation.landscapeLeft, CGPoint(x: 200, y: 1700), CGPoint(x: 600, y: 400)),
            (VPhoneDisplayOrientation.landscapeRight, CGPoint(x: 700, y: 100), CGPoint(x: 300, y: 1400)),
        ] {
            control.orientation = orientation
            let shot = await response(["t": "screenshot", "save": false])
            verifyCoordinateContract(
                reply: shot, expectedWidth: 1800, expectedHeight: 900,
                expectedDisplayID: nil, expectedPointScale: nil, savedPath: nil, expectedFileType: nil,
            )
            let geometry = await response(["t": "display.geometry"])
            let report = geometry["result"] as! [String: Any]
            precondition(report["screenshot_pixels"] as? [Int] == [1800, 900], "Geometry must match the cropped screenshot")
            precondition(report["input_orientation"] as? Int == orientation.rawValue)

            let tap = await response(["t": "tap", "x": 100.0, "y": 200.0])
            precondition(tap["ok"] as? Bool == true && view.tapPoint == start && view.inputPanelSize == panelSize)
            view.inputPanelSize = nil
            let swipe = await response(["t": "swipe", "x1": 100.0, "y1": 200.0, "x2": 1400.0, "y2": 600.0, "ms": 0])
            precondition(swipe["ok"] as? Bool == true && view.swipePoints == [start, end] && view.inputPanelSize == panelSize)
        }
        server.windowedView = nil

        // 10. Input validation and disconnected guest errors.
        for invalid: [String: Any] in [
            ["t": "screenshot", "save": "false"],
            ["t": "screenshot", "path": ""],
            ["t": "screenshot", "format": "webp"],
            ["t": "screenshot", "path": "/tmp/a.jpg", "format": "png"],
            ["t": "screenshot", "path": "/tmp/a.png", "format": "jpeg"],
        ] {
            let reply = await response(invalid)
            precondition(reply["ok"] as? Bool == false)
        }

        control.isConnected = false
        let offlineReply = await response(pngRequest)
        precondition(offlineReply["ok"] as? Bool == false)
        precondition((offlineReply["error"] as? String)?.contains("guest not connected") == true)

        print("Automation screenshot display-binding tests passed")
    }
}
