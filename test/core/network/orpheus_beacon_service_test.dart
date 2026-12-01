import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:orpheus/core/network/local_sync_client.dart';
import 'package:orpheus/core/network/orpheus_beacon_service.dart';

void main() {
  group('DiscoveredNode Parsing and Model', () {
    final senderIp = InternetAddress('192.168.1.100');

    test('parses valid beacon JSON correctly', () {
      final validJson = jsonEncode({
        'service': 'orpheus-sync',
        'version': '1.0.0',
        'device_id': 'fedora-desktop-uuid-42',
        'device_name': 'Aldo-Fedora-Workstation',
        'platform': 'linux',
        'port': 50505,
      });

      final node = DiscoveredNode.parse(
        rawBytes: utf8.encode(validJson),
        senderAddress: senderIp,
      );

      expect(node, isNotNull);
      expect(node!.deviceId, equals('fedora-desktop-uuid-42'));
      expect(node.deviceName, equals('Aldo-Fedora-Workstation'));
      expect(node.platform, equals('linux'));
      expect(node.port, equals(50505));
      expect(node.address.address, equals('192.168.1.100'));
      expect(node.version, equals('1.0.0'));
      expect(node.baseUrl, equals('http://192.168.1.100:50505'));
    });

    test('serializes back to JSON matching spec format', () {
      final node = DiscoveredNode(
        deviceId: 'macbook-uuid-99',
        deviceName: 'Aldo-MacBook',
        platform: 'macos',
        port: 50505,
        address: senderIp,
        version: '1.0.0',
        lastSeen: DateTime(2026, 10, 24),
      );

      final json = node.toJson();
      expect(json['service'], equals('orpheus-sync'));
      expect(json['version'], equals('1.0.0'));
      expect(json['device_id'], equals('macbook-uuid-99'));
      expect(json['device_name'], equals('Aldo-MacBook'));
      expect(json['platform'], equals('macos'));
      expect(json['port'], equals(50505));
    });

    test('discards non-orpheus services', () {
      final invalidJson = jsonEncode({
        'service': 'other-service',
        'version': '1.0.0',
        'device_id': 'some-id',
        'device_name': 'Some-Device',
        'platform': 'android',
        'port': 8080,
      });

      final node = DiscoveredNode.parse(
        rawBytes: utf8.encode(invalidJson),
        senderAddress: senderIp,
      );

      expect(node, isNull);
    });

    test('discards malformed JSON string or invalid byte sequence', () {
      final node = DiscoveredNode.parse(
        rawBytes: [0xFF, 0xFE, 0x00],
        senderAddress: senderIp,
      );
      expect(node, isNull);

      final malformedNode = DiscoveredNode.parse(
        rawBytes: utf8.encode('{ "service": "orpheus-sync", incomplete...'),
        senderAddress: senderIp,
      );
      expect(malformedNode, isNull);
    });

    test('discards payload missing mandatory fields or invalid port', () {
      final missingFields = jsonEncode({
        'service': 'orpheus-sync',
        'device_name': 'Incomplete-Device',
      });
      expect(
        DiscoveredNode.parse(
          rawBytes: utf8.encode(missingFields),
          senderAddress: senderIp,
        ),
        isNull,
      );

      final invalidPortJson = jsonEncode({
        'service': 'orpheus-sync',
        'device_id': 'id-1',
        'device_name': 'Dev',
        'platform': 'linux',
        'port': -5,
      });
      expect(
        DiscoveredNode.parse(
          rawBytes: utf8.encode(invalidPortJson),
          senderAddress: senderIp,
        ),
        isNull,
      );

      final portTooHighJson = jsonEncode({
        'service': 'orpheus-sync',
        'device_id': 'id-1',
        'device_name': 'Dev',
        'platform': 'linux',
        'port': 70000,
      });
      expect(
        DiscoveredNode.parse(
          rawBytes: utf8.encode(portTooHighJson),
          senderAddress: senderIp,
        ),
        isNull,
      );
    });
  });

  group('OrpheusBeaconService Discovery Lifecycle & Networking', () {
    const testPort = 42499;

    test('filters out announcements from own deviceId', () async {
      final service = OrpheusBeaconService(
        deviceId: 'self-device-123',
        deviceName: 'Self-Node',
        platform: 'linux',
      );

      await service.startListening(
        beaconPort: testPort,
        bindAddress: InternetAddress.loopbackIPv4,
      );

      bool emitted = false;
      service.onNodeDiscovered.listen((_) => emitted = true);

      // Simulate sending own beacon to listener
      final ownPayload = jsonEncode({
        'service': 'orpheus-sync',
        'version': '1.0.0',
        'device_id': 'self-device-123',
        'device_name': 'Self-Node',
        'platform': 'linux',
        'port': 50505,
      });

      final sender = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
      sender.send(
        utf8.encode(ownPayload),
        InternetAddress.loopbackIPv4,
        testPort,
      );
      sender.close();

      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(emitted, isFalse);
      expect(service.activeNodes, isEmpty);

      await service.dispose();
    });

    test('discovers remote peer over loopback datagram socket', () async {
      final listenerService = OrpheusBeaconService(
        deviceId: 'client-phone-id',
        deviceName: 'Android-Pixel-8',
        platform: 'android',
      );

      final hostService = OrpheusBeaconService(
        deviceId: 'server-desktop-id',
        deviceName: 'Fedora-Desktop',
        platform: 'linux',
        serverPort: 50505,
      );

      await listenerService.startListening(
        beaconPort: testPort + 1,
        bindAddress: InternetAddress.loopbackIPv4,
      );

      final discoveredFuture = listenerService.onNodeDiscovered.first;

      await hostService.startAnnouncing(
        beaconPort: testPort + 1,
        broadcastAddress: InternetAddress.loopbackIPv4,
        interval: const Duration(milliseconds: 500),
      );

      final discovered = await discoveredFuture.timeout(
        const Duration(seconds: 3),
      );

      expect(discovered.deviceId, equals('server-desktop-id'));
      expect(discovered.deviceName, equals('Fedora-Desktop'));
      expect(discovered.platform, equals('linux'));
      expect(discovered.port, equals(50505));
      expect(listenerService.activeNodes.length, equals(1));

      await hostService.dispose();
      await listenerService.dispose();
    });

    test('purges expired nodes after timeout', () async {
      final service = OrpheusBeaconService(
        deviceId: 'manager-id',
        deviceName: 'Manager',
        platform: 'macos',
      );

      await service.startListening(
        beaconPort: testPort + 2,
        bindAddress: InternetAddress.loopbackIPv4,
        nodeTimeout: const Duration(milliseconds: 200),
      );

      // Send a single beacon from an external peer
      final peerPayload = jsonEncode({
        'service': 'orpheus-sync',
        'version': '1.0.0',
        'device_id': 'temporary-peer-id',
        'device_name': 'Temp-Peer',
        'platform': 'android',
        'port': 50505,
      });

      final sender = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
      sender.send(
        utf8.encode(peerPayload),
        InternetAddress.loopbackIPv4,
        testPort + 2,
      );
      sender.close();

      await service.onNodeDiscovered.first;
      expect(service.activeNodes.length, equals(1));

      // Wait past nodeTimeout + sweep interval (sweep is every 2 seconds, wait 2.5s)
      await Future<void>.delayed(const Duration(milliseconds: 2500));

      expect(service.activeNodes, isEmpty);

      await service.dispose();
    });

    test('pause and resume lifecycle controls discovery and announcement', () async {
      final service = OrpheusBeaconService(
        deviceId: 'lifecycle-device',
        deviceName: 'Tester',
        platform: 'linux',
      );

      await service.startListening(
        beaconPort: testPort + 3,
        bindAddress: InternetAddress.loopbackIPv4,
      );
      await service.startAnnouncing(
        beaconPort: testPort + 3,
        broadcastAddress: InternetAddress.loopbackIPv4,
      );

      expect(service.isListening, isTrue);
      expect(service.isAnnouncing, isTrue);

      service.pause();
      expect(service.isListening, isFalse);
      expect(service.isAnnouncing, isFalse);

      await service.resume(beaconPort: testPort + 3);
      expect(service.isListening, isTrue);
      expect(service.isAnnouncing, isTrue);

      await service.dispose();
      expect(service.isListening, isFalse);
      expect(service.isAnnouncing, isFalse);
    });

    test('deduplicates manual fallback node when UDP beacon arrives with canonical deviceId', () async {
      final service = OrpheusBeaconService(
        deviceId: 'local-client-id',
        deviceName: 'Client',
        platform: 'macos',
      );

      await service.startListening(
        beaconPort: testPort + 4,
        bindAddress: InternetAddress.loopbackIPv4,
      );

      // Register a manual node with legacy fallback deviceId at 127.0.0.1:50505
      service.addOrUpdateNode(
        DiscoveredNode(
          deviceId: 'manual_127.0.0.1_50505',
          deviceName: 'Phone-Hotspot',
          platform: 'android',
          port: 50505,
          address: InternetAddress.loopbackIPv4,
          version: '1.0.0',
          lastSeen: DateTime.now(),
          isManual: true,
        ),
      );
      expect(service.activeNodes.length, equals(1));

      // Now receive a UDP beacon from 127.0.0.1 advertising port 50505 with real device_id
      final peerPayload = jsonEncode({
        'service': 'orpheus-sync',
        'version': '1.0.0',
        'device_id': 'real-phone-uuid-999',
        'device_name': 'Phone-Hotspot',
        'platform': 'android',
        'port': 50505,
      });

      final sender = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
      sender.send(
        utf8.encode(peerPayload),
        InternetAddress.loopbackIPv4,
        testPort + 4,
      );
      sender.close();

      await service.onNodeDiscovered.first;

      expect(service.activeNodes.length, equals(1));
      expect(service.activeNodes.first.deviceId, equals('real-phone-uuid-999'));
      expect(service.activeNodes.first.isManual, isTrue);

      await service.dispose();
    });

    test('manual node does not expire from UDP timeout and uses HTTP keep-alive', () async {
      bool shouldFailPing = false;
      int pingCount = 0;

      final service = OrpheusBeaconService(
        deviceId: 'local-laptop-id',
        manualKeepAliveInterval: const Duration(hours: 1),
        maxManualPingFailures: 3,
        manualPingProbe: (node) async {
          pingCount++;
          if (shouldFailPing) {
            throw LocalSyncClientException('Connection refused');
          }
          return NodePingResponse(
            status: 'ok',
            service: 'orpheus-sync',
            version: '1.0.0',
            deviceId: node.deviceId,
            deviceName: node.deviceName,
            platform: node.platform,
            port: node.port,
          );
        },
      );

      await service.startListening(
        beaconPort: testPort + 5,
        bindAddress: InternetAddress.loopbackIPv4,
        nodeTimeout: const Duration(milliseconds: 100),
      );

      final initialSeen = DateTime.now().subtract(const Duration(seconds: 30));
      service.addOrUpdateNode(
        DiscoveredNode(
          deviceId: 'hotspot-phone-id',
          deviceName: 'Hotspot-Phone',
          platform: 'android',
          port: 50505,
          address: InternetAddress('192.168.43.1'),
          version: '1.0.0',
          lastSeen: initialSeen,
          isManual: true,
        ),
      );

      // Wait past UDP expiration sweep interval (2s)
      await Future<void>.delayed(const Duration(milliseconds: 2200));

      // Manual node must still be active despite stale UDP lastSeen
      expect(service.activeNodes.length, equals(1));

      // Healthy keep-alive refreshes lastSeen
      await service.checkManualNodesHealthNow();
      expect(pingCount, equals(1));
      expect(service.activeNodes.length, equals(1));
      expect(service.activeNodes.first.lastSeen.isAfter(initialSeen), isTrue);

      // 2 consecutive failures keep node alive; 3rd removes it and emits change
      shouldFailPing = true;
      await service.checkManualNodesHealthNow();
      await service.checkManualNodesHealthNow();
      expect(service.activeNodes.length, equals(1));

      final emptyEvent = service.onNodesChanged.firstWhere((nodes) => nodes.isEmpty);
      await service.checkManualNodesHealthNow();
      await emptyEvent.timeout(const Duration(seconds: 1));
      expect(service.activeNodes, isEmpty);

      await service.dispose();
    });

    test('connectManualNode validates /api/v1/ping and registers manual node', () async {
      final service = OrpheusBeaconService(
        deviceId: 'laptop-node',
        manualKeepAliveInterval: const Duration(hours: 1),
      );

      final mockHttp = MockClient((request) async {
        expect(request.url.path, '/api/v1/ping');
        return http.Response(
          jsonEncode({
            'status': 'ok',
            'service': 'orpheus-sync',
            'version': '1.0.0',
            'deviceId': 'pixel-hotspot-01',
            'deviceName': 'Pixel-8-Hotspot',
            'platform': 'android',
            'port': 50505,
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });

      final client = LocalSyncClient(
        baseUrl: 'http://192.168.43.1:50505',
        client: mockHttp,
      );

      final connected = await service.connectManualNode(
        '192.168.43.1',
        port: 50505,
        client: client,
      );

      expect(connected.deviceId, equals('pixel-hotspot-01'));
      expect(connected.deviceName, equals('Pixel-8-Hotspot'));
      expect(connected.isManual, isTrue);
      expect(connected.baseUrl, equals('http://192.168.43.1:50505'));
      expect(service.activeNodes.length, equals(1));

      await service.dispose();
    });

    test('computeSubnetBroadcastTargets computes directed /24 broadcasts and deduplicates', () {
      final targets = OrpheusBeaconService.computeSubnetBroadcastTargets([
        '192.168.43.1',
        '192.168.43.25',
        '172.20.10.1',
        '10.42.0.1',
        '127.0.0.1',
        '169.254.12.34',
      ]);

      final addrs = targets.map((t) => t.address).toList();
      expect(addrs, contains('192.168.43.255'));
      expect(addrs, contains('172.20.10.255'));
      expect(addrs, contains('10.42.0.255'));
      expect(addrs, contains('255.255.255.255'));
      expect(addrs.where((a) => a == '192.168.43.255').length, equals(1));
      expect(addrs, isNot(contains('127.0.0.255')));
      expect(addrs, isNot(contains('169.254.12.255')));
    });

    test('acquireListening and releaseListening manage shared listener leases', () async {
      final service = OrpheusBeaconService(deviceId: 'lease-device');

      await service.acquireListening(
        beaconPort: testPort + 6,
        bindAddress: InternetAddress.loopbackIPv4,
      );
      expect(service.isListening, isTrue);
      expect(service.listenerRefCount, equals(1));

      // Second consumer (e.g. NearbyDevicesView) acquires lease
      await service.acquireListening(
        beaconPort: testPort + 6,
        bindAddress: InternetAddress.loopbackIPv4,
      );
      expect(service.isListening, isTrue);
      expect(service.listenerRefCount, equals(2));

      // Releasing one lease keeps shared listening socket open
      service.releaseListening();
      expect(service.listenerRefCount, equals(1));
      expect(service.isListening, isTrue);

      // Pause + resume preserves lease and reopens socket
      service.pause();
      expect(service.isListening, isFalse);
      expect(service.listenerRefCount, equals(1));

      await service.resume();
      expect(service.isListening, isTrue);
      expect(service.listenerRefCount, equals(1));

      // Final release closes socket
      service.releaseListening();
      expect(service.listenerRefCount, equals(0));
      expect(service.isListening, isFalse);

      await service.dispose();
    });

    test('multi-interface announce tolerates interface enumeration or bind errors', () async {
      final service = OrpheusBeaconService(
        deviceId: 'multi-iface-host',
        interfaceProvider: () async => throw const SocketException('Simulated interface error'),
      );

      // Should not throw even if NetworkInterface enumeration fails
      await service.startAnnouncing(beaconPort: testPort + 7);
      expect(service.isAnnouncing, isTrue);
      await service.sendBeaconNow();

      await service.dispose();
    });

    test('connectivity changes refresh UDP bindings without dropping manual nodes', () async {
      final controller = StreamController<List<ConnectivityResult>>.broadcast();
      final service = OrpheusBeaconService(
        deviceId: 'net-watch-device',
        manualKeepAliveInterval: const Duration(hours: 1),
      );

      service.addOrUpdateNode(
        DiscoveredNode(
          deviceId: 'pinned-hotspot',
          deviceName: 'Hotspot-Node',
          platform: 'android',
          port: 50505,
          address: InternetAddress('192.168.43.1'),
          version: '1.0.0',
          lastSeen: DateTime.now(),
          isManual: true,
        ),
      );

      await service.acquireListening(
        beaconPort: testPort + 8,
        bindAddress: InternetAddress.loopbackIPv4,
      );
      await service.startAnnouncing(
        beaconPort: testPort + 8,
        broadcastAddress: InternetAddress.loopbackIPv4,
      );

      service.startConnectivityMonitoring(
        connectivityStream: controller.stream,
        debounce: const Duration(milliseconds: 20),
      );

      // Trigger network change (e.g. Hotspot enabled)
      controller.add([ConnectivityResult.wifi]);
      await Future<void>.delayed(const Duration(milliseconds: 80));

      expect(service.isListening, isTrue);
      expect(service.isAnnouncing, isTrue);
      expect(service.activeNodes.length, equals(1));
      expect(service.activeNodes.first.deviceId, equals('pinned-hotspot'));

      await controller.close();
      await service.dispose();
    });
  });
}
