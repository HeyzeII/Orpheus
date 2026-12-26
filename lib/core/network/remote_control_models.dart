/// Lifecycle states for a LAN remote-control session.
enum RemoteSessionState {
  disconnected,
  requestingPair,
  pendingApproval,
  connected,
  reconnecting,
  rejected,
  expired,
}

/// Incoming pairing request sent by a mobile controller to a desktop host.
class RemotePairingRequest {
  static const Duration kDefaultExpiration = Duration(seconds: 30);

  final String requestId;
  final String controllerDeviceId;
  final String controllerDeviceName;
  final String controllerPlatform;
  final DateTime createdAt;
  final DateTime expiresAt;

  RemotePairingRequest({
    required this.requestId,
    required this.controllerDeviceId,
    required this.controllerDeviceName,
    required this.controllerPlatform,
    DateTime? createdAt,
    DateTime? expiresAt,
  })  : createdAt = createdAt ?? DateTime.now().toUtc(),
        expiresAt = expiresAt ??
            (createdAt ?? DateTime.now().toUtc()).add(kDefaultExpiration);

  /// Whether this pairing request has expired at [now] (defaults to UTC now).
  bool isExpired([DateTime? now]) {
    final checkTime = (now ?? DateTime.now()).toUtc();
    return !checkTime.isBefore(expiresAt.toUtc());
  }

  Map<String, dynamic> toJson() => {
        'requestId': requestId,
        'controllerDeviceId': controllerDeviceId,
        'controllerDeviceName': controllerDeviceName,
        'controllerPlatform': controllerPlatform,
        'createdAt': createdAt.toUtc().toIso8601String(),
        'expiresAt': expiresAt.toUtc().toIso8601String(),
      };

  factory RemotePairingRequest.fromJson(Map<String, dynamic> json) {
    final created = _parseUtcDate(json['createdAt']) ?? DateTime.now().toUtc();
    final expires =
        _parseUtcDate(json['expiresAt']) ?? created.add(kDefaultExpiration);

    return RemotePairingRequest(
      requestId: _readString(json['requestId']),
      controllerDeviceId: _readString(json['controllerDeviceId']),
      controllerDeviceName:
          _readString(json['controllerDeviceName'], fallback: 'Dispositivo móvil'),
      controllerPlatform: _readString(json['controllerPlatform']),
      createdAt: created,
      expiresAt: expires,
    );
  }
}

/// Lightweight metadata for the currently playing track on a remote desktop host.
class RemoteTrackInfo {
  final String id;
  final String title;
  final String artist;
  final String album;
  final int durationMs;
  final String? artHash;
  final bool hasArt;
  final bool isLiked;

  RemoteTrackInfo({
    required this.id,
    required this.title,
    required this.artist,
    this.album = '',
    int durationMs = 0,
    this.artHash,
    this.hasArt = false,
    this.isLiked = false,
  }) : durationMs = durationMs < 0 ? 0 : durationMs;

  RemoteTrackInfo copyWith({
    String? id,
    String? title,
    String? artist,
    String? album,
    int? durationMs,
    String? artHash,
    bool? hasArt,
    bool? isLiked,
  }) {
    return RemoteTrackInfo(
      id: id ?? this.id,
      title: title ?? this.title,
      artist: artist ?? this.artist,
      album: album ?? this.album,
      durationMs: durationMs ?? this.durationMs,
      artHash: artHash ?? this.artHash,
      hasArt: hasArt ?? this.hasArt,
      isLiked: isLiked ?? this.isLiked,
    );
  }

  /// Cache key used by `EphemeralRemoteArtStore` to detect artwork changes.
  String get effectiveArtKey {
    final hash = artHash?.trim();
    if (hash != null && hash.isNotEmpty) return '${id}_$hash';
    return id;
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'artist': artist,
        'album': album,
        'durationMs': durationMs,
        'artHash': artHash,
        'hasArt': hasArt,
        'isLiked': isLiked,
      };

