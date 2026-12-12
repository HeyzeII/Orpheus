import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';

import '../services/audio_player_service.dart';
import '../utils/debug_logger.dart';
import '../utils/platform_capabilities.dart';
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
  final bool canBeControlled;
  final bool isPlaying;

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
    this.canBeControlled = false,
    this.isPlaying = false,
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
      final canBeControlled = decoded['can_be_controlled'] == true;
      final isPlaying = decoded['is_playing'] == true;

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
        canBeControlled: canBeControlled,
        isPlaying: isPlaying,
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
        'can_be_controlled': canBeControlled,
        'is_playing': isPlaying,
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
    bool? canBeControlled,
    bool? isPlaying,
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
      canBeControlled: canBeControlled ?? this.canBeControlled,
      isPlaying: isPlaying ?? this.isPlaying,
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
  static const Duration kMobileIdleBeaconInterval = Duration(seconds: 15);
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
  final Future<List<NetworkInterface>> Function()? interfaceProvider;
  final bool Function()? isPlayingProvider;

  RawDatagramSocket? _broadcastSocket;
  final Map<String, RawDatagramSocket> _interfaceBroadcastSockets = {};
  RawDatagramSocket? _listeningSocket;

  Timer? _announcementTimer;
  Timer? _expirationTimer;
  Timer? _manualKeepAliveTimer;
  Timer? _connectivityDebounceTimer;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;

  int _activeAnnouncePort = kDefaultBeaconPort;
  Duration _activeAnnounceInterval = kDefaultBeaconInterval;
  InternetAddress? _explicitBroadcastAddress;

  int _activeListenPort = kDefaultBeaconPort;
  Duration _activeNodeTimeout = kDefaultNodeTimeout;
  InternetAddress? _activeListenBindAddress;
  int _listenerRefCount = 0;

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
    this.interfaceProvider,
    this.isPlayingProvider,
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

  /// Number of active UI/service consumers holding a listening lease.
  int get listenerRefCount => _listenerRefCount;

  /// Stream of newly discovered or refreshed nodes.
  Stream<DiscoveredNode> get onNodeDiscovered =>
      _nodeDiscoveredController.stream;

  /// Stream of the full list of active LAN nodes whenever peers join or expire.
  Stream<List<DiscoveredNode>> get onNodesChanged =>
      _nodesChangedController.stream;

  /// Current snapshot of active, unexpired nodes.
  List<DiscoveredNode> get activeNodes =>
      List<DiscoveredNode>.unmodifiable(_activeNodes.values);

  // ── Subnet & Interface Helpers ───────────────────────────────────────────

  /// Extracts non-loopback, non-link-local IPv4 address strings from [interfaces],
  /// ordered by LAN/Hotspot priority via [LocalSyncServer.prioritizeNetworkInterfaces].
  static List<String> extractUsableIpv4Addresses(
    List<NetworkInterface> interfaces,
  ) {
    return LocalSyncServer.prioritizeNetworkInterfaces(interfaces)
        .where((ip) => !ip.startsWith('169.254.'))
        .toList();
  }

  /// Computes `/24` directed broadcast addresses for each IPv4 in [ipv4Addresses],
  /// optionally appending `255.255.255.255` without duplicates.
  static List<InternetAddress> computeSubnetBroadcastTargets(
    List<String> ipv4Addresses, {
    bool includeGlobalBroadcast = true,
  }) {
    final targetStrings = <String>{};
    for (final ip in ipv4Addresses) {
      final broadcastIp = _directedBroadcastForIpv4(ip);
      if (broadcastIp != null) {
        targetStrings.add(broadcastIp);
      }
    }
    if (includeGlobalBroadcast) {
      targetStrings.add('255.255.255.255');
    }
    return targetStrings
        .map((s) => InternetAddress.tryParse(s))
        .whereType<InternetAddress>()
        .toList();
  }

  static String? _directedBroadcastForIpv4(String ip) {
    final parts = ip.trim().split('.');
    if (parts.length != 4) return null;
    for (final part in parts) {
      final octet = int.tryParse(part);
      if (octet == null || octet < 0 || octet > 255) return null;
    }
    if (parts[0] == '127' || (parts[0] == '169' && parts[1] == '254')) {
      return null;
    }
    return '${parts[0]}.${parts[1]}.${parts[2]}.255';
  }

  // ── Announcement Mode (Host / Desktop) ───────────────────────────────────

  /// Starts emitting periodic UDP beacon packets across active LAN/hotspot
  /// interfaces on [beaconPort] (or to [broadcastAddress] when specified).
  Future<void> startAnnouncing({
    int beaconPort = kDefaultBeaconPort,
    Duration interval = kDefaultBeaconInterval,
    InternetAddress? broadcastAddress,
  }) async {
    if (_isAnnouncing) return;

    _activeAnnouncePort = beaconPort;
    _activeAnnounceInterval = interval;
    _explicitBroadcastAddress = broadcastAddress;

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

      // Send initial broadcast burst immediately
      await _sendBeaconBurst(beaconPort);

      // Schedule periodic broadcasts
      _announcementTimer?.cancel();
      _announcementTimer = Timer.periodic(interval, (_) {
        unawaited(_sendBeaconBurst(beaconPort));
      });
    } catch (e, stack) {
      DebugLogger.log('OrpheusBeaconService: Failed to start announcing: $e\n$stack');
      _isAnnouncing = false;
      rethrow;
    }
  }

  /// Sends an immediate beacon burst if announcing is active.
  Future<void> sendBeaconNow() async {
    if (!_isAnnouncing) return;
    await _sendBeaconBurst(_activeAnnouncePort);
  }

  /// Stops emitting UDP announcements and releases all sender sockets.
  void stopAnnouncing() {
    _announcementTimer?.cancel();
    _announcementTimer = null;
    _isAnnouncing = false;

    _closeBroadcastSockets();
    DebugLogger.log('OrpheusBeaconService: Stopped announcing');
  }

  void _closeBroadcastSockets() {
    if (_broadcastSocket != null) {
      try {
        _broadcastSocket!.close();
      } catch (_) {}
      _broadcastSocket = null;
    }
    for (final socket in _interfaceBroadcastSockets.values) {
      try {
        socket.close();
      } catch (_) {}
    }
    _interfaceBroadcastSockets.clear();
  }

  bool _resolveIsPlaying() {
    final provider = isPlayingProvider;
    if (provider != null) {
      return provider();
    }
    try {
      return AudioPlayerService.instance.isPlaying;
    } catch (_) {
      return false;
    }
  }

  Uint8List _encodeBeaconPayload() {
    final payload = {
      'service': kServiceName,
      'version': kProtocolVersion,
      'device_id': deviceId,
      'device_name': deviceName,
      'platform': platformName,
      'port': serverPort,
      'can_be_controlled': PlatformCapabilities.canActAsRemoteHost,
      'is_playing': _resolveIsPlaying(),
    };
    return Uint8List.fromList(utf8.encode(jsonEncode(payload)));
  }

  /// Sends beacons across all active IPv4 interfaces (directed `/24` subnet
  /// broadcast + `255.255.255.255`) or to [_explicitBroadcastAddress] if set.
  Future<void> _sendBeaconBurst(int port) async {
    if (!_isAnnouncing || _broadcastSocket == null) return;

    final data = _encodeBeaconPayload();

    if (_explicitBroadcastAddress != null) {
      _safeSocketSend(_broadcastSocket!, data, _explicitBroadcastAddress!, port);
      return;
    }

    List<String> localIps = const [];
    try {
      final interfaces = await (interfaceProvider ??
          () => NetworkInterface.list(
                type: InternetAddressType.IPv4,
                includeLoopback: false,
              ))();
      localIps = extractUsableIpv4Addresses(interfaces);
    } catch (e) {
      DebugLogger.log('OrpheusBeaconService: Error enumerating interfaces: $e');
    }

    if (!_isAnnouncing || _broadcastSocket == null) return;

    final targets = computeSubnetBroadcastTargets(localIps);
    for (final target in targets) {
      _safeSocketSend(_broadcastSocket!, data, target, port);
    }

    // Bind dedicated sender sockets per active IPv4 interface so multi-homed
    // hosts (e.g. phone with cellular + hotspot AP) transmit out the AP/Wi-Fi
    // interface instead of only the default route.
    await _syncInterfaceBroadcastSockets(localIps);
    if (!_isAnnouncing) return;

    for (final entry in _interfaceBroadcastSockets.entries) {
      final ifaceIp = entry.key;
      final socket = entry.value;
      final directedIp = _directedBroadcastForIpv4(ifaceIp);
      if (directedIp != null) {
        final addr = InternetAddress.tryParse(directedIp);
        if (addr != null) {
          _safeSocketSend(socket, data, addr, port);
        }
      }
      _safeSocketSend(
        socket,
        data,
        InternetAddress('255.255.255.255'),
        port,
      );
    }
  }

  Future<void> _syncInterfaceBroadcastSockets(List<String> localIps) async {
    final activeSet = localIps.toSet();
    final staleKeys = _interfaceBroadcastSockets.keys
        .where((ip) => !activeSet.contains(ip))
        .toList();
    for (final key in staleKeys) {
      try {
        _interfaceBroadcastSockets.remove(key)?.close();
      } catch (_) {}
    }

    for (final ip in localIps) {
      if (_interfaceBroadcastSockets.containsKey(ip)) continue;
      final bindAddr = InternetAddress.tryParse(ip);
      if (bindAddr == null) continue;
      try {
        final socket = await RawDatagramSocket.bind(
          bindAddr,
          0,
          reuseAddress: true,
          reusePort: true,
        );
        socket.broadcastEnabled = true;
        if (_isAnnouncing) {
          _interfaceBroadcastSockets[ip] = socket;
        } else {
          socket.close();
        }
      } catch (e) {
        DebugLogger.log(
          'OrpheusBeaconService: Skipping broadcast socket for $ip: $e',
        );
      }
    }
  }

  void _safeSocketSend(
    RawDatagramSocket socket,
    List<int> data,
    InternetAddress destination,
    int port,
  ) {
    try {
      socket.send(data, destination, port);
    } catch (e) {
      DebugLogger.log(
        'OrpheusBeaconService: Error sending beacon to ${destination.address}:$port: $e',
      );
    }
  }

  // ── Listening Mode (Client / Mobile) ─────────────────────────────────────

  /// Acquires a shared listening lease and starts UDP listening if not active.
  /// Pair with [releaseListening] so closing one UI screen does not stop
  /// discovery for other active screens such as [NexusView].
  Future<void> acquireListening({
    int beaconPort = kDefaultBeaconPort,
    Duration nodeTimeout = kDefaultNodeTimeout,
    InternetAddress? bindAddress,
  }) async {
    _listenerRefCount++;
    if (!_isListening) {
      await startListening(
        beaconPort: beaconPort,
        nodeTimeout: nodeTimeout,
        bindAddress: bindAddress,
      );
    }
  }

  /// Releases one shared listening lease and stops the UDP socket only when
  /// no consumers remain.
  void releaseListening() {
    if (_listenerRefCount > 0) {
      _listenerRefCount--;
    }
    if (_listenerRefCount == 0) {
      stopListening(force: true);
    }
  }

  /// Starts listening for LAN beacon announcements on [beaconPort].
  Future<void> startListening({
    int beaconPort = kDefaultBeaconPort,
    Duration nodeTimeout = kDefaultNodeTimeout,
    InternetAddress? bindAddress,
  }) async {
    _activeListenPort = beaconPort;
    _activeNodeTimeout = nodeTimeout;
    _activeListenBindAddress = bindAddress;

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

      final boundSocket = _listeningSocket!;
      boundSocket.listen(
        (event) {
          if (event == RawSocketEvent.read) {
            _handleIncomingDatagram();
          }
        },
        onError: (e, stack) {
          DebugLogger.log('OrpheusBeaconService: Socket listen error: $e');
        },
        onDone: () {
          if (identical(_listeningSocket, boundSocket)) {
            _isListening = false;
          }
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
  /// When [force] is `false` and multiple leases are active, decrements the
  /// lease count without tearing down the shared socket.
  void stopListening({bool force = false}) {
    if (!force && _listenerRefCount > 1) {
      _listenerRefCount--;
      return;
    }
    _listenerRefCount = 0;
    _closeListeningSocketOnly();
    DebugLogger.log('OrpheusBeaconService: Stopped listening');
  }

  void _closeListeningSocketOnly() {
    _expirationTimer?.cancel();
    _expirationTimer = null;
    _isListening = false;

    final socket = _listeningSocket;
    _listeningSocket = null;
    if (socket != null) {
      try {
        socket.close();
      } catch (_) {}
    }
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

      final resolvedPlatform = ping.platform.trim().isNotEmpty
          ? ping.platform.trim()
          : 'unknown';
      final canControl = ping.raw['canBeControlled'] == true ||
          PlatformCapabilities.isEligibleRemoteHostPlatform(resolvedPlatform);

      final node = DiscoveredNode(
        deviceId: resolvedId,
        deviceName: ping.deviceName.trim().isNotEmpty
            ? ping.deviceName.trim()
            : resolvedAddress.address,
        platform: resolvedPlatform,
        port: port,
        address: resolvedAddress,
        version: ping.version.trim().isNotEmpty
            ? ping.version.trim()
            : kProtocolVersion,
        lastSeen: DateTime.now(),
        isManual: true,
        canBeControlled: canControl,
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

  // ── Connectivity Change Monitoring ────────────────────────────────────────

  /// Subscribes to OS network/connectivity changes (with [debounce]) so UDP
  /// broadcast and listening sockets are automatically rebound when a hotspot
  /// or Wi-Fi network is toggled after app startup.
  void startConnectivityMonitoring({
    Stream<List<ConnectivityResult>>? connectivityStream,
    Duration debounce = const Duration(milliseconds: 600),
  }) {
    if (_isDisposed) return;
    _connectivitySub?.cancel();
    final stream = connectivityStream ?? Connectivity().onConnectivityChanged;
    _connectivitySub = stream.listen(
      (results) {
        if (_isDisposed) return;
        final hasInterface = results.any((r) => r != ConnectivityResult.none);
        if (!hasInterface) return;

        _connectivityDebounceTimer?.cancel();
        _connectivityDebounceTimer = Timer(debounce, () {
          unawaited(refreshNetworkBindings());
        });
      },
      onError: (e) {
        DebugLogger.log('OrpheusBeaconService: Connectivity stream error: $e');
      },
    );
  }

  /// Stops listening to connectivity changes.
  void stopConnectivityMonitoring() {
    _connectivityDebounceTimer?.cancel();
    _connectivityDebounceTimer = null;
    _connectivitySub?.cancel();
    _connectivitySub = null;
  }

  /// Re-binds active UDP sockets and sends a fresh beacon burst across all
  /// currently active IPv4 interfaces.
  Future<void> refreshNetworkBindings() async {
    if (_isDisposed) return;

    DebugLogger.log('OrpheusBeaconService: Refreshing UDP network bindings...');

    if (_isAnnouncing) {
      _closeBroadcastSockets();
      _isAnnouncing = false;
      try {
        await startAnnouncing(
          beaconPort: _activeAnnouncePort,
          interval: _activeAnnounceInterval,
          broadcastAddress: _explicitBroadcastAddress,
        );
      } catch (e) {
        DebugLogger.log(
          'OrpheusBeaconService: Failed to refresh announce sockets: $e',
        );
      }
    }

    if (_isListening || _listenerRefCount > 0) {
      _closeListeningSocketOnly();
      try {
        await startListening(
          beaconPort: _activeListenPort,
          nodeTimeout: _activeNodeTimeout,
          bindAddress: _activeListenBindAddress,
        );
      } catch (e) {
        DebugLogger.log(
          'OrpheusBeaconService: Failed to refresh listening socket: $e',
        );
      }
    }
  }

  // ── Lifecycle & Power Management ──────────────────────────────────────────

  /// Pauses advertising and discovery to conserve battery on mobile devices.
  void pause() {
    _wasAnnouncingBeforePause = _isAnnouncing;
    _wasListeningBeforePause = _isListening || _listenerRefCount > 0;

    if (_isAnnouncing) {
      stopAnnouncing();
    }
    if (_isListening) {
      _closeListeningSocketOnly();
    }
    _stopManualKeepAliveTimer();
    DebugLogger.log('OrpheusBeaconService: Paused');
  }

  /// Resumes advertising and discovery if they were active before pausing.
  Future<void> resume({
    int? beaconPort,
    Duration? interval,
    Duration? nodeTimeout,
  }) async {
    if (_isDisposed) return;
    DebugLogger.log('OrpheusBeaconService: Resuming...');
    if (_wasAnnouncingBeforePause) {
      await startAnnouncing(
        beaconPort: beaconPort ?? _activeAnnouncePort,
        interval: interval ?? _activeAnnounceInterval,
        broadcastAddress: _explicitBroadcastAddress,
      );
    }
    if (_wasListeningBeforePause || _listenerRefCount > 0) {
      await startListening(
        beaconPort: beaconPort ?? _activeListenPort,
        nodeTimeout: nodeTimeout ?? _activeNodeTimeout,
        bindAddress: _activeListenBindAddress,
      );
    }
    _ensureManualKeepAliveTimer();
  }

  /// Cleans up all sockets, timers, and broadcast stream controllers.
  Future<void> dispose() async {
    _isDisposed = true;
    stopConnectivityMonitoring();
    stopAnnouncing();
    stopListening(force: true);
    _stopManualKeepAliveTimer();
    _manualFailureCounts.clear();
    _activeNodes.clear();

    await _nodeDiscoveredController.close();
    await _nodesChangedController.close();
  }
}
