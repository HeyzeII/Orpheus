import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../database/local_database.dart';
import '../models/playlist.dart';
import '../models/track.dart';
import '../services/audio_player_service.dart';
import '../utils/platform_capabilities.dart';
import 'remote_control_models.dart';

/// Abstraction over the local desktop playback engine so [RemoteHostController]
/// can be tested deterministically without initializing native libmpv.
abstract class RemotePlayerAdapter {
  bool get isPlaying;
  Duration get position;
  Duration get duration;
  double get volume;
  bool get shuffleEnabled;
  PlayerRepeatMode get repeatMode;
  String get contextName;
  Track? get currentTrack;
  List<Track> get userQueue;
  List<Track> get contextQueue;

  Future<void> play();
  Future<void> pause();
  Future<void> next();
  Future<void> previous();
  Future<void> seek(Duration position);
  Future<void> setVolume(double volume);
  Future<void> playUserQueueItem(int index);
  Future<void> playContextQueueItem(int relativeIndex);
  Future<void> loadPlaylist(
    List<Track> tracks, {
    int initialIndex = 0,
    String? contextName,
    bool? shuffle,
  });
  bool isTrackLiked(String trackId);
  Future<bool> toggleTrackLike(String trackId);
  Future<void> toggleShuffle();
  Future<void> toggleRepeat();
}

class _AudioPlayerServiceAdapter implements RemotePlayerAdapter {
  AudioPlayerService get _service => AudioPlayerService.instance;

  @override
  bool get isPlaying => _service.isPlaying;
  @override
  Duration get position => _service.position;
  @override
  Duration get duration => _service.duration;
  @override
  double get volume => _service.volume;
  @override
  bool get shuffleEnabled => _service.shuffleEnabled;
  @override
  PlayerRepeatMode get repeatMode => _service.repeatMode;
  @override
  String get contextName => _service.contextName;
  @override
  Track? get currentTrack => _service.currentTrack;
  @override
  List<Track> get userQueue => _service.userQueue;
  @override
  List<Track> get contextQueue => _service.contextQueue;

  @override
  Future<void> play() => _service.play();
  @override
  Future<void> pause() => _service.pause();
  @override
  Future<void> next() => _service.next();
  @override
  Future<void> previous() => _service.previous();
  @override
  Future<void> seek(Duration position) => _service.seek(position);
  @override
  Future<void> setVolume(double volume) => _service.setVolume(volume);
  @override
  Future<void> playUserQueueItem(int index) => _service.playUserQueueItem(index);
  @override
  Future<void> playContextQueueItem(int relativeIndex) =>
      _service.playContextQueueItem(relativeIndex);
  @override
  Future<void> loadPlaylist(
    List<Track> tracks, {
    int initialIndex = 0,
    String? contextName,
    bool? shuffle,
  }) =>
      _service.loadPlaylist(
        tracks,
        initialIndex: initialIndex,
        contextName: contextName,
        shuffle: shuffle,
      );
  @override
  bool isTrackLiked(String trackId) =>
      LocalDatabase.instance.likedTrackIdsNotifier.value.contains(trackId);
  @override
  Future<bool> toggleTrackLike(String trackId) =>
      LocalDatabase.instance.toggleLikeOptimistic(trackId);
  @override
  Future<void> toggleShuffle() async => _service.toggleShuffle();
  @override
  Future<void> toggleRepeat() async => _service.toggleRepeat();
}

/// Thrown when a client exceeds pairing request rate/cooldown limits or tries
/// to overwrite an active pending pairing request.
class RemotePairingRateLimitException implements Exception {
  final String message;
  final int retryAfterSeconds;

  const RemotePairingRateLimitException(
    this.message, {
    this.retryAfterSeconds = 5,
  });

  @override
  String toString() => 'RemotePairingRateLimitException: $message';
}

