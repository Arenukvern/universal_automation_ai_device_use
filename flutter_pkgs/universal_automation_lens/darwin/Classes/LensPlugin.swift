import AppKit
import CoreMedia
import CoreVideo
import FlutterMacOS
import Foundation
import ScreenCaptureKit

// ADR 0010 — the lens: ScreenCaptureKit window streams land in the Flutter
// texture registrar. Capture delivers GPU-resident IOSurface-backed pixel
// buffers; the engine's Metal renderer wraps them — nothing is serialized
// on the hot path. Encoding happens only at the output boundary (burst).
//
// Registry law: ONE stream per windowId in-process, reference-counted
// consumers. The last consumer stops the stream and unregisters the
// texture (no consumer → no stream).
//
// Minimum macOS 12.3 (ScreenCaptureKit); burst one-shots need 14+.

/// Registered external texture backed by the latest captured pixel buffer.
/// `copyPixelBuffer` transfers ownership to the engine (+1), which wraps
/// the IOSurface in a Metal texture.
final class LensTexture: NSObject, FlutterTexture {
    private let lock = NSLock()
    // Unmanaged because CVPixelBuffer retain/release are unavailable in
    // Swift (27.x SDK): passRetained holds the +1 until the engine pops it.
    private var latest: Unmanaged<CVPixelBuffer>?

    func present(_ buffer: CVPixelBuffer) {
        let retained = Unmanaged.passRetained(buffer)
        lock.lock()
        let previous = latest
        latest = retained
        lock.unlock()
        previous?.release()
    }

    func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
        lock.lock()
        let buffer = latest
        latest = nil
        lock.unlock()
        // The retained +1 rides to the engine unchanged.
        return buffer
    }

    var pixelSize: CGSize {
        lock.lock()
        defer { lock.unlock() }
        guard let buffer = latest?.takeUnretainedValue() else { return .zero }
        return CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
    }
}

/// One SCK stream per window + its refcount and energy configuration.
/// All registry mutations run on the platform thread; SCK callbacks arrive
/// on its private queue and hop to main before touching Flutter surfaces.
final class LensStream: NSObject, SCStreamOutput, SCStreamDelegate {
    let windowId: Int32
    let texture: LensTexture
    let textures: FlutterTextureRegistry
    let channel: FlutterMethodChannel
    private(set) var consumers: Int = 1
    private(set) var energy: LensEnergySpec
    private(set) var stream: SCStream?
    private(set) var window: SCWindow?
    private var stopping = false

    var textureId: Int64 = 0
    /// Removal callback into the plugin registry (main-thread safe).
    var registryCleanup: (() -> Void)?

    init(
        windowId: Int32,
        textures: FlutterTextureRegistry,
        channel: FlutterMethodChannel,
        energy: LensEnergySpec
    ) {
        self.windowId = windowId
        self.texture = LensTexture()
        self.textures = textures
        self.channel = channel
        self.energy = energy
        super.init()
    }

    func retainConsumer() {
        consumers += 1
    }

    /// Returns the remaining consumer count.
    @discardableResult
    func releaseConsumer() -> Int {
        consumers -= 1
        return consumers
    }

