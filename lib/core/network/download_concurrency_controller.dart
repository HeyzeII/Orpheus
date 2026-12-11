import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

/// Request surfaced to the host UI when a 2nd or 3rd device asks to download
/// concurrently from the local library.
class DownloadApprovalRequest {
  final String requestId;
  final String clientId;
  final String clientAddress;
  final String trackTitle;
  final int activeDownloads;
  final DateTime createdAt;
  final DateTime expiresAt;

  DownloadApprovalRequest({
    required this.requestId,
    required this.clientId,
    required this.clientAddress,
    required this.trackTitle,
    required this.activeDownloads,
    DateTime? createdAt,
    DateTime? expiresAt,
  })  : createdAt = createdAt ?? DateTime.now().toUtc(),
        expiresAt = expiresAt ??
            (createdAt ?? DateTime.now().toUtc()).add(const Duration(seconds: 25));
}

enum DownloadAcquireStatus {
  granted,
  clientAlreadyDownloading,
  globalLimitReached,
  rejected,
  timedOut,
}

class DownloadAcquireResult {
  final DownloadAcquireStatus status;
  final String? leaseId;
  final String? clientId;

  const DownloadAcquireResult._({
    required this.status,
    this.leaseId,
    this.clientId,
  });

  const DownloadAcquireResult.granted({
    required String leaseId,
    required String clientId,
  }) : this._(
          status: DownloadAcquireStatus.granted,
          leaseId: leaseId,
          clientId: clientId,
        );

  const DownloadAcquireResult.denied(DownloadAcquireStatus status)
      : this._(status: status);

  bool get isGranted => status == DownloadAcquireStatus.granted;
}

class _PendingDownloadEntry {
  final DownloadApprovalRequest request;
  final Completer<bool> completer;
  Timer? timeoutTimer;

  _PendingDownloadEntry({
    required this.request,
    required this.completer,
  });
}

/// Coordinates tiered concurrent downloads on `LocalSyncServer`:
/// - Max 1 concurrent download per client IP/device.
/// - Max 3 concurrent downloading devices globally.
/// - 1st device: auto-approved immediately.
/// - 2nd & 3rd devices: require host confirmation before streaming starts.
/// - 4th+ device: rejected immediately with `globalLimitReached` (HTTP 429).
class DownloadConcurrencyController {
  static const int kMaxConcurrentClients = 3;
  static const Duration kDefaultApprovalTimeout = Duration(seconds: 25);

  final int maxConcurrentClients;
  final Duration approvalTimeout;
  final DateTime Function() _now;

  /// Optional programmatic hook (primarily for unit tests) to auto-approve or
  /// reject 2nd/3rd device requests without UI interaction.
  Future<bool> Function(DownloadApprovalRequest request)? approvalHandler;

  final ValueNotifier<DownloadApprovalRequest?> pendingRequestNotifier =
      ValueNotifier<DownloadApprovalRequest?>(null);

  final Map<String, String> _activeClientToLease = {};
  final Map<String, String> _leaseToClient = {};
  final Map<String, _PendingDownloadEntry> _pendingByClient = {};
  final Map<String, _PendingDownloadEntry> _pendingByRequestId = {};

  bool _disposed = false;

  DownloadConcurrencyController({
    this.maxConcurrentClients = kMaxConcurrentClients,
    this.approvalTimeout = kDefaultApprovalTimeout,
    DateTime Function()? nowProvider,
    this.approvalHandler,
  }) : _now = nowProvider ?? DateTime.now;

  int get activeCount => _activeClientToLease.length;
  int get pendingCount => _pendingByClient.length;
  int get totalOccupiedSlots => activeCount + pendingCount;