/// Active paired mobile controller session on the desktop host.
class RemoteActiveSession {
  final String sessionToken;
  final String controllerDeviceId;
  final String controllerDeviceName;
  final String controllerPlatform;
  final DateTime connectedAt;
  DateTime lastActivityAt;

  RemoteActiveSession({
    required this.sessionToken,
    required this.controllerDeviceId,
    required this.controllerDeviceName,
    required this.controllerPlatform,
    DateTime? connectedAt,
    DateTime? lastActivityAt,
  })  : connectedAt = connectedAt ?? DateTime.now().toUtc(),
        lastActivityAt = lastActivityAt ?? DateTime.now().toUtc();
}

class _PairingOutcome {
  RemoteSessionState state;
  String? sessionToken;
  final RemotePairingRequest request;

  _PairingOutcome({
    required this.state,
    required this.request,
  });
}

/// Desktop-only controller managing incoming LAN remote-control pairing,
/// session authorization, playback snapshots, command execution, and ephemeral
/// cover art bytes.
class RemoteHostController {
  static const int kMaxUpcomingQueueItems = 50;
  static const Duration kDefaultSessionInactivityTimeout = Duration(hours: 2);
  static const Duration kDefaultPairRequestCooldown = Duration(seconds: 5);
  static const Duration kDefaultRejectedPairCooldown = Duration(seconds: 20);

  static final RemoteHostController instance = RemoteHostController();

  final RemotePlayerAdapter _player;
  final Duration requestExpiration;
  final Duration sessionInactivityTimeout;
  final Duration pairRequestCooldown;
  final Duration rejectedPairCooldown;
  final DateTime Function() _now;
  final Future<({Uint8List bytes, String mimeType})?> Function(Track track)?
      coverArtReader;
  final Future<List<({Playlist playlist, List<Track> tracks})>> Function()?
      playlistsProvider;

  final ValueNotifier<RemotePairingRequest?> pendingRequestNotifier =
      ValueNotifier<RemotePairingRequest?>(null);
  final ValueNotifier<RemoteActiveSession?> activeSessionNotifier =
      ValueNotifier<RemoteActiveSession?>(null);

  final Map<String, _PairingOutcome> _pairingOutcomes = {};
  final Map<String, String> _requestSourceKeys = {};
  final Map<String, DateTime> _lastPairRequestBySource = {};
  final Map<String, DateTime> _rejectedCooldownUntilBySource = {};
  Timer? _expirationTimer;
  bool _disposed = false;

  RemoteHostController({
    RemotePlayerAdapter? playerAdapter,
    this.requestExpiration = RemotePairingRequest.kDefaultExpiration,
    this.sessionInactivityTimeout = kDefaultSessionInactivityTimeout,
    this.pairRequestCooldown = kDefaultPairRequestCooldown,
    this.rejectedPairCooldown = kDefaultRejectedPairCooldown,
    DateTime Function()? nowProvider,
    this.coverArtReader,
    this.playlistsProvider,
  })  : _player = playerAdapter ?? _AudioPlayerServiceAdapter(),
        _now = nowProvider ?? DateTime.now;

  RemotePairingRequest? get pendingRequest => pendingRequestNotifier.value;
  RemoteActiveSession? get activeSession => activeSessionNotifier.value;
  bool get hasActiveSession => activeSessionNotifier.value != null;

