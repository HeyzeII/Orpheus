import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

/// In-memory-only store for the active remote track's cover artwork.
///
/// Guarantees zero disk persistence: never writes to `MediaCacheService`,
/// `getTemporaryDirectory()`, or any filesystem path. All bytes live solely in
/// RAM and are purged on disconnect.
class EphemeralRemoteArtStore {
  EphemeralRemoteArtStore();

  static final EphemeralRemoteArtStore instance = EphemeralRemoteArtStore();

  final ValueNotifier<Uint8List?> bytesNotifier = ValueNotifier<Uint8List?>(null);

  String? _artKey;
  Uint8List? _bytes;

  String? get artKey => _artKey;
  Uint8List? get bytes => _bytes;
  bool get hasArt => _bytes != null && _bytes!.isNotEmpty;

  /// Stores [bytes] for [artKey] in RAM, evicting any previous image from
  /// Flutter's in-memory image cache.
  void setArt({required String artKey, required Uint8List bytes}) {
    if (bytes.isEmpty) {
      clear();
      return;
    }

    final previousBytes = _bytes;
    if (previousBytes != null && !identical(previousBytes, bytes)) {
      _evictMemoryImage(previousBytes);
    }

    _artKey = artKey;
    _bytes = bytes;
    bytesNotifier.value = bytes;
  }

  /// Releases the RAM reference and purges Flutter's in-memory image cache.
  void clear() {
    final previousBytes = _bytes;
    _artKey = null;
    _bytes = null;
    bytesNotifier.value = null;

    if (previousBytes != null) {
      _evictMemoryImage(previousBytes);
    }
    _clearFlutterImageCache();
  }

  void _evictMemoryImage(Uint8List bytes) {
    try {
      PaintingBinding.instance.imageCache.evict(MemoryImage(bytes));
    } catch (_) {
      // PaintingBinding may not be initialized in pure Dart unit tests.
    }
  }

  void _clearFlutterImageCache() {
    try {
      PaintingBinding.instance.imageCache.clear();
    } catch (_) {
      // PaintingBinding may not be initialized in pure Dart unit tests.
    }
  }
}
