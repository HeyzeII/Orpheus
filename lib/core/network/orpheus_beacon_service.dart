import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../utils/debug_logger.dart';
import 'local_sync_client.dart';
import 'local_sync_server.dart';

/// Represents a remote or local Orpheus peer discovered on the LAN.
class DiscoveredNode {
  final String deviceId;
  final String deviceName;
  final String platform;
  final int port;
  final InternetAddress address;
  final String version;
  final DateTime lastSeen;
  final bool isManual;

  /// Alias indicating this node was pinned via manual IP/port connection.
  bool get isPinned => isManual;

  DiscoveredNode({
    required this.deviceId,
    required this.deviceName,
    required this.platform,
    required this.port,
    required this.address,
    required this.version,
    required this.lastSeen,
    this.isManual = false,
  });

  /// Base HTTP URL to communicate with this node's sync server.
  String get baseUrl => 'http://${address.address}:$port';

  /// Deserializes a beacon JSON payload received from [senderAddress].
  /// Returns `null` if the payload is invalid, malformed, or not an Orpheus beacon.
  static DiscoveredNode? parse({
    required List<int> rawBytes,
    required InternetAddress senderAddress,
    DateTime? timestamp,
  }) {
    try {
      final jsonString = utf8.decode(rawBytes);
      final dynamic decoded = jsonDecode(jsonString);

      if (decoded is! Map<String, dynamic>) {
        return null;
      }

      if (decoded['service'] != OrpheusBeaconService.kServiceName) {
        return null;
      }

      final deviceId = decoded['device_id'] as String?;
      final deviceName = decoded['device_name'] as String?;
      final platform = decoded['platform'] as String?;
      final port = decoded['port'] as int?;
      final version = (decoded['version'] as String?) ?? '1.0.0';

      if (deviceId == null ||
          deviceId.trim().isEmpty ||
          deviceName == null ||
          platform == null ||
          port == null ||
          port <= 0 ||
          port > 65535) {
        return null;
      }

      return DiscoveredNode(
        deviceId: deviceId,
        deviceName: deviceName,
        platform: platform,
        port: port,
        address: senderAddress,
        version: version,
        lastSeen: timestamp ?? DateTime.now(),
      );
    } catch (_) {
      return null;
    }
  }

  /// Serializes the beacon metadata into a JSON map.
  Map<String, dynamic> toJson() => {
        'service': OrpheusBeaconService.kServiceName,
        'version': version,
        'device_id': deviceId,
        'device_name': deviceName,
        'platform': platform,
        'port': port,
      };

