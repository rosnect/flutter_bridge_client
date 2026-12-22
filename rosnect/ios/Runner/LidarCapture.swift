// Copyright 2026 Rosnect contributors.
// SPDX-License-Identifier: Apache-2.0

import ARKit
import Flutter
import UIKit

final class LidarCapture: NSObject, ARSessionDelegate {
  static var supported: Bool {
    #if targetEnvironment(simulator)
    return false
    #else
    guard #available(iOS 14, *) else { return false }
    return ARWorldTrackingConfiguration.isSupported &&
      ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
    #endif
  }

  private let session = ARSession()
  private let receive: MediaSample
  private let failure: (String) -> Void
  private var nextFrame = 0.0

  init(receive: @escaping MediaSample, failure: @escaping (String) -> Void) {
    self.receive = receive
    self.failure = failure
  }

  func start() {
    guard #available(iOS 14, *), Self.supported else {
      failure("LiDAR scene depth unavailable.")
      return
    }
    // Serialize ownership of the rear camera with the existing video capture queue.
    CameraCapture.queue.async { [self] in
      session.delegateQueue = CameraCapture.queue
      session.delegate = self
      let config = ARWorldTrackingConfiguration()
      config.frameSemantics = [.sceneDepth]
      session.run(config)
    }
  }

  func stop() {
    CameraCapture.queue.async {
      self.session.delegate = nil
      self.session.pause()
    }
  }

  func session(_ session: ARSession, didFailWithError error: Error) {
    DispatchQueue.main.async { self.failure(error.localizedDescription) }
  }

  func sessionWasInterrupted(_ session: ARSession) {
    DispatchQueue.main.async { self.failure("LiDAR interrupted. Turn LiDAR off and on to retry.") }
  }

  func session(_ session: ARSession, didUpdate frame: ARFrame) {
    guard #available(iOS 14, *), frame.timestamp >= nextFrame,
          let depth = frame.sceneDepth else { return }
    nextFrame = frame.timestamp + 0.5
    let acquired = Date(timeIntervalSinceNow: frame.timestamp - ProcessInfo.processInfo.systemUptime)
    guard let sample = Self.project(depth.depthMap, intrinsics: frame.camera.intrinsics,
                                    resolution: frame.camera.imageResolution) else { return }
    // Release ARFrame on this queue. Only the sampled cloud and preview go to Flutter.
    DispatchQueue.main.async { self.receive(sample, acquired) }
  }

  /// Unproject depth pixels using the rear camera calibration in its native image orientation.
  /// The ROS optical frame has X right, Y down, Z forward, independent of screen rotation.
  static func project(_ depth: CVPixelBuffer, intrinsics k: simd_float3x3,
                      resolution: CGSize) -> [String: Any]? {
    guard CVPixelBufferGetPixelFormatType(depth) == kCVPixelFormatType_DepthFloat32,
          CVPixelBufferLockBaseAddress(depth, .readOnly) == kCVReturnSuccess else { return nil }
    defer { CVPixelBufferUnlockBaseAddress(depth, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(depth) else { return nil }
    let width = CVPixelBufferGetWidth(depth)
    let height = CVPixelBufferGetHeight(depth)
    let rowBytes = CVPixelBufferGetBytesPerRow(depth)
    let sx = Float(resolution.width) / Float(width)
    let sy = Float(resolution.height) / Float(height)
    guard sx > 0, sy > 0, k[0][0] > 0, k[1][1] > 0 else { return nil }

    // At most 12,288 packed XYZ samples, 192 KiB after Base64.
    let step = max(1, (width + 127) / 128, (height + 95) / 96)
    let cols = (width + step - 1) / step
    let rows = (height + step - 1) / step
    var points = [Float]()
    points.reserveCapacity(rows * cols * 3)
    var gray = [UInt8](repeating: 0, count: cols * rows)
    var nearest = Float.infinity
    var farthest: Float = 0
    for v in stride(from: 0, to: height, by: step) {
      let row = base.advanced(by: v * rowBytes).assumingMemoryBound(to: Float.self)
      for u in stride(from: 0, to: width, by: step) {
        let z = row[u]
        guard z.isFinite, z > 0 else { continue }
        let x = (Float(u) * sx - k[2][0]) * z / k[0][0]
        let y = (Float(v) * sy - k[2][1]) * z / k[1][1]
        guard x.isFinite, y.isFinite else { continue }
        points.append(x)
        points.append(y)
        points.append(z)
        nearest = min(nearest, z)
        farthest = max(farthest, z)
        gray[(v / step) * cols + u / step] = UInt8(255 - min(230, z * 46))
      }
    }
    guard !points.isEmpty else { return nil }
    // iOS uses little-endian IEEE 754 Float. A flat array avoids SIMD3 padding.
    let bytes = points.withUnsafeBytes { Data($0) }
    var sample: [String: Any] = [
      "xyz": FlutterStandardTypedData(bytes: bytes), "count": points.count / 3,
      "nearest": Double(nearest), "farthest": Double(farthest)
    ]
    if let provider = CGDataProvider(data: Data(gray) as CFData),
       let image = CGImage(width: cols, height: rows, bitsPerComponent: 8, bitsPerPixel: 8,
                           bytesPerRow: cols, space: CGColorSpaceCreateDeviceGray(),
                           bitmapInfo: CGBitmapInfo(rawValue: 0), provider: provider,
                           decode: nil, shouldInterpolate: false, intent: .defaultIntent),
       let png = UIImage(cgImage: image).pngData() {
      sample["preview"] = FlutterStandardTypedData(bytes: png)
    }
    return sample
  }
}
