import 'dart:async';
import 'dart:typed_data';

import 'local_sync_client.dart';
import 'orpheus_beacon_service.dart';
import 'remote_control_models.dart';
import 'remote_control_session_manager.dart';
import 'ephemeral_remote_art_store.dart';

/// Singleton coordinator wiring [RemoteControlSessionManager] to [LocalSyncClient],
/// [OrpheusBeaconService], and [EphemeralRemoteArtStore] for mobile devices.
class RemoteControlCoordinator {
  RemoteControlCoordinator._() {
    sessionManager = RemoteControlSessionManager(
      artStore: EphemeralRemoteArtStore.instance,
      requestPair: _requestPair,
      pollPairStatus: _pollPairStatus,
      fetchSnapshot: _fetchSnapshot,
      sendCommand: _sendCommand,
      fetchArt: _fetchArt,
      notifyDisconnect: _notifyDisconnect,
      fetchPlaylists: _fetchPlaylists,
      resolveHostById: _resolveHostById,
    );
  }

  static final RemoteControlCoordinator instance = RemoteControlCoordinator._();

  late final RemoteControlSessionManager sessionManager;
  final LocalSyncClient _client = LocalSyncClient(timeout: const Duration(seconds: 4));

  RemoteSessionState get state => sessionManager.state;
  RemotePlaybackSnapshot? get snapshot => sessionManager.snapshot;
  DiscoveredNode? get activeHost => sessionManager.activeHost;

  Future<RemotePairResult> _requestPair(DiscoveredNode host) {
    final beacon = OrpheusBeaconService.instance;
    return _client.requestRemotePairing(
      host,
      controllerDeviceId: beacon.deviceId,
      controllerDeviceName: beacon.deviceName,
      controllerPlatform: beacon.platformName,
    );
  }

  Future<RemotePairResult> _pollPairStatus(DiscoveredNode host, String requestId) {
    return _client.getRemotePairingStatus(host, requestId);
  }

  Future<RemotePlaybackSnapshot> _fetchSnapshot(
    DiscoveredNode host,
    String sessionToken,
  ) {
    return _client.fetchRemotePlaybackState(host, sessionToken);
  }

  Future<void> _sendCommand(
    DiscoveredNode host,
    String sessionToken,
    RemoteCommand command,
  ) async {
    final updatedSnapshot = await _client.sendRemoteCommand(
      host,
      sessionToken,
      command,
    );
    sessionManager.snapshotNotifier.value = updatedSnapshot;
  }

  Future<Uint8List?> _fetchArt(
    DiscoveredNode host,
    String sessionToken,
    String trackId,
    String? artHash,
  ) {
    return _client.fetchRemoteCoverArtBytes(host, sessionToken);
  }

  Future<void> _notifyDisconnect(DiscoveredNode host, String sessionToken) {
    return _client.disconnectRemoteSession(host, sessionToken);
  }

  Future<List<RemotePlaylistSummary>> _fetchPlaylists(
    DiscoveredNode host,
    String sessionToken,
  ) {
    return _client.fetchRemotePlaylists(host, sessionToken);
  }

  DiscoveredNode? _resolveHostById(String deviceId) {
    for (final node in OrpheusBeaconService.instance.activeNodes) {
      if (node.deviceId == deviceId) return node;
    }
    return null;
  }

  /// Fetches the connected desktop host's playlists on demand.
  Future<List<RemotePlaylistSummary>> fetchPlaylists() {
    return sessionManager.fetchRemotePlaylists();
  }

  /// Initiates pairing and remote control against an eligible desktop [host].
  Future<void> connectToHost(DiscoveredNode host) {
    return sessionManager.connectToHost(host);
  }

  /// Sends a [RemoteCommand] to the connected desktop host and refreshes art if needed.
  Future<void> sendCommand(RemoteCommand command) async {
    await sessionManager.sendCommand(command);
    unawaited(sessionManager.refreshSnapshot());
  }

  /// Terminates the active session and purges in-memory artwork.
  Future<void> disconnect() {
    return sessionManager.disconnect();
  }
}