  /// Registers a new pairing request from a mobile controller.
  ///
  /// Throws [StateError] if called on a non-desktop platform.
  RemotePairingRequest submitPairingRequest({
    required String controllerDeviceId,
    required String controllerDeviceName,
    required String controllerPlatform,
    String? sourceIp,
  }) {
    if (!PlatformCapabilities.canActAsRemoteHost) {
      throw StateError(
        'Solo los dispositivos de escritorio pueden aceptar control remoto.',
      );
    }

    final nowUtc = _now().toUtc();
    final cleanDeviceId = controllerDeviceId.trim().isNotEmpty
        ? controllerDeviceId.trim()
        : _generateHexToken(8);
    final sourceKey = (sourceIp != null && sourceIp.trim().isNotEmpty)
        ? sourceIp.trim()
        : cleanDeviceId;

    // Enforce rejection cooldown and per-source request rate limit.
    final rejectedUntil = _rejectedCooldownUntilBySource[sourceKey];
    if (rejectedUntil != null && nowUtc.isBefore(rejectedUntil)) {
      final secs = rejectedUntil.difference(nowUtc).inSeconds.clamp(1, 300);
      throw RemotePairingRateLimitException(
        'Solicitud rechazada recientemente. Espera $secs s antes de reintentar.',
        retryAfterSeconds: secs,
      );
    }
    final lastReqAt = _lastPairRequestBySource[sourceKey];
    if (lastReqAt != null &&
        nowUtc.difference(lastReqAt) < pairRequestCooldown) {
      final remaining =
          (pairRequestCooldown - nowUtc.difference(lastReqAt)).inSeconds.clamp(1, 60);
      throw RemotePairingRateLimitException(
        'Demasiadas solicitudes de vinculación. Espera $remaining s.',
        retryAfterSeconds: remaining,
      );
    }

    // Do not overwrite an active non-expired pending pairing prompt.
    final prev = pendingRequestNotifier.value;
    if (prev != null) {
      final outcome = _pairingOutcomes[prev.requestId];
      if (outcome != null && outcome.state == RemoteSessionState.pendingApproval) {
        if (!prev.isExpired(nowUtc)) {
          final secs = prev.expiresAt.toUtc().difference(nowUtc).inSeconds.clamp(1, 30);
          throw RemotePairingRateLimitException(
            'Ya hay una solicitud de vinculación pendiente en este equipo.',
            retryAfterSeconds: secs,
          );
        }
        outcome.state = RemoteSessionState.expired;
      }
    }

    _lastPairRequestBySource[sourceKey] = nowUtc;

    final request = RemotePairingRequest(
      requestId: _generateHexToken(12),
      controllerDeviceId: cleanDeviceId,
      controllerDeviceName: controllerDeviceName.trim().isNotEmpty
          ? controllerDeviceName.trim()
          : 'Dispositivo móvil',
      controllerPlatform: controllerPlatform.trim().toLowerCase(),
      createdAt: nowUtc,
      expiresAt: nowUtc.add(requestExpiration),
    );

    _pairingOutcomes[request.requestId] = _PairingOutcome(
      state: RemoteSessionState.pendingApproval,
      request: request,
    );
    _requestSourceKeys[request.requestId] = sourceKey;
    pendingRequestNotifier.value = request;

    _expirationTimer?.cancel();
    _expirationTimer = Timer(requestExpiration, () {
      _expirePendingRequestIfNeeded(request.requestId);
    });

    _pruneOldOutcomes();
    return request;
  }

  /// Approves [requestId], creates a new active session, and returns its token.
  String? approvePairing(String requestId) {
    final outcome = _pairingOutcomes[requestId];
    if (outcome == null) return null;

    if (outcome.state == RemoteSessionState.pendingApproval &&
        outcome.request.isExpired(_now())) {
      outcome.state = RemoteSessionState.expired;
      if (pendingRequestNotifier.value?.requestId == requestId) {
        pendingRequestNotifier.value = null;
      }
      return null;
    }

    if (outcome.state != RemoteSessionState.pendingApproval) {
      return outcome.sessionToken;
    }

    final token = _generateHexToken(24);
    outcome.state = RemoteSessionState.connected;
    outcome.sessionToken = token;

    _expirationTimer?.cancel();
    _expirationTimer = null;

    if (pendingRequestNotifier.value?.requestId == requestId) {
      pendingRequestNotifier.value = null;
    }

    activeSessionNotifier.value = RemoteActiveSession(
      sessionToken: token,
      controllerDeviceId: outcome.request.controllerDeviceId,
      controllerDeviceName: outcome.request.controllerDeviceName,
      controllerPlatform: outcome.request.controllerPlatform,
      connectedAt: _now().toUtc(),
      lastActivityAt: _now().toUtc(),
    );

    return token;
  }

