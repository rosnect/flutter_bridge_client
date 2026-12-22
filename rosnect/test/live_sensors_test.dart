// Copyright 2026 Rosnect contributors.
// SPDX-License-Identifier: Apache-2.0

import 'dart:async';
import 'dart:convert';
import 'dart:ui' show AppLifecycleState;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ros2_embedded_bridge_client/ros2_embedded_bridge_client.dart';
import 'package:rosnect/live_sensors.dart';

class _Transport
    implements BridgeConnectionHandler, BridgeConfigurationChannel {
  final control = StreamController<Map<String, Object?>>.broadcast();
  final sent = <BridgePayload>[];
  late Map<String, Object?> snapshot;

  @override
  bool isConnected = false;
  @override
  Stream<BridgeConnectionStatus> get connectionChanges => const Stream.empty();
  @override
  Stream<BridgePayload> get messages => const Stream.empty();
  @override
  Stream<Map<String, Object?>> get configurationMessages => control.stream;
  @override
  Future<void> connect(ConnectionConfig config) async {
    isConnected = true;
  }

  @override
  Future<void> disconnect() async {
    isConnected = false;
  }

  @override
  Future<void> send(BridgePayload payload) async => sent.add(payload);
  @override
  Future<void> sendConfiguration(Map<String, Object?> value) async {
    snapshot = value;
  }
}

void main() {
  testWidgets(
      'LiDAR needs hardware, exclusive camera access and a matching ACK',
      (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    const events = MethodChannel('rosnect/sensor_events');
    const methods = MethodChannel('rosnect/sensors');
    final started = <String>[];
    messenger.setMockMethodCallHandler(events, (_) async => null);
    messenger.setMockMethodCallHandler(methods, (call) async {
      if (call.method == 'capabilities') {
        return {'camera': true, 'lidar': false};
      }
      if (call.method == 'start') started.add(call.arguments['kind'] as String);
      return null;
    });
    final handler = _Transport();
    final session = ConnectionSession(factory: (_) => handler);
    final live = LiveSensors(session, operatingSystem: 'ios');
    const lidar = PhoneSensorKind.lidar;
    await tester.pump();
    await live.enable(lidar, true);
    expect(live.sensors[lidar]!.enabled, isFalse);
    live.available[lidar] = true;
    await live.enable(lidar, true);
    await live.enable(PhoneSensorKind.camera, true);
    expect(live.sensors[PhoneSensorKind.camera]!.enabled, isFalse);
    await session.connect(const ConnectionConfig(
        connectionId: 'phone',
        domainId: 7,
        transport: BridgeTransport.mqtt,
        host: 'localhost'));
    await tester.pump();
    expect(started, isEmpty);
    expect((handler.snapshot['bindings'] as List).single, {
      'identifier': 'phone.lidar',
      'direction': 'DEVICE_TO_ROS',
      'ros_topic': 'lidar/points',
      'value_type': 'JSON',
      'ros_message_type': 'sensor_msgs/msg/PointCloud2',
    });
    handler.control.add(
        {...handler.snapshot, 'accepted': true, '_control': 'config_status'});
    await tester.pump();
    expect(started, ['lidar']);
    const xyz = 'AACAPwAAAMAAAEBA';
    await messenger.handlePlatformMessage(
        events.name,
        const StandardMethodCodec().encodeSuccessEnvelope({
          'kind': 'lidar',
          'timestamp_unix_ms': 1234,
          'value': {
            'xyz': base64Decode(xyz),
            'count': 1,
            'nearest': 3.0,
            'farthest': 3.0,
            'preview': Uint8List(20)
          },
        }),
        (_) {});
    await tester.pump();
    expect(handler.sent.single.value, {
      'header': {
        'frame_id': 'phone_lidar_optical',
        'stamp': {'sec': 1, 'nanosec': 234000000}
      },
      'xyz_base64': xyz,
    });
    expect(live.history[lidar]!.samples.single.values['Nearest depth'], 3);
    expect(() => sensorRosValue(lidar, {'xyz': Uint8List(13)}, 1),
        throwsFormatException);
    await live.enable(lidar, false);
    expect(live.latest[lidar], isNull);
    expect(live.captureConflict(PhoneSensorKind.camera), isNull);
    live.dispose();
    session.dispose();
    await handler.control.close();
  });

  for (final platform in ['ios', 'android']) {
    testWidgets(
        '$platform capture waits for ACK and publishes the advertised battery schema',
        (tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      const events = MethodChannel('rosnect/sensor_events');
      const methods = MethodChannel('rosnect/sensors');
      final calls = <String>[];
      messenger.setMockMethodCallHandler(events, (_) async => null);
      messenger.setMockMethodCallHandler(methods, (call) async {
        calls.add(call.method);
        if (call.method == 'capabilities') {
          return {'battery': true, 'light': platform == 'android'};
        }
        return null;
      });

      final handler = _Transport();
      final session = ConnectionSession(factory: (_) => handler);
      final live = LiveSensors(session, operatingSystem: platform);
      await tester.pump();
      expect(live.available[PhoneSensorKind.battery], true);
      expect(live.available[PhoneSensorKind.light], platform == 'android');
      await live.enable(PhoneSensorKind.battery, true);
      await session.connect(const ConnectionConfig(
          connectionId: 'phone',
          domainId: 7,
          transport: BridgeTransport.mqtt,
          host: 'localhost'));
      await tester.pump();
      final binding = (handler.snapshot['bindings'] as List).single as Map;
      expect(
          binding['ros_message_type'],
          platform == 'ios'
              ? 'std_msgs/msg/String'
              : 'sensor_msgs/msg/BatteryState');
      expect(calls, ['capabilities']);

      handler.control.add(
          {...handler.snapshot, 'accepted': true, '_control': 'config_status'});
      await tester.pump();
      expect(calls.last, 'start');
      if (platform == 'ios') {
        live.didChangeAppLifecycleState(AppLifecycleState.inactive);
        live.didChangeAppLifecycleState(AppLifecycleState.resumed);
        await tester.pump();
        expect(calls.where((m) => m == 'start'), hasLength(1));
      }

      Future<void> sample() async {
        await messenger.handlePlatformMessage(
            events.name,
            const StandardMethodCodec().encodeSuccessEnvelope({
              'kind': 'battery',
              'timestamp_unix_ms': 1234,
              'value': {
                'percentage': 0.6,
                'power_supply_status': 2,
                if (platform == 'android') 'voltage': 3.9
              },
            }),
            (_) {});
        await tester.pump();
      }

      await sample();
      final value = handler.sent.single.value as Map;
      expect(value['percentage'], 0.6);
      expect(value.containsKey('voltage'), platform == 'android');
      expect(
          (value['header'] as Map)['stamp'], {'sec': 1, 'nanosec': 234000000});
      live.didChangeAppLifecycleState(AppLifecycleState.paused);
      await tester.pump();
      expect(calls.last, 'stop');
      await sample();
      expect(handler.sent, hasLength(1));
      live.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await tester.pump();
      expect(calls.last, 'start');
      live.dispose();
      await tester.pump();
      expect(calls.last, 'stopAll');
      session.dispose();
      await handler.control.close();
    });
  }
}