  factory RemoteTrackInfo.fromJson(Map<String, dynamic> json) {
    final rawArtHash = json['artHash']?.toString().trim();
    final artHash =
        (rawArtHash != null && rawArtHash.isNotEmpty) ? rawArtHash : null;

    return RemoteTrackInfo(
      id: _readString(json['id'] ?? json['trackId']),
      title: _readString(json['title'], fallback: 'Sin título'),
      artist: _readString(json['artist'], fallback: 'Artista desconocido'),
      album: _readString(json['album']),
      durationMs: _readNonNegInt(json['durationMs']),
      artHash: artHash,
      hasArt: json['hasArt'] == true,
      isLiked: json['isLiked'] == true,
    );
  }
}

/// Summary item for an upcoming track in the remote desktop queue.
class RemoteQueueItem {
  final String id;
  final String title;
  final String artist;
  final int durationMs;
  final bool hasArt;

  RemoteQueueItem({
    required this.id,
    required this.title,
    required this.artist,
    int durationMs = 0,
    this.hasArt = false,
  }) : durationMs = durationMs < 0 ? 0 : durationMs;

  RemoteQueueItem copyWith({
    String? id,
    String? title,
    String? artist,
    int? durationMs,
    bool? hasArt,
  }) {
    return RemoteQueueItem(
      id: id ?? this.id,
      title: title ?? this.title,
      artist: artist ?? this.artist,
      durationMs: durationMs ?? this.durationMs,
      hasArt: hasArt ?? this.hasArt,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'artist': artist,
        'durationMs': durationMs,
        'hasArt': hasArt,
      };

  factory RemoteQueueItem.fromJson(Map<String, dynamic> json) {
    return RemoteQueueItem(
      id: _readString(json['id'] ?? json['trackId']),
      title: _readString(json['title'], fallback: 'Sin título'),
      artist: _readString(json['artist'], fallback: 'Artista desconocido'),
      durationMs: _readNonNegInt(json['durationMs']),
      hasArt: json['hasArt'] == true,
    );
  }
}

/// Lightweight playlist summary + track list for LAN remote control.
class RemotePlaylistSummary {
  final String playlistId;
  final String name;
  final bool isDefault;
  final int trackCount;
  final List<RemoteQueueItem> tracks;

  RemotePlaylistSummary({
    required this.playlistId,
    required this.name,
    this.isDefault = false,
    int? trackCount,
    List<RemoteQueueItem> tracks = const [],
  })  : tracks = List.unmodifiable(tracks),
        trackCount = trackCount != null
            ? (trackCount < 0 ? 0 : trackCount)
            : tracks.length;

  Map<String, dynamic> toJson() => {
        'playlistId': playlistId,
        'name': name,
        'isDefault': isDefault,
        'trackCount': trackCount,
        'tracks': tracks.map((t) => t.toJson()).toList(),
      };

