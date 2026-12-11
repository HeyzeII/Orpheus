import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_router/shelf_router.dart';

import '../database/local_database.dart';
import '../models/playlist.dart';
import '../models/track.dart';
import '../utils/debug_logger.dart';
import '../utils/platform_capabilities.dart';
import 'download_concurrency_controller.dart';
import 'orpheus_beacon_service.dart';
import 'remote_control_models.dart';
import 'remote_host_controller.dart';

class _PayloadTooLargeException implements Exception {
  const _PayloadTooLargeException();
}

/// Lightweight embedded HTTP server providing local network synchronization
/// and real-time audio streaming for Orpheus.
///
/// Features:
/// - Node discovery ping (`/api/v1/ping`)
/// - Library metadata catalog (`/api/v1/library`)
/// - HTTP Range-based audio streaming with 64 KB chunks (`/api/v1/stream/<trackId>`)
/// - Cover artwork distribution (`/api/v1/art/<trackId>`)
/// - Bit-for-bit file download with SHA-256 verification (`/api/v1/download/<trackId>`)
class LocalSyncServer {
  final LocalDatabase? db;
  final Future<List<Track>> Function()? tracksProvider;
  final Future<Track?> Function(String trackId)? trackByIdProvider;
  final Future<List<Playlist>> Function()? playlistsProvider;
  final RemoteHostController? remoteHostController;
  final DownloadConcurrencyController? downloadConcurrencyController;
  final String? _customDeviceName;
  final String? _customDeviceId;

  /// Default port for the Orpheus sync server.
  static const int kDefaultPort = 50505;
  static const String kSessionTokenHeader = 'X-Orpheus-Session-Token';
  static const String kDeviceIdHeader = 'X-Orpheus-Device-Id';
  static const int kMaxRemoteBodyBytes = 16 * 1024;

  /// Chunk size for RandomAccessFile streaming (64 KB).
  static const int kStreamingChunkSize = 64 * 1024;

  HttpServer? _server;
  int? _actualPort;

  // In-memory cache for SHA-256 checksums to prevent repeated heavy hashing on downloads.
  final Map<String, String> _sha256Cache = {};

  LocalSyncServer({
    this.db,
    this.tracksProvider,
    this.trackByIdProvider,
    this.playlistsProvider,
    this.remoteHostController,
    this.downloadConcurrencyController,
    String? deviceName,
    String? deviceId,
  })  : _customDeviceName = deviceName,
        _customDeviceId = deviceId;

  RemoteHostController get _remoteHost =>
      remoteHostController ?? RemoteHostController.instance;

  final DownloadConcurrencyController _defaultDownloadController =
      DownloadConcurrencyController();

  DownloadConcurrencyController get downloadController =>
      downloadConcurrencyController ?? _defaultDownloadController;

  /// Global singleton instance.
  static final LocalSyncServer instance = LocalSyncServer();

  /// Whether the HTTP server is currently listening.
  bool get isRunning => _server != null;

  /// Currently bound port or default if inactive.
  int get port => _actualPort ?? _server?.port ?? kDefaultPort;

  /// Human-readable device name exposed to LAN peers.
  String get deviceName {
    final custom = _customDeviceName;
    if (custom != null && custom.trim().isNotEmpty) {
      return custom;
    }
    return Platform.localHostname;
  }

  /// Stable node identifier shared with [OrpheusBeaconService].
  String get deviceId {
    final custom = _customDeviceId;
    if (custom != null && custom.trim().isNotEmpty) {
      return custom;
    }
    return OrpheusBeaconService.instance.deviceId;
  }

  /// Protocol version.
  String get version => '1.0.0';

  /// Reactive notifier for server running state changes.
  final ValueNotifier<bool> isRunningNotifier = ValueNotifier<bool>(false);

