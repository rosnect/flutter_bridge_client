// Copyright 2026 Rosnect contributors.
// SPDX-License-Identifier: Apache-2.0

import Accelerate
import AVFoundation
import CoreImage
import Flutter
import UIKit

typealias MediaSample = (Any, Date) -> Void

final class CameraCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
  // Serialize stops and starts across lens switches. Never block Flutter on startRunning().
  static let queue = DispatchQueue(label: "rosnect.camera")
  private let session = AVCaptureSession()
  private let output = AVCaptureVideoDataOutput()
  private let context = CIContext()
  private var interval = 0.5
  private var nextFrame = -Double.infinity
  private let receive: MediaSample
  private let failure: (String) -> Void

  init(receive: @escaping MediaSample, failure: @escaping (String) -> Void) {
    self.receive = receive
    self.failure = failure
  }

  func start(front: Bool, fps: Int) {
    let center = NotificationCenter.default
    for name in [AVCaptureSession.runtimeErrorNotification, AVCaptureSession.wasInterruptedNotification] {
      center.addObserver(self, selector: #selector(interrupted), name: name, object: session)
    }
    center.addObserver(self, selector: #selector(rotate),
                       name: UIApplication.didChangeStatusBarOrientationNotification, object: nil)
    center.addObserver(self, selector: #selector(rotate),
                       name: UIApplication.didBecomeActiveNotification, object: nil)
    let orientation = Self.orientation()
    Self.queue.async { [self] in
      interval = 1 / Double(min(5, max(1, fps)))
      guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video,
                                                position: front ? .front : .back),
            let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
        report("Selected camera unavailable.")
        return
      }
      // The microphone has an independent lifetime and owns the audio session.
      session.automaticallyConfiguresApplicationAudioSession = false
      session.addInput(input)
      session.sessionPreset = session.canSetSessionPreset(.vga640x480) ? .vga640x480 : .medium
      output.alwaysDiscardsLateVideoFrames = true
      output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
      output.setSampleBufferDelegate(self, queue: Self.queue)
      guard session.canAddOutput(output) else {
        report("Unable to capture video frames.")
        return
      }
      session.addOutput(output)
      orient(orientation)
      session.startRunning()
      if !session.isRunning { report("Camera failed to start.") }
    }
  }

  private static func orientation() -> AVCaptureVideoOrientation {
    if #available(iOS 13, *),
       let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
         .first(where: { $0.activationState == .foregroundActive }) {
      return AVCaptureVideoOrientation(rawValue: scene.interfaceOrientation.rawValue) ?? .portrait
    }
    // The existing Flutter runner uses the app delegate window without a scene manifest.
    return AVCaptureVideoOrientation(rawValue: UIApplication.shared.statusBarOrientation.rawValue) ?? .portrait
  }

  @objc private func rotate() {
    let orientation = Self.orientation()
    Self.queue.async { self.orient(orientation) }
  }

  private func orient(_ orientation: AVCaptureVideoOrientation) {
    if let connection = output.connection(with: .video), connection.isVideoOrientationSupported {
      connection.videoOrientation = orientation
    }
  }

  @objc private func interrupted() {
    report("Camera interrupted. Turn Camera off and on to retry.")
  }

  private func report(_ message: String) {
    DispatchQueue.main.async { self.failure(message) }
  }

  func captureOutput(_ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer,
                     from connection: AVCaptureConnection) {
    let stamp = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
    guard stamp.isFinite, stamp >= nextFrame, let pixels = CMSampleBufferGetImageBuffer(buffer) else {
      return
    }
    nextFrame = stamp + interval - 0.001
    let acquired = Date(timeIntervalSinceNow: stamp - CMClockGetTime(CMClockGetHostTimeClock()).seconds)
    guard let jpeg = encode(CIImage(cvPixelBuffer: pixels)) else {
      report("Cannot encode a camera frame within the 256 KiB limit.")
      return
    }
    DispatchQueue.main.async {
      self.receive(FlutterStandardTypedData(bytes: jpeg), acquired)
    }
  }

  func encode(_ image: CIImage) -> Data? {
    let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
    guard let jpeg = context.jpegRepresentation(of: image, colorSpace: CGColorSpaceCreateDeviceRGB(),
                                                options: [quality: 0.55]),
          jpeg.count <= 256 * 1024 else { return nil }
    return jpeg
  }

  func stop() {
    NotificationCenter.default.removeObserver(self)
    Self.queue.async {
      self.output.setSampleBufferDelegate(nil, queue: nil)
      self.session.stopRunning()
    }
  }
}

final class MicrophoneCapture {
  private let engine = AVAudioEngine()
  private var tapping = false
  private var interruption: NSObjectProtocol?

  func start(receive: @escaping MediaSample, failure: @escaping (String) -> Void) throws {
    let session = AVAudioSession.sharedInstance()
    try session.setCategory(.record, mode: .measurement)
    try session.setActive(true)
    let input = engine.inputNode
    let format = input.outputFormat(forBus: 0)
    guard format.channelCount > 0, format.sampleRate > 0, format.commonFormat == .pcmFormatFloat32 else {
      failure("Microphone input unavailable.")
      return
    }
    interruption = NotificationCenter.default.addObserver(
      forName: AVAudioSession.interruptionNotification, object: session, queue: .main
    ) { note in
      if note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue {
        failure("Microphone interrupted. Turn Microphone off and on to retry.")
      }
    }
    // Reduce each buffer to a level here. No audio samples are saved or sent to Dart.
    var next = 0.0
    input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, time in
      guard buffer.frameLength > 0, let channel = buffer.floatChannelData?[0] else { return }
      let now = ProcessInfo.processInfo.systemUptime
      let stamp = time.isHostTimeValid ? AVAudioTime.seconds(forHostTime: time.hostTime) : now
      guard stamp >= next else { return }
      next = stamp + 0.095
      let acquired = Date(timeIntervalSinceNow: stamp - now)
      var rms: Float = 0
      vDSP_rmsqv(channel, vDSP_Stride(buffer.stride), &rms, vDSP_Length(buffer.frameLength))
      guard rms.isFinite else { return }
      let level = Self.level(Double(rms))
      DispatchQueue.main.async { receive(level, acquired) }
    }
    tapping = true
    try engine.start()
  }

  static func level(_ rms: Double) -> [String: Double] {
    ["rms": rms, "dbfs": 20 * log10(max(rms, 0.000001))]
  }

  func stop() {
    if let observer = interruption { NotificationCenter.default.removeObserver(observer) }
    if tapping { engine.inputNode.removeTap(onBus: 0) }
    engine.stop()
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }
}
