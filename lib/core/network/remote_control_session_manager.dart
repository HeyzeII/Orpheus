import 'dart:async';

import 'package:flutter/foundation.dart';

import '../utils/platform_capabilities.dart';
import 'ephemeral_remote_art_store.dart';
import 'local_sync_client.dart';
import 'orpheus_beacon_service.dart';
import 'remote_control_models.dart';

/// Outcome returned by a pairing request or pairing-status poll.
enum RemotePairStatus {
  approved,
  pending,
  rejected,
  expired,
}

class RemotePairResult {
  final RemotePairStatus status;
  final String? sessionToken;
  final String? requestId;

  const RemotePairResult({
    required this.status,
    this.sessionToken,
    this.requestId,
  });
}

typedef RemotePairRequester = Future<RemotePairResult> Function(
  DiscoveredNode host,
);
typedef RemotePairStatusPoller = Future<RemotePairResult> Function(
  DiscoveredNode host,
  String requestId,
);
typedef RemoteSnapshotFetcher = Future<RemotePlaybackSnapshot> Function(
  DiscoveredNode host,
  String sessionToken,
);
typedef RemoteCommandSender = Future<void> Function(
  DiscoveredNode host,
  String sessionToken,
  RemoteCommand command,
);
typedef RemoteArtFetcher = Future<Uint8List?> Function(
  DiscoveredNode host,
  String sessionToken,
  String trackId,
  String? artHash,
);
typedef RemoteDisconnectNotifier = Future<void> Function(
  DiscoveredNode host,
  String sessionToken,
);
typedef RemotePlaylistsFetcher = Future<List<RemotePlaylistSummary>> Function(
  DiscoveredNode host,
  String sessionToken,
);
typedef RemoteHostResolver = DiscoveredNode? Function(String deviceId);

/// State machine managing a mobile controller's LAN remote-control session.
///
/// Supports a configurable grace window (`graceWindow`, default 15s) on
/// transient connection loss: transitions `connected -> reconnecting`, retries
/// silently every `reconnectInterval` (default 2s), restores `connected` with
/// the same `sessionToken` if the host responds in time, or purges state and
/// `EphemeralRemoteArtStore` on timeout or manual `disconnect()`.
class RemoteControlSessionManager {
  static const Duration kDefaultGraceWindow = Duration(seconds: 15);
  static const Duration kDefaultReconnectInterval = Duration(seconds: 2);
  static const Duration kDefaultPollInterval = Duration(seconds: 1);
  static const Duration kDefaultPausedPollInterval = Duration(seconds: 4);
  static const Duration kDefaultBackgroundUiPollInterval = Duration(seconds: 4);

  final Duration graceWindow;
  final Duration reconnectInterval;
  final Duration pollInterval;
  final Duration pausedPollInterval;
  final Duration backgroundUiPollInterval;
  final EphemeralRemoteArtStore artStore;
  final DateTime Function() _now;

  final RemotePairRequester? requestPair;
  final RemotePairStatusPoller? pollPairStatus;
  final RemoteSnapshotFetcher? fetchSnapshot;
  final RemoteCommandSender? sendCommandCallback;
  final RemoteArtFetcher? fetchArt;
  final RemoteDisconnectNotifier? notifyDisconnect;
  final RemotePlaylistsFetcher? fetchPlaylists;
  final RemoteHostResolver? resolveHostById;

  final ValueNotifier<RemoteSessionState> stateNotifier =
      ValueNotifier<RemoteSessionState>(RemoteSessionState.disconnected);
  final ValueNotifier<RemotePlaybackSnapshot?> snapshotNotifier =
      ValueNotifier<RemotePlaybackSnapshot?>(null);
  final ValueNotifier<DiscoveredNode?> activeHostNotifier =
      ValueNotifier<DiscoveredNode?>(null);

  String? _sessionToken;
  String? _pendingRequestId;
  DateTime? _reconnectDeadline;
  String? _lastFetchedArtKey;