    func start(completion: @escaping (Error?) -> Void) {
        Task { [weak self] in
            guard let self, !self.stopping else {
                completion(nil)
                return
            }
            do {
                // The 27.x SDK surface is async-first (the capture bridge's
                // measured pattern): excludingDesktopWindows awaits, output
                // add throws synchronously, startCapture awaits.
                let content = try await SCShareableContent
                    .excludingDesktopWindows(false, onScreenWindowsOnly: false)
                guard !self.stopping else {
                    completion(nil)
                    return
                }
                guard let window = content.windows.first(where: {
                    Int($0.windowID) == Int(self.windowId)
                }) else {
                    completion(LensError.windowNotFound(self.windowId))
                    return
                }
                self.window = window
                let filter = SCContentFilter(desktopIndependentWindow: window)
                let config = LensEnergySpec.makeConfiguration(for: window, energy: self.energy)
                let stream = SCStream(filter: filter, configuration: config, delegate: self)
                self.stream = stream
                try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: nil)
                if self.stopping {
                    try await stream.stopCapture()
                    completion(nil)
                    return
                }
                try await stream.startCapture()
                completion(nil)
            } catch {
                completion(error)
            }
        }
    }

    func reconfigure(_ energy: LensEnergySpec, completion: @escaping (Error?) -> Void) {
        self.energy = energy
        guard let stream, let window else {
            completion(nil) // not started yet; the config applies at start
            return
        }
        Task {
            do {
                try await stream.updateConfiguration(
                    LensEnergySpec.makeConfiguration(for: window, energy: energy)
                )
                completion(nil)
            } catch {
                completion(error)
            }
        }
    }

    func stop() {
        stopping = true
        guard let stream else { return }
        self.stream = nil
        let output = self
        Task {
            try? await stream.removeStreamOutput(output, type: .screen)
            try? await stream.stopCapture()
        }
    }

    // MARK: - SCStreamOutput (SCK private queue)

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        texture.present(pixelBuffer)
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.stopping else { return }
            // textureFrameAvailable must run on the platform thread.
            self.textures.textureFrameAvailable(self.textureId)
        }
    }

    // MARK: - SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.channel.invokeMethod("windowGone", arguments: ["windowId": self.windowId])
            self.registryCleanup?()
        }
    }
}

struct LensEnergySpec {
    var fps: Int
    var maxSide: Double?

    static func from(_ any: Any?) -> LensEnergySpec {
        var fps = 30
        var maxSide: Double? = 1440
        if let dict = any as? [String: Any] {
            switch dict["mode"] as? String {
            case "performance":
                fps = 60
                maxSide = nil
            case "saver":
                fps = 10
                maxSide = 720
            default:
                fps = 30
                maxSide = 1440
            }
            if let explicit = dict["fps"] as? NSNumber {
                fps = explicit.intValue
            }
            if let raw = dict["maxSide"] as? NSNumber {
                maxSide = raw.doubleValue == 0 ? nil : raw.doubleValue
            } else if dict["maxSide"] is NSNull {
                maxSide = nil
            }
        }
        return LensEnergySpec(fps: max(1, fps), maxSide: maxSide)
    }

    static func makeConfiguration(for window: SCWindow, energy: LensEnergySpec) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(energy.fps))
        config.queueDepth = 3
        config.showsCursor = true
        if let maxSide = energy.maxSide {
            let frame = window.frame
            let longest = max(frame.width, frame.height)
            if longest > maxSide, longest > 0 {
                let scale = maxSide / longest
                config.width = max(1, Int((frame.width * scale).rounded()))
                config.height = max(1, Int((frame.height * scale).rounded()))
            }
        }
        return config
    }
}

enum LensError: Error, CustomStringConvertible {
    case windowNotFound(Int32)
    case consentMissing
    case burstBusy
    case encodeFailed

    var description: String {
        switch self {
        case .windowNotFound(let id): return "window \(id) not found in shareable content"
        case .consentMissing: return "screen recording consent missing for the host app"
        case .burstBusy: return "a burst grab is already in flight for this window"
        case .encodeFailed: return "PNG encode failed"
        }
    }
}

public class UniversalAutomationLensPlugin: NSObject, FlutterPlugin {
    private var textures: FlutterTextureRegistry?
    private var channel: FlutterMethodChannel?
    private var streams: [Int32: LensStream] = [:]
    private var burstsInFlight: Set<Int32> = []