  /// Rejects [requestId] and notifies polling controllers.
  bool rejectPairing(String requestId) {
    final outcome = _pairingOutcomes[requestId];
    if (outcome == null) return false;

    if (outcome.state == RemoteSessionState.pendingApproval) {
      outcome.state = RemoteSessionState.rejected;
      _expirationTimer?.cancel();
      _expirationTimer = null;
      final sourceKey = _requestSourceKeys[requestId];
      if (sourceKey != null) {
        _rejectedCooldownUntilBySource[sourceKey] =
            _now().toUtc().add(rejectedPairCooldown);
      }
      if (pendingRequestNotifier.value?.requestId == requestId) {
        pendingRequestNotifier.value = null;
      }
      return true;
    }
    return false;
  }

  /// Returns the current pairing state (and `sessionToken` once approved).
  ({RemoteSessionState state, String? sessionToken}) getPairingStatus(
    String requestId,
  ) {
    final outcome = _pairingOutcomes[requestId];
    if (outcome == null) {
      return (state: RemoteSessionState.expired, sessionToken: null);
    }

    if (outcome.state == RemoteSessionState.pendingApproval &&
        outcome.request.isExpired(_now())) {
      outcome.state = RemoteSessionState.expired;
      if (pendingRequestNotifier.value?.requestId == requestId) {
        pendingRequestNotifier.value = null;
      }
    }

    return (state: outcome.state, sessionToken: outcome.sessionToken);
  }

  /// Validates [token] against the active session using constant-time
  /// comparison, checks inactivity expiration, and refreshes activity time.
  bool validateSessionToken(String? token) {
    if (!PlatformCapabilities.canActAsRemoteHost) return false;
    final clean = token?.trim() ?? '';
    if (clean.isEmpty) return false;
    final session = activeSessionNotifier.value;
    if (session == null) return false;

    final nowUtc = _now().toUtc();
    if (nowUtc.difference(session.lastActivityAt) > sessionInactivityTimeout) {
      activeSessionNotifier.value = null;
      return false;
    }

    if (!_constantTimeEquals(session.sessionToken, clean)) return false;

    session.lastActivityAt = nowUtc;
    return true;
  }