  Timer? _pollTimer;
  Timer? _reconnectTimer;
  Timer? _pairPollTimer;
  bool _isPollingSnapshot = false;
  bool _isReconnectingTick = false;
  bool _isBackgroundSuspended = false;
  bool _isRemoteViewVisible = false;
  int _commandEpoch = 0;
  Duration? _activePollInterval;
  bool _disposed = false;

  RemoteControlSessionManager({
    this.graceWindow = kDefaultGraceWindow,
    this.reconnectInterval = kDefaultReconnectInterval,
    this.pollInterval = kDefaultPollInterval,
    this.pausedPollInterval = kDefaultPausedPollInterval,
    this.backgroundUiPollInterval = kDefaultBackgroundUiPollInterval,
    EphemeralRemoteArtStore? artStore,
    DateTime Function()? nowProvider,
    this.requestPair,
    this.pollPairStatus,
    this.fetchSnapshot,
    RemoteCommandSender? sendCommand,
    this.fetchArt,
    this.notifyDisconnect,
    this.fetchPlaylists,
    this.resolveHostById,
  })  : artStore = artStore ?? EphemeralRemoteArtStore.instance,
        _now = nowProvider ?? DateTime.now,
        sendCommandCallback = sendCommand;

  RemoteSessionState get state => stateNotifier.value;
  RemotePlaybackSnapshot? get snapshot => snapshotNotifier.value;
  DiscoveredNode? get activeHost => activeHostNotifier.value;
  String? get sessionToken => _sessionToken;
  bool get isConnected => state == RemoteSessionState.connected;
  bool get isBackgroundSuspended => _isBackgroundSuspended;
  bool get isRemoteUiActive => _isRemoteViewVisible;

  @visibleForTesting
  Duration get currentEffectivePollInterval => _computeEffectivePollInterval();

  Duration _computeEffectivePollInterval() {
    if (!_isRemoteViewVisible) {
      return backgroundUiPollInterval;
    }
    if (snapshotNotifier.value?.isPlaying == true) {
      return pollInterval;
    }
    return pausedPollInterval;
  }

  /// Notifies the session manager whether [RemoteControlView] is currently
  /// visible in the foreground UI so polling can adapt between active (1s) and
  /// background-chip / paused (4s) cadence.
  void setRemoteUiActive(bool active) {
    if (_disposed || _isRemoteViewVisible == active) return;
    _isRemoteViewVisible = active;
    if (state == RemoteSessionState.connected && !_isBackgroundSuspended) {
      _syncPollingCadence();
      if (active) {
        unawaited(refreshSnapshot());
      }
    }
  }

  bool _isUnauthorizedError(Object error) {
    return error is LocalSyncClientException &&
        (error.statusCode == 401 || error.statusCode == 403);
  }

  /// Initiates a pairing and remote-control session with [host].
  ///
  /// Enforces platform role rules: the local device must be mobile
  /// (`PlatformCapabilities.canActAsRemoteController`) and [host] must be an
  /// eligible desktop platform.
  Future<void> connectToHost(DiscoveredNode host) async {
    _ensureNotDisposed();
    if (!PlatformCapabilities.canActAsRemoteController) {
      throw StateError(
        'Solo dispositivos móviles pueden actuar como control remoto.',
      );
    }
    if (!PlatformCapabilities.isEligibleRemoteHostPlatform(host.platform)) {
      throw ArgumentError(
        'El nodo "${host.deviceName}" (${host.platform}) no es un reproductor de escritorio elegible.',
      );
    }
    final requester = requestPair;
    if (requester == null) {
      throw StateError('No se configuró un transporte de emparejamiento.');
    }

    await disconnect();

    activeHostNotifier.value = host;
    stateNotifier.value = RemoteSessionState.requestingPair;

    try {
      final result = await requester(host);
      if (_disposed) return;
      await _handlePairResult(host, result);
    } catch (_) {
      if (!_disposed) {
        await disconnect();
      }
      rethrow;
    }
  }