    public static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(name: "universal_automation_lens", binaryMessenger: registrar.messenger)
        let instance = UniversalAutomationLensPlugin()
        instance.textures = registrar.textures
        instance.channel = channel
        registrar.addMethodCallDelegate(instance, channel: channel)
    }

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "consentPreflight":
            result(CGPreflightScreenCaptureAccess())
        case "consentRequest":
            result(CGRequestScreenCaptureAccess())
        case "listWindows":
            result(Self.listWindows())
        case "attach":
            handleAttach(call, result: result)
        case "setEnergy":
            handleSetEnergy(call, result: result)
        case "detach":
            handleDetach(call, result: result)
        case "burst":
            handleBurst(call, result: result)
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    // MARK: - listWindows (CG metadata: universal background awareness)

    private static func listWindows() -> [[String: Any]] {
        let options: CGWindowListOption = [.excludeDesktopElements]
        guard let raw = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var out: [[String: Any]] = []
        for entry in raw {
            guard (entry[kCGWindowLayer as String] as? Int) == 0,
                  let number = entry[kCGWindowNumber as String] as? Int else { continue }
            let bounds = entry[kCGWindowBounds as String] as? [String: Int] ?? [:]
            out.append([
                "windowId": number,
                "appName": entry[kCGWindowOwnerName as String] ?? "",
                "title": entry[kCGWindowName as String] ?? "", // titles need consent
                "x": bounds["X"] ?? 0,
                "y": bounds["Y"] ?? 0,
                "width": bounds["Width"] ?? 0,
                "height": bounds["Height"] ?? 0,
            ])
        }
        return out
    }

    // MARK: - attach / setEnergy / detach

    private func handleAttach(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [String: Any],
              let windowId = (args["windowId"] as? NSNumber)?.int32Value else {
            result(FlutterError(code: "badArguments", message: "attach needs windowId", details: nil))
            return
        }
        guard CGPreflightScreenCaptureAccess() else {
            result(FlutterError(
                code: "screenRecordingDenied",
                message: LensError.consentMissing.description,
                details: "grant Screen Recording to the host app in System Settings → Privacy & Security, then retry"
            ))
            return
        }
        guard let textures, let channel else {
            result(FlutterError(code: "notRegistered", message: "plugin registrar unavailable", details: nil))
            return
        }

        if let existing = streams[windowId] {
            existing.retainConsumer()
            existing.reconfigure(LensEnergySpec.from(args["energy"])) { _ in } // best-effort mid-flight
            result(attachmentPayload(existing))
            return
        }

        let energy = LensEnergySpec.from(args["energy"])
        let stream = LensStream(windowId: windowId, textures: textures, channel: channel, energy: energy)

        // Texture registration must run on the platform thread — we are on it.
        // Insert into the registry BEFORE start so concurrent attaches share
        // the same stream instead of racing a second one.
        let textureId = textures.register(stream.texture)
        guard textureId != 0 else {
            result(FlutterError(code: "textureRegisterFailed", message: "texture registrar rejected registration", details: nil))
            return
        }
        stream.textureId = textureId
        stream.registryCleanup = { [weak self] in
            self?.removeStream(windowId)
        }
        streams[windowId] = stream

        stream.start { [weak self] error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let error {
                    self.removeStream(windowId)
                    result(FlutterError(code: "streamStartFailed", message: "SCK stream failed: \(error)", details: nil))
                    return
                }
                result(self.attachmentPayload(self.streams[windowId] ?? stream))
            }
        }
    }

    private func attachmentPayload(_ stream: LensStream) -> [String: Any] {
        let size = stream.texture.pixelSize
        var width = size.width
        var height = size.height
        if width == 0, let window = stream.window, window.frame.width > 0 {
            width = window.frame.width
            height = window.frame.height
        }
        if width == 0 {
            width = 16
            height = 9
        }
        return [
            "textureId": stream.textureId,
            "width": width,
            "height": height,
            "fps": stream.energy.fps,
            "refCount": stream.consumers,
        ]
    }

    private func handleSetEnergy(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [String: Any],
              let windowId = (args["windowId"] as? NSNumber)?.int32Value else {
            result(FlutterError(code: "badArguments", message: "setEnergy needs windowId", details: nil))
            return
        }
        guard let stream = streams[windowId] else {
            result(nil) // nothing attached
            return
        }
        stream.reconfigure(LensEnergySpec.from(args["energy"])) { error in
            DispatchQueue.main.async {
                if let error {
                    result(FlutterError(code: "reconfigureFailed", message: "\(error)", details: nil))
                } else {
                    result(self.attachmentPayload(stream))
                }
            }
        }
    }

    private func handleDetach(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [String: Any],
              let windowId = (args["windowId"] as? NSNumber)?.int32Value else {
            result(FlutterError(code: "badArguments", message: "detach needs windowId", details: nil))
            return
        }
        guard let stream = streams[windowId] else {
            result(0)
            return
        }
        let remaining = stream.releaseConsumer()
        if remaining <= 0 {
            removeStream(windowId)
        }
        result(max(0, remaining))
    }

    private func removeStream(_ windowId: Int32) {
        guard let stream = streams.removeValue(forKey: windowId) else { return }
        stream.registryCleanup = nil
        let textureId = stream.textureId
        stream.stop()
        DispatchQueue.main.async { [weak self] in
            self?.textures?.unregisterTexture(textureId)
        }
    }

    // MARK: - burst (the byte plane — on-demand only)

    private func handleBurst(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [String: Any],
              let windowId = (args["windowId"] as? NSNumber)?.int32Value else {
            result(FlutterError(code: "badArguments", message: "burst needs windowId", details: nil))
            return
        }
        let maxPx = (args["maxPx"] as? NSNumber)?.intValue ?? 1280

        let inFlight = burstsInFlight.contains(windowId)
        guard !inFlight else {
            result(FlutterError(code: "burstBusy", message: LensError.burstBusy.description, details: nil))
            return
        }
        burstsInFlight.insert(windowId)
        let activeStream = streams[windowId]

        func finish(_ data: Data?) {
            // All in-flight state and replies stay on the platform thread.
            DispatchQueue.main.async {
                self.burstsInFlight.remove(windowId)
                if let data {
                    result(FlutterStandardTypedData(bytes: data))
                } else {
                    result(FlutterError(code: "encodeFailed", message: LensError.encodeFailed.description, details: nil))
                }
            }
        }

        // One-shot full-res grab — the Mode H evidence path. Uses the live
        // stream's cached SCWindow when present, else enumerates fresh
        // (works with no stream attached at all).
        if let window = activeStream?.window {
            Self.grabBurstImage(window: window) { image in
                finish(image.flatMap { Self.pngData(from: $0, maxPx: maxPx) })
            }
        } else {
            Task {
                do {
                    let content = try await SCShareableContent
                        .excludingDesktopWindows(false, onScreenWindowsOnly: false)
                    guard let window = content.windows.first(where: {
                        Int($0.windowID) == Int(windowId)
                    }) else {
                        finish(nil)
                        return
                    }
                    Self.grabBurstImage(window: window) { image in
                        finish(image.flatMap { Self.pngData(from: $0, maxPx: maxPx) })
                    }
                } catch {
                    finish(nil)
                }
            }
        }
    }

    private static func grabBurstImage(window: SCWindow, completion: @escaping (CGImage?) -> Void) {
        if #available(macOS 14.0, *) {
            SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(desktopIndependentWindow: window),
                configuration: SCStreamConfiguration()
            ) { image, error in
                completion(error == nil ? image : nil)
            }
        } else {
            // Honest refusal: no one-shot API below macOS 14; the live
            // stream stays untouched (never pop its frame for a burst).
            completion(nil)
        }
    }


    private static func pngData(from image: CGImage, maxPx: Int) -> Data? {
        let scale = min(1.0, Double(maxPx) / Double(max(image.width, image.height)))
        let dw = max(1, Int((Double(image.width) * scale).rounded()))
        let dh = max(1, Int((Double(image.height) * scale).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil, width: dw, height: dh,
                  bitsPerComponent: 8, bytesPerRow: dw * 4,
                  space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: dw, height: dh))
        guard let scaled = context.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: scaled)
            .representation(using: .png, properties: [:])
    }
}
