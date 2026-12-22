// Copyright 2026 Rosnect contributors.
// SPDX-License-Identifier: Apache-2.0

import CoreImage
import CoreMotion
import simd
import Flutter
import UIKit
import XCTest
@testable import Runner

final class RunnerTests: XCTestCase {
  func testPortraitFrameIsBoundedDecodableJPEG() throws {
    let camera = CameraCapture(receive: { _, _ in }, failure: { XCTFail($0) })
    let frame = CIImage(color: CIColor(red: 0.1, green: 0.2, blue: 0.3))
      .cropped(to: CGRect(x: 0, y: 0, width: 480, height: 640))
    let jpeg = try XCTUnwrap(camera.encode(frame))
    XCTAssertTrue(jpeg.starts(with: [0xff, 0xd8]))
    XCTAssertLessThanOrEqual(jpeg.count, 256 * 1024)
    XCTAssertEqual(UIImage(data: jpeg)?.size, CGSize(width: 480, height: 640))
  }

  func testAccelerationMatchesAndroidSpecificForce() {
    let x = SensorBridge.acceleration(CMAcceleration(x: 0.5, y: -0.5, z: -1))
    XCTAssertEqual(x, [-4.903325, 4.903325, 9.80665])
  }

  func testMicrophoneOnlyExportsLevels() {
    XCTAssertEqual(MicrophoneCapture.level(0), ["rms": 0, "dbfs": -120])
    XCTAssertEqual(MicrophoneCapture.level(0.5)["dbfs"]!, -6.0206, accuracy: 0.0001)
  }

  func testSensorInventoryAndUnsupportedLight() {
    let bridge = SensorBridge()
    XCTAssertEqual(Set(bridge.capabilities.keys), [
      "accelerometer", "gyroscope", "magnetometer", "barometer", "light",
      "location", "camera", "microphone", "battery", "touch", "lidar"
    ])
    XCTAssertEqual(bridge.capabilities["light"], false)
    #if targetEnvironment(simulator)
    XCTAssertEqual(bridge.capabilities["lidar"], false)
    bridge.handle(FlutterMethodCall(methodName: "start", arguments: ["kind": "lidar"])) {
      XCTAssertEqual(($0 as? FlutterError)?.code, "unavailable")
    }
    #endif
    let start = FlutterMethodCall(methodName: "start", arguments: ["kind": "light"])
    let rejected = expectation(description: "Unsupported sensor rejected")
    bridge.handle(start) { reply in
      XCTAssertEqual((reply as? FlutterError)?.code, "unavailable")
      rejected.fulfill()
    }
    wait(for: [rejected], timeout: 1)
  }

  func testLidarUnprojectsWithScaledIntrinsicsAndSkipsInvalidPixels() throws {
    var buffer: CVPixelBuffer?
    XCTAssertEqual(CVPixelBufferCreate(nil, 3, 2, kCVPixelFormatType_DepthFloat32, nil, &buffer), kCVReturnSuccess)
    let depth = try XCTUnwrap(buffer)
    XCTAssertEqual(CVPixelBufferLockBaseAddress(depth, []), kCVReturnSuccess)
    let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(depth))
    let samples: [[Float]] = [[.nan, 0, 3], [.infinity, 2, -1]]
    for (v, row) in samples.enumerated() {
      let pointer = base.advanced(by: v * CVPixelBufferGetBytesPerRow(depth))
        .assumingMemoryBound(to: Float.self)
      for (u, z) in row.enumerated() { pointer[u] = z }
    }
    CVPixelBufferUnlockBaseAddress(depth, [])
    let k = simd_float3x3(columns: (SIMD3(6, 0, 0), SIMD3(0, 3, 0), SIMD3(2, 2, 1)))
    let sample = try XCTUnwrap(LidarCapture.project(depth, intrinsics: k, resolution: CGSize(width: 6, height: 4)))
    XCTAssertEqual(sample["count"] as? Int, 2)
    XCTAssertEqual(sample["nearest"] as? Double, 2)
    XCTAssertEqual(sample["farthest"] as? Double, 3)
    let cloud = try XCTUnwrap(sample["xyz"] as? FlutterStandardTypedData)
    XCTAssertEqual(cloud.data.base64EncodedString(), "AACAPwAAAMAAAEBAAAAAAAAAAAAAAABA")
    let preview = try XCTUnwrap(sample["preview"] as? FlutterStandardTypedData)
    XCTAssertEqual(UIImage(data: preview.data)?.size, CGSize(width: 3, height: 2))
  }

  func testBatteryChannelAndCleanup() {
    let bridge = SensorBridge()
    var event: [String: Any]?
    _ = bridge.onListen(withArguments: nil) { event = $0 as? [String: Any] }
    defer { _ = bridge.onCancel(withArguments: nil) }
    bridge.handle(FlutterMethodCall(methodName: "start", arguments: ["kind": "battery"])) {
      XCTAssertNil($0)
    }
    XCTAssertEqual(event?["kind"] as? String, "battery")
    XCTAssertNotNil(event?["timestamp_unix_ms"] as? Int64)
    let value = event?["value"] as? [String: Any]
    XCTAssertNotNil(value?["power_supply_status"])
    XCTAssertNil(value?["voltage"])
    bridge.handle(FlutterMethodCall(methodName: "stopAll", arguments: nil)) { XCTAssertNil($0) }
    event = nil
    NotificationCenter.default.post(name: UIDevice.batteryLevelDidChangeNotification, object: UIDevice.current)
    XCTAssertNil(event)
  }
}
