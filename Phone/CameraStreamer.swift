import AVFoundation
import CoreImage
import UIKit

/// Capture and encoder mutations are serialized, including camera replacement.
final class CameraStreamer: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    enum State: Equatable {
        case stopped, starting, live, failed(String)
    }
    var onPacket: ((VideoPacket) -> Bool)?
    var onState: ((State) -> Void)?
    private let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "camera", qos: .userInteractive)
    private var input: AVCaptureDeviceInput?
    private var encoder: H264Encoder?
    private var position: AVCaptureDevice.Position = .front
    private var orientation: UIInterfaceOrientation = .landscapeRight
    private var destination: ((VideoPacket) -> Bool)?
    private var requested = false
    private var controls = CameraControls.neutral
    private var wantedFormat = CameraFormat.standard
    private var generation = 0
    private var state: State = .stopped
    private var lastPacket = Date.distantPast
    private var watchdog: DispatchSourceTimer?
    /// Shrinks each frame when the wanted size is below what the lens captures; nil otherwise.
    private var scaler: FrameScaler?

    override init() {
        super.init()
        for name in [AVCaptureSession.wasInterruptedNotification, AVCaptureSession.runtimeErrorNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(captureFailed), name: name, object: session)
        }
    }

    deinit { NotificationCenter.default.removeObserver(self); watchdog?.cancel() }

    @objc private func captureFailed() {
        queue.async { [self] in
            guard requested else { return }
            halt()
            publish(.failed("Camera interrupted. Turn webcam off and on to retry."))
        }
    }

    private func publish(_ value: State) {
        guard state != value else { return }
        state = value
        DispatchQueue.main.async { [weak self] in self?.onState?(value) }
    }

    func start(orientation: UIInterfaceOrientation) {
        let deliver = onPacket
        queue.async { [self] in
            self.orientation = orientation
            destination = deliver
            guard !requested else { return }
            requested = true
            restart()
        }
    }

    func selectCamera(back: Bool) {
        queue.async { [self] in
            let next: AVCaptureDevice.Position = back ? .back : .front
            guard next != position else { return }
            position = next
            if requested { restart() }
        }
    }

    /// Takes effect straight away on a running camera, and is kept for the next start or lens switch.
    func apply(_ new: CameraControls) {
        queue.async { [self] in
            guard new != controls else { return }
            controls = new
            if let device = input?.device, session.isRunning { applyControls(to: device) }
        }
    }

    /// A new size or speed restarts capture; it is also kept for the next start.
    func apply(_ new: CameraFormat) {
        queue.async { [self] in
            guard new != wantedFormat else { return }
            wantedFormat = new
            if requested { restart() }
        }
    }

    /// The lens format closest to what was asked, and the frame rate it will really run at: the
    /// capture size for the wanted one (else 720p), the wanted speed or the nearest slower one, and
    /// full-sensor formats before binned ones, which crop less.
    private func bestFormat(for device: AVCaptureDevice) -> (format: AVCaptureDevice.Format, fps: Int, width: Int, height: Int)? {
        func size(_ format: AVCaptureDevice.Format) -> CMVideoDimensions {
            CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        }
        func runs(_ format: AVCaptureDevice.Format, at fps: Int) -> Bool {
            format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= Double(fps) && $0.maxFrameRate >= Double(fps) }
        }
        let video = device.formats.filter {
            CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        }
        for height in CameraFormat.lensHeights.filter({ $0 <= wantedFormat.captureHeight }).reversed() {
            let sized = video.filter { Int(size($0).height) == height && Int(size($0).width) == height * 16 / 9 }
            guard let fps = CameraFormat.bestFrameRate(wanted: wantedFormat.fps, supports: { rate in
                sized.contains { runs($0, at: rate) }
            }) else { continue }
            let fits = sized.filter { runs($0, at: fps) }
            guard let chosen = fits.first(where: { !$0.isVideoBinned }) ?? fits.first else { continue }
            return (chosen, fps, Int(size(chosen).width), height)
        }
        return nil
    }

    /// Each setting is limited to what this lens can do; an unsupported one is skipped, not an error.
    private func applyControls(to device: AVCaptureDevice) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        let wanted = controls

        let bias = min(max(wanted.exposureStops, device.minExposureTargetBias), device.maxExposureTargetBias)
        device.setExposureTargetBias(bias, completionHandler: nil)

        if wanted.whiteBalance == 0 {
            if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                device.whiteBalanceMode = .continuousAutoWhiteBalance
            }
        } else if device.isWhiteBalanceModeSupported(.locked) {
            let temperature = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: Float(wanted.whiteBalance), tint: 0)
            var gains = device.deviceWhiteBalanceGains(for: temperature)
            let top = device.maxWhiteBalanceGain
            gains.redGain = min(max(gains.redGain, 1), top)
            gains.greenGain = min(max(gains.greenGain, 1), top)
            gains.blueGain = min(max(gains.blueGain, 1), top)
            device.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
        }

        let focus: AVCaptureDevice.FocusMode = wanted.focusLocked ? .locked : .continuousAutoFocus
        if device.isFocusModeSupported(focus) { device.focusMode = focus }

        let zoom = min(max(CGFloat(wanted.zoomFactor), 1), device.activeFormat.videoMaxZoomFactor)
        device.videoZoomFactor = zoom
    }

    func stop() {
        queue.async { [self] in requested = false; halt(); publish(.stopped) }
    }

    private func halt() {
        generation += 1
        watchdog?.cancel()
        watchdog = nil
        encoder = nil
        scaler = nil
        if session.isRunning { session.stopRunning() }
    }

    private func restart() {
        halt()
        publish(.starting)
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            publish(.failed("Allow camera access in Settings, then turn webcam on again.")); return
        }
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position),
              let replacement = try? AVCaptureDeviceInput(device: device) else {
            publish(.failed("Selected camera is unavailable.")); return
        }
        session.beginConfiguration()
        // The lens format is picked below, so the session must not pick one itself.
        session.sessionPreset = .inputPriority
        let previous = input
        if let previous { session.removeInput(previous) }
        guard session.canAddInput(replacement) else {
            if let previous, session.canAddInput(previous) { session.addInput(previous) }
            session.commitConfiguration()
            publish(.failed("Could not switch camera.")); return
        }
        session.addInput(replacement)
        input = replacement
        if !session.outputs.contains(output) {
            guard session.canAddOutput(output) else {
                session.commitConfiguration()
                publish(.failed("Camera output is unavailable.")); return
            }
            output.alwaysDiscardsLateVideoFrames = true
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
            output.setSampleBufferDelegate(self, queue: queue)
            session.addOutput(output)
        }
        session.commitConfiguration()
        guard let chosen = bestFormat(for: device), (try? device.lockForConfiguration()) != nil else {
            publish(.failed("This camera can't do the selected video size.")); return
        }
        device.activeFormat = chosen.format
        device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: CMTimeScale(chosen.fps))
        device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: CMTimeScale(chosen.fps))
        device.unlockForConfiguration()
        applyControls(to: device)
        applyOrientation()
        // Sizes below what the lens captures are shrunk here, before encoding.
        let sent = CameraFormat(height: min(wantedFormat.height, chosen.height), fps: chosen.fps,
                                bitrateKbps: wantedFormat.bitrateKbps)
        guard let encoder = H264Encoder(width: sent.width, height: sent.height, fps: sent.fps,
                                     bitrate: sent.bitrate, lowLatency: false,
                                     capped: sent.bitrateKbps > 0) else {
            publish(.failed("Could not start video encoder.")); return
        }
        if sent.height < chosen.height {
            guard let shrink = FrameScaler(width: sent.width, height: sent.height) else {
                publish(.failed("Could not start video scaling.")); return
            }
            scaler = shrink
        }
        self.encoder = encoder
        let current = generation
        let deliver = destination
        encoder.onPacket = { [weak self] packet in
            guard let self else { return }
            self.queue.async {
                guard self.requested, self.generation == current else { return }
                if deliver?(packet) == true {
                    self.lastPacket = Date()
                    self.publish(.live)
                } else {
                    self.publish(.starting)
                    self.encoder?.forceNextKeyframe()
                }
            }
        }
        encoder.forceNextKeyframe()
        lastPacket = Date()
        session.startRunning()
        guard session.isRunning else { halt(); publish(.failed("Camera did not start.")); return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self, Date().timeIntervalSince(self.lastPacket) > 3 else { return }
            self.halt()
            self.publish(.failed("Video stopped. Turn webcam off and on to retry."))
        }
        watchdog = timer
        timer.resume()
    }

    func forceKeyframe() { queue.async { [self] in encoder?.forceNextKeyframe() } }
    func setOrientation(_ orientation: UIInterfaceOrientation) {
        queue.async { [self] in
            guard self.orientation != orientation else { return }
            self.orientation = orientation
            if requested { restart() }
        }
    }
    private func applyOrientation() {
        guard let connection = output.connection(with: .video), connection.isVideoOrientationSupported else { return }
        connection.videoOrientation = orientation == .landscapeLeft ? .landscapeLeft : .landscapeRight
        if connection.isVideoMirroringSupported { connection.isVideoMirrored = false }
    }
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let frame = scaler.map { $0.scale(pixelBuffer) } ?? pixelBuffer
        guard let frame else { return }
        encoder?.encode(frame, ptsNanos: Int64(pts.seconds * 1_000_000_000))
    }
}

/// Shrinks camera frames on the GPU, for webcam sizes below the lens's smallest (720p).
private final class FrameScaler {
    private let width: Int
    private let height: Int
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var pool: CVPixelBufferPool?
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    init?(width: Int, height: Int) {
        self.width = width
        self.height = height
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [String: Any](),
        ]
        guard CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool) == kCVReturnSuccess,
              pool != nil else { return nil }
    }

    func scale(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        guard let pool else { return nil }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out) == kCVReturnSuccess, let out else { return nil }
        let image = CIImage(cvPixelBuffer: source)
        let sx = CGFloat(width) / image.extent.width
        let sy = CGFloat(height) / image.extent.height
        context.render(image.transformed(by: CGAffineTransform(scaleX: sx, y: sy)), to: out,
                       bounds: CGRect(x: 0, y: 0, width: width, height: height), colorSpace: colorSpace)
        return out
    }
}