  Future<void> _handlePairResult(
    DiscoveredNode host,
    RemotePairResult result,
  ) async {
    switch (result.status) {
      case RemotePairStatus.approved:
        final token = result.sessionToken?.trim() ?? '';
        if (token.isEmpty) {
          throw StateError('El host aprobó la sesión sin sessionToken.');
        }
        _sessionToken = token;
        _pendingRequestId = null;
        _pairPollTimer?.cancel();
        _pairPollTimer = null;
        stateNotifier.value = RemoteSessionState.connected;
        await refreshSnapshot();
        _startSnapshotPolling();
        break;

      case RemotePairStatus.pending:
        _pendingRequestId = result.requestId;
        stateNotifier.value = RemoteSessionState.pendingApproval;
        _startPairStatusPolling(host);
        break;

      case RemotePairStatus.rejected:
        _clearTransientSession(nextState: RemoteSessionState.rejected);
        break;

      case RemotePairStatus.expired:
        _clearTransientSession(nextState: RemoteSessionState.expired);
        break;
    }
  }

  void _startPairStatusPolling(DiscoveredNode host) {
    _pairPollTimer?.cancel();
    final poller = pollPairStatus;
    final reqId = _pendingRequestId;
    if (poller == null || reqId == null || reqId.isEmpty) return;

    _pairPollTimer = Timer.periodic(pollInterval, (_) async {
      if (_disposed || state != RemoteSessionState.pendingApproval) {
        _pairPollTimer?.cancel();
        return;
      }
      try {
        final result = await poller(host, reqId);
        if (_disposed || state != RemoteSessionState.pendingApproval) return;
        if (result.status != RemotePairStatus.pending) {
          await _handlePairResult(host, result);
        }
      } catch (_) {
        // Keep waiting until explicit rejection/expiration or manual disconnect.
      }
    });
  }

  void _startSnapshotPolling() {
    _pollTimer?.cancel();
    if (fetchSnapshot == null) {
      _activePollInterval = null;
      return;
    }
    final interval = _computeEffectivePollInterval();
    _activePollInterval = interval;
    _pollTimer = Timer.periodic(interval, (_) {
      unawaited(refreshSnapshot());
    });
  }

  void _syncPollingCadence() {
    if (_disposed ||
        _isBackgroundSuspended ||
        state != RemoteSessionState.connected ||
        fetchSnapshot == null) {
      return;
    }
    final nextInterval = _computeEffectivePollInterval();
    if (_pollTimer == null || _activePollInterval != nextInterval) {
      _startSnapshotPolling();
    }
  }

  /// Fetches the latest [RemotePlaybackSnapshot] from the connected host.
  ///
  /// If fetching fails while `connected`, enters `reconnecting` with the
  /// configured grace window instead of disconnecting immediately.
  Future<void> refreshSnapshot() async {
    if (_disposed || _isPollingSnapshot || _isBackgroundSuspended) return;
    if (state != RemoteSessionState.connected) return;
    final host = activeHostNotifier.value;
    final token = _sessionToken;
    final fetcher = fetchSnapshot;
    if (host == null || token == null || fetcher == null) return;

    _isPollingSnapshot = true;
    final startEpoch = _commandEpoch;
    try {
      final snap = await fetcher(host, token);
      if (_disposed ||
          _isBackgroundSuspended ||
          state != RemoteSessionState.connected ||
          _commandEpoch != startEpoch) {
        return;
      }
      snapshotNotifier.value = snap;
      _syncPollingCadence();
      await _syncEphemeralArt(host, token, snap.currentTrack);
    } catch (e) {
      if (!_disposed && _isUnauthorizedError(e)) {
        await disconnect();
        return;
      }
      if (!_disposed &&
          !_isBackgroundSuspended &&
          state == RemoteSessionState.connected) {
        _enterReconnecting();
      }
    } finally {
      _isPollingSnapshot = false;
    }
  }