  /// Returns non-loopback IPv4 addresses assigned to active network interfaces,
  /// prioritized so LAN / Wi-Fi / Hotspot addresses (`192.168.x.x`,
  /// `172.16-31.x.x`, `10.x.x.x`) appear before cellular/CGNAT (`100.64-127.x.x`),
  /// virtual/VPN, or link-local (`169.254.x.x`) addresses.
  static Future<List<String>> getLocalIpAddresses() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      return prioritizeNetworkInterfaces(interfaces);
    } catch (_) {
      return [];
    }
  }

  /// Extracts, deduplicates, and sorts IPv4 addresses from [interfaces] by
  /// LAN/Hotspot suitability, taking both IP range and interface name into account.
  static List<String> prioritizeNetworkInterfaces(
    List<NetworkInterface> interfaces,
  ) {
    final candidates = <({String ip, int score, int order})>[];
    int order = 0;

    for (final interface in interfaces) {
      final ifaceName = interface.name.toLowerCase();
      for (final addr in interface.addresses) {
        if (addr.type != InternetAddressType.IPv4 || addr.isLoopback) {
          continue;
        }
        final ip = addr.address.trim();
        if (!_isValidNonLoopbackIpv4(ip)) continue;
        candidates.add((
          ip: ip,
          score: _ipPriorityScore(ip, interfaceName: ifaceName),
          order: order++,
        ));
      }
    }

    return _deduplicateSortedIps(candidates);
  }

  /// Prioritizes and deduplicates raw IPv4 strings by LAN/Hotspot suitability.
  static List<String> prioritizeLocalIpAddresses(Iterable<String> ips) {
    final candidates = <({String ip, int score, int order})>[];
    int order = 0;

    for (final raw in ips) {
      final ip = raw.trim();
      if (!_isValidNonLoopbackIpv4(ip)) continue;
      candidates.add((
        ip: ip,
        score: _ipPriorityScore(ip),
        order: order++,
      ));
    }

    return _deduplicateSortedIps(candidates);
  }

  static List<String> _deduplicateSortedIps(
    List<({String ip, int score, int order})> candidates,
  ) {
    candidates.sort((a, b) {
      final scoreCmp = a.score.compareTo(b.score);
      if (scoreCmp != 0) return scoreCmp;
      return a.order.compareTo(b.order);
    });

    final seen = <String>{};
    final result = <String>[];
    for (final entry in candidates) {
      if (seen.add(entry.ip)) {
        result.add(entry.ip);
      }
    }
    return result;
  }

  static bool _isValidNonLoopbackIpv4(String ip) {
    if (ip.isEmpty) return false;
    final parts = ip.split('.');
    if (parts.length != 4) return false;
    for (final part in parts) {
      final octet = int.tryParse(part);
      if (octet == null || octet < 0 || octet > 255) return false;
    }
    if (parts[0] == '127' || ip == '0.0.0.0') return false;
    return true;
  }

  static int _ipPriorityScore(String ip, {String interfaceName = ''}) {
    final parts = ip.split('.');
    final o1 = int.parse(parts[0]);
    final o2 = int.parse(parts[1]);

    // Link-local (169.254.x.x) — lowest priority (no DHCP)
    if (o1 == 169 && o2 == 254) return 400;

    // Carrier-grade NAT (100.64.0.0/10) — typical cellular / Tailscale
    if (o1 == 100 && o2 >= 64 && o2 <= 127) return 300;

    final isVirtualOrCellularIface = interfaceName.isNotEmpty &&
        RegExp(
          r'^(rmnet|ccmni|pdp_ip|tun|utun|tap|wg|tailscale|ppp|docker|veth|virbr|vmnet|vboxnet|br-)',
        ).hasMatch(interfaceName);

    if (isVirtualOrCellularIface) return 250;

    // Preferred RFC1918 LAN / Wi-Fi / Hotspot ranges
    if (o1 == 192 && o2 == 168) return 10;
    if (o1 == 172 && o2 >= 16 && o2 <= 31) return 20;
    if (o1 == 10) return 30;

    return 100;
  }

  /// Starts the HTTP server on [port]. If port is 0, an ephemeral port is assigned.
  /// Binds by default to `InternetAddress.anyIPv4` (0.0.0.0) to accept incoming connections
  /// from any device on the local network.
  Future<void> start({
    int port = kDefaultPort,
    dynamic bindAddress,
    bool shared = true,
  }) async {
    if (_server != null) return;

    try {
      final pipeline = const Pipeline()
          .addMiddleware(_corsMiddleware())
          .addHandler(router.call);

      InternetAddress resolvedAddress;
      if (bindAddress == null) {
        resolvedAddress = InternetAddress.anyIPv4;
      } else if (bindAddress is InternetAddress) {
        resolvedAddress = bindAddress;
      } else if (bindAddress is String) {
        resolvedAddress = InternetAddress(bindAddress);
      } else {
        resolvedAddress = InternetAddress.anyIPv4;
      }

      _server = await shelf_io.serve(
        pipeline,
        resolvedAddress,
        port,
        shared: shared,
      );

      _actualPort = _server!.port;
      isRunningNotifier.value = true;

      final localIps = await getLocalIpAddresses();
      final reachableUrls = localIps.isNotEmpty
          ? localIps.map((ip) => 'http://$ip:$_actualPort').join(', ')
          : 'http://${resolvedAddress.address}:$_actualPort';

      DebugLogger.log(
        'LocalSyncServer: Listening on $reachableUrls ($deviceName)',
      );
    } catch (e, stack) {
      DebugLogger.log('LocalSyncServer: Failed to start on port $port: $e\n$stack');
      rethrow;
    }
  }

  /// Stops the HTTP server and releases bound sockets.
  Future<void> stop() async {
    if (_server != null) {
      final oldPort = _actualPort;
      await _server!.close(force: true);
      _server = null;
      _actualPort = null;
      _sha256Cache.clear();
      isRunningNotifier.value = false;
      DebugLogger.log('LocalSyncServer: Stopped on port $oldPort');
    }
  }

  /// Exposes the shelf [Handler] directly (useful for hermetic unit testing without sockets).
  Handler get handler => const Pipeline()
      .addMiddleware(_corsMiddleware())
      .addHandler(router.call);

  /// Configures and returns the shelf [Router] with all `/api/v1/` endpoints.
  Router get router {
    final app = Router();

    app.get('/api/v1/ping', _handlePing);
    app.get('/api/v1/library', _handleLibrary);
    app.get('/api/v1/stream/<trackId>', _handleStream);
    app.get('/api/v1/art/<trackId>', _handleArt);
    app.get('/api/v1/download/<trackId>', _handleDownload);

    // LAN Remote Control endpoints (desktop host only)
    app.post('/api/v1/remote/pair/request', _handleRemotePairRequest);
    app.get('/api/v1/remote/pair/status', _handleRemotePairStatus);
    app.get('/api/v1/remote/state', _handleRemoteState);
    app.get('/api/v1/remote/playlists', _handleRemotePlaylists);
    app.post('/api/v1/remote/command', _handleRemoteCommand);
    app.get('/api/v1/remote/art', _handleRemoteArt);
    app.post('/api/v1/remote/disconnect', _handleRemoteDisconnect);

    return app;
  }

  // ── Route Handlers ────────────────────────────────────────────────────────

  /// `GET /api/v1/ping`
  /// Returns node health, platform, version, and device name.
  Response _handlePing(Request request) {
    final payload = {
      'status': 'ok',
      'service': 'orpheus-sync',
      'version': version,
      'deviceId': deviceId,
      'deviceName': deviceName,
      'platform': Platform.operatingSystem,
      'port': port,
      'canBeControlled': PlatformCapabilities.canActAsRemoteHost,
      'timestamp': DateTime.now().toUtc().toIso8601String(),
    };

    return Response.ok(
      jsonEncode(payload),
      headers: {'Content-Type': 'application/json; charset=utf-8'},
    );
  }

  /// `GET /api/v1/library`
  /// Returns all indexed tracks with structured metadata and resource endpoints.
  Future<Response> _handleLibrary(Request request) async {
    try {
      final tracks = await _getAllTracks();
      final trackIdMap = <int, String>{};
      for (final t in tracks) {
        trackIdMap[t.id] = t.trackId;
      }

      final items = tracks.map((t) {
        final hasCover = t.customMetadata.customCoverPath != null &&
            t.customMetadata.customCoverPath!.trim().isNotEmpty;
        return {
          'trackId': t.trackId,
          'title': t.displayTitle,
          'artist': t.displayArtist,
          'album': t.displayAlbum,
          'duration': t.duration,
          'fileType': t.fileType.name,
          'audioQuality': t.audioQuality,
          'hasCover': hasCover,
          'isLiked': t.isLiked,
          'streamUrl': '/api/v1/stream/${t.trackId}',
          'artUrl': hasCover ? '/api/v1/art/${t.trackId}' : null,
          'downloadUrl': '/api/v1/download/${t.trackId}',
        };
      }).toList();

      final playlists = await _getAllPlaylists();
      final playlistItems = playlists.map((p) {
        final trackUuids = p.trackIds
            .map((id) => trackIdMap[id])
            .whereType<String>()
            .toList();
        return {
          'playlistId': p.playlistId,
          'name': p.name,
          'description': p.description,
          'isDefault': p.isDefault,
          'trackCount': trackUuids.length,
          'trackIds': trackUuids,
          'updatedAt': p.updatedAt?.toUtc().toIso8601String(),
        };
      }).toList();

      final payload = {
        'status': 'ok',
        'count': items.length,
        'tracks': items,
        'playlists': playlistItems,
      };

      return Response.ok(
        jsonEncode(payload),
        headers: {'Content-Type': 'application/json; charset=utf-8'},
      );
    } catch (e, stack) {
      DebugLogger.log('LocalSyncServer: Error fetching library: $e\n$stack');
      return Response.internalServerError(
        body: jsonEncode({'error': 'Failed to retrieve library: $e'}),
        headers: {'Content-Type': 'application/json; charset=utf-8'},
      );
    }
  }

  /// `GET /api/v1/stream/<trackId>`
  /// Audio streaming with full HTTP 206 Partial Content support for Seek.
  Future<Response> _handleStream(Request request, String trackId) async {
    final track = await _getTrackById(trackId);
    if (track == null) {
      return Response.notFound(
        jsonEncode({'error': 'Track not found: $trackId'}),
        headers: {'Content-Type': 'application/json; charset=utf-8'},
      );
    }

    final file = File(track.filePath);
    if (!await file.exists()) {
      return Response.notFound(
        jsonEncode({'error': 'Audio file does not exist on disk'}),
        headers: {'Content-Type': 'application/json; charset=utf-8'},
      );
    }

    final fileLength = await file.length();
    final mimeType = _mimeTypeForAudio(track.filePath, track.fileType);
    final rangeHeader = request.headers['range'] ?? request.headers['Range'];

    if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
      return _serveByteRange(file, fileLength, mimeType, rangeHeader);
    }

    // Full playback (HTTP 200) when client requests no range
    final raf = await file.open(mode: FileMode.read);
    return Response.ok(
      _streamByteRange(raf, fileLength),
      headers: {
        'Content-Type': mimeType,
        'Content-Length': fileLength.toString(),
        'Accept-Ranges': 'bytes',
        'Cache-Control': 'no-cache',
      },
    );
  }

  /// Serves an HTTP 206 Partial Content slice using RandomAccessFile seeking.
  Future<Response> _serveByteRange(
    File file,
    int fileLength,
    String mimeType,
    String rangeHeader,
  ) async {
    final match = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(rangeHeader.trim());
    if (match == null) {
      return Response(
        416,
        body: jsonEncode({'error': 'Invalid Range syntax'}),
        headers: {
          'Content-Range': 'bytes */$fileLength',
          'Accept-Ranges': 'bytes',
          'Content-Type': 'application/json; charset=utf-8',
        },
      );
    }

    final startStr = match.group(1);
    final endStr = match.group(2);

    int start = 0;
    int end = fileLength - 1;

    if (startStr != null && startStr.isNotEmpty && (endStr == null || endStr.isEmpty)) {
      // bytes=1024-
      start = int.tryParse(startStr) ?? 0;
    } else if ((startStr == null || startStr.isEmpty) && endStr != null && endStr.isNotEmpty) {
      // bytes=-500 (suffix bytes)
      final suffix = int.tryParse(endStr) ?? 0;
      start = (fileLength - suffix).clamp(0, fileLength - 1);
    } else if (startStr != null && startStr.isNotEmpty && endStr != null && endStr.isNotEmpty) {
      // bytes=1024-2048
      start = int.tryParse(startStr) ?? 0;
      end = int.tryParse(endStr) ?? (fileLength - 1);
    }

    if (fileLength == 0 || start > end || start >= fileLength || start < 0) {
      return Response(
        416,
        body: jsonEncode({'error': 'Requested Range Not Satisfiable'}),
        headers: {
          'Content-Range': 'bytes */$fileLength',
          'Accept-Ranges': 'bytes',
          'Content-Type': 'application/json; charset=utf-8',
        },
      );
    }

    end = end.clamp(0, fileLength - 1);
    final contentLength = end - start + 1;

    final raf = await file.open(mode: FileMode.read);
    await raf.setPosition(start);

    return Response(
      206,
      body: _streamByteRange(raf, contentLength),
      headers: {
        'Content-Range': 'bytes $start-$end/$fileLength',
        'Accept-Ranges': 'bytes',
        'Content-Length': contentLength.toString(),
        'Content-Type': mimeType,
        'Cache-Control': 'no-cache',
      },
    );
  }

  /// Streams up to [length] bytes in chunks of [chunkSize] (default 64 KB).
  /// Closes the [raf] handle reliably on completion or early cancellation.
  Stream<List<int>> _streamByteRange(
    RandomAccessFile raf,
    int length, {
    int chunkSize = kStreamingChunkSize,
  }) async* {
    try {
      int remaining = length;
      while (remaining > 0) {
        final toRead = remaining > chunkSize ? chunkSize : remaining;
        final buffer = await raf.read(toRead);
        if (buffer.isEmpty) break;
        yield buffer;
        remaining -= buffer.length;
      }
    } finally {
      try {
        await raf.close();
      } catch (_) {}
    }
  }

  /// `GET /api/v1/art/<trackId>`
  /// Returns the cover art image binary for the specified track.
  Future<Response> _handleArt(Request request, String trackId) async {
    final track = await _getTrackById(trackId);
    if (track == null) {
      return Response.notFound(
        jsonEncode({'error': 'Track not found: $trackId'}),
        headers: {'Content-Type': 'application/json; charset=utf-8'},
      );
    }

    final coverPath = track.customMetadata.customCoverPath;
    if (coverPath == null || coverPath.trim().isEmpty) {
      return Response.notFound(
        jsonEncode({'error': 'No custom cover art found for track: $trackId'}),
        headers: {'Content-Type': 'application/json; charset=utf-8'},
      );
    }

    final file = File(coverPath);
    if (!await file.exists()) {
      return Response.notFound(
        jsonEncode({'error': 'Cover art file does not exist on disk'}),
        headers: {'Content-Type': 'application/json; charset=utf-8'},
      );
    }

    final length = await file.length();
    final mimeType = _mimeTypeForImage(coverPath);

    return Response.ok(
      file.openRead(),
      headers: {
        'Content-Type': mimeType,
        'Content-Length': length.toString(),
        'Cache-Control': 'public, max-age=86400',
      },
    );
  }

  /// `GET /api/v1/download/<trackId>`
  /// Transmits the raw original file with 'X-Orpheus-SHA256' verification header.
  Future<Response> _handleDownload(Request request, String trackId) async {
    final track = await _getTrackById(trackId);
    if (track == null) {
      return Response.notFound(
        jsonEncode({'error': 'Track not found: $trackId'}),
        headers: {'Content-Type': 'application/json; charset=utf-8'},
      );
    }

    final file = File(track.filePath);
    if (!await file.exists()) {
      return Response.notFound(
        jsonEncode({'error': 'File not found on disk: ${track.filePath}'}),
        headers: {'Content-Type': 'application/json; charset=utf-8'},
      );
    }

    final length = await file.length();
    final clientIp = _extractClientIp(request);
    final clientDeviceId = request.headers[kDeviceIdHeader]?.trim();
    final clientKey = (clientDeviceId != null && clientDeviceId.isNotEmpty)
        ? clientDeviceId
        : clientIp;

    final acquire = await downloadController.acquire(
      clientId: clientKey,
      clientAddress: clientIp,
      trackTitle: track.displayTitle,
    );

    if (!acquire.isGranted) {
      switch (acquire.status) {
        case DownloadAcquireStatus.clientAlreadyDownloading:
        case DownloadAcquireStatus.globalLimitReached:
          return Response(
            429,
            body: jsonEncode({
              'error': 'download_limit_reached',
              'message':
                  'Ya hay muchos dispositivos descargando. Por favor espera un momento.',
            }),
            headers: {
              'Content-Type': 'application/json; charset=utf-8',
              'Retry-After': '5',
            },
          );
        case DownloadAcquireStatus.rejected:
          return Response.forbidden(
            jsonEncode({
              'error': 'download_rejected',
              'message': 'Descarga rechazada por el dispositivo anfitrión.',
            }),
            headers: {'Content-Type': 'application/json; charset=utf-8'},
          );
        case DownloadAcquireStatus.timedOut:
          return Response(
            408,
            body: jsonEncode({
              'error': 'download_approval_timeout',
              'message': 'Tiempo de espera de confirmación agotado.',
            }),
            headers: {'Content-Type': 'application/json; charset=utf-8'},
          );
        case DownloadAcquireStatus.granted:
          break;
      }
    }

    try {
      final checksum = await _calculateFileSha256(file, trackId);
      final rawFileName = p.basename(track.filePath);
      final mimeType = _mimeTypeForAudio(track.filePath, track.fileType);

      // RFC 6266 / RFC 5987: Avoid FormatException in dart:io when track filenames contain
      // non-ASCII characters (tildes, eñes, NFD decomposed Unicode from macOS, etc.).
      final asciiFallback = rawFileName.replaceAll(RegExp(r'[^\x20-\x7E]'), '_');
      final rfc5987Encoded = Uri.encodeComponent(rawFileName);

      final headers = <String, String>{
        'Content-Type': mimeType,
        'Content-Length': length.toString(),
        'Content-Disposition':
            'attachment; filename="$asciiFallback"; filename*=UTF-8\'\'$rfc5987Encoded',
        'Cache-Control': 'no-cache',
      };
      if (checksum.isNotEmpty) {
        headers['X-Orpheus-SHA256'] = checksum;
      }

      final leaseId = acquire.leaseId;
      final wrappedStream = _wrapStreamWithRelease(
        file.openRead(),
        () => downloadController.release(leaseId),
      );

      return Response.ok(
        wrappedStream,
        headers: headers,
      );
    } catch (e) {
      downloadController.release(acquire.leaseId);
      rethrow;
    }
  }

  Stream<List<int>> _wrapStreamWithRelease(
    Stream<List<int>> source,
    VoidCallback onRelease,
  ) {
    var released = false;
    void releaseOnce() {
      if (!released) {
        released = true;
        onRelease();
      }
    }

    late final StreamController<List<int>> controller;
    StreamSubscription<List<int>>? sub;

    controller = StreamController<List<int>>(
      onListen: () {
        sub = source.listen(
          controller.add,
          onError: (Object err, StackTrace st) {
            releaseOnce();
            controller.addError(err, st);
          },
          onDone: () {
            releaseOnce();
            unawaited(controller.close());
          },
          cancelOnError: true,
        );
      },
      onPause: () => sub?.pause(),
      onResume: () => sub?.resume(),
      onCancel: () async {
        releaseOnce();
        await sub?.cancel();
      },
    );

    return controller.stream;
  }

  // ── Helpers ───────────────────────────────────────────────────────────────

  Future<List<Track>> _getAllTracks() async {
    final provider = tracksProvider;
    if (provider != null) {
      return provider();
    }
    final database = db ?? LocalDatabase.instance;
    return database.getAllTracks();
  }

  Future<List<Playlist>> _getAllPlaylists() async {
    final provider = playlistsProvider;
    if (provider != null) {
      return provider();
    }
    final database = db ?? LocalDatabase.instance;
    return database.getAllPlaylists();
  }

  Future<Track?> _getTrackById(String trackId) async {
    final provider = trackByIdProvider;
    if (provider != null) {
      return provider(trackId);
    }
    final database = db ?? LocalDatabase.instance;
    return database.getTrackByTrackId(trackId);
  }

  Future<String> _calculateFileSha256(File file, String trackId) async {
    try {
      final stat = await file.stat();
      final cacheKey = '$trackId:${stat.modified.millisecondsSinceEpoch}:${stat.size}';
      if (_sha256Cache.containsKey(cacheKey)) {
        return _sha256Cache[cacheKey]!;
      }

      // If the file is large (> 25 MB), schedule background hashing and do not block headers.
      if (stat.size > 25 * 1024 * 1024) {
        unawaited(
          sha256.bind(file.openRead()).first.then((d) {
            _sha256Cache[cacheKey] = d.toString();
          }).catchError((_) {}),
        );
        return '';
      }

      // For files <= 25 MB, compute with a strict timeout to ensure initial headers dispatch immediately.
      try {
        final digest = await sha256.bind(file.openRead()).first.timeout(
          const Duration(milliseconds: 500),
        );
        final hex = digest.toString();
        _sha256Cache[cacheKey] = hex;
        return hex;
      } on TimeoutException {
        // If taking longer than 500ms, compute in background for subsequent requests and return empty to not block
        unawaited(
          sha256.bind(file.openRead()).first.then((d) {
            _sha256Cache[cacheKey] = d.toString();
          }).catchError((_) {}),
        );
        return '';
      }
    } catch (e) {
      // Fallback: Return empty and allow immediate streaming
      return '';
    }
  }

  static String _mimeTypeForAudio(String filePath, FileType fileType) {
    final ext = p.extension(filePath).toLowerCase().replaceAll('.', '');
    switch (ext) {
      case 'flac':
        return 'audio/flac';
      case 'mp3':
        return 'audio/mpeg';
      case 'm4a':
        return 'audio/mp4';
      case 'wav':
        return 'audio/wav';
      case 'ogg':
      case 'opus':
        return 'audio/ogg';
      case 'mp4':
      case 'm4v':
        return 'video/mp4';
      case 'mkv':
        return 'video/x-matroska';
      case 'webm':
        return 'video/webm';
      default:
        if (fileType == FileType.flac) return 'audio/flac';
        if (fileType == FileType.mp3) return 'audio/mpeg';
        if (fileType == FileType.m4a) return 'audio/mp4';
        if (fileType == FileType.wav) return 'audio/wav';
        if (fileType == FileType.mp4) return 'video/mp4';
        return 'application/octet-stream';
    }
  }

  static String _mimeTypeForImage(String filePath) {
    final ext = p.extension(filePath).toLowerCase().replaceAll('.', '');
    switch (ext) {
      case 'png':
        return 'image/png';
      case 'jpg':
      case 'jpeg':
        return 'image/jpeg';
      case 'webp':
        return 'image/webp';
      case 'gif':
        return 'image/gif';
      default:
        return 'image/jpeg';
    }
  }

  // ── LAN Remote Control Handlers ───────────────────────────────────────────

  Response? _guardDesktopHost() {
    if (!PlatformCapabilities.canActAsRemoteHost) {
      return Response.forbidden(
        jsonEncode({
          'error': 'Remote control host mode is only available on desktop.',
        }),
        headers: {'Content-Type': 'application/json; charset=utf-8'},
      );
    }
    return null;
  }

  String _extractClientIp(Request request) {
    final conn = request.context['shelf.io.connection_info'];
    if (conn is HttpConnectionInfo) {
      return conn.remoteAddress.address;
    }
    return request.headers['x-forwarded-for']?.split(',').first.trim() ?? 'unknown';
  }

  Future<Map<String, dynamic>> _readLimitedJsonBody(
    Request request, {
    int maxBytes = kMaxRemoteBodyBytes,
    bool allowEmpty = false,
  }) async {
    final contentLengthHeader = request.headers['content-length'];
    if (contentLengthHeader != null) {
      final declared = int.tryParse(contentLengthHeader.trim());
      if (declared != null && declared > maxBytes) {
        throw const _PayloadTooLargeException();
      }
    }

    final builder = BytesBuilder(copy: false);
    await for (final chunk in request.read()) {
      if (builder.length + chunk.length > maxBytes) {
        throw const _PayloadTooLargeException();
      }
      builder.add(chunk);
    }

    final raw = utf8.decode(builder.takeBytes());
    if (raw.trim().isEmpty) {
      if (allowEmpty) return const {};
      throw const FormatException('Empty JSON body');
    }
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Expected JSON object body');
    }
    return decoded;
  }

  String? _extractSessionToken(Request request, [Map<String, dynamic>? body]) {
    for (final entry in request.headers.entries) {
      if (entry.key.toLowerCase() == kSessionTokenHeader.toLowerCase() &&
          entry.value.trim().isNotEmpty) {
        return entry.value.trim();
      }
    }
    final bodyToken = body?['sessionToken']?.toString().trim();
    if (bodyToken != null && bodyToken.isNotEmpty) {
      return bodyToken;
    }
    return null;
  }

  Response _unauthorizedResponse() {
    return Response(
      401,
      body: jsonEncode({'error': 'Invalid or missing remote session token.'}),
      headers: {'Content-Type': 'application/json; charset=utf-8'},
    );
  }

  Future<Response> _handleRemotePairRequest(Request request) async {
    final forbidden = _guardDesktopHost();
    if (forbidden != null) return forbidden;

    Map<String, dynamic> body = const {};
    try {
      body = await _readLimitedJsonBody(request, allowEmpty: true);
    } on _PayloadTooLargeException {
      return Response(
        413,
        body: jsonEncode({'error': 'Payload too large'}),
        headers: {'Content-Type': 'application/json; charset=utf-8'},
      );
    } catch (_) {
      return Response(
        400,
        body: jsonEncode({'error': 'Malformed JSON body'}),
        headers: {'Content-Type': 'application/json; charset=utf-8'},
      );
    }

    final controllerPlatform =
        (body['controllerPlatform'] ?? body['platform'] ?? '').toString();
    try {
      final pairingReq = _remoteHost.submitPairingRequest(
        controllerDeviceId:
            (body['controllerDeviceId'] ?? body['deviceId'] ?? '').toString(),
        controllerDeviceName:
            (body['controllerDeviceName'] ?? body['deviceName'] ?? '')
                .toString(),
        controllerPlatform: controllerPlatform,
        sourceIp: _extractClientIp(request),
      );

      return Response.ok(
        jsonEncode({
          'requestId': pairingReq.requestId,
          'status': RemoteSessionState.pendingApproval.name,
          'expiresAt': pairingReq.expiresAt.toUtc().toIso8601String(),
        }),
        headers: {'Content-Type': 'application/json; charset=utf-8'},
      );
    } on RemotePairingRateLimitException catch (e) {
      return Response(
        429,
        body: jsonEncode({
          'error': 'pair_rate_limited',
          'message': e.message,
          'retryAfterSeconds': e.retryAfterSeconds,
        }),
        headers: {
          'Content-Type': 'application/json; charset=utf-8',
          'Retry-After': e.retryAfterSeconds.toString(),
        },
      );
    }
  }

  Response _handleRemotePairStatus(Request request) {
    final forbidden = _guardDesktopHost();
    if (forbidden != null) return forbidden;

    final requestId = request.url.queryParameters['requestId']?.trim() ?? '';
    if (requestId.isEmpty) {
      return Response(
        400,
        body: jsonEncode({'error': 'Missing requestId query parameter'}),
        headers: {'Content-Type': 'application/json; charset=utf-8'},
      );
    }

    final result = _remoteHost.getPairingStatus(requestId);
    final payload = <String, dynamic>{
      'requestId': requestId,
      'status': result.state.name,
    };
    if (result.state == RemoteSessionState.connected &&
        result.sessionToken != null) {
      payload['sessionToken'] = result.sessionToken;
      payload['hostDeviceId'] = deviceId;
      payload['hostDeviceName'] = deviceName;
      payload['hostPlatform'] = PlatformCapabilities.operatingSystem;
      payload['port'] = port;
    }

    return Response.ok(
      jsonEncode(payload),
      headers: {'Content-Type': 'application/json; charset=utf-8'},
    );
  }

  Response _handleRemoteState(Request request) {
    final forbidden = _guardDesktopHost();
    if (forbidden != null) return forbidden;

    final token = _extractSessionToken(request);
    if (!_remoteHost.validateSessionToken(token)) {
      return _unauthorizedResponse();
    }

    final snapshot = _remoteHost.buildSnapshot();
    return Response.ok(
      jsonEncode(snapshot.toJson()),
      headers: {'Content-Type': 'application/json; charset=utf-8'},
    );
  }

  Future<Response> _handleRemotePlaylists(Request request) async {
    final forbidden = _guardDesktopHost();
    if (forbidden != null) return forbidden;

    final token = _extractSessionToken(request);
    if (!_remoteHost.validateSessionToken(token)) {
      return _unauthorizedResponse();
    }

    final playlists = await _remoteHost.getRemotePlaylists();
    return Response.ok(
      jsonEncode({
        'playlists': playlists.map((p) => p.toJson()).toList(),
      }),
      headers: {'Content-Type': 'application/json; charset=utf-8'},
    );
  }

  Future<Response> _handleRemoteCommand(Request request) async {
    final forbidden = _guardDesktopHost();
    if (forbidden != null) return forbidden;

    Map<String, dynamic> body;
    try {
      body = await _readLimitedJsonBody(request);
    } on _PayloadTooLargeException {
      return Response(
        413,
        body: jsonEncode({'error': 'Payload too large'}),
        headers: {'Content-Type': 'application/json; charset=utf-8'},
      );
    } catch (_) {
      return Response(
        400,
        body: jsonEncode({'error': 'Malformed JSON body'}),
        headers: {'Content-Type': 'application/json; charset=utf-8'},
      );
    }

    final token = _extractSessionToken(request);
    if (!_remoteHost.validateSessionToken(token)) {
      return _unauthorizedResponse();
    }

    try {
      final commandMap = body['command'] is Map<String, dynamic>
          ? body['command'] as Map<String, dynamic>
          : body;
      final command = RemoteCommand.fromJson(commandMap);
      final snapshot = await _remoteHost.executeCommand(command);
      return Response.ok(
        jsonEncode(snapshot.toJson()),
        headers: {'Content-Type': 'application/json; charset=utf-8'},
      );
    } on FormatException catch (e) {
      return Response(
        400,
        body: jsonEncode({'error': e.message}),
        headers: {'Content-Type': 'application/json; charset=utf-8'},
      );
    } catch (e) {
      return Response.internalServerError(
        body: jsonEncode({'error': 'Command execution failed: $e'}),
        headers: {'Content-Type': 'application/json; charset=utf-8'},
      );
    }
  }

  Future<Response> _handleRemoteArt(Request request) async {
    final forbidden = _guardDesktopHost();
    if (forbidden != null) return forbidden;

    final token = _extractSessionToken(request);
    if (!_remoteHost.validateSessionToken(token)) {
      return _unauthorizedResponse();
    }

    final art = await _remoteHost.readCurrentCoverArtBytes();
    if (art == null || art.bytes.isEmpty) {
      return Response(204);
    }

    return Response.ok(
      art.bytes,
      headers: {
        'Content-Type': art.mimeType,
        'Content-Length': art.bytes.length.toString(),
        'Cache-Control': 'no-store',
      },
    );
  }

  Future<Response> _handleRemoteDisconnect(Request request) async {
    final forbidden = _guardDesktopHost();
    if (forbidden != null) return forbidden;

    Map<String, dynamic>? body;
    try {
      body = await _readLimitedJsonBody(request, allowEmpty: true);
    } on _PayloadTooLargeException {
      return Response(
        413,
        body: jsonEncode({'error': 'Payload too large'}),
        headers: {'Content-Type': 'application/json; charset=utf-8'},
      );
    } catch (_) {}

    final token = _extractSessionToken(request, body);
    final disconnected = _remoteHost.disconnectSession(token: token);
    return Response.ok(
      jsonEncode({'status': disconnected ? 'disconnected' : 'ignored'}),
      headers: {'Content-Type': 'application/json; charset=utf-8'},
    );
  }

  /// CORS Middleware enabling local sync clients while restricting remote
  /// control endpoints from arbitrary browser origins.
  static Middleware _corsMiddleware() {
    return (Handler innerHandler) {
      return (Request request) async {
        final isRemoteRoute = request.url.path.startsWith('api/v1/remote/');
        if (request.method == 'OPTIONS') {
          if (isRemoteRoute) {
            return Response.forbidden(
              jsonEncode({'error': 'CORS preflight disabled for remote routes'}),
              headers: {'Content-Type': 'application/json; charset=utf-8'},
            );
          }
          return Response.ok('', headers: {
            'Access-Control-Allow-Origin': '*',
            'Access-Control-Allow-Methods': 'GET, POST, OPTIONS',
            'Access-Control-Allow-Headers':
                'Origin, Content-Type, Range, X-Orpheus-SHA256, X-Orpheus-Session-Token, X-Orpheus-Device-Id',
            'Access-Control-Expose-Headers':
                'Content-Range, Accept-Ranges, Content-Length, X-Orpheus-SHA256',
          });
        }
        final response = await innerHandler(request);
        if (isRemoteRoute) {
          return response;
        }
        return response.change(headers: {
          'Access-Control-Allow-Origin': '*',
          'Access-Control-Expose-Headers':
              'Content-Range, Accept-Ranges, Content-Length, X-Orpheus-SHA256',
        });
      };
    };
  }
}
