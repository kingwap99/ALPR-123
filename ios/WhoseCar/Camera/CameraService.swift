// 相機層。規格 §6.1 的兩段式取圖在這裡落地：偵測走 720p/1080p 連續幀（省電、ANE 友善），
// 手動快門才取全解析 JPEG。對焦設成連續自動，因為 §12.2 判定「最近對焦距離 + 手震」
// 才是 A 模式的頭號風險，不是模型。
import AVFoundation
import CoreImage
import ImageIO
import os
import Foundation
import WhoseCarKit

final class CameraService: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate,
                           AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    enum CameraError: LocalizedError {
        case cameraUnavailable
        case sessionConfigFailed(String)
        case photoCaptureFailed

        var errorDescription: String? {
            switch self {
            case .cameraUnavailable: return "找不到可用相機"
            case .sessionConfigFailed(let why): return "相機設定失敗：\(why)"
            case .photoCaptureFailed: return "拍照失敗"
            }
        }
    }

    /// Detection frames.  bufferingNewest(1) means a slow engine drops frames instead of
    /// building a queue — which is what keeps the device cool (spec §6.4 point 5).
    let frames: AsyncStream<FrameRef>
    private let continuation: AsyncStream<FrameRef>.Continuation

    let session = AVCaptureSession()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let photoOutput = AVCapturePhotoOutput()
    private let queue = DispatchQueue(label: "com.kingwap99.whosecar.camera", qos: .userInteractive)
    private let lock = NSLock()
    /// Field evidence for the question "did the frame reach Vision upright?".  This is the
    /// number that was missing when the shipped build read nothing on a real iPhone while every
    /// simulator test passed: the preview layer rotates by itself, so the screen looked right.
    let cameraLog = Logger(subsystem: "com.kingwap99.whosecar", category: "camera")
    private var yieldedFrames = 0
    /// Same evidence as `cameraLog`, but inside the app container so it can be pulled with
    /// `devicectl device copy from` on a wirelessly-paired iPhone (no USB, no root tunnel).
    /// Set by `ScanViewModel`; `nil` in normal use, which costs nothing.
    var diagnostics: DiagnosticSink?

    /// Frame rate cap for the scan loop: 15 fps, matching spec §6.1's 6–8 fps budget with
    /// headroom for the shutter path.
    var preferredFPS: Float64 = 15 {
        didSet { applyFrameRate() }
    }

    override init() {
        var stream: AsyncStream<FrameRef>!
        var cont: AsyncStream<FrameRef>.Continuation!
        stream = AsyncStream(bufferingPolicy: .bufferingNewest(1)) { cont = $0 }
        self.frames = stream
        self.continuation = cont
        super.init()
        configure()
    }

    private func configure() {
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        // 1280x720 keeps the measured pixel widths from probe2 meaningful; the plate-width
        // gates (minPlateWidthPx / comfortablePlateWidthPx) are calibrated for this size.
        session.sessionPreset = .hd1280x720

        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
            return
        }
        session.addInput(input)

        // Continuous autofocus: the nearest-focus-distance problem (spec §12.2) has to be
        // handled by the camera, because a defocused frame cannot be rescued downstream.
        if device.isFocusModeSupported(.continuousAutoFocus) {
            try? device.lockForConfiguration()
            device.focusMode = .continuousAutoFocus
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            device.unlockForConfiguration()
        }

        videoOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
        ]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }

        if session.canAddOutput(photoOutput) {
            session.addOutput(photoOutput)
            // Two-stage capture (spec §6.1): detection runs on the 720p stream, the shutter
            // grabs at the sensor's max photo size so a marginal crop still has detail.
            // `supportedMaxPhotoDimensions` is the real API (iOS 16+); pick the largest area.
            // A failure here is non-fatal: the default still size is used.
            if let best = device.activeFormat.supportedMaxPhotoDimensions.max(by: {
                Int64($0.width) * Int64($0.height) < Int64($1.width) * Int64($1.height)
            }) {
                photoOutput.maxPhotoDimensions = best
            }
        }
        applyFrameRate()
    }

    /// Cap the frame rate so the scan loop cannot heat the device (spec §6.4 point 5).
    /// Unsupported values simply fail the configuration call and are ignored.
    private func applyFrameRate() {
        guard let device = (session.inputs.first as? AVCaptureDeviceInput)?.device else { return }
        do { try device.lockForConfiguration() } catch { return }
        let duration = CMTime(value: 1, timescale: CMTimeScale(max(1, preferredFPS)))
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
        device.unlockForConfiguration()
    }

    func start() throws {
        guard !session.inputs.isEmpty else { throw CameraError.cameraUnavailable }
        if !session.isRunning { session.startRunning() }
        diagnostics?.write(["kind": "camera", "event": "start",
                            "preset": session.sessionPreset.rawValue,
                            "inputs": session.inputs.count,
                            "fps": preferredFPS])
    }

    func stop() {
        if session.isRunning { session.stopRunning() }
        diagnostics?.write(["kind": "camera", "event": "stop", "yielded": yieldedFrames])
        continuation.finish()
    }

    /// Manual shutter: full-resolution JPEG, used for the record crop and for the
    /// "I pressed it, so it counts" read (spec §6.4 point 3).
    ///
    /// Waiters are matched FIFO rather than by photo tag: `AVCapturePhotoSettings` has no
    /// portable user-info field, and one shutter at a time is enough for a handheld app.
    func captureJPEG() async throws -> Data {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            lock.lock()
            let alreadyWaiting = !photoWaiters.isEmpty
            photoWaiters.append(cont)
            lock.unlock()
            guard !alreadyWaiting else { return }   // an in-flight capture will drain us
            // JPEG only; the record stores a plate crop, not HEIF/RAW.
            let settings = AVCapturePhotoSettings()
            photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }

    private var photoWaiters: [CheckedContinuation<Data, Error>] = []

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        // The attachment is authoritative when AVFoundation writes one; a portrait-locked app
        // with the back camera otherwise owes Vision a 90° clockwise turn (see FrameOrientation).
        let attachment = CMGetAttachment(sampleBuffer, key: kCGImagePropertyOrientation,
                                         attachmentModeOut: nil)
        // One rule for camera and replay (`FrameOrientation.uprightTurn`): the attachment says how
        // it was captured, the geometry says whether there is anything left to turn.
        let orientation = FrameOrientation.uprightTurn(
            attribute: attachment,
            width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        let upright = FrameNormalizer.rotate(buffer, by: orientation) ?? buffer
        continuation.yield(FrameRef(buffer: upright))
        yieldedFrames += 1
        // Every frame while a diagnostic session is open: the point of the file is to answer
        // "what exactly did Vision get", and sampling would drop the one frame that mattered.
        diagnostics?.write(["kind": "camera", "seq": yieldedFrames,
                            "raw": "\(CVPixelBufferGetWidth(buffer))x\(CVPixelBufferGetHeight(buffer))",
                            "exif": orientation.rawValue,
                            "handed": "\(CVPixelBufferGetWidth(upright))x\(CVPixelBufferGetHeight(upright))",
                            "rotated": orientation != .up])
        if yieldedFrames == 1 || yieldedFrames % 60 == 0 {
            cameraLog.log("frame #\(self.yieldedFrames, privacy: .public) \(CVPixelBufferGetWidth(buffer), privacy: .public)x\(CVPixelBufferGetHeight(buffer), privacy: .public) exif=\(orientation.rawValue, privacy: .public) handed=\(CVPixelBufferGetWidth(upright), privacy: .public)x\(CVPixelBufferGetHeight(upright), privacy: .public) rotated=\(orientation != .up, privacy: .public)")
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        lock.lock()
        let waiter = photoWaiters.isEmpty ? nil : photoWaiters.removeFirst()
        lock.unlock()
        if let error {
            waiter?.resume(throwing: error)
            return
        }
        guard let data = photo.fileDataRepresentation() else {
            waiter?.resume(throwing: CameraError.photoCaptureFailed)
            return
        }
        waiter?.resume(returning: data)
    }

    /// Grayscale copy of the newest frame, for the sharpness gate.  Thin wrapper now: the
    /// conversion itself lives in WhoseCarKit (`PixelBufferFactory.grayscale`) so the numbers
    /// measured by `vision-probe` are produced by the same code path that runs on device.
    static func grayscaleCopy(_ buffer: CVPixelBuffer) -> (gray: [UInt8], width: Int, height: Int)? {
        PixelBufferFactory.grayscale(buffer)
    }
}