  /// Fetches the connected host's playlists on demand.
  Future<List<RemotePlaylistSummary>> fetchRemotePlaylists() async {
    _ensureNotDisposed();
    if (state != RemoteSessionState.connected) {
      throw StateError('No hay una sesión remota conectada.');
    }
    final host = activeHostNotifier.value;
    final token = _sessionToken;
    final fetcher = fetchPlaylists;
    if (host == null || token == null || fetcher == null) {
      return const [];
    }
    try {
      return await fetcher(host, token);
    } catch (e) {
      if (!_disposed && _isUnauthorizedError(e)) {
        await disconnect();
      }
      rethrow;
    }
  }

  /// Sends a [RemoteCommand] to the active desktop host.
  Future<void> sendCommand(RemoteCommand command) async {
    _ensureNotDisposed();
    if (state != RemoteSessionState.connected) {
      throw StateError('No hay una sesión remota conectada.');
    }
    final host = activeHostNotifier.value;
    final token = _sessionToken;
    final sender = sendCommandCallback;
    if (host == null || token == null || sender == null) {
      throw StateError('Transporte de comandos no disponible.');
    }

    _commandEpoch++;
    try {
      await sender(host, token, command);
    } catch (e) {
      if (!_disposed && _isUnauthorizedError(e)) {
        await disconnect();
        rethrow;
      }
      if (!_disposed &&
          !_isBackgroundSuspended &&
          state == RemoteSessionState.connected) {
        _enterReconnecting();
      }
      rethrow;
    }
  }

  /// Suspends active snapshot polling and reconnect timers while the app is
  /// backgrounded or the screen is turned off, preserving [sessionToken] and
  /// [activeHost] so the session can be recovered on resume.
  void onAppPaused() {
    if (_disposed) return;
    if (state != RemoteSessionState.connected &&
        state != RemoteSessionState.reconnecting) {
      return;
    }
    _isBackgroundSuspended = true;
    _pollTimer?.cancel();
    _pollTimer = null;
    _activePollInterval = null;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _reconnectDeadline = null;
  }

  /// Resumes a backgrounded remote session with a fresh [graceWindow] and
  /// triggers an immediate sync attempt so transient Wi-Fi wakeups recover
  /// seamlessly without requiring re-pairing.
  Future<void> onAppResumed() async {
    if (_disposed) return;
    _isBackgroundSuspended = false;
    if (_sessionToken == null || activeHostNotifier.value == null) return;
    if (state != RemoteSessionState.connected &&
        state != RemoteSessionState.reconnecting) {
      return;
    }

    _pollTimer?.cancel();
    _pollTimer = null;
    _activePollInterval = null;
    _reconnectTimer?.cancel();
    _reconnectDeadline = _now().add(graceWindow);
    stateNotifier.value = RemoteSessionState.reconnecting;
    _reconnectTimer = Timer.periodic(reconnectInterval, (_) {
      unawaited(attemptReconnectTick());
    });
    await attemptReconnectTick();
  }

  void _enterReconnecting() {
    if (_disposed ||
        _isBackgroundSuspended ||
        state == RemoteSessionState.reconnecting) {
      return;
    }
    _pollTimer?.cancel();
    _pollTimer = null;
    _activePollInterval = null;
    _reconnectDeadline = _now().add(graceWindow);
    stateNotifier.value = RemoteSessionState.reconnecting;

    _reconnectTimer?.cancel();
    _reconnectTimer = Timer.periodic(reconnectInterval, (_) {
      unawaited(attemptReconnectTick());
    });
  }

