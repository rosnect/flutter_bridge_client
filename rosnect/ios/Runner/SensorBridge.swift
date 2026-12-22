// Copyright 2026 Rosnect contributors.
// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import CoreLocation
import CoreMotion
import Flutter
import UIKit

/// Main-thread owner of the same channels and sample shapes used by Android.
final class SensorBridge: NSObject, FlutterStreamHandler, CLLocationManagerDelegate {
  private let motion = CMMotionManager()
  private let altimeter = CMAltimeter()
  private var location: CLLocationManager?
  private var locationStart = Date.distantFuture
  private var camera: CameraCapture?
  private var lidar: LidarCapture?
  private var microphone: MicrophoneCapture?
  private var sink: FlutterEventSink?
  // A stopped stream may still have queued samples or a pending permission reply.
  private var active: [String: UUID] = [:]
  private var pending: [String: FlutterResult] = [:]

  func register(with messenger: FlutterBinaryMessenger) {
    FlutterEventChannel(name: "rosnect/sensor_events", binaryMessenger: messenger)
      .setStreamHandler(self)
    FlutterMethodChannel(name: "rosnect/sensors", binaryMessenger: messenger)
      .setMethodCallHandler(handle)
    NotificationCenter.default.addObserver(
      self, selector: #selector(stopAll), name: UIApplication.didEnterBackgroundNotification,
      object: nil)
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink)
    -> FlutterError? {
    sink = events
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    stopAll()
    sink = nil
    return nil
  }