  factory RemotePlaylistSummary.fromJson(Map<String, dynamic> json) {
    final rawTracks = json['tracks'];
    final List<RemoteQueueItem> parsedTracks = [];
    if (rawTracks is List) {
      for (final item in rawTracks) {
        if (item is Map<String, dynamic>) {
          parsedTracks.add(RemoteQueueItem.fromJson(item));
        } else if (item is Map) {
          parsedTracks.add(RemoteQueueItem.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }

    return RemotePlaylistSummary(
      playlistId: _readString(json['playlistId'] ?? json['id']),
      name: _readString(json['name'], fallback: 'Playlist'),
      isDefault: json['isDefault'] == true,
      trackCount: _readNonNegInt(
        json['trackCount'],
        fallback: parsedTracks.length,
      ),
      tracks: parsedTracks,
    );
  }
}

/// Lightweight playback telemetry snapshot sent by the desktop host.
class RemotePlaybackSnapshot {
  final bool isPlaying;
  final int positionMs;
  final int durationMs;
  final double volume;
  final bool shuffle;
  final String repeatMode;
  final String? contextName;
  final RemoteTrackInfo? currentTrack;
  final List<RemoteQueueItem> upcomingQueue;
  final int updatedAtMs;

  RemotePlaybackSnapshot({
    this.isPlaying = false,
    int positionMs = 0,
    int durationMs = 0,
    double volume = 1.0,
    this.shuffle = false,
    this.repeatMode = 'off',
    String? contextName,
    this.currentTrack,
    List<RemoteQueueItem> upcomingQueue = const [],
    int? updatedAtMs,
  })  : positionMs = positionMs < 0 ? 0 : positionMs,
        durationMs = durationMs < 0 ? 0 : durationMs,
        volume = volume.isNaN ? 1.0 : volume.clamp(0.0, 1.0),
        contextName =
            (contextName != null && contextName.trim().isNotEmpty)
                ? contextName.trim()
                : null,
        upcomingQueue = List.unmodifiable(upcomingQueue),
        updatedAtMs = updatedAtMs ?? DateTime.now().toUtc().millisecondsSinceEpoch;

  Map<String, dynamic> toJson() => {
        'isPlaying': isPlaying,
        'positionMs': positionMs,
        'durationMs': durationMs,
        'volume': volume,
        'shuffle': shuffle,
        'repeatMode': repeatMode,
        if (contextName != null) 'contextName': contextName,
        'currentTrack': currentTrack?.toJson(),
        'upcomingQueue': upcomingQueue.map((item) => item.toJson()).toList(),
        'updatedAtMs': updatedAtMs,
      };

  factory RemotePlaybackSnapshot.fromJson(Map<String, dynamic> json) {
    final rawTrack = json['currentTrack'];
    RemoteTrackInfo? track;
    if (rawTrack is Map<String, dynamic>) {
      track = RemoteTrackInfo.fromJson(rawTrack);
    } else if (rawTrack is Map) {
      track = RemoteTrackInfo.fromJson(Map<String, dynamic>.from(rawTrack));
    }

    final rawQueue = json['upcomingQueue'];
    final List<RemoteQueueItem> queue = [];
    if (rawQueue is List) {
      for (final item in rawQueue) {
        if (item is Map<String, dynamic>) {
          queue.add(RemoteQueueItem.fromJson(item));
        } else if (item is Map) {
          queue.add(RemoteQueueItem.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }

    final rawVolume = (json['volume'] as num?)?.toDouble() ?? 1.0;

    final rawContextName = json['contextName']?.toString().trim();

    return RemotePlaybackSnapshot(
      isPlaying: json['isPlaying'] == true,
      positionMs: _readNonNegInt(json['positionMs']),
      durationMs: _readNonNegInt(json['durationMs']),
      volume: rawVolume,
      shuffle: json['shuffle'] == true,
      repeatMode: _readString(json['repeatMode'], fallback: 'off'),
      contextName:
          (rawContextName != null && rawContextName.isNotEmpty)
              ? rawContextName
              : null,
      currentTrack: track,
      upcomingQueue: queue,
      updatedAtMs: _readNonNegInt(
        json['updatedAtMs'],
        fallback: DateTime.now().toUtc().millisecondsSinceEpoch,
      ),
    );
  }
}

/// Supported remote-control command types.
enum RemoteCommandType {
  play,
  pause,
  togglePlayPause,
  next,
  previous,
  seek,
  setVolume,
  skipToIndex,
  playPlaylist,
  toggleLike,
  toggleShuffle,
  toggleRepeat,
}

/// Typed remote-control command with range-validated payload parameters.
class RemoteCommand {
  final RemoteCommandType type;
  final int? positionMs;
  final double? volume;
  final int? index;
  final String? playlistId;
  final String? trackId;
  final bool? shuffle;

  const RemoteCommand._({
    required this.type,
    this.positionMs,
    this.volume,
    this.index,
    this.playlistId,
    this.trackId,
    this.shuffle,
  });

  const RemoteCommand.play() : this._(type: RemoteCommandType.play);
  const RemoteCommand.pause() : this._(type: RemoteCommandType.pause);
  const RemoteCommand.togglePlayPause()
      : this._(type: RemoteCommandType.togglePlayPause);
  const RemoteCommand.next() : this._(type: RemoteCommandType.next);
  const RemoteCommand.previous() : this._(type: RemoteCommandType.previous);

  factory RemoteCommand.seek(int positionMs) {
    return RemoteCommand._(
      type: RemoteCommandType.seek,
      positionMs: positionMs < 0 ? 0 : positionMs,
    );
  }

  factory RemoteCommand.setVolume(double volume) {
    final safe = volume.isNaN ? 1.0 : volume.clamp(0.0, 1.0);
    return RemoteCommand._(
      type: RemoteCommandType.setVolume,
      volume: safe,
    );
  }

  factory RemoteCommand.skipToIndex(int index) {
    return RemoteCommand._(
      type: RemoteCommandType.skipToIndex,
      index: index < 0 ? 0 : index,
    );
  }

  factory RemoteCommand.playPlaylist(
    String playlistId, {
    int? index,
    bool? shuffle,
  }) {
    final cleanId = playlistId.trim();
    if (cleanId.isEmpty) {
      throw const FormatException('playlistId cannot be empty');
    }
    return RemoteCommand._(
      type: RemoteCommandType.playPlaylist,
      playlistId: cleanId,
      index: index == null ? null : (index < 0 ? 0 : index),
      shuffle: shuffle,
    );
  }

  factory RemoteCommand.toggleLike({String? trackId}) {
    final clean = trackId?.trim();
    return RemoteCommand._(
      type: RemoteCommandType.toggleLike,
      trackId: (clean != null && clean.isNotEmpty) ? clean : null,
    );
  }

  const RemoteCommand.toggleShuffle()
      : this._(type: RemoteCommandType.toggleShuffle);

  const RemoteCommand.toggleRepeat()
      : this._(type: RemoteCommandType.toggleRepeat);

  Map<String, dynamic> toJson() => {
        'type': type.name,
        if (positionMs != null) 'positionMs': positionMs,
        if (volume != null) 'volume': volume,
        if (index != null) 'index': index,
        if (playlistId != null) 'playlistId': playlistId,
        if (trackId != null) 'trackId': trackId,
        if (shuffle != null) 'shuffle': shuffle,
      };

  factory RemoteCommand.fromJson(Map<String, dynamic> json) {
    final rawType = _readString(json['type']);
    final type = RemoteCommandType.values.firstWhere(
      (e) => e.name == rawType,
      orElse: () => throw FormatException('Unknown RemoteCommandType: $rawType'),
    );

    switch (type) {
      case RemoteCommandType.play:
        return const RemoteCommand.play();
      case RemoteCommandType.pause:
        return const RemoteCommand.pause();
      case RemoteCommandType.togglePlayPause:
        return const RemoteCommand.togglePlayPause();
      case RemoteCommandType.next:
        return const RemoteCommand.next();
      case RemoteCommandType.previous:
        return const RemoteCommand.previous();
      case RemoteCommandType.seek:
        return RemoteCommand.seek(_readNonNegInt(json['positionMs']));
      case RemoteCommandType.setVolume:
        final vol = (json['volume'] as num?)?.toDouble() ?? 1.0;
        return RemoteCommand.setVolume(vol);
      case RemoteCommandType.skipToIndex:
        return RemoteCommand.skipToIndex(_readNonNegInt(json['index']));
      case RemoteCommandType.playPlaylist:
        final rawId = _readString(json['playlistId']);
        if (rawId.trim().isEmpty) {
          throw const FormatException('playPlaylist requires a non-empty playlistId');
        }
        final rawIdx = json['index'];
        final int? idx = rawIdx is num
            ? (rawIdx.toInt() < 0 ? 0 : rawIdx.toInt())
            : null;
        final rawShuffle = json['shuffle'];
        final bool? shuffle = rawShuffle is bool ? rawShuffle : null;
        return RemoteCommand.playPlaylist(rawId, index: idx, shuffle: shuffle);
      case RemoteCommandType.toggleLike:
        final rawTrackId = json['trackId']?.toString().trim();
        return RemoteCommand.toggleLike(
          trackId: (rawTrackId != null && rawTrackId.isNotEmpty) ? rawTrackId : null,
        );
      case RemoteCommandType.toggleShuffle:
        return const RemoteCommand.toggleShuffle();
      case RemoteCommandType.toggleRepeat:
        return const RemoteCommand.toggleRepeat();
    }
  }
}

String _readString(dynamic value, {String fallback = ''}) {
  if (value == null) return fallback;
  final str = value.toString();
  return str.isEmpty ? fallback : str;
}

int _readNonNegInt(dynamic value, {int fallback = 0}) {
  if (value is num) {
    final v = value.toInt();
    return v < 0 ? 0 : v;
  }
  return fallback;
}

DateTime? _parseUtcDate(dynamic value) {
  if (value is String && value.trim().isNotEmpty) {
    return DateTime.tryParse(value)?.toUtc();
  }
  return null;
}