  /// Executes a single silent reconnection attempt during the grace window.
  ///
  /// Exposed for deterministic testing; also invoked automatically by the
  /// internal `reconnectInterval` timer.
  @visibleForTesting
  Future<void> attemptReconnectTick() async {
    if (_disposed || _isReconnectingTick || _isBackgroundSuspended) return;
    if (state != RemoteSessionState.reconnecting) return;

    final host = activeHostNotifier.value;
    final token = _sessionToken;
    final fetcher = fetchSnapshot;
    final deadline = _reconnectDeadline;

    if (host == null || token == null || fetcher == null || deadline == null) {
      await disconnect();
      return;
    }

    if (!_now().isBefore(deadline)) {
      await disconnect();
      return;
    }

    _isReconnectingTick = true;
    try {
      final snap = await fetcher(host, token);
      if (_disposed ||
          _isBackgroundSuspended ||
          state != RemoteSessionState.reconnecting) {
        return;
      }
      _reconnectTimer?.cancel();
      _reconnectTimer = null;
      _reconnectDeadline = null;
      stateNotifier.value = RemoteSessionState.connected;
      snapshotNotifier.value = snap;
      _syncPollingCadence();
      await _syncEphemeralArt(host, token, snap.currentTrack);
      _startSnapshotPolling();
    } catch (e) {
      if (!_disposed && _isUnauthorizedError(e)) {
        await disconnect();
        return;
      }
      // Only during reconnect failure, check if the beacon discovered a new IP
      // for the same host deviceId without touching active/healthy sessions.
      if (!_disposed && !_isBackgroundSuspended && resolveHostById != null) {
        final updatedHost = resolveHostById!(host.deviceId);
        if (updatedHost != null &&
            (updatedHost.address.address != host.address.address ||
                updatedHost.port != host.port)) {
          activeHostNotifier.value = updatedHost;
        }
      }
      if (!_disposed &&
          !_isBackgroundSuspended &&
          state == RemoteSessionState.reconnecting &&
          !_now().isBefore(deadline)) {
        await disconnect();
      }
    } finally {
      _isReconnectingTick = false;
    }
  }

  Future<void> _syncEphemeralArt(
    DiscoveredNode host,
    String token,
    RemoteTrackInfo? track,
  ) async {
    if (track == null || !track.hasArt) {
      _lastFetchedArtKey = null;
      artStore.clear();
      return;
    }

    final artKey = track.effectiveArtKey;
    if (_lastFetchedArtKey == artKey && artStore.hasArt) {
      return;
    }

    final fetcher = fetchArt;
    if (fetcher == null) return;

    try {
      final bytes = await fetcher(host, token, track.id, track.artHash);
      if (_disposed ||
          (state != RemoteSessionState.connected &&
              state != RemoteSessionState.reconnecting)) {
        return;
      }
      if (bytes != null && bytes.isNotEmpty) {
        _lastFetchedArtKey = artKey;
        artStore.setArt(artKey: artKey, bytes: bytes);
      } else {
        _lastFetchedArtKey = null;
        artStore.clear();
      }
    } catch (_) {
      // Non-fatal: keep playback telemetry alive even if cover fetch fails.
    }
  }

  /// Manually closes the active session, notifies the host (best-effort),
  /// clears the `sessionToken`, and purges `EphemeralRemoteArtStore`.
  Future<void> disconnect() async {
    final host = activeHostNotifier.value;
    final token = _sessionToken;

    _clearTransientSession(nextState: RemoteSessionState.disconnected);

    if (host != null && token != null && notifyDisconnect != null) {
      try {
        await notifyDisconnect!(host, token);
      } catch (_) {}
    }
  }

  void _clearTransientSession({required RemoteSessionState nextState}) {
    _pollTimer?.cancel();
    _pollTimer = null;
    _activePollInterval = null;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _pairPollTimer?.cancel();
    _pairPollTimer = null;

    _sessionToken = null;
    _pendingRequestId = null;
    _reconnectDeadline = null;
    _lastFetchedArtKey = null;
    _isBackgroundSuspended = false;

    snapshotNotifier.value = null;
    activeHostNotifier.value = null;
    artStore.clear();
    stateNotifier.value = nextState;
  }

  void _ensureNotDisposed() {
    if (_disposed) {
      throw StateError('RemoteControlSessionManager ya fue cerrado.');
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _clearTransientSession(nextState: RemoteSessionState.disconnected);
    stateNotifier.dispose();
    snapshotNotifier.dispose();
    activeHostNotifier.dispose();
  }
}
