import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import '../models/custom_metadata.dart';
import '../models/track.dart';
import '../utils/debug_logger.dart';
import 'local_sync_server.dart';
import 'orpheus_beacon_service.dart';
import 'remote_control_models.dart';
import 'remote_control_session_manager.dart';

/// Exception thrown by [LocalSyncClient] when an HTTP or parsing error occurs.
class LocalSyncClientException implements Exception {
  final String message;
  final int? statusCode;
  final Object? cause;

  LocalSyncClientException(this.message, {this.statusCode, this.cause});

  @override
  String toString() {
    if (statusCode != null) {
      return 'LocalSyncClientException (HTTP $statusCode): $message';
    }
    return 'LocalSyncClientException: $message';
  }
}

/// Structured response from an Orpheus node ping endpoint (`/api/v1/ping`).
class NodePingResponse {
  final String status;
  final String service;
  final String version;
  final String deviceId;
  final String deviceName;
  final String platform;
  final int port;
  final DateTime? timestamp;
  final Map<String, dynamic> raw;

  /// Returns `true` if the node responded with healthy status and the Orpheus service identifier.
  bool get isOk => status == 'ok' && service == 'orpheus-sync';

  /// Generates a deterministic fallback device ID for legacy nodes that omit `deviceId`.
  static String fallbackDeviceId(String host, int port) {
    final cleanHost = host.trim().isNotEmpty ? host.trim() : 'unknown';
    return 'manual_${cleanHost}_$port';
  }

  NodePingResponse({
    required this.status,
    required this.service,
    required this.version,
    this.deviceId = '',
    required this.deviceName,
    required this.platform,
    required this.port,
    this.timestamp,
    this.raw = const {},
  });

  factory NodePingResponse.fromJson(
    Map<String, dynamic> json, {
    String? fallbackHost,
    int? fallbackPort,
  }) {
    final parsedPort =
        (json['port'] as num?)?.toInt() ?? fallbackPort ?? LocalSyncServer.kDefaultPort;
    final rawDeviceId =
        (json['deviceId'] as String?) ?? (json['device_id'] as String?) ?? '';
    final resolvedDeviceId = rawDeviceId.trim().isNotEmpty
        ? rawDeviceId.trim()
        : (fallbackHost != null && fallbackHost.trim().isNotEmpty
            ? fallbackDeviceId(fallbackHost, fallbackPort ?? parsedPort)
            : '');

    return NodePingResponse(
      status: (json['status'] as String?) ?? '',
      service: (json['service'] as String?) ?? '',
      version: (json['version'] as String?) ?? '',
      deviceId: resolvedDeviceId,
      deviceName: (json['deviceName'] as String?) ?? '',
      platform: (json['platform'] as String?) ?? '',
      port: parsedPort,
      timestamp: json['timestamp'] != null
          ? DateTime.tryParse(json['timestamp'] as String)
          : null,
      raw: json,
    );
  }

  Map<String, dynamic> toJson() => {
        'status': status,
        'service': service,
        'version': version,
        'deviceId': deviceId,
        'deviceName': deviceName,
        'platform': platform,
        'port': port,
        'timestamp': timestamp?.toUtc().toIso8601String(),
      };
}

/// Represents a playlist shared by a remote Orpheus peer node.
class RemotePlaylist {
  final String playlistId;
  final String name;
  final String? description;
  final bool isDefault;
  final int trackCount;
  final List<String> trackIds;
  final DateTime? updatedAt;

  const RemotePlaylist({
    required this.playlistId,
    required this.name,
    this.description,
    this.isDefault = false,
    required this.trackCount,
    required this.trackIds,
    this.updatedAt,
  });

