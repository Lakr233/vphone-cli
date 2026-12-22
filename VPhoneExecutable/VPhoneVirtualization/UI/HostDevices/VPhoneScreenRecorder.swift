import AppKit
import AVFoundation
import CoreVideo
import ImageIO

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

    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var timer: Timer?
    private var timeline = VPhoneRecordingTimeline()
    private var outputURL: URL?
    private var captureSource: VPhoneHypervisorBackend?
    private var didLogCaptureFailure = false

    var isRecording: Bool {
        writer?.status == .writing
    }

    func startRecording(view: NSView) throws {
        guard !isRecording else { return }

        let source = try resolveCaptureSource(for: view)
        let (displayWidth, displayHeight) = source.displaySize
        let width = max(displayWidth, 1)
        let height = max(displayHeight, 1)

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
        input.mediaTimeScale = VPhoneRecordingTimeline.mediaTimeScale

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
        writer.startSession(atSourceTime: CMTime(value: 0, timescale: VPhoneRecordingTimeline.mediaTimeScale))

        self.writer = writer
        videoInput = input
        self.adaptor = adaptor
        captureSource = source
        timeline = VPhoneRecordingTimeline()
        didLogCaptureFailure = false

        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) {
            [weak self] _ in
            Task { @MainActor in
                self?.captureFrame()
            }
        }

        print(
            "[record] started - \(url.lastPathComponent) (\(width)x\(height), source: Hypervisor PGDisplay frames)",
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

        guard let cgImage = captureSource.captureDisplayCGImage() else {
            if !didLogCaptureFailure {
                print("[record] graphics screenshot returned no image")
                didLogCaptureFailure = true
            }
            return
        }
        let capturedAt = DispatchTime.now().uptimeNanoseconds
        didLogCaptureFailure = false
        appendFrame(from: adaptor, cgImage: cgImage, capturedAt: capturedAt)
    }

    func captureStillImage(from view: NSView) async throws -> CGImage {
        guard let cgImage = try resolveCaptureSource(for: view).captureDisplayCGImage() else {
            throw CaptureError.captureFailed
        }
        return cgImage
    }

    private func appendFrame(from adaptor: AVAssetWriterInputPixelBufferAdaptor, cgImage: CGImage, capturedAt: UInt64) {
        guard let input = videoInput, input.isReadyForMoreMediaData,
              let time = timeline.presentationTime(for: capturedAt) else { return }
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

        if adaptor.append(pb, withPresentationTime: time) {
            let isFirstFrame = timeline.firstCaptureUptimeNanoseconds == nil
            timeline.didAppend(at: capturedAt)
            if isFirstFrame, let outputURL {
                print("[record] first frame - uptime_ns=\(capturedAt) file=\(outputURL.path)")
            }
        }
    }

    private func resolveCaptureSource(for view: NSView) throws -> VPhoneHypervisorBackend {
        guard let hv = (view as? VPhoneVirtualMachineView)?.hypervisorBackend else {
            throw CaptureError.captureFailed
        }
        return hv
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