  var capabilities: [String: Bool] {
    [
      "accelerometer": motion.isAccelerometerAvailable,
      "gyroscope": motion.isGyroAvailable,
      "magnetometer": motion.isMagnetometerAvailable,
      "barometer": CMAltimeter.isRelativeAltitudeAvailable(),
      "light": false,
      "location": true,
      "camera": AVCaptureDevice.default(for: .video) != nil,
      "lidar": LidarCapture.supported,
      "microphone": AVCaptureDevice.default(for: .audio) != nil,
      "battery": true,
      "touch": true
    ]
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    let kind = args["kind"] as? String ?? ""
    switch call.method {
    case "capabilities":
      result(capabilities)
    case "settings":
      UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!)
      result(nil)
    case "stop":
      stop(kind)
      result(nil)
    case "stopAll":
      stopAll()
      result(nil)
    case "start":
      guard capabilities[kind] == true, UIApplication.shared.applicationState != .background else {
        result(FlutterError(code: "unavailable", message: "Sensor unavailable.", details: nil))
        return
      }
      if (kind == "lidar" && active["camera"] != nil) ||
          (kind == "camera" && active["lidar"] != nil) {
        result(FlutterError(code: "busy", message: "Camera and LiDAR share the same camera.", details: nil))
        return
      }
      stop(kind)
      let id = UUID()
      active[kind] = id
      pending[kind] = result
      switch kind {
      case "camera", "lidar", "microphone":
        let media: AVMediaType = kind == "microphone" ? .audio : .video
        AVCaptureDevice.requestAccess(for: media) { [weak self] granted in
          DispatchQueue.main.async {
            guard let self = self, self.active[kind] == id else { return }
            guard granted else {
              let permission = media == .audio ? "microphone" : "camera"
              self.fail(kind, "Allow \(permission) access in Settings, then enable it again.")
              return
            }
            self.startMedia(kind, id: id, args: args)
          }
        }
        return
      case "location":
        let manager = CLLocationManager()
        location = manager
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        if #available(iOS 14, *) {
          authorize(manager, status: manager.authorizationStatus)
        } else {
          authorize(manager, status: CLLocationManager.authorizationStatus())
        }
        return
      case "battery":
        let device = UIDevice.current
        device.isBatteryMonitoringEnabled = true
        for name in [UIDevice.batteryLevelDidChangeNotification, UIDevice.batteryStateDidChangeNotification] {
          NotificationCenter.default.addObserver(
            self, selector: #selector(batteryChanged), name: name, object: device)
        }
        batteryChanged()
      case "touch":
        break // The Flutter touch pad produces these events.
      default:
        startMotion(kind, id: id)
      }
      pending.removeValue(forKey: kind)?(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func emit(_ kind: String, _ value: Any, at date: Date = Date()) {
    guard active[kind] != nil else { return }
    sink?(["kind": kind, "value": value, "timestamp_unix_ms": Int64(date.timeIntervalSince1970 * 1000)])
  }

  private func fail(_ kind: String, _ message: String) {
    let result = pending.removeValue(forKey: kind)
    stop(kind)
    if let result = result {
      result(FlutterError(code: "capture_error", message: message, details: nil))
    } else {
      sink?(["kind": kind, "error": message])
    }
  }

  private func startMotion(_ kind: String, id: UUID) {
    func sample(_ data: CMLogItem?, _ error: Error?, _ values: [Double]?) {
      guard active[kind] == id else { return }
      if let error = error {
        fail(kind, error.localizedDescription)
      } else if let data = data, let values = values, values.allSatisfy({ $0.isFinite }) {
        let acquired = Date(timeIntervalSinceNow: data.timestamp - ProcessInfo.processInfo.systemUptime)
        emit(kind, values, at: acquired)
      }
    }
    switch kind {
    case "accelerometer":
      motion.accelerometerUpdateInterval = 0.1
      motion.startAccelerometerUpdates(to: .main) { data, error in
        sample(data, error, data.map { Self.acceleration($0.acceleration) })
      }
    case "gyroscope":
      motion.gyroUpdateInterval = 0.1
      motion.startGyroUpdates(to: .main) { data, error in
        sample(data, error, data.map { [$0.rotationRate.x, $0.rotationRate.y, $0.rotationRate.z] })
      }
    case "magnetometer":
      motion.magnetometerUpdateInterval = 0.1
      motion.startMagnetometerUpdates(to: .main) { data, error in
        sample(data, error, data.map { [$0.magneticField.x, $0.magneticField.y, $0.magneticField.z] })
      }
    case "barometer":
      altimeter.startRelativeAltitudeUpdates(to: .main) { data, error in
        // Core Motion reports kPa. The shared Dart decoder expects hPa.
        sample(data, error, data.map { [$0.pressure.doubleValue * 10] })
      }
    default:
      fail(kind, "Unsupported sensor.")
    }
  }

  static func acceleration(_ g: CMAcceleration) -> [Double] {
    // Core Motion reports -1 g along Z at rest face up. Match Android/ROS specific force.
    [g.x, g.y, g.z].map { -9.80665 * $0 }
  }

  @objc private func batteryChanged() {
    let device = UIDevice.current
    var value: [String: Any] = [:]
    switch device.batteryState {
    case .charging: value["power_supply_status"] = 1
    case .unplugged: value["power_supply_status"] = 2
    case .full: value["power_supply_status"] = 4
    default: value["power_supply_status"] = 0
    }
    if device.batteryLevel >= 0 { value["percentage"] = Double(device.batteryLevel) }
    emit("battery", value)
  }

  @available(iOS 14, *)
  func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
    authorize(manager, status: manager.authorizationStatus)
  }

  func locationManager(_ manager: CLLocationManager, didChangeAuthorization status: CLAuthorizationStatus) {
    if #available(iOS 14, *) { return }
    authorize(manager, status: status)
  }

  private func authorize(_ manager: CLLocationManager, status: CLAuthorizationStatus) {
    guard manager === location else { return }
    switch status {
    case .notDetermined:
      manager.requestWhenInUseAuthorization()
    case .authorizedAlways, .authorizedWhenInUse:
      guard pending["location"] != nil else { return }
      locationStart = Date()
      manager.startUpdatingLocation()
      pending.removeValue(forKey: "location")?(nil)
    default:
      fail("location", "Allow location access in Settings, then enable it again.")
    }
  }

  func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
    guard manager === location, let fix = locations.last, fix.timestamp >= locationStart,
          fix.horizontalAccuracy >= 0, CLLocationCoordinate2DIsValid(fix.coordinate) else { return }
    var value = [
      "latitude": fix.coordinate.latitude, "longitude": fix.coordinate.longitude,
      "accuracy": fix.horizontalAccuracy
    ]
    if #available(iOS 15, *), fix.verticalAccuracy > 0 {
      value["altitude"] = fix.ellipsoidalAltitude
    }
    if fix.speed >= 0 { value["speed"] = fix.speed }
    emit("location", value, at: fix.timestamp)
  }

  func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
    guard manager === location, (error as? CLError)?.code != .locationUnknown else { return }
    fail("location", error.localizedDescription)
  }

  private func startMedia(_ kind: String, id: UUID, args: [String: Any]) {
    let receive: MediaSample = { [weak self] value, date in
      guard let self = self, self.active[kind] == id else { return }
      self.emit(kind, value, at: date)
    }
    let failure: (String) -> Void = { [weak self] message in
      guard let self = self, self.active[kind] == id else { return }
      self.fail(kind, message)
    }
    if kind == "lidar" {
      let capture = LidarCapture(receive: receive, failure: failure)
      lidar = capture
      capture.start()
    } else if kind == "camera" {
      let capture = CameraCapture(receive: receive, failure: failure)
      camera = capture
      capture.start(front: args["front"] as? Bool ?? false, fps: args["fps"] as? Int ?? 2)
    } else {
      let capture = MicrophoneCapture()
      microphone = capture
      do {
        try capture.start(receive: receive, failure: failure)
      } catch {
        failure(error.localizedDescription)
      }
    }
    pending.removeValue(forKey: kind)?(nil)
  }

  @objc private func stopAll() {
    for kind in Array(active.keys) { stop(kind) }
  }

  private func stop(_ kind: String) {
    guard active.removeValue(forKey: kind) != nil else { return }
    pending.removeValue(forKey: kind)?(nil)
    switch kind {
    case "accelerometer": motion.stopAccelerometerUpdates()
    case "gyroscope": motion.stopGyroUpdates()
    case "magnetometer": motion.stopMagnetometerUpdates()
    case "barometer": altimeter.stopRelativeAltitudeUpdates()
    case "location":
      location?.delegate = nil
      location?.stopUpdatingLocation()
      location = nil
    case "battery":
      NotificationCenter.default.removeObserver(self, name: UIDevice.batteryLevelDidChangeNotification, object: UIDevice.current)
      NotificationCenter.default.removeObserver(self, name: UIDevice.batteryStateDidChangeNotification, object: UIDevice.current)
      UIDevice.current.isBatteryMonitoringEnabled = false
    case "camera":
      camera?.stop()
      camera = nil
    case "lidar":
      lidar?.stop()
      lidar = nil
    case "microphone":
      microphone?.stop()
      microphone = nil
    default: break
    }
  }
}