  factory RemotePlaylist.fromJson(Map<String, dynamic> json) {
    final rawTrackIds = json['trackIds'];
    final List<String> ids = [];
    if (rawTrackIds is List) {
      for (final id in rawTrackIds) {
        if (id != null) ids.add(id.toString());
      }
    }

    return RemotePlaylist(
      playlistId: (json['playlistId'] as String?) ?? '',
      name: (json['name'] as String?) ?? 'Sin título',
      description: json['description'] as String?,
      isDefault: json['isDefault'] == true,
      trackCount: (json['trackCount'] as num?)?.toInt() ?? ids.length,
      trackIds: ids,
      updatedAt: json['updatedAt'] != null
          ? DateTime.tryParse(json['updatedAt'] as String)
          : null,
    );
  }

  Map<String, dynamic> toJson() => {
        'playlistId': playlistId,
        'name': name,
        'description': description,
        'isDefault': isDefault,
        'trackCount': trackCount,
        'trackIds': trackIds,
        'updatedAt': updatedAt?.toUtc().toIso8601String(),
      };
}

/// Encapsulates the entire synced catalog from a remote node (tracks and playlists).
class RemoteCatalog {
  final List<Track> tracks;
  final List<RemotePlaylist> playlists;

  const RemoteCatalog({
    required this.tracks,
    required this.playlists,
  });

  factory RemoteCatalog.empty() => const RemoteCatalog(
        tracks: [],
        playlists: [],
      );
}

/// HTTP client for interacting with remote Orpheus desktop sync servers on the LAN.
///
/// Handles:
/// - Node health checks and discovery verification (`pingNode()`)
/// - Library metadata synchronization (`fetchLibrary()`, `fetchCatalog()`)
/// - URL resolution for streaming, artwork, and full-fidelity downloads
/// - Track binary downloads with optional SHA-256 verification
class LocalSyncClient {
  final String? baseUrl;
  final http.Client _client;
  final bool _shouldCloseClient;
  final Duration timeout;

  LocalSyncClient({
    this.baseUrl,
    http.Client? client,
    this.timeout = const Duration(seconds: 5),
  })  : _client = client ?? http.Client(),
        _shouldCloseClient = client == null;

  /// Creates a client targeting a [DiscoveredNode] found via [OrpheusBeaconService].
  factory LocalSyncClient.fromNode(
    DiscoveredNode node, {
    http.Client? client,
    Duration timeout = const Duration(seconds: 5),
  }) {
    return LocalSyncClient(
      baseUrl: node.baseUrl,
      client: client,
      timeout: timeout,
    );
  }

  // ── URL Resolution Helpers ──────────────────────────────────────────────────

  /// Normalizes a base URL string to guarantee no trailing slashes and default `http://`.
  static String normalizeBaseUrl(String url) {
    var trimmed = url.trim();
    if (trimmed.endsWith('/')) {
      trimmed = trimmed.substring(0, trimmed.length - 1);
    }
    if (!trimmed.startsWith('http://') && !trimmed.startsWith('https://')) {
      trimmed = 'http://$trimmed';
    }
    return trimmed;
  }

  /// Resolves the effective base URL, preferring [overrideBaseUrl] if provided.
  String _resolveBaseUrl([String? overrideBaseUrl]) {
    final candidate = overrideBaseUrl ?? baseUrl;
    if (candidate == null || candidate.trim().isEmpty) {
      throw LocalSyncClientException(
        'Base URL must be specified in the constructor or passed as an argument.',
      );
    }
    return normalizeBaseUrl(candidate);
  }

  /// Combines a base URL with a relative path. If [pathOrUrl] is already absolute, returns it unchanged.
  static String joinUrl(String base, String pathOrUrl) {
    if (pathOrUrl.startsWith('http://') || pathOrUrl.startsWith('https://')) {
      return pathOrUrl;
    }
    final cleanBase = normalizeBaseUrl(base);
    final cleanPath = pathOrUrl.startsWith('/') ? pathOrUrl : '/$pathOrUrl';
    return '$cleanBase$cleanPath';
  }

  /// Returns the full streaming URL for [trackId].
  String getStreamUrl(String trackId, [String? baseUrl]) =>
      buildStreamUrl(trackId, baseUrl: baseUrl);

  /// Named-argument variant for building streaming URLs.
  String buildStreamUrl(String trackId, {String? baseUrl}) {
    final effectiveBase = _resolveBaseUrl(baseUrl);
    return '$effectiveBase/api/v1/stream/$trackId';
  }

