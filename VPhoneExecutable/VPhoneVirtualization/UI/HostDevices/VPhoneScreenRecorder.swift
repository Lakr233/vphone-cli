import AppKit
import AVFoundation
import CoreVideo
import ImageIO
import Virtualization

// MARK: - Screen Recorder

@MainActor
class VPhoneScreenRecorder {
    private enum CaptureError: LocalizedError {
        case captureFailed
        case clipboardWriteFailed
        case encodingFailed

        var errorDescription: String? {
            switch self {
            case .captureFailed:
                "Unable to capture the screen. Try again."
            case .clipboardWriteFailed:
                "Unable to copy the screenshot to the clipboard. Try again."
            case .encodingFailed:
                "Unable to save the screenshot. Try again."
            }
        }
    }


    private enum CaptureSource {
        case vz(VZGraphicsDisplay)
        case hypervisor(VPhoneHypervisorBackend)

        @MainActor var sizeInPixels: CGSize {
            switch self {
            case let .vz(display):
                display.sizeInPixels
            case let .hypervisor(hv):
                {
                    let (w, h) = hv.displaySize
                    return CGSize(width: w, height: h)
                }()
            }
        }

        @MainActor var label: String {
            switch self {
            case .vz: "private VZGraphicsDisplay screenshots"
            case .hypervisor: "Hypervisor PGDisplay frames"
            }
        }
    }

    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var timer: Timer?
    private var frameCount: Int64 = 0
    private var outputURL: URL?
    private var captureSource: CaptureSource?
    private var screenshotInFlight = false
    private var didLogCaptureFailure = false

    var isRecording: Bool {
        writer?.status == .writing
    }

