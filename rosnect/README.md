# Rosnect

Rosnect connects Android and iOS devices to ROS 2 through the Flutter ROS2 Embedded Bridge Client. See [the package README](../README.md) for the MQTT contract and host setup.

## Run on an iPhone or iPad

1. On a Mac with Flutter and Xcode, run `flutter pub get` from this directory. Open `ios/Runner.xcworkspace` in Xcode. Select the Runner target, check the signing team and use an available bundle identifier.
2. Select your connected device. Run from Xcode or use `flutter run --release -d <device-id>`. To compile without signing, run `flutter build ios --release --no-codesign`. The unsigned build needs signing before installation.
3. Start the ROS bridge with `config_source:=device` and JSON encoding. Set the same broker, domain and connection ID in Rosnect. Give each simultaneously connected phone its own ID and corresponding bridge. Allow Local Network access when connecting to a LAN broker.
4. Enable Accelerometer. Wait for the ROS interface acknowledgement and check the topic shown in Sensor settings with `ros2 topic echo <topic>`. A stationary face-up phone should read approximately +9.81 m/s² on Z. Add a `robot.status` String subscription and send a reply on the exact topic displayed by the app.
5. Test each available sensor on the device. Switch camera lenses and frame rates, check the JPEG preview and ROS output, then lock and unlock the device. Capture should stop in the background and resume when connected and acknowledged. After a denied permission, open Settings from Sensors, allow access and toggle the sensor off and on.

The simulator can exercise the UI, touch, MQTT and channel handling. Use physical hardware for motion, camera, microphone, pressure, location accuracy and battery validation.

## iOS sensor support

| Input | Behavior |
|---|---|
| Accelerometer, gyroscope, magnetometer, barometer | Core Motion supplies available readings. The bridge receives the same SI units and ROS types as on Android. |
| Location | Uses foreground Core Location fixes. WGS84 ellipsoid altitude is included on iOS 15+ when vertical accuracy is valid. |
| Camera | Front or rear JPEG preview and `CompressedImage` at 1, 2 or 5 FPS, with a 256 KiB frame limit. |
| LiDAR | On supported iPhones and iPads, streams a 3D XYZ cloud and displays a local depth preview. |
| Microphone | Sends RMS and dBFS only. Audio samples stay on the device. |
| Battery | Sends available charge fraction and charging status as JSON in `std_msgs/msg/String`. The host requires voltage for `BatteryState`, which UIKit does not supply. Android keeps `BatteryState`. |
| Touch | Uses the same normalized Flutter touch pad as Android. |
| Ambient light | Unavailable. Apple's [SensorKit entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.sensorkit.reader.allow) requires an approved research study. |

## Stream LiDAR to RViz

Rebuild and source the [ROS bridge](https://github.com/rosnect/ros2embedded) with PointCloud2 support first. Older bridges reject the whole interface update when LiDAR is included.

Rosnect shows the LiDAR tile only when [ARKit scene depth](https://developer.apple.com/documentation/arkit/arconfiguration/framesemantics-swift.struct/scenedepth) is available on iOS 14 or later. Turn off Camera, enable LiDAR and grant camera access. The two modes share camera hardware. Open the tile to see the depth map and depth range. The preview stays on the device.

In RViz, set Fixed Frame to `phone_lidar_optical`, add a PointCloud2 display and select the topic shown in Sensor settings. For `phone_1` in domain 7 the topic is `/ros2embedded/domain_7/connection_phone_5f1/lidar/points`. Use the AxisColor transformer with Z for depth. Move an object toward the scanner to check that Z decreases.

Rosnect sends up to two clouds per second with up to 12,288 points per cloud. Each frame uses the camera's native optical axes in metres, with X right, Y down and Z forward. The cloud moves with the phone. No world pose or accumulated map is published.

## Using Rosnect

The Sensors screen uses two columns of compact tiles. Switches control sharing; tap a tile to open its readings, 30-second time-series graph, camera preview or touch pad. Motion plots show X/Y/Z together. GPS, battery and microphone graphs offer a measurement selector. ROS identifiers and topics are under Sensor settings.

Displayed measurements use four significant digits, with six decimal places for GPS coordinates. This formatting does not round outgoing ROS payloads. Plot history is bounded to 30 seconds and 600 samples per sensor.

Use the sun/moon toggle in the header to switch between light and dark themes. The selected theme is remembered on Android and iOS. Rosnect uses original geometric icons, a circular logo that inverts for the light theme, and a lowercase wordmark. Connections, Sensors and Subscribe share the same monochrome card layout.

Inside motion/touch details, the axis chips independently select X/Y/Z (X/Y for touch). Any combination, including all hidden, is supported; All axes restores every line. Axis colors stay consistent when isolating a line. These controls only affect the on-screen graph and readings; all enabled sensor data continues to reach ROS.