  /// Returns the full cover artwork URL for [trackId].
  String getArtUrl(String trackId, [String? baseUrl]) =>
      buildArtUrl(trackId, baseUrl: baseUrl);

  /// Named-argument variant for building artwork URLs.
  String buildArtUrl(String trackId, {String? baseUrl}) {
    final effectiveBase = _resolveBaseUrl(baseUrl);
    return '$effectiveBase/api/v1/art/$trackId';
  }

  /// Returns the full file download URL for [trackId].
  String getDownloadUrl(String trackId, [String? baseUrl]) =>
      buildDownloadUrl(trackId, baseUrl: baseUrl);

  /// Named-argument variant for building download URLs.
  String buildDownloadUrl(String trackId, {String? baseUrl}) {
    final effectiveBase = _resolveBaseUrl(baseUrl);
    return '$effectiveBase/api/v1/download/$trackId';
  }

  /// Returns the streaming URL as a parsed [Uri].
  Uri getStreamUri(String trackId, [String? baseUrl]) =>
      Uri.parse(getStreamUrl(trackId, baseUrl));

  /// Returns the artwork URL as a parsed [Uri].
  Uri getArtUri(String trackId, [String? baseUrl]) =>
      Uri.parse(getArtUrl(trackId, baseUrl));

  /// Returns the download URL as a parsed [Uri].
  Uri getDownloadUri(String trackId, [String? baseUrl]) =>
      Uri.parse(getDownloadUrl(trackId, baseUrl));

  // ── Network Operations ──────────────────────────────────────────────────────