  static bool _constantTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }

  /// Disconnects the active session. If [token] is provided, only disconnects
  /// when it matches the active session token.
  bool disconnectSession({String? token}) {
    final session = activeSessionNotifier.value;
    if (session == null) return false;
    if (token != null &&
        token.trim().isNotEmpty &&
        session.sessionToken != token.trim()) {
      return false;
    }
    activeSessionNotifier.value = null;
    return true;
  }

  /// Builds a lightweight telemetry snapshot of the current desktop player.
  RemotePlaybackSnapshot buildSnapshot() {
    final track = _player.currentTrack;
    final upcoming = <RemoteQueueItem>[];

    for (final t in _player.userQueue) {
      if (upcoming.length >= kMaxUpcomingQueueItems) break;
      upcoming.add(_toQueueItem(t));
    }
    for (final t in _player.contextQueue) {
      if (upcoming.length >= kMaxUpcomingQueueItems) break;
      upcoming.add(_toQueueItem(t));
    }

    final coverPath = track?.customMetadata.customCoverPath?.trim();
    final hasArt = coverPath != null && coverPath.isNotEmpty;
    final durMs = _player.duration.inMilliseconds > 0
        ? _player.duration.inMilliseconds
        : (track != null ? track.duration * 1000 : 0);

    return RemotePlaybackSnapshot(
      isPlaying: _player.isPlaying,
      positionMs: _player.position.inMilliseconds,
      durationMs: durMs,
      volume: _player.volume,
      shuffle: _player.shuffleEnabled,
      repeatMode: _player.repeatMode.name,
      contextName: _player.contextName,
      currentTrack: track == null
          ? null
          : RemoteTrackInfo(
              id: track.trackId,
              title: track.displayTitle,
              artist: track.displayArtist,
              album: track.displayAlbum,
              durationMs: track.duration * 1000,
              artHash: hasArt ? _artHashFor(track.trackId, coverPath) : null,
              hasArt: hasArt,
              isLiked: _player.isTrackLiked(track.trackId),
            ),
      upcomingQueue: upcoming,
      updatedAtMs: _now().toUtc().millisecondsSinceEpoch,
    );
  }

  /// Executes a typed [command] on the local desktop player and returns the
  /// updated [RemotePlaybackSnapshot].
  Future<RemotePlaybackSnapshot> executeCommand(RemoteCommand command) async {
    switch (command.type) {
      case RemoteCommandType.play:
        await _player.play();
        break;
      case RemoteCommandType.pause:
        await _player.pause();
        break;
      case RemoteCommandType.togglePlayPause:
        if (_player.isPlaying) {
          await _player.pause();
        } else {
          await _player.play();
        }
        break;
      case RemoteCommandType.next:
        await _player.next();
        break;
      case RemoteCommandType.previous:
        await _player.previous();
        break;
      case RemoteCommandType.seek:
        await _player.seek(Duration(milliseconds: command.positionMs ?? 0));
        break;
      case RemoteCommandType.setVolume:
        await _player.setVolume(command.volume ?? 1.0);
        break;
      case RemoteCommandType.skipToIndex:
        final targetIndex = command.index ?? 0;
        final userLen = _player.userQueue.length;
        if (targetIndex < userLen) {
          await _player.playUserQueueItem(targetIndex);
        } else {
          final contextRelIndex = targetIndex - userLen;
          if (contextRelIndex >= 0 &&
              contextRelIndex < _player.contextQueue.length) {
            await _player.playContextQueueItem(contextRelIndex);
          }
        }
        break;
      case RemoteCommandType.playPlaylist:
        final targetId = command.playlistId?.trim() ?? '';
        if (targetId.isEmpty) {
          throw const FormatException('playlistId cannot be empty');
        }
        final all = await _loadPlaylistsWithTracks();
        final match = all.where((e) => e.playlist.playlistId == targetId);
        if (match.isEmpty) {
          throw FormatException('Playlist not found: $targetId');
        }
        final entry = match.first;
        if (entry.tracks.isNotEmpty) {
          final int rawIdx;
          if (command.index != null) {
            rawIdx = command.index!;
          } else if (command.shuffle == true) {
            rawIdx = entry.tracks.length > 1
                ? 1 + Random().nextInt(entry.tracks.length - 1)
                : 0;
          } else {
            rawIdx = 0;
          }
          final safeIdx = rawIdx.clamp(0, entry.tracks.length - 1);
          await _player.loadPlaylist(
            entry.tracks,
            initialIndex: safeIdx,
            contextName: entry.playlist.name,
            shuffle: command.shuffle,
          );
        }
        break;
      case RemoteCommandType.toggleLike:
        final activeTrackId = _player.currentTrack?.trackId;
        final requestedTrackId = command.trackId?.trim();
        final targetTrackId = (requestedTrackId != null && requestedTrackId.isNotEmpty)
            ? requestedTrackId
            : activeTrackId;
        if (targetTrackId != null && targetTrackId.isNotEmpty) {
          await _player.toggleTrackLike(targetTrackId);
        }
        break;
      case RemoteCommandType.toggleShuffle:
        await _player.toggleShuffle();
        break;
      case RemoteCommandType.toggleRepeat:
        await _player.toggleRepeat();
        break;
    }
    return buildSnapshot();
  }

  /// Returns lightweight playlist summaries + track metadata for authenticated
  /// remote controllers.
  Future<List<RemotePlaylistSummary>> getRemotePlaylists() async {
    final entries = await _loadPlaylistsWithTracks();
    return entries.map((entry) {
      return RemotePlaylistSummary(
        playlistId: entry.playlist.playlistId,
        name: entry.playlist.name,
        isDefault: entry.playlist.isDefault,
        trackCount: entry.tracks.length,
        tracks: entry.tracks.map(_toQueueItem).toList(),
      );
    }).toList();
  }

  Future<List<({Playlist playlist, List<Track> tracks})>>
      _loadPlaylistsWithTracks() async {
    if (playlistsProvider != null) {
      return playlistsProvider!();
    }
    final playlists = await LocalDatabase.instance.getAllPlaylistsSortedByRecent();
    final allTracks = await LocalDatabase.instance.getAllTracks();
    final trackById = <int, Track>{
      for (final t in allTracks) t.id: t,
    };

    return playlists.map((p) {
      final resolved = <Track>[];
      for (final id in p.trackIds) {
        final track = trackById[id];
        if (track != null) resolved.add(track);
      }
      return (playlist: p, tracks: resolved);
    }).toList();
  }

  /// Reads the cover art bytes for the currently playing track directly into
  /// memory without creating any extra disk cache.
  Future<({Uint8List bytes, String mimeType})?> readCurrentCoverArtBytes() async {
    final track = _player.currentTrack;
    if (track == null) return null;

    if (coverArtReader != null) {
      return coverArtReader!(track);
    }

    final coverPath = track.customMetadata.customCoverPath?.trim();
    if (coverPath == null || coverPath.isEmpty) return null;

    final file = File(coverPath);
    if (!await file.exists()) return null;

    final bytes = await file.readAsBytes();
    if (bytes.isEmpty) return null;

    return (bytes: bytes, mimeType: _mimeTypeForImage(coverPath));
  }

  void _expirePendingRequestIfNeeded(String requestId) {
    if (_disposed) return;
    final outcome = _pairingOutcomes[requestId];
    if (outcome != null && outcome.state == RemoteSessionState.pendingApproval) {
      outcome.state = RemoteSessionState.expired;
      if (pendingRequestNotifier.value?.requestId == requestId) {
        pendingRequestNotifier.value = null;
      }
    }
  }

  void _pruneOldOutcomes() {
    if (_pairingOutcomes.length <= 20) return;
    final keysToRemove = _pairingOutcomes.keys
        .where((id) => id != pendingRequestNotifier.value?.requestId)
        .take(_pairingOutcomes.length - 10)
        .toList();
    for (final k in keysToRemove) {
      _pairingOutcomes.remove(k);
    }
  }

  static RemoteQueueItem _toQueueItem(Track t) {
    final coverPath = t.customMetadata.customCoverPath?.trim();
    return RemoteQueueItem(
      id: t.trackId,
      title: t.displayTitle,
      artist: t.displayArtist,
      durationMs: t.duration * 1000,
      hasArt: coverPath != null && coverPath.isNotEmpty,
    );
  }

  static String _artHashFor(String trackId, String coverPath) {
    return '${trackId.hashCode}_${coverPath.hashCode}';
  }

  static String _mimeTypeForImage(String filePath) {
    final ext = p.extension(filePath).toLowerCase().replaceAll('.', '');
    switch (ext) {
      case 'png':
        return 'image/png';
      case 'webp':
        return 'image/webp';
      case 'gif':
        return 'image/gif';
      default:
        return 'image/jpeg';
    }
  }

  static String _generateHexToken(int byteCount) {
    final rand = Random.secure();
    final bytes = List<int>.generate(byteCount, (_) => rand.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _expirationTimer?.cancel();
    _expirationTimer = null;
    pendingRequestNotifier.dispose();
    activeSessionNotifier.dispose();
  }
}