  DiscoveredNode copyWith({
    String? deviceId,
    String? deviceName,
    String? platform,
    int? port,
    InternetAddress? address,
    String? version,
    DateTime? lastSeen,
    bool? isManual,
  }) {
    return DiscoveredNode(
      deviceId: deviceId ?? this.deviceId,
      deviceName: deviceName ?? this.deviceName,
      platform: platform ?? this.platform,
      port: port ?? this.port,
      address: address ?? this.address,
      version: version ?? this.version,
      lastSeen: lastSeen ?? this.lastSeen,
      isManual: isManual ?? this.isManual,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is DiscoveredNode &&
          runtimeType == other.runtimeType &&
          deviceId == other.deviceId &&
          address.address == other.address.address &&
          port == other.port;

  @override
  int get hashCode =>
      deviceId.hashCode ^ address.address.hashCode ^ port.hashCode;

  @override
  String toString() =>
      'DiscoveredNode($deviceName [$platform] @ $baseUrl, id=$deviceId, seen=$lastSeen)';
}

/// UDP Beacon Discovery Service for Orpheus LAN synchronization.
///
/// Features:
/// - Announcement mode (Host/Desktop): Periodically broadcasts UDP beacons.
/// - Listening mode (Client/Mobile): Listens on the beacon port for active peers.
/// - Node lifecycle tracking and automatic expiration of inactive peers.
/// - Power management (pause/resume) for battery efficiency on mobile devices.
class OrpheusBeaconService {
  static const String kServiceName = 'orpheus-sync';
  static const String kProtocolVersion = '1.0.0';
  static const int kDefaultBeaconPort = 42424;
  static const Duration kDefaultBeaconInterval = Duration(seconds: 3);
  static const Duration kDefaultNodeTimeout = Duration(seconds: 10);
  static const Duration kDefaultManualKeepAliveInterval = Duration(seconds: 8);
  static const int kDefaultMaxManualPingFailures = 3;

  final String deviceId;
  final String _customDeviceName;
  final String _customPlatform;
  final int serverPort;
  final Duration manualKeepAliveInterval;
  final int maxManualPingFailures;
  final Future<NodePingResponse> Function(DiscoveredNode node)? manualPingProbe;

  RawDatagramSocket? _broadcastSocket;
  RawDatagramSocket? _listeningSocket;

  Timer? _announcementTimer;
  Timer? _expirationTimer;
  Timer? _manualKeepAliveTimer;

  bool _isAnnouncing = false;
  bool _isListening = false;
  bool _wasAnnouncingBeforePause = false;
  bool _wasListeningBeforePause = false;
  bool _isCheckingManualNodes = false;
  bool _isDisposed = false;

  final Map<String, DiscoveredNode> _activeNodes = {};
  final Map<String, int> _manualFailureCounts = {};

  final StreamController<DiscoveredNode> _nodeDiscoveredController =
      StreamController<DiscoveredNode>.broadcast();
  final StreamController<List<DiscoveredNode>> _nodesChangedController =
      StreamController<List<DiscoveredNode>>.broadcast();

  static final OrpheusBeaconService instance = OrpheusBeaconService();

  OrpheusBeaconService({
    String? deviceId,
    String? deviceName,
    String? platform,
    this.serverPort = 50505,
    this.manualKeepAliveInterval = kDefaultManualKeepAliveInterval,
    this.maxManualPingFailures = kDefaultMaxManualPingFailures,
    this.manualPingProbe,
  })  : deviceId = deviceId ?? _generateRandomDeviceId(),
        _customDeviceName = deviceName ?? '',
        _customPlatform = platform ?? '';

  /// Generates a pseudo-random hex identifier for the local device.
  static String _generateRandomDeviceId() {
    final rand = Random.secure();
    final bytes = List<int>.generate(8, (_) => rand.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  /// Local device name.
  String get deviceName {
    if (_customDeviceName.trim().isNotEmpty) {
      return _customDeviceName;
    }
    return Platform.localHostname;
  }

  /// Local operating system/platform.
  String get platformName {
    if (_customPlatform.trim().isNotEmpty) {
      return _customPlatform;
    }
    return Platform.operatingSystem;
  }

  /// Whether announcement broadcasts are actively running.
  bool get isAnnouncing => _isAnnouncing;

  /// Whether UDP discovery listener is actively running.
  bool get isListening => _isListening;

  /// Stream of newly discovered or refreshed nodes.
  Stream<DiscoveredNode> get onNodeDiscovered =>
      _nodeDiscoveredController.stream;

  /// Stream of the full list of active LAN nodes whenever peers join or expire.
  Stream<List<DiscoveredNode>> get onNodesChanged =>
      _nodesChangedController.stream;

  /// Current snapshot of active, unexpired nodes.
  List<DiscoveredNode> get activeNodes =>
      List<DiscoveredNode>.unmodifiable(_activeNodes.values);

  // ── Announcement Mode (Host / Desktop) ───────────────────────────────────

  /// Starts emitting periodic UDP beacon packets to [broadcastAddress] on [beaconPort].
  Future<void> startAnnouncing({
    int beaconPort = kDefaultBeaconPort,
    Duration interval = kDefaultBeaconInterval,
    InternetAddress? broadcastAddress,
  }) async {
    if (_isAnnouncing) return;

    try {
      _broadcastSocket ??= await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        0, // Ephemeral sending port
        reuseAddress: true,
        reusePort: true,
      );
      _broadcastSocket!.broadcastEnabled = true;

      _isAnnouncing = true;
      DebugLogger.log(
        'OrpheusBeaconService: Started announcing as "$deviceName" ($deviceId) on port $beaconPort',
      );

      final targetAddress = broadcastAddress ?? InternetAddress('255.255.255.255');

      // Send initial broadcast immediately
      _sendBeacon(targetAddress, beaconPort);

      // Schedule periodic broadcasts
      _announcementTimer?.cancel();
      _announcementTimer = Timer.periodic(interval, (_) {
        _sendBeacon(targetAddress, beaconPort);
      });
    } catch (e, stack) {
      DebugLogger.log('OrpheusBeaconService: Failed to start announcing: $e\n$stack');
      _isAnnouncing = false;
      rethrow;
    }
  }

  /// Stops emitting UDP announcements and releases the sender socket.
  void stopAnnouncing() {
    _announcementTimer?.cancel();
    _announcementTimer = null;
    _isAnnouncing = false;

    if (_broadcastSocket != null) {
      try {
        _broadcastSocket!.close();
      } catch (_) {}
      _broadcastSocket = null;
    }
    DebugLogger.log('OrpheusBeaconService: Stopped announcing');
  }

  /// Encodes and sends a single beacon packet.
  void _sendBeacon(InternetAddress destination, int port) {
    if (!_isAnnouncing || _broadcastSocket == null) return;

    try {
      final payload = {
        'service': kServiceName,
        'version': kProtocolVersion,
        'device_id': deviceId,
        'device_name': deviceName,
        'platform': platformName,
        'port': serverPort,
      };

      final data = utf8.encode(jsonEncode(payload));
      _broadcastSocket!.send(data, destination, port);
    } catch (e) {
      DebugLogger.log('OrpheusBeaconService: Error sending beacon: $e');
    }
  }

  // ── Listening Mode (Client / Mobile) ─────────────────────────────────────

  /// Starts listening for LAN beacon announcements on [beaconPort].
  Future<void> startListening({
    int beaconPort = kDefaultBeaconPort,
    Duration nodeTimeout = kDefaultNodeTimeout,
    InternetAddress? bindAddress,
  }) async {
    if (_isListening) return;

    try {
      final addressToBind = bindAddress ?? InternetAddress.anyIPv4;
      _listeningSocket = await RawDatagramSocket.bind(
        addressToBind,
        beaconPort,
        reuseAddress: true,
        reusePort: true,
      );
      _listeningSocket!.broadcastEnabled = true;

      _isListening = true;
      DebugLogger.log(
        'OrpheusBeaconService: Listening for peers on port $beaconPort',
      );

      _listeningSocket!.listen(
        (event) {
          if (event == RawSocketEvent.read) {
            _handleIncomingDatagram();
          }
        },
        onError: (e, stack) {
          DebugLogger.log('OrpheusBeaconService: Socket listen error: $e');
        },
        onDone: () {
          _isListening = false;
        },
        cancelOnError: false,
      );

      // Start periodic sweep to remove dead peers
      _expirationTimer?.cancel();
      _expirationTimer = Timer.periodic(const Duration(seconds: 2), (_) {
        _purgeExpiredNodes(nodeTimeout);
      });
    } catch (e, stack) {
      DebugLogger.log('OrpheusBeaconService: Failed to bind listening socket on port $beaconPort: $e\n$stack');
      _isListening = false;
      rethrow;
    }
  }

  /// Stops listening for peers and releases the socket.
  void stopListening() {
    _expirationTimer?.cancel();
    _expirationTimer = null;
    _isListening = false;

    if (_listeningSocket != null) {
      try {
        _listeningSocket!.close();
      } catch (_) {}
      _listeningSocket = null;
    }
    DebugLogger.log('OrpheusBeaconService: Stopped listening');
  }

  /// Reads and processes available datagrams from the listening socket.
  void _handleIncomingDatagram() {
    final socket = _listeningSocket;
    if (socket == null) return;

    Datagram? datagram;
    while ((datagram = socket.receive()) != null) {
      try {
        final node = DiscoveredNode.parse(
          rawBytes: datagram!.data,
          senderAddress: datagram.address,
        );

        if (node == null) continue;

        // Ignore announcements from our own device
        if (node.deviceId == deviceId) continue;

        final upsertResult = _upsertNode(node);

        if (upsertResult.isNew) {
          DebugLogger.log(
            'OrpheusBeaconService: Discovered new peer: ${upsertResult.node.deviceName} (${upsertResult.node.baseUrl})',
          );
        }

        if (!_nodeDiscoveredController.isClosed) {
          _nodeDiscoveredController.add(upsertResult.node);
        }
        _notifyNodesChanged();
      } catch (e) {
        DebugLogger.log('OrpheusBeaconService: Error processing datagram: $e');
      }
    }
  }

  /// Removes UDP nodes that haven't sent a beacon within [timeout].
  /// Manual/pinned nodes are exempt from UDP timeout expiration and are
  /// managed instead by HTTP keep-alive checks.
  void _purgeExpiredNodes(Duration timeout) {
    if (_activeNodes.isEmpty) return;

    final now = DateTime.now();
    final expiredIds = <String>[];

    for (final entry in _activeNodes.entries) {
      if (entry.value.isManual) continue;
      if (now.difference(entry.value.lastSeen) > timeout) {
        expiredIds.add(entry.key);
      }
    }

    if (expiredIds.isNotEmpty) {
      for (final id in expiredIds) {
        final node = _activeNodes.remove(id);
        _manualFailureCounts.remove(id);
        DebugLogger.log(
          'OrpheusBeaconService: Node expired: ${node?.deviceName} ($id)',
        );
      }
      _notifyNodesChanged();
    }
  }

  void _notifyNodesChanged() {
    if (!_nodesChangedController.isClosed) {
      _nodesChangedController.add(activeNodes);
    }
  }

  /// Inserts or merges [incoming] into [_activeNodes], deduplicating by both
  /// `deviceId` and `address:port` so manual HTTP connections and UDP beacons
  /// for the same peer never create duplicate entries.
  ({DiscoveredNode node, bool isNew}) _upsertNode(DiscoveredNode incoming) {
    final existingById = _activeNodes[incoming.deviceId];
    final matchingByEndpoint = _activeNodes.entries
        .where((e) =>
            e.key != incoming.deviceId &&
            e.value.address.address == incoming.address.address &&
            e.value.port == incoming.port)
        .toList();

    bool mergedManual =
        incoming.isManual || (existingById?.isManual ?? false);
    String targetKey = incoming.deviceId;
    DiscoveredNode? replacedByEndpoint;

    for (final entry in matchingByEndpoint) {
      mergedManual = mergedManual || entry.value.isManual;
      // Preserve a canonical non-fallback deviceId if the incoming node only
      // carries a synthetic `manual_host_port` identifier.
      if (incoming.deviceId.startsWith('manual_') &&
          !entry.key.startsWith('manual_')) {
        targetKey = entry.key;
      } else {
        replacedByEndpoint = _activeNodes.remove(entry.key);
        _manualFailureCounts.remove(entry.key);
      }
    }

    final isNew =
        !_activeNodes.containsKey(targetKey) && replacedByEndpoint == null;

    final mergedNode = incoming.copyWith(
      deviceId: targetKey,
      isManual: mergedManual,
    );

    _activeNodes[targetKey] = mergedNode;

    if (mergedManual) {
      _manualFailureCounts[targetKey] = 0;
      _ensureManualKeepAliveTimer();
    }

    return (node: mergedNode, isNew: isNew);
  }

  /// Validates a remote node over HTTP `/api/v1/ping` and registers it as a
  /// persistent manual node in [_activeNodes].
  Future<DiscoveredNode> connectManualNode(
    String host, {
    int port = LocalSyncServer.kDefaultPort,
    LocalSyncClient? client,
  }) async {
    final trimmedHost = host.trim();
    if (trimmedHost.isEmpty) {
      throw ArgumentError('La dirección IP o host no puede estar vacía.');
    }
    if (port <= 0 || port > 65535) {
      throw ArgumentError('Puerto inválido: $port');
    }

    InternetAddress? resolvedAddress = InternetAddress.tryParse(trimmedHost);
    if (resolvedAddress == null) {
      if (trimmedHost.toLowerCase() == 'localhost') {
        resolvedAddress = InternetAddress.loopbackIPv4;
      } else {
        final lookedUp = await InternetAddress.lookup(
          trimmedHost,
          type: InternetAddressType.IPv4,
        );
        if (lookedUp.isEmpty) {
          throw LocalSyncClientException(
            'No se pudo resolver la dirección: $trimmedHost',
          );
        }
        resolvedAddress = lookedUp.first;
      }
    }

    final effectiveClient = client ??
        LocalSyncClient(baseUrl: 'http://${resolvedAddress.address}:$port');

    try {
      final ping = await effectiveClient.pingNode();
      if (!ping.isOk) {
        throw LocalSyncClientException(
          'El dispositivo respondió pero no es un servidor Orpheus compatible.',
        );
      }

      final resolvedId = ping.deviceId.trim().isNotEmpty
          ? ping.deviceId.trim()
          : NodePingResponse.fallbackDeviceId(resolvedAddress.address, port);

      final node = DiscoveredNode(
        deviceId: resolvedId,
        deviceName: ping.deviceName.trim().isNotEmpty
            ? ping.deviceName.trim()
            : resolvedAddress.address,
        platform: ping.platform.trim().isNotEmpty
            ? ping.platform.trim()
            : 'unknown',
        port: port,
        address: resolvedAddress,
        version: ping.version.trim().isNotEmpty
            ? ping.version.trim()
            : kProtocolVersion,
        lastSeen: DateTime.now(),
        isManual: true,
      );

      final merged = addOrUpdateNode(node);
      return merged;
    } finally {
      if (client == null) {
        effectiveClient.close();
      }
    }
  }

  /// Manually registers or updates a [DiscoveredNode] (useful for manual addition or tests).
  DiscoveredNode addOrUpdateNode(DiscoveredNode node) {
    final result = _upsertNode(node);
    _notifyNodesChanged();
    return result.node;
  }

  /// Clears all discovered nodes.
  void clearNodes() {
    _activeNodes.clear();
    _manualFailureCounts.clear();
    _stopManualKeepAliveTimer();
    _notifyNodesChanged();
  }

  /// Removes a single [DiscoveredNode] by its [deviceId] (useful for test simulations or unpairing).
  void removeNode(String deviceId) {
    final removed = _activeNodes.remove(deviceId);
    _manualFailureCounts.remove(deviceId);
    if (!_activeNodes.values.any((n) => n.isManual)) {
      _stopManualKeepAliveTimer();
    }
    if (removed != null) {
      _notifyNodesChanged();
    }
  }

  // ── Manual Node HTTP Keep-Alive ──────────────────────────────────────────

  void _ensureManualKeepAliveTimer() {
    if (_isDisposed) return;
    if (!_activeNodes.values.any((n) => n.isManual)) return;
    if (_manualKeepAliveTimer != null && _manualKeepAliveTimer!.isActive) return;

    _manualKeepAliveTimer = Timer.periodic(manualKeepAliveInterval, (_) {
      unawaited(checkManualNodesHealthNow());
    });
  }

  void _stopManualKeepAliveTimer() {
    _manualKeepAliveTimer?.cancel();
    _manualKeepAliveTimer = null;
  }

  Future<NodePingResponse> _defaultManualPing(DiscoveredNode node) async {
    final client = LocalSyncClient.fromNode(
      node,
      timeout: const Duration(seconds: 3),
    );
    try {
      return await client.pingNode();
    } finally {
      client.close();
    }
  }

  /// Checks all active manual nodes via HTTP `/api/v1/ping`, updating `lastSeen`
  /// on success and removing peers after [maxManualPingFailures] consecutive failures.
  @visibleForTesting
  Future<void> checkManualNodesHealthNow() async {
    if (_isDisposed || _isCheckingManualNodes) return;
    final manualNodes = _activeNodes.values.where((n) => n.isManual).toList();
    if (manualNodes.isEmpty) {
      _stopManualKeepAliveTimer();
      return;
    }

    _isCheckingManualNodes = true;
    bool nodesRemoved = false;

    try {
      await Future.wait(
        manualNodes.map((node) async {
          try {
            final ping = manualPingProbe != null
                ? await manualPingProbe!(node)
                : await _defaultManualPing(node);

            if (_isDisposed) return;
            final current = _activeNodes[node.deviceId];
            if (current == null || !current.isManual) return;

            if (ping.isOk) {
              _manualFailureCounts[node.deviceId] = 0;
              _activeNodes[node.deviceId] = current.copyWith(
                lastSeen: DateTime.now(),
                deviceName: ping.deviceName.trim().isNotEmpty
                    ? ping.deviceName.trim()
                    : current.deviceName,
                platform: ping.platform.trim().isNotEmpty
                    ? ping.platform.trim()
                    : current.platform,
              );
              return;
            }
          } catch (_) {
            // Handled below as a failed ping attempt.
          }

          if (_isDisposed) return;
          if (!_activeNodes.containsKey(node.deviceId)) return;

          final failures = (_manualFailureCounts[node.deviceId] ?? 0) + 1;
          _manualFailureCounts[node.deviceId] = failures;

          if (failures >= maxManualPingFailures) {
            _activeNodes.remove(node.deviceId);
            _manualFailureCounts.remove(node.deviceId);
            nodesRemoved = true;
            DebugLogger.log(
              'OrpheusBeaconService: Manual node disconnected after $failures failed pings: ${node.deviceName} (${node.baseUrl})',
            );
          }
        }),
      );
    } finally {
      _isCheckingManualNodes = false;
    }

    if (!_activeNodes.values.any((n) => n.isManual)) {
      _stopManualKeepAliveTimer();
    }

    if (nodesRemoved) {
      _notifyNodesChanged();
    }
  }

  // ── Lifecycle & Power Management ──────────────────────────────────────────

  /// Pauses advertising and discovery to conserve battery on mobile devices.
  void pause() {
    _wasAnnouncingBeforePause = _isAnnouncing;
    _wasListeningBeforePause = _isListening;

    if (_isAnnouncing) {
      stopAnnouncing();
    }
    if (_isListening) {
      stopListening();
    }
    _stopManualKeepAliveTimer();
    DebugLogger.log('OrpheusBeaconService: Paused');
  }

  /// Resumes advertising and discovery if they were active before pausing.
  Future<void> resume({
    int beaconPort = kDefaultBeaconPort,
    Duration interval = kDefaultBeaconInterval,
    Duration nodeTimeout = kDefaultNodeTimeout,
  }) async {
    DebugLogger.log('OrpheusBeaconService: Resuming...');
    if (_wasAnnouncingBeforePause) {
      await startAnnouncing(beaconPort: beaconPort, interval: interval);
    }
    if (_wasListeningBeforePause) {
      await startListening(beaconPort: beaconPort, nodeTimeout: nodeTimeout);
    }
    _ensureManualKeepAliveTimer();
  }

  /// Cleans up all sockets, timers, and broadcast stream controllers.
  Future<void> dispose() async {
    _isDisposed = true;
    stopAnnouncing();
    stopListening();
    _stopManualKeepAliveTimer();
    _manualFailureCounts.clear();
    _activeNodes.clear();

    await _nodeDiscoveredController.close();
    await _nodesChangedController.close();
  }
}