  /// Pings the remote Orpheus node at [nodeBaseUrl] or [baseUrl].
  ///
  /// Returns a [NodePingResponse] containing device identity, platform, and server health.
  Future<NodePingResponse> pingNode([String? nodeBaseUrl]) async {
    final effectiveBase = _resolveBaseUrl(nodeBaseUrl);
    final uri = Uri.parse('$effectiveBase/api/v1/ping');

    try {
      final response = await _client.get(uri).timeout(timeout);

      if (response.statusCode != 200) {
        throw LocalSyncClientException(
          'Node ping failed with HTTP status ${response.statusCode}',
          statusCode: response.statusCode,
        );
      }

      final dynamic decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is! Map<String, dynamic>) {
        throw LocalSyncClientException('Malformed ping JSON response: expected Map');
      }

      final parsedPort = uri.hasPort ? uri.port : LocalSyncServer.kDefaultPort;
      return NodePingResponse.fromJson(
        decoded,
        fallbackHost: uri.host,
        fallbackPort: parsedPort,
      );
    } on LocalSyncClientException {
      rethrow;
    } on TimeoutException catch (e) {
      throw LocalSyncClientException('Node ping timed out after ${timeout.inSeconds}s', cause: e);
    } catch (e) {
      throw LocalSyncClientException('Node ping network error: $e', cause: e);
    }
  }

  /// Fetches the complete remote catalog (tracks and playlists) from [nodeBaseUrl] or [baseUrl].
  Future<RemoteCatalog> fetchCatalog([String? nodeBaseUrl]) async {
    final effectiveBase = _resolveBaseUrl(nodeBaseUrl);
    final uri = Uri.parse('$effectiveBase/api/v1/library');

    try {
      final response = await _client.get(uri).timeout(timeout);

      if (response.statusCode != 200) {
        throw LocalSyncClientException(
          'Failed to fetch catalog with HTTP status ${response.statusCode}',
          statusCode: response.statusCode,
        );
      }

      final dynamic decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is! Map<String, dynamic>) {
        throw LocalSyncClientException('Malformed library response: expected Map');
      }

      if (decoded['status'] != 'ok') {
        throw LocalSyncClientException(
          'Server returned non-ok status: ${decoded['status']}',
        );
      }

      final tracksList = decoded['tracks'];
      if (tracksList is! List) {
        throw LocalSyncClientException('Malformed library response: tracks is not a list');
      }

      final List<Track> tracks = [];
      for (final rawItem in tracksList) {
        if (rawItem is! Map<String, dynamic>) continue;
        final track = _mapRemoteItemToTrack(rawItem, effectiveBase);
        tracks.add(track);
      }

      final List<RemotePlaylist> playlists = [];
      final rawPlaylists = decoded['playlists'];
      if (rawPlaylists is List) {
        for (final item in rawPlaylists) {
          if (item is Map<String, dynamic>) {
            playlists.add(RemotePlaylist.fromJson(item));
          }
        }
      }

      DebugLogger.log(
        'LocalSyncClient: Successfully fetched ${tracks.length} tracks and ${playlists.length} playlists from $effectiveBase',
      );
      return RemoteCatalog(tracks: tracks, playlists: playlists);
    } on LocalSyncClientException {
      rethrow;
    } on TimeoutException catch (e) {
      throw LocalSyncClientException('Catalog fetch timed out after ${timeout.inSeconds}s', cause: e);
    } catch (e) {
      throw LocalSyncClientException('Failed to retrieve remote catalog: $e', cause: e);
    }
  }

  /// Fetches the remote library catalog tracks from [nodeBaseUrl] or [baseUrl].
  ///
  /// Converts the remote tracks into [Track] instances configured for immediate
  /// streaming playback via [AudioPlayerService], with [Track.filePath] set to the
  /// full streaming URL and [Track.customMetadata.customCoverPath] set to the remote art URL.
  Future<List<Track>> fetchLibrary([String? nodeBaseUrl]) async {
    final catalog = await fetchCatalog(nodeBaseUrl);
    return catalog.tracks;
  }

  /// Exposes the underlying HTTP client (useful for custom streaming, connection reuse, or tests).
  http.Client get httpClient => _client;

  /// Opens an HTTP streaming download response for [trackId], ideal for chunked downloads
  /// with real-time progress, speed tracking, and lower memory footprint.
  Future<http.StreamedResponse> openDownloadStream(
    String trackId, {
    String? baseUrl,
    String? deviceId,
    Duration timeout = const Duration(seconds: 35),
  }) async {
    final downloadUrl = getDownloadUrl(trackId, baseUrl);
    final request = http.Request('GET', Uri.parse(downloadUrl));
    final resolvedDeviceId =
        (deviceId != null && deviceId.trim().isNotEmpty)
            ? deviceId.trim()
            : OrpheusBeaconService.instance.deviceId;
    request.headers[LocalSyncServer.kDeviceIdHeader] = resolvedDeviceId;
    try {
      return await _client.send(request).timeout(timeout);
    } on TimeoutException catch (e) {
      throw LocalSyncClientException(
        'Download connection timed out after ${timeout.inSeconds}s waiting for headers',
        cause: e,
      );
    } catch (e) {
      if (e is LocalSyncClientException) rethrow;
      throw LocalSyncClientException('Failed to open download stream: $e', cause: e);
    }
  }

  /// Downloads the complete media file for [trackId].
  ///
  /// If the server supplies an `X-Orpheus-SHA256` header, the file's hash
  /// is checked to guarantee bit-for-bit integrity.
  Future<List<int>> downloadTrack(
    String trackId, {
    String? baseUrl,
    bool verifyChecksum = true,
  }) async {
    final downloadUrl = getDownloadUrl(trackId, baseUrl);
    final uri = Uri.parse(downloadUrl);

    try {
      final response = await _client.get(uri);

      if (response.statusCode != 200) {
        throw LocalSyncClientException(
          'Failed to download track $trackId',
          statusCode: response.statusCode,
        );
      }

      final bytes = response.bodyBytes;

      if (verifyChecksum) {
        final expectedSha = response.headers['x-orpheus-sha256'] ??
            response.headers['X-Orpheus-SHA256'];
        if (expectedSha != null && expectedSha.trim().isNotEmpty) {
          final actualSha = sha256.convert(bytes).toString();
          if (actualSha.toLowerCase() != expectedSha.trim().toLowerCase()) {
            throw LocalSyncClientException(
              'SHA-256 integrity verification failed for track $trackId: expected $expectedSha, got $actualSha',
            );
          }
        }
      }

      return bytes;
    } on LocalSyncClientException {
      rethrow;
    } catch (e) {
      throw LocalSyncClientException('Download failed for track $trackId: $e', cause: e);
    }
  }

  /// Maps an individual item from the `/api/v1/library` response into an Orpheus [Track].
  Track _mapRemoteItemToTrack(Map<String, dynamic> item, String effectiveBase) {
    final trackId = (item['trackId'] as String?) ?? '';
    final streamPath = (item['streamUrl'] as String?) ?? '/api/v1/stream/$trackId';
    final streamUrl = joinUrl(effectiveBase, streamPath);

    final track = Track()
      ..trackId = trackId
      ..filePath = streamUrl
      ..title = item['title'] as String?
      ..artist = item['artist'] as String?
      ..album = item['album'] as String?
      ..duration = (item['duration'] as num?)?.toInt() ?? 0
      ..fileType = _parseFileType(item['fileType'])
      ..audioQuality = (item['audioQuality'] as String?) ?? 'STREAM'
      ..isLiked = item['isLiked'] == true;

    final hasCover = item['hasCover'] == true;
    final artPath = item['artUrl'] as String?;
    if (hasCover && artPath != null && artPath.isNotEmpty) {
      final fullArtUrl = joinUrl(effectiveBase, artPath);
      track.hasCustomMetadata = true;
      track.customMetadata = CustomMetadata()..customCoverPath = fullArtUrl;
    } else {
      track.hasCustomMetadata = false;
      track.customMetadata = CustomMetadata();
    }

    final downloadPath = item['downloadUrl'] as String?;
    if (downloadPath != null && downloadPath.isNotEmpty) {
      track.downloadSource = joinUrl(effectiveBase, downloadPath);
    }

    return track;
  }

  // ── LAN Remote Control Operations ──────────────────────────────────────────

  /// Sends a pairing request to a desktop [host] and returns the initial [RemotePairResult].
  Future<RemotePairResult> requestRemotePairing(
    DiscoveredNode host, {
    required String controllerDeviceId,
    required String controllerDeviceName,
    required String controllerPlatform,
  }) async {
    final uri = Uri.parse('${normalizeBaseUrl(host.baseUrl)}/api/v1/remote/pair/request');
    try {
      final response = await _client
          .post(
            uri,
            headers: const {'Content-Type': 'application/json; charset=utf-8'},
            body: jsonEncode({
              'controllerDeviceId': controllerDeviceId,
              'controllerDeviceName': controllerDeviceName,
              'controllerPlatform': controllerPlatform,
            }),
          )
          .timeout(timeout);

      if (response.statusCode != 200) {
        throw LocalSyncClientException(
          'Remote pairing request failed with HTTP status ${response.statusCode}',
          statusCode: response.statusCode,
        );
      }

      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is! Map<String, dynamic>) {
        throw LocalSyncClientException('Malformed pair request response');
      }

      return _parsePairResult(decoded);
    } on LocalSyncClientException {
      rethrow;
    } on TimeoutException catch (e) {
      throw LocalSyncClientException(
        'Remote pairing request timed out after ${timeout.inSeconds}s',
        cause: e,
      );
    } catch (e) {
      throw LocalSyncClientException('Remote pairing request error: $e', cause: e);
    }
  }

  /// Polls the current pairing approval status for [requestId] on [host].
  Future<RemotePairResult> getRemotePairingStatus(
    DiscoveredNode host,
    String requestId,
  ) async {
    final uri = Uri.parse(
      '${normalizeBaseUrl(host.baseUrl)}/api/v1/remote/pair/status',
    ).replace(queryParameters: {'requestId': requestId});

    try {
      final response = await _client.get(uri).timeout(timeout);
      if (response.statusCode != 200) {
        throw LocalSyncClientException(
          'Remote pair status check failed with HTTP status ${response.statusCode}',
          statusCode: response.statusCode,
        );
      }

      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is! Map<String, dynamic>) {
        throw LocalSyncClientException('Malformed pair status response');
      }

      return _parsePairResult(decoded);
    } on LocalSyncClientException {
      rethrow;
    } on TimeoutException catch (e) {
      throw LocalSyncClientException(
        'Remote pair status timed out after ${timeout.inSeconds}s',
        cause: e,
      );
    } catch (e) {
      throw LocalSyncClientException('Remote pair status error: $e', cause: e);
    }
  }

  /// Fetches the live [RemotePlaybackSnapshot] from [host] using [sessionToken].
  Future<RemotePlaybackSnapshot> fetchRemotePlaybackState(
    DiscoveredNode host,
    String sessionToken,
  ) async {
    final uri = Uri.parse('${normalizeBaseUrl(host.baseUrl)}/api/v1/remote/state');
    try {
      final response = await _client
          .get(
            uri,
            headers: {LocalSyncServer.kSessionTokenHeader: sessionToken},
          )
          .timeout(timeout);

      if (response.statusCode != 200) {
        throw LocalSyncClientException(
          'Failed to fetch remote state with HTTP status ${response.statusCode}',
          statusCode: response.statusCode,
        );
      }

      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is! Map<String, dynamic>) {
        throw LocalSyncClientException('Malformed remote state response');
      }

      return RemotePlaybackSnapshot.fromJson(decoded);
    } on LocalSyncClientException {
      rethrow;
    } on TimeoutException catch (e) {
      throw LocalSyncClientException(
        'Remote state fetch timed out after ${timeout.inSeconds}s',
        cause: e,
      );
    } catch (e) {
      throw LocalSyncClientException('Remote state fetch error: $e', cause: e);
    }
  }

  /// Fetches the desktop host's playlists on demand for an active remote session.
  Future<List<RemotePlaylistSummary>> fetchRemotePlaylists(
    DiscoveredNode host,
    String sessionToken,
  ) async {
    final uri =
        Uri.parse('${normalizeBaseUrl(host.baseUrl)}/api/v1/remote/playlists');
    try {
      final response = await _client
          .get(
            uri,
            headers: {LocalSyncServer.kSessionTokenHeader: sessionToken},
          )
          .timeout(timeout);

      if (response.statusCode != 200) {
        throw LocalSyncClientException(
          'Failed to fetch remote playlists with HTTP status ${response.statusCode}',
          statusCode: response.statusCode,
        );
      }

      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is! Map<String, dynamic> || decoded['playlists'] is! List) {
        throw LocalSyncClientException('Malformed remote playlists response');
      }

      final rawList = decoded['playlists'] as List;
      final result = <RemotePlaylistSummary>[];
      for (final item in rawList) {
        if (item is Map<String, dynamic>) {
          result.add(RemotePlaylistSummary.fromJson(item));
        } else if (item is Map) {
          result.add(
            RemotePlaylistSummary.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
      return result;
    } on LocalSyncClientException {
      rethrow;
    } on TimeoutException catch (e) {
      throw LocalSyncClientException(
        'Remote playlists fetch timed out after ${timeout.inSeconds}s',
        cause: e,
      );
    } catch (e) {
      throw LocalSyncClientException(
        'Remote playlists fetch error: $e',
        cause: e,
      );
    }
  }

  /// Sends a [RemoteCommand] to [host] and returns the updated [RemotePlaybackSnapshot].
  Future<RemotePlaybackSnapshot> sendRemoteCommand(
    DiscoveredNode host,
    String sessionToken,
    RemoteCommand command,
  ) async {
    final uri = Uri.parse('${normalizeBaseUrl(host.baseUrl)}/api/v1/remote/command');
    try {
      final response = await _client
          .post(
            uri,
            headers: {
              'Content-Type': 'application/json; charset=utf-8',
              LocalSyncServer.kSessionTokenHeader: sessionToken,
            },
            body: jsonEncode(command.toJson()),
          )
          .timeout(timeout);

      if (response.statusCode != 200) {
        throw LocalSyncClientException(
          'Remote command failed with HTTP status ${response.statusCode}',
          statusCode: response.statusCode,
        );
      }

      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is! Map<String, dynamic>) {
        throw LocalSyncClientException('Malformed remote command response');
      }

      return RemotePlaybackSnapshot.fromJson(decoded);
    } on LocalSyncClientException {
      rethrow;
    } on TimeoutException catch (e) {
      throw LocalSyncClientException(
        'Remote command timed out after ${timeout.inSeconds}s',
        cause: e,
      );
    } catch (e) {
      throw LocalSyncClientException('Remote command error: $e', cause: e);
    }
  }

  /// Fetches the current track's cover art bytes directly into RAM without
  /// persisting anything to disk. Returns `null` if no cover is available.
  Future<Uint8List?> fetchRemoteCoverArtBytes(
    DiscoveredNode host,
    String sessionToken,
  ) async {
    final uri = Uri.parse('${normalizeBaseUrl(host.baseUrl)}/api/v1/remote/art');
    try {
      final response = await _client
          .get(
            uri,
            headers: {LocalSyncServer.kSessionTokenHeader: sessionToken},
          )
          .timeout(timeout);

      if (response.statusCode == 204 || response.statusCode == 404) {
        return null;
      }
      if (response.statusCode != 200) {
        throw LocalSyncClientException(
          'Remote art fetch failed with HTTP status ${response.statusCode}',
          statusCode: response.statusCode,
        );
      }

      return response.bodyBytes.isEmpty ? null : response.bodyBytes;
    } on LocalSyncClientException {
      rethrow;
    } on TimeoutException catch (e) {
      throw LocalSyncClientException(
        'Remote art fetch timed out after ${timeout.inSeconds}s',
        cause: e,
      );
    } catch (e) {
      throw LocalSyncClientException('Remote art fetch error: $e', cause: e);
    }
  }

  /// Notifies [host] to invalidate the active remote session.
  Future<void> disconnectRemoteSession(
    DiscoveredNode host,
    String sessionToken,
  ) async {
    final uri =
        Uri.parse('${normalizeBaseUrl(host.baseUrl)}/api/v1/remote/disconnect');
    try {
      await _client
          .post(
            uri,
            headers: {
              'Content-Type': 'application/json; charset=utf-8',
              LocalSyncServer.kSessionTokenHeader: sessionToken,
            },
            body: jsonEncode({'sessionToken': sessionToken}),
          )
          .timeout(timeout);
    } catch (_) {
      // Best-effort disconnect notification.
    }
  }

  static RemotePairResult _parsePairResult(Map<String, dynamic> json) {
    final rawStatus = (json['status'] as String?) ?? '';
    final requestId = json['requestId'] as String?;
    final token = json['sessionToken'] as String?;

    switch (rawStatus) {
      case 'connected':
      case 'approved':
        return RemotePairResult(
          status: RemotePairStatus.approved,
          sessionToken: token,
          requestId: requestId,
        );
      case 'rejected':
        return RemotePairResult(
          status: RemotePairStatus.rejected,
          requestId: requestId,
        );
      case 'expired':
        return RemotePairResult(
          status: RemotePairStatus.expired,
          requestId: requestId,
        );
      case 'pendingApproval':
      case 'pending':
      default:
        return RemotePairResult(
          status: RemotePairStatus.pending,
          requestId: requestId,
        );
    }
  }

  /// Converts a file type string into the corresponding [FileType] enum.
  FileType _parseFileType(dynamic val) {
    if (val is! String) return FileType.unknown;
    final clean = val.toLowerCase().trim();
    for (final type in FileType.values) {
      if (type.name.toLowerCase() == clean) return type;
    }
    return FileType.unknown;
  }

  /// Closes the internal HTTP client if this instance owns it.
  void close() {
    if (_shouldCloseClient) {
      _client.close();
    }
  }

  /// Alias for [close].
  void dispose() => close();
}
