import AVFoundation
import Foundation
import VideoToolbox

/// Sends the phone camera to a computer as H.264, for one `mediaStart` of the Camera feature.
/// It follows the computer's keyframe requests and the bitrate that the link can carry.
public final class CameraStreamer: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    public let start: MediaStart
    private let runtime: LLTSRuntime
    private let captureSession = AVCaptureSession()
    private let queue = DispatchQueue(label: "org.crownos.CrownLink.camera")
    private var encoder: VTCompressionSession?
    private var bitrateKbps: UInt32
    private var firstPresentation: CMTime?

    public init(runtime: LLTSRuntime, start: MediaStart) {
        self.runtime = runtime
        self.start = start
        bitrateKbps = max(start.bitrateKbps, 500)
    }

    /// Asks for camera access when needed, then starts to capture and send.
    public func begin() async throws {
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            throw LLTSError(description: "CrownLink may not use the camera. Allow it in Settings.")
        }
        let front = start.request.contains("Front")
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video,
                                                   position: front ? .front : .back)
        else { throw LLTSError(description: "This iPhone has no such camera") }
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)

        captureSession.beginConfiguration()
        captureSession.automaticallyConfiguresApplicationAudioSession = false
        captureSession.sessionPreset = start.height >= 1080 && captureSession.canSetSessionPreset(.hd1920x1080)
            ? .hd1920x1080 : .hd1280x720
        guard captureSession.canAddInput(input), captureSession.canAddOutput(output) else {
            captureSession.commitConfiguration()
            throw LLTSError(description: "The camera is in use by another app")
        }
        captureSession.addInput(input)
        captureSession.addOutput(output)
        captureSession.commitConfiguration()
        try limitFrameRate(device)
        queue.async { self.captureSession.startRunning() }
    }

    public func end() {
        queue.async {
            self.captureSession.stopRunning()
            if let encoder = self.encoder {
                VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: .invalid)
                VTCompressionSessionInvalidate(encoder)
            }
            self.encoder = nil
        }
    }

    private func limitFrameRate(_ device: AVCaptureDevice) throws {
        let wanted = start.framesPerSecond > 0 ? min(start.framesPerSecond, 60) : 30
        guard device.activeFormat.videoSupportedFrameRateRanges.contains(where: { $0.maxFrameRate >= wanted })
        else { return }
        try device.lockForConfiguration()
        device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: CMTimeScale(wanted))
        device.unlockForConfiguration()
    }

    // MARK: Capture

    public func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixels = CMSampleBufferGetImageBuffer(sample),
              let encoder = encoder ?? makeEncoder(width: Int32(CVPixelBufferGetWidth(pixels)),
                                                   height: Int32(CVPixelBufferGetHeight(pixels)))
        else { return }
        followTheLink(encoder)
        let forceKeyframe = runtime.takeKeyframeRequest(peer: start.peer, index: start.index)
        let options: CFDictionary? = forceKeyframe
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
            : nil
        let presented = CMSampleBufferGetPresentationTimeStamp(sample)
        VTCompressionSessionEncodeFrame(encoder, imageBuffer: pixels, presentationTimeStamp: presented,
                                        duration: .invalid, frameProperties: options, infoFlagsOut: nil) {
            [weak self] status, _, encoded in
            guard status == noErr, let encoded, let self else { return }
            self.send(encoded)
        }
    }

    private func send(_ encoded: CMSampleBuffer) {
        guard let access = AnnexB.accessUnit(from: encoded) else { return }
        let presented = CMSampleBufferGetPresentationTimeStamp(encoded)
        let first = firstPresentation ?? presented
        firstPresentation = first
        let micros = UInt64(max(0, CMTimeGetSeconds(CMTimeSubtract(presented, first))) * 1_000_000)
        try? runtime.pushVideo(peer: start.peer, index: start.index, unit: access.unit,
                               presentedMicros: micros, keyframe: access.keyframe)
    }

    // MARK: Encoder

    private func makeEncoder(width: Int32, height: Int32) -> VTCompressionSession? {
        var made: VTCompressionSession?
        let specification = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: kCFBooleanTrue] as CFDictionary
        guard VTCompressionSessionCreate(allocator: nil, width: width, height: height,
                                         codecType: kCMVideoCodecType_H264,
                                         encoderSpecification: specification, imageBufferAttributes: nil,
                                         compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                                         compressionSessionOut: &made) == noErr,
            let session = made
        else { return nil }
        let fps = start.framesPerSecond > 0 ? start.framesPerSecond : 30
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel,
                             value: kVTProfileLevel_H264_ConstrainedHigh_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 2))
        setBitrate(session, kbps: bitrateKbps)
        VTCompressionSessionPrepareToEncodeFrames(session)
        encoder = session
        return session
    }

    private func followTheLink(_ session: VTCompressionSession) {
        let kbps = runtime.videoBitrateKbps(peer: start.peer, index: start.index)
        guard kbps > 0, kbps != bitrateKbps else { return }
        bitrateKbps = kbps
        setBitrate(session, kbps: kbps)
    }

    private func setBitrate(_ session: VTCompressionSession, kbps: UInt32) {
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate,
                             value: NSNumber(value: Int(kbps) * 1000))
    }
}