    func startRecording(view: NSView) throws {
        guard !isRecording else { return }

        let source = try resolveCaptureSource(for: view)
        let captureSize = source.sizeInPixels
        let width = max(Int(captureSize.width), 1)
        let height = max(Int(captureSize.height), 1)

        let url = recordingOutputURL()
        outputURL = url

        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        input.expectsMediaDataInRealTime = true

        let bufferAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: bufferAttrs,
        )

        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        self.writer = writer
        videoInput = input
        self.adaptor = adaptor
        captureSource = source
        frameCount = 0
        screenshotInFlight = false
        didLogCaptureFailure = false

        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) {
            [weak self] _ in
            Task { @MainActor in
                self?.captureFrame()
            }
        }

        print(
            "[record] started - \(url.lastPathComponent) (\(width)x\(height), source: \(source.label))",
        )
    }

    func stopRecording() async -> URL? {
        guard let writer, writer.status == .writing else { return nil }

        timer?.invalidate()
        timer = nil

        videoInput?.markAsFinished()
        await writer.finishWriting()

        let url = outputURL
        self.writer = nil
        videoInput = nil
        adaptor = nil
        outputURL = nil
        captureSource = nil
        screenshotInFlight = false
        didLogCaptureFailure = false

        if let url {
            print("[record] saved - \(url.path)")
        }
        return url
    }

    func copyScreenshotToPasteboard(jpegData: Data) throws {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.setData(jpegData, forType: .init("public.jpeg")) else {
            throw CaptureError.clipboardWriteFailed
        }
        print("[record] guest screenshot copied to clipboard")
    }

    func saveScreenshot(jpegData: Data, pathExtension: String = "jpg") throws -> URL {
        let url = screenshotOutputURL(pathExtension: pathExtension)
        return try saveScreenshot(jpegData: jpegData, to: url)
    }

    func saveScreenshot(jpegData: Data, to url: URL) throws -> URL {
        if url.pathExtension.lowercased() == "png" {
            guard let source = CGImageSourceCreateWithData(jpegData as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
            else { throw CaptureError.encodingFailed }
            return try saveScreenshot(image: image, to: url)
        }
        do {
            try jpegData.write(to: url, options: .atomic)
        } catch {
            throw CaptureError.encodingFailed
        }
        print("[record] guest screenshot saved - \(url.path)")
        return url
    }

    func saveScreenshot(image: CGImage) throws -> URL {
        let url = screenshotOutputURL(pathExtension: "png")
        return try saveScreenshot(image: image, to: url)
    }

    /// Encode the display pixels directly and publish the file only after the encoder finishes.
    func saveScreenshot(image: CGImage, to url: URL) throws -> URL {
        do {
            let png = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil) else {
                throw CaptureError.encodingFailed
            }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { throw CaptureError.encodingFailed }
            try (png as Data).write(to: url, options: .atomic)
        } catch {
            throw CaptureError.encodingFailed
        }
        print("[record] guest screenshot saved - \(url.path)")
        return url
    }

    // MARK: - Frame Capture

    private func captureFrame() {
        guard let adaptor, let input = videoInput,
              input.isReadyForMoreMediaData,
              let captureSource
        else { return }

        captureGraphicsDisplayFrame(captureSource, adaptor: adaptor)
    }

    private func captureGraphicsDisplayFrame(
        _ source: CaptureSource,
        adaptor: AVAssetWriterInputPixelBufferAdaptor,
    ) {
        guard !screenshotInFlight else { return }

        screenshotInFlight = true
        takeGraphicsScreenshot(from: source) { [weak self] cgImage in
            Task { @MainActor in
                guard let self else { return }

                self.screenshotInFlight = false

                guard let input = self.videoInput, input.isReadyForMoreMediaData else { return }

                guard let cgImage else {
                    if !self.didLogCaptureFailure {
                        print("[record] graphics screenshot returned no image")
                        self.didLogCaptureFailure = true
                    }
                    return
                }

                self.didLogCaptureFailure = false
                self.appendFrame(from: adaptor, cgImage: cgImage)
            }
        }
    }

    func captureStillImage(from view: NSView) async throws -> CGImage {
        let source = try resolveCaptureSource(for: view)
        guard let cgImage = await takeGraphicsScreenshot(from: source) else {
            throw CaptureError.captureFailed
        }
        return cgImage
    }

    private func appendFrame(from adaptor: AVAssetWriterInputPixelBufferAdaptor, cgImage: CGImage) {
        guard let input = videoInput, input.isReadyForMoreMediaData else { return }
        guard let pool = adaptor.pixelBufferPool else { return }

        var pixelBuffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer)
        guard let pb = pixelBuffer else { return }

        CVPixelBufferLockBaseAddress(pb, [])
        let pbWidth = CVPixelBufferGetWidth(pb)
        let pbHeight = CVPixelBufferGetHeight(pb)
        if let ctx = CGContext(
            data: CVPixelBufferGetBaseAddress(pb),
            width: pbWidth,
            height: pbHeight,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue,
        ) {
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: pbWidth, height: pbHeight))
        }
        CVPixelBufferUnlockBaseAddress(pb, [])

        let time = CMTime(value: frameCount, timescale: 30)
        adaptor.append(pb, withPresentationTime: time)
        frameCount += 1
    }

    private func resolveCaptureSource(for view: NSView) throws -> CaptureSource {
        guard let vmView = view as? VPhoneVirtualMachineView else {
            throw CaptureError.captureFailed
        }
        if let graphicsDisplay = vmView.recordingGraphicsDisplay {
            return .vz(graphicsDisplay)
        }
        if let hv = vmView.hypervisorBackend {
            return .hypervisor(hv)
        }
        throw CaptureError.captureFailed
    }

    private func takeGraphicsScreenshot(
        from source: CaptureSource,
        completion: @escaping (CGImage?) -> Void,
    ) {
        switch source {
        case let .vz(graphicsDisplay):
            VPhoneGraphicsDisplayCapture.capture(graphicsDisplay, completion: completion)
        case let .hypervisor(hv):
            completion(hv.captureDisplayCGImage())
        }
    }

    private func takeGraphicsScreenshot(from source: CaptureSource) async -> CGImage? {
        switch source {
        case let .vz(graphicsDisplay):
            await VPhoneGraphicsDisplayCapture.capture(graphicsDisplay)
        case let .hypervisor(hv):
            hv.captureDisplayCGImage()
        }
    }

    private func recordingOutputURL() -> URL {
        desktopDirectory().appendingPathComponent("vphone-recording-\(timestampString()).mov")
    }

    private func screenshotOutputURL(pathExtension: String = "jpg") -> URL {
        desktopDirectory().appendingPathComponent("vphone-screenshot-\(timestampString()).\(pathExtension)")
    }

    private func timestampString() -> String {
        ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
    }

    private func desktopDirectory() -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")
    }
}