  /// Attempts to acquire a download slot for [clientId].
  ///
  /// The caller MUST call [release] with the returned `leaseId` once the
  /// download completes, fails, or is cancelled.
  Future<DownloadAcquireResult> acquire({
    required String clientId,
    required String clientAddress,
    required String trackTitle,
  }) async {
    if (_disposed) {
      return const DownloadAcquireResult.denied(DownloadAcquireStatus.rejected);
    }

    final cleanClient = clientId.trim().isNotEmpty ? clientId.trim() : clientAddress;

    // 1. Enforce max 1 concurrent download per device/IP.
    if (_activeClientToLease.containsKey(cleanClient) ||
        _pendingByClient.containsKey(cleanClient)) {
      return const DownloadAcquireResult.denied(
        DownloadAcquireStatus.clientAlreadyDownloading,
      );
    }

    // 2. Enforce global cap of 3 concurrent devices (active + pending).
    if (totalOccupiedSlots >= maxConcurrentClients) {
      return const DownloadAcquireResult.denied(
        DownloadAcquireStatus.globalLimitReached,
      );
    }

    // 3. First device (when 0 active & 0 pending): grant immediately without prompt.
    if (totalOccupiedSlots == 0) {
      final leaseId = _generateHexToken(12);
      _activeClientToLease[cleanClient] = leaseId;
      _leaseToClient[leaseId] = cleanClient;
      return DownloadAcquireResult.granted(
        leaseId: leaseId,
        clientId: cleanClient,
      );
    }

    // 4. 2nd & 3rd device: reserve slot while awaiting host confirmation.
    final nowUtc = _now().toUtc();
    final request = DownloadApprovalRequest(
      requestId: _generateHexToken(10),
      clientId: cleanClient,
      clientAddress: clientAddress,
      trackTitle: trackTitle,
      activeDownloads: activeCount,
      createdAt: nowUtc,
      expiresAt: nowUtc.add(approvalTimeout),
    );

    final completer = Completer<bool>();
    final entry = _PendingDownloadEntry(request: request, completer: completer);
    _pendingByClient[cleanClient] = entry;
    _pendingByRequestId[request.requestId] = entry;

    if (approvalHandler != null) {
      unawaited(
        approvalHandler!(request).then((approved) {
          if (approved) {
            approve(request.requestId);
          } else {
            reject(request.requestId);
          }
        }).catchError((_) {
          reject(request.requestId);
        }),
      );
    } else {
      pendingRequestNotifier.value = request;
    }

    var timedOut = false;
    entry.timeoutTimer = Timer(approvalTimeout, () {
      timedOut = true;
      if (!completer.isCompleted) {
        completer.complete(false);
      }
    });

    final approved = await completer.future;
    entry.timeoutTimer?.cancel();
    _pendingByClient.remove(cleanClient);
    _pendingByRequestId.remove(request.requestId);
    if (pendingRequestNotifier.value?.requestId == request.requestId) {
      pendingRequestNotifier.value = _nextPendingRequest();
    }

    if (!approved || _disposed) {
      return DownloadAcquireResult.denied(
        timedOut
            ? DownloadAcquireStatus.timedOut
            : DownloadAcquireStatus.rejected,
      );
    }

    final leaseId = _generateHexToken(12);
    _activeClientToLease[cleanClient] = leaseId;
    _leaseToClient[leaseId] = cleanClient;
    return DownloadAcquireResult.granted(
      leaseId: leaseId,
      clientId: cleanClient,
    );
  }

  /// Approves a pending 2nd/3rd device download request.
  bool approve(String requestId) {
    final entry = _pendingByRequestId[requestId];
    if (entry == null || entry.completer.isCompleted) return false;
    entry.completer.complete(true);
    return true;
  }

  /// Rejects a pending 2nd/3rd device download request.
  bool reject(String requestId) {
    final entry = _pendingByRequestId[requestId];
    if (entry == null || entry.completer.isCompleted) return false;
    entry.completer.complete(false);
    return true;
  }

  /// Releases a previously acquired download lease. Safe to call multiple times.
  void release(String? leaseId) {
    if (leaseId == null || leaseId.isEmpty) return;
    final clientId = _leaseToClient.remove(leaseId);
    if (clientId != null) {
      _activeClientToLease.remove(clientId);
    }
  }

  DownloadApprovalRequest? _nextPendingRequest() {
    if (_pendingByRequestId.isEmpty) return null;
    return _pendingByRequestId.values.first.request;
  }

  static String _generateHexToken(int byteCount) {
    final rand = Random.secure();
    final bytes = List<int>.generate(byteCount, (_) => rand.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final entry in _pendingByRequestId.values) {
      entry.timeoutTimer?.cancel();
      if (!entry.completer.isCompleted) {
        entry.completer.complete(false);
      }
    }
    _pendingByClient.clear();
    _pendingByRequestId.clear();
    _activeClientToLease.clear();
    _leaseToClient.clear();
    pendingRequestNotifier.dispose();
  }
}
