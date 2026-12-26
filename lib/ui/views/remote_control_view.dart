import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../core/network/ephemeral_remote_art_store.dart';
import '../../core/network/orpheus_beacon_service.dart';
import '../../core/network/remote_control_coordinator.dart';
import '../../core/network/remote_control_models.dart';
import '../../core/network/remote_control_session_manager.dart';
import '../theme/app_theme.dart';
import '../widgets/track_cover_art.dart';

/// Full-featured LAN Remote Control panel for mobile controllers.
///
/// Renders ephemeral cover art strictly from [EphemeralRemoteArtStore]
/// (`memoryBytes`) and sends transport, seek, volume, and queue commands to
/// the paired desktop Orpheus player.
class RemoteControlView extends StatefulWidget {
  const RemoteControlView({
    super.key,
    this.sessionManager,
    this.artStore,
    this.initialHost,
  });

  final RemoteControlSessionManager? sessionManager;
  final EphemeralRemoteArtStore? artStore;
  final DiscoveredNode? initialHost;

  static Future<void> open(
    BuildContext context, {
    RemoteControlSessionManager? sessionManager,
    EphemeralRemoteArtStore? artStore,
    DiscoveredNode? host,
  }) {
    return Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => RemoteControlView(
          sessionManager: sessionManager,
          artStore: artStore,
          initialHost: host,
        ),
      ),
    );
  }

  @override
  State<RemoteControlView> createState() => _RemoteControlViewState();
}

class _RemoteControlViewState extends State<RemoteControlView> {
  late final RemoteControlSessionManager _manager;
  late final EphemeralRemoteArtStore _artStore;
  late final ValueNotifier<RemotePlaybackSnapshot?> _structuralSnapshotNotifier;

  double? _draggingVolume;
  bool _showPlaylistsTab = false;
  bool _loadingPlaylists = false;
  String? _playlistsError;
  List<RemotePlaylistSummary>? _playlists;
  String? _expandedPlaylistId;

  Future<void> _loadPlaylists({bool force = false}) async {
    if (_loadingPlaylists) return;
    if (!force && _playlists != null) return;

    setState(() {
      _loadingPlaylists = true;
      _playlistsError = null;
    });
    try {
      final list = await _manager.fetchRemotePlaylists();
      if (!mounted) return;
      setState(() {
        _playlists = list;
        _loadingPlaylists = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _playlistsError = 'No se pudieron cargar las playlists.';
        _loadingPlaylists = false;
      });
    }
  }

  @override
  void initState() {
    super.initState();
    _manager =
        widget.sessionManager ?? RemoteControlCoordinator.instance.sessionManager;
    _artStore = widget.artStore ?? _manager.artStore;
    _structuralSnapshotNotifier =
        ValueNotifier<RemotePlaybackSnapshot?>(_manager.snapshotNotifier.value);
    _manager.snapshotNotifier.addListener(_onSnapshotChanged);
    _manager.setRemoteUiActive(true);
  }

  @override
  void dispose() {
    _manager.setRemoteUiActive(false);
    _manager.snapshotNotifier.removeListener(_onSnapshotChanged);
    _structuralSnapshotNotifier.dispose();
    super.dispose();
  }

  void _onSnapshotChanged() {
    final next = _manager.snapshotNotifier.value;
    final prev = _structuralSnapshotNotifier.value;
    if (_isStructurallyDifferent(prev, next)) {
      _structuralSnapshotNotifier.value = next;
    }
  }

  static bool _isStructurallyDifferent(
    RemotePlaybackSnapshot? a,
    RemotePlaybackSnapshot? b,
  ) {
    if (identical(a, b)) return false;
    if (a == null || b == null) return true;
    if (a.isPlaying != b.isPlaying ||
        a.shuffle != b.shuffle ||
        a.repeatMode != b.repeatMode ||
        (a.volume - b.volume).abs() > 0.005 ||
        a.contextName != b.contextName ||
        a.currentTrack?.id != b.currentTrack?.id ||
        a.currentTrack?.title != b.currentTrack?.title ||
        a.currentTrack?.isLiked != b.currentTrack?.isLiked ||
        a.currentTrack?.effectiveArtKey != b.currentTrack?.effectiveArtKey ||
        a.upcomingQueue.length != b.upcomingQueue.length) {
      return true;
    }
    for (var i = 0; i < a.upcomingQueue.length; i++) {
      if (a.upcomingQueue[i].id != b.upcomingQueue[i].id ||
          a.upcomingQueue[i].hasArt != b.upcomingQueue[i].hasArt) {
        return true;
      }
    }
    return false;
  }

  Future<void> _send(RemoteCommand command) async {
    try {
      await _manager.sendCommand(command);
    } catch (_) {
      // Errors trigger reconnecting state in RemoteControlSessionManager.
    }
  }

  Future<void> _disconnectAndClose() async {
    await _manager.disconnect();
    if (mounted) {
      Navigator.of(context).maybePop();
    }
  }

  String? _queueArtUrl(RemoteQueueItem item) {
    if (!item.hasArt) return null;
    final host = _manager.activeHost;
    if (host == null) return null;
    return 'http://${host.address.address}:${host.port}/api/v1/art/${item.id}';
  }

  String _repeatTooltip(String repeatMode) {
    switch (repeatMode) {
      case 'playlist':
        return 'Repetir lista';
      case 'single':
        return 'Repetir pista';
      default:
        return 'Repetir desactivado';
    }
  }

  String _formatMs(int ms) {
    final totalSec = (ms / 1000).floor().clamp(0, 359999);
    final minutes = totalSec ~/ 60;
    final seconds = totalSec % 60;
    return '$minutes:${seconds.toString().padLeft(2, '0')}';
  }

  (String label, Color color) _stateBadge(RemoteSessionState state) {
    switch (state) {
      case RemoteSessionState.connected:
        return ('Conectado', const Color(0xFF4CAF50));
      case RemoteSessionState.reconnecting:
        return ('Reconectando...', Colors.amber);
      case RemoteSessionState.requestingPair:
        return ('Solicitando...', Colors.cyanAccent);
      case RemoteSessionState.pendingApproval:
        return ('Esperando aprobación', Colors.cyanAccent);
      case RemoteSessionState.rejected:
        return ('Rechazado', Colors.redAccent);
      case RemoteSessionState.expired:
        return ('Expirado', Colors.orangeAccent);
      case RemoteSessionState.disconnected:
        return ('Desconectado', AppTheme.textHint);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppTheme.bgDeep,
      appBar: AppBar(
        backgroundColor: AppTheme.bgDeep,
        elevation: 0,
        title: ValueListenableBuilder<DiscoveredNode?>(
          valueListenable: _manager.activeHostNotifier,
          builder: (context, host, _) {
            final name = host?.deviceName ??
                widget.initialHost?.deviceName ??
                'Control Remoto LAN';
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontFamily: 'Inter',
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    color: AppTheme.textPrimary,
                  ),
                ),
                ValueListenableBuilder<RemoteSessionState>(
                  valueListenable: _manager.stateNotifier,
                  builder: (context, state, _) {
                    final (label, color) = _stateBadge(state);
                    return Text(
                      label,
                      style: TextStyle(
                        fontFamily: 'Inter',
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: color,
                      ),
                    );
                  },
                ),
              ],
            );
          },
        ),
        actions: [
          ValueListenableBuilder<RemoteSessionState>(
            valueListenable: _manager.stateNotifier,
            builder: (context, state, _) {
              if (state == RemoteSessionState.disconnected) {
                return const SizedBox.shrink();
              }
              return TextButton.icon(
                onPressed: _disconnectAndClose,
                icon: const Icon(Icons.link_off_rounded, size: 17),
                label: const Text('Desvincular'),
                style: TextButton.styleFrom(
                  foregroundColor: Colors.redAccent,
                ),
              );
            },
          ),
        ],
      ),
      body: ValueListenableBuilder<RemoteSessionState>(
        valueListenable: _manager.stateNotifier,
        builder: (context, state, _) {
          if (state == RemoteSessionState.requestingPair ||
              state == RemoteSessionState.pendingApproval) {
            return _buildPairingState(state);
          }

          if (state == RemoteSessionState.rejected ||
              state == RemoteSessionState.expired ||
              state == RemoteSessionState.disconnected) {
            return _buildInactiveState(state);
          }

          return _buildConnectedBody(isReconnecting: state == RemoteSessionState.reconnecting);
        },
      ),
    );
  }

  Widget _buildPairingState(RemoteSessionState state) {
    final hostName = _manager.activeHost?.deviceName ??
        widget.initialHost?.deviceName ??
        'la computadora';
    final message = state == RemoteSessionState.requestingPair
        ? 'Enviando solicitud a $hostName...'
        : 'Esperando aprobación en $hostName...';

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(color: AppTheme.accent),
            const SizedBox(height: 20),
            Text(
              message,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontFamily: 'Inter',
                fontSize: 15,
                fontWeight: FontWeight.w600,
                color: AppTheme.textPrimary,
              ),
            ),
            const SizedBox(height: 8),
            const Text(
              'Acepta la solicitud de vinculación en la pantalla de escritorio.',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontFamily: 'Inter',
                fontSize: 12.5,
                color: AppTheme.textSecondary,
              ),
            ),
            const SizedBox(height: 20),
            OutlinedButton(
              onPressed: _disconnectAndClose,
              child: const Text('Cancelar'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildInactiveState(RemoteSessionState state) {
    final (title, subtitle, icon) = switch (state) {
      RemoteSessionState.rejected => (
          'Solicitud rechazada',
          'El reproductor de escritorio rechazó la vinculación.',
          Icons.block_rounded,
        ),
      RemoteSessionState.expired => (
          'Solicitud expirada',
          'No hubo respuesta a tiempo en el reproductor de escritorio.',
          Icons.timer_off_rounded,
        ),
      _ => (
          'Sesión desconectada',
          'La sesión remota ha finalizado.',
          Icons.link_off_rounded,
        ),
    };

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 48, color: AppTheme.textHint),
            const SizedBox(height: 16),
            Text(
              title,
              style: const TextStyle(
                fontFamily: 'Inter',
                fontSize: 16,
                fontWeight: FontWeight.w700,
                color: AppTheme.textPrimary,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              subtitle,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontFamily: 'Inter',
                fontSize: 13,
                color: AppTheme.textSecondary,
              ),
            ),
            const SizedBox(height: 20),
            ElevatedButton(
              onPressed: () => Navigator.of(context).maybePop(),
              child: const Text('Cerrar'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildConnectedBody({required bool isReconnecting}) {
    return ValueListenableBuilder<RemotePlaybackSnapshot?>(
      valueListenable: _structuralSnapshotNotifier,
      builder: (context, snapshot, _) {
        final track = snapshot?.currentTrack;
        final volume =
            (_draggingVolume ?? snapshot?.volume ?? 1.0).clamp(0.0, 1.0);
        final isPlaying = snapshot?.isPlaying ?? false;
        final queue = snapshot?.upcomingQueue ?? const <RemoteQueueItem>[];

        return ListView(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 28),
          children: [
            if (isReconnecting)
              Container(
                margin: const EdgeInsets.only(bottom: 16),
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                decoration: BoxDecoration(
                  color: Colors.amber.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: Colors.amber.withValues(alpha: 0.45),
                  ),
                ),
                child: const Row(
                  children: [
                    SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.amber,
                      ),
                    ),
                    SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        'Conexión inestable, intentando reconectar...',
                        style: TextStyle(
                          fontFamily: 'Inter',
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: Colors.amber,
                        ),
                      ),
                    ),
                  ],
                ),
              ),

            // Cover art (strictly in-memory via EphemeralRemoteArtStore)
            Center(
              child: Container(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(
                    color: Colors.white.withValues(alpha: 0.08),
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.45),
                      blurRadius: 24,
                      offset: const Offset(0, 10),
                    ),
                  ],
                ),
                child: ValueListenableBuilder<Uint8List?>(
                  valueListenable: _artStore.bytesNotifier,
                  builder: (context, artBytes, _) {
                    return TrackCoverArt(
                      coverPath: null,
                      memoryBytes: artBytes,
                      width: 220,
                      height: 220,
                      borderRadius: BorderRadius.circular(17),
                      fallbackIconSize: 54,
                    );
                  },
                ),
              ),
            ),
            const SizedBox(height: 20),

            // Track metadata + Like button
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                const SizedBox(width: 40),
                Expanded(
                  child: Column(
                    children: [
                      Text(
                        track?.title ?? 'Sin pista activa',
                        textAlign: TextAlign.center,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontFamily: 'Inter',
                          fontSize: 18,
                          fontWeight: FontWeight.w700,
                          color: AppTheme.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        track == null
                            ? 'Esperando reproducción en escritorio'
                            : (track.album.isNotEmpty
                                ? '${track.artist} • ${track.album}'
                                : track.artist),
                        textAlign: TextAlign.center,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontFamily: 'Inter',
                          fontSize: 13.5,
                          color: AppTheme.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
                SizedBox(
                  width: 40,
                  child: IconButton(
                    iconSize: 22,
                    tooltip: (track?.isLiked ?? false)
                        ? 'Quitar de Me gusta'
                        : 'Añadir a Me gusta',
                    color: (track?.isLiked ?? false)
                        ? AppTheme.accent
                        : AppTheme.textSecondary,
                    onPressed: (track == null || isReconnecting)
                        ? null
                        : () => _send(
                              RemoteCommand.toggleLike(trackId: track.id),
                            ),
                    icon: Icon(
                      (track?.isLiked ?? false)
                          ? Icons.favorite_rounded
                          : Icons.favorite_border_rounded,
                    ),
                  ),
                ),
              ],
            ),
            if (snapshot?.contextName != null) ...[
              const SizedBox(height: 6),
              Center(
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                  decoration: BoxDecoration(
                    color: AppTheme.bgSurface,
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: AppTheme.divider),
                  ),
                  child: Text(
                    snapshot!.contextName!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontFamily: 'Inter',
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: AppTheme.accent,
                    ),
                  ),
                ),
              ),
            ],
            const SizedBox(height: 18),

            // Seek bar (isolated RepaintBoundary so 1s ticks don't rebuild queue)
            RepaintBoundary(
              child: _RemoteSeekBarSection(
                snapshotNotifier: _manager.snapshotNotifier,
                isReconnecting: isReconnecting,
                formatMs: _formatMs,
                onSeek: (posMs) => _send(RemoteCommand.seek(posMs)),
              ),
            ),
            const SizedBox(height: 12),

            // Transport controls (Shuffle, Previous, Play/Pause, Next, Repeat)
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                IconButton(
                  iconSize: 22,
                  tooltip: (snapshot?.shuffle ?? false)
                      ? 'Desactivar aleatorio'
                      : 'Activar aleatorio',
                  color: (snapshot?.shuffle ?? false)
                      ? AppTheme.accent
                      : AppTheme.textSecondary,
                  onPressed: isReconnecting
                      ? null
                      : () => _send(const RemoteCommand.toggleShuffle()),
                  icon: const Icon(Icons.shuffle_rounded),
                ),
                const SizedBox(width: 8),
                IconButton(
                  iconSize: 34,
                  tooltip: 'Anterior',
                  color: AppTheme.textPrimary,
                  onPressed: isReconnecting
                      ? null
                      : () => _send(const RemoteCommand.previous()),
                  icon: const Icon(Icons.skip_previous_rounded),
                ),
                const SizedBox(width: 16),
                FloatingActionButton(
                  heroTag: 'remote_play_pause',
                  backgroundColor: AppTheme.accent,
                  foregroundColor: AppTheme.bgDeep,
                  onPressed: isReconnecting
                      ? null
                      : () => _send(const RemoteCommand.togglePlayPause()),
                  child: Icon(
                    isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
                    size: 32,
                  ),
                ),
                const SizedBox(width: 16),
                IconButton(
                  iconSize: 34,
                  tooltip: 'Siguiente',
                  color: AppTheme.textPrimary,
                  onPressed: isReconnecting
                      ? null
                      : () => _send(const RemoteCommand.next()),
                  icon: const Icon(Icons.skip_next_rounded),
                ),
                const SizedBox(width: 8),
                IconButton(
                  iconSize: 22,
                  tooltip: _repeatTooltip(snapshot?.repeatMode ?? 'off'),
                  color: (snapshot?.repeatMode ?? 'off') != 'off'
                      ? AppTheme.accent
                      : AppTheme.textSecondary,
                  onPressed: isReconnecting
                      ? null
                      : () => _send(const RemoteCommand.toggleRepeat()),
                  icon: Icon(
                    (snapshot?.repeatMode ?? 'off') == 'single'
                        ? Icons.repeat_one_rounded
                        : Icons.repeat_rounded,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 20),

            // Volume slider (desktop player internal volume 0%-100%)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: AppTheme.bgSurface,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: AppTheme.divider),
              ),
              child: Row(
                children: [
                  Icon(
                    volume == 0
                        ? Icons.volume_off_rounded
                        : volume < 0.5
                            ? Icons.volume_down_rounded
                            : Icons.volume_up_rounded,
                    size: 20,
                    color: AppTheme.textSecondary,
                  ),
                  Expanded(
                    child: Slider(
                      value: volume,
                      min: 0.0,
                      max: 1.0,
                      onChanged: isReconnecting
                          ? null
                          : (v) => setState(() => _draggingVolume = v),
                      onChangeEnd: isReconnecting
                          ? null
                          : (v) {
                              setState(() => _draggingVolume = null);
                              unawaited(_send(RemoteCommand.setVolume(v)));
                            },
                    ),
                  ),
                  SizedBox(
                    width: 40,
                    child: Text(
                      '${(volume * 100).round()}%',
                      textAlign: TextAlign.end,
                      style: const TextStyle(
                        fontFamily: 'JetBrainsMono',
                        fontSize: 11.5,
                        color: AppTheme.textSecondary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 24),

            // Queue / Playlists selector
            Row(
              children: [
                _SectionTabChip(
                  label: 'Cola',
                  selected: !_showPlaylistsTab,
                  onTap: () => setState(() => _showPlaylistsTab = false),
                ),
                const SizedBox(width: 8),
                _SectionTabChip(
                  label: 'Playlists',
                  selected: _showPlaylistsTab,
                  onTap: () {
                    setState(() => _showPlaylistsTab = true);
                    unawaited(_loadPlaylists());
                  },
                ),
                const Spacer(),
                if (_showPlaylistsTab)
                  IconButton(
                    icon: const Icon(Icons.refresh_rounded, size: 18),
                    tooltip: 'Actualizar playlists',
                    color: AppTheme.textSecondary,
                    onPressed: _loadingPlaylists
                        ? null
                        : () => unawaited(_loadPlaylists(force: true)),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            if (!_showPlaylistsTab) ...[
              if (track != null) ...[
                const Text(
                  'Reproduciendo ahora',
                  style: TextStyle(
                    fontFamily: 'Inter',
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: AppTheme.textSecondary,
                    letterSpacing: 0.3,
                  ),
                ),
                const SizedBox(height: 8),
                _NowPlayingQueueCard(
                  track: track,
                  artStore: _artStore,
                  isPlaying: isPlaying,
                  isReconnecting: isReconnecting,
                  contextName: snapshot?.contextName,
                  onTogglePlayPause: () =>
                      _send(const RemoteCommand.togglePlayPause()),
                ),
                const SizedBox(height: 16),
              ],
              const Text(
                'A continuación',
                style: TextStyle(
                  fontFamily: 'Inter',
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: AppTheme.textSecondary,
                  letterSpacing: 0.3,
                ),
              ),
              const SizedBox(height: 6),
              if (queue.isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 12),
                  child: Text(
                    'No hay más pistas en la cola.',
                    style: TextStyle(
                      fontFamily: 'Inter',
                      fontSize: 12.5,
                      color: AppTheme.textHint,
                    ),
                  ),
                )
              else
                for (int i = 0; i < queue.length; i++)
                  Padding(
                    key: ValueKey('queue_item_${queue[i].id}_$i'),
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Material(
                      color: AppTheme.bgSurface.withValues(alpha: 0.45),
                      borderRadius: BorderRadius.circular(10),
                      clipBehavior: Clip.antiAlias,
                      child: ListTile(
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 2,
                        ),
                        dense: true,
                        leading: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            SizedBox(
                              width: 18,
                              child: Text(
                                '${i + 1}',
                                textAlign: TextAlign.center,
                                style: const TextStyle(
                                  fontFamily: 'JetBrainsMono',
                                  fontSize: 11.5,
                                  color: AppTheme.textHint,
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            TrackCoverArt(
                              coverPath: _queueArtUrl(queue[i]),
                              width: 40,
                              height: 40,
                              cacheWidth: 96,
                              borderRadius: BorderRadius.circular(8),
                              fallbackIconSize: 18,
                            ),
                          ],
                        ),
                        title: Text(
                          queue[i].title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontFamily: 'Inter',
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                            color: AppTheme.textPrimary,
                          ),
                        ),
                        subtitle: Text(
                          queue[i].artist,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontFamily: 'Inter',
                            fontSize: 12,
                            color: AppTheme.textSecondary,
                          ),
                        ),
                        trailing: Text(
                          _formatMs(queue[i].durationMs),
                          style: const TextStyle(
                            fontFamily: 'JetBrainsMono',
                            fontSize: 11.5,
                            color: AppTheme.textHint,
                          ),
                        ),
                        onTap: isReconnecting
                            ? null
                            : () => _send(RemoteCommand.skipToIndex(i)),
                      ),
                    ),
                  ),
            ] else ...[
              _buildPlaylistsSection(
                isReconnecting: isReconnecting,
                activeTrackId: track?.id,
                isPlaying: isPlaying,
              ),
            ],
          ],
        );
      },
    );
  }

  Widget _buildPlaylistsSection({
    required bool isReconnecting,
    String? activeTrackId,
    bool isPlaying = false,
  }) {
    if (_loadingPlaylists) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 20),
        child: Center(
          child: CircularProgressIndicator(
            strokeWidth: 2,
            color: AppTheme.accent,
          ),
        ),
      );
    }

    if (_playlistsError != null) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Row(
          children: [
            Expanded(
              child: Text(
                _playlistsError!,
                style: const TextStyle(
                  fontFamily: 'Inter',
                  fontSize: 12.5,
                  color: Colors.amber,
                ),
              ),
            ),
            TextButton(
              onPressed: () => unawaited(_loadPlaylists(force: true)),
              child: const Text('Reintentar'),
            ),
          ],
        ),
      );
    }

    final playlists = _playlists ?? const [];
    if (playlists.isEmpty) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 12),
        child: Text(
          'No hay playlists disponibles en el escritorio.',
          style: TextStyle(
            fontFamily: 'Inter',
            fontSize: 12.5,
            color: AppTheme.textHint,
          ),
        ),
      );
    }

    return Column(
      children: [
        for (final pl in playlists) ...[
          _buildPlaylistCard(
            pl: pl,
            isReconnecting: isReconnecting,
            activeTrackId: activeTrackId,
            isPlaying: isPlaying,
          ),
        ],
      ],
    );
  }

  Widget _buildPlaylistCard({
    required RemotePlaylistSummary pl,
    required bool isReconnecting,
    String? activeTrackId,
    bool isPlaying = false,
  }) {
    final isLiked = pl.playlistId == '__liked__' || pl.isDefault;
    final isExpanded = _expandedPlaylistId == pl.playlistId;

    final Color cardColor = isLiked
        ? const Color(0xFF3B82F6).withValues(alpha: isExpanded ? 0.14 : 0.09)
        : AppTheme.bgSurface.withValues(alpha: isExpanded ? 0.85 : 0.65);

    final Color borderColor = isLiked
        ? const Color(0xFFEC4899).withValues(alpha: isExpanded ? 0.55 : 0.35)
        : (isExpanded
            ? AppTheme.accent.withValues(alpha: 0.45)
            : AppTheme.divider);

    void toggleExpand() {
      if (pl.tracks.isEmpty) return;
      setState(() {
        _expandedPlaylistId = isExpanded ? null : pl.playlistId;
      });
    }

    return Container(
      key: ValueKey('playlist_card_${pl.playlistId}'),
      margin: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        color: cardColor,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: borderColor),
      ),
      child: Column(
        children: [
          Material(
            color: Colors.transparent,
            borderRadius: BorderRadius.circular(14),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: pl.tracks.isEmpty ? null : toggleExpand,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                child: Row(
                  children: [
                    _PlaylistLeadingBadge(
                      isLiked: isLiked,
                      isExpanded: isExpanded,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            pl.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontFamily: 'Inter',
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                              color: AppTheme.textPrimary,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '${pl.trackCount} ${pl.trackCount == 1 ? 'pista' : 'pistas'}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontFamily: 'Inter',
                              fontSize: 12,
                              color: AppTheme.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 4),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (isExpanded)
                          SizedBox(
                            width: 36,
                            height: 36,
                            child: IconButton(
                              padding: EdgeInsets.zero,
                              visualDensity: VisualDensity.compact,
                              iconSize: 19,
                              icon: const Icon(Icons.shuffle_rounded),
                              tooltip: 'Aleatorio en playlist',
                              color: AppTheme.textSecondary,
                              onPressed: isReconnecting || pl.trackCount == 0
                                  ? null
                                  : () => _send(
                                        RemoteCommand.playPlaylist(
                                          pl.playlistId,
                                          shuffle: true,
                                        ),
                                      ),
                            ),
                          ),
                        SizedBox(
                          width: 36,
                          height: 36,
                          child: IconButton(
                            padding: EdgeInsets.zero,
                            visualDensity: VisualDensity.compact,
                            iconSize: 22,
                            icon: const Icon(Icons.play_arrow_rounded),
                            tooltip: 'Reproducir playlist',
                            color: AppTheme.accent,
                            onPressed: isReconnecting || pl.trackCount == 0
                                ? null
                                : () => _send(
                                      RemoteCommand.playPlaylist(pl.playlistId),
                                    ),
                          ),
                        ),
                        if (pl.tracks.isNotEmpty)
                          if (isExpanded)
                            SizedBox(
                              width: 36,
                              height: 36,
                              child: IconButton(
                                padding: EdgeInsets.zero,
                                visualDensity: VisualDensity.compact,
                                iconSize: 20,
                                icon: const Icon(Icons.expand_less_rounded),
                                tooltip: 'Cerrar playlist',
                                color: AppTheme.textHint,
                                onPressed: toggleExpand,
                              ),
                            )
                          else
                            const Padding(
                              padding: EdgeInsets.symmetric(horizontal: 6),
                              child: Icon(
                                Icons.expand_more_rounded,
                                color: AppTheme.textHint,
                                size: 20,
                              ),
                            ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (isExpanded) ...[
            Divider(
              height: 1,
              thickness: 1,
              color: borderColor.withValues(alpha: 0.45),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
              child: Column(
                children: [
                  for (int idx = 0; idx < pl.tracks.length; idx++) ...[
                    () {
                      final isTrackActive = activeTrackId != null &&
                          pl.tracks[idx].id == activeTrackId;
                      return Material(
                        key: ValueKey('playlist_track_${pl.playlistId}_$idx'),
                        color: isTrackActive
                            ? AppTheme.accent.withValues(alpha: 0.12)
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(8),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(8),
                          onTap: isReconnecting
                              ? null
                              : () => _send(
                                    RemoteCommand.playPlaylist(
                                      pl.playlistId,
                                      index: idx,
                                    ),
                                  ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 7,
                            ),
                            child: Row(
                              children: [
                                SizedBox(
                                  width: 22,
                                  child: isTrackActive && isPlaying
                                      ? const Icon(
                                          Icons.equalizer_rounded,
                                          size: 15,
                                          color: AppTheme.accent,
                                        )
                                      : Text(
                                          '${idx + 1}',
                                          style: TextStyle(
                                            fontFamily: 'JetBrainsMono',
                                            fontSize: 11,
                                            fontWeight: isTrackActive
                                                ? FontWeight.w700
                                                : FontWeight.w400,
                                            color: isTrackActive
                                                ? AppTheme.accent
                                                : AppTheme.textHint,
                                          ),
                                        ),
                                ),
                                Expanded(
                                  child: Row(
                                    children: [
                                      Flexible(
                                        flex: 3,
                                        child: Text(
                                          pl.tracks[idx].title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontFamily: 'Inter',
                                            fontSize: 12.5,
                                            fontWeight: isTrackActive
                                                ? FontWeight.w700
                                                : FontWeight.w600,
                                            color: isTrackActive
                                                ? AppTheme.accent
                                                : AppTheme.textPrimary,
                                          ),
                                        ),
                                      ),
                                      Text(
                                        ' · ',
                                        style: TextStyle(
                                          fontFamily: 'Inter',
                                          fontSize: 12,
                                          color: isTrackActive
                                              ? AppTheme.accent
                                                  .withValues(alpha: 0.85)
                                              : AppTheme.textHint,
                                        ),
                                      ),
                                      Flexible(
                                        flex: 2,
                                        child: Text(
                                          pl.tracks[idx].artist,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontFamily: 'Inter',
                                            fontSize: 12,
                                            color: isTrackActive
                                                ? AppTheme.accent
                                                    .withValues(alpha: 0.85)
                                                : AppTheme.textSecondary,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 6),
                                Text(
                                  '· ',
                                  style: TextStyle(
                                    fontFamily: 'Inter',
                                    fontSize: 11,
                                    color: isTrackActive
                                        ? AppTheme.accent
                                            .withValues(alpha: 0.85)
                                        : AppTheme.textHint,
                                  ),
                                ),
                                Text(
                                  _formatMs(pl.tracks[idx].durationMs),
                                  style: TextStyle(
                                    fontFamily: 'JetBrainsMono',
                                    fontSize: 11,
                                    color: isTrackActive
                                        ? AppTheme.accent
                                            .withValues(alpha: 0.85)
                                        : AppTheme.textHint,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    }(),
                  ],
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _PlaylistLeadingBadge extends StatelessWidget {
  const _PlaylistLeadingBadge({
    required this.isLiked,
    required this.isExpanded,
  });

  final bool isLiked;
  final bool isExpanded;

  @override
  Widget build(BuildContext context) {
    if (isLiked) {
      return Container(
        width: 38,
        height: 38,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(10),
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              Color(0xFF3B82F6),
              Color(0xFFEC4899),
            ],
          ),
        ),
        alignment: Alignment.center,
        child: const Icon(
          Icons.favorite_rounded,
          color: Colors.white,
          size: 19,
        ),
      );
    }

    return Container(
      width: 38,
      height: 38,
      decoration: BoxDecoration(
        color: AppTheme.bgHover,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: isExpanded
              ? AppTheme.accent.withValues(alpha: 0.45)
              : AppTheme.divider,
        ),
      ),
      alignment: Alignment.center,
      child: Icon(
        Icons.queue_music_rounded,
        color: isExpanded ? AppTheme.accent : AppTheme.textSecondary,
        size: 19,
      ),
    );
  }
}

class _NowPlayingQueueCard extends StatelessWidget {
  const _NowPlayingQueueCard({
    required this.track,
    required this.artStore,
    required this.isPlaying,
    required this.isReconnecting,
    required this.onTogglePlayPause,
    this.contextName,
  });

  final RemoteTrackInfo track;
  final EphemeralRemoteArtStore artStore;
  final bool isPlaying;
  final bool isReconnecting;
  final VoidCallback onTogglePlayPause;
  final String? contextName;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: AppTheme.bgSurface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: AppTheme.accent.withValues(alpha: 0.35),
        ),
      ),
      child: Row(
        children: [
          ValueListenableBuilder<Uint8List?>(
            valueListenable: artStore.bytesNotifier,
            builder: (context, artBytes, _) {
              return TrackCoverArt(
                coverPath: null,
                memoryBytes: artBytes,
                width: 44,
                height: 44,
                cacheWidth: 96,
                borderRadius: BorderRadius.circular(8),
                fallbackIconSize: 20,
              );
            },
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  track.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontFamily: 'Inter',
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    color: AppTheme.textPrimary,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  contextName != null
                      ? '${track.artist} • $contextName'
                      : track.artist,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontFamily: 'Inter',
                    fontSize: 12,
                    color: AppTheme.textSecondary,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: AppTheme.accent.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(999),
            ),
            child: Text(
              isPlaying ? 'Reproduciendo' : 'En pausa',
              style: const TextStyle(
                fontFamily: 'Inter',
                fontSize: 10.5,
                fontWeight: FontWeight.w700,
                color: AppTheme.accent,
              ),
            ),
          ),
          IconButton(
            iconSize: 26,
            tooltip: isPlaying ? 'Pausar' : 'Reproducir',
            color: AppTheme.accent,
            onPressed: isReconnecting ? null : onTogglePlayPause,
            icon: Icon(
              isPlaying
                  ? Icons.pause_circle_outline_rounded
                  : Icons.play_circle_outline_rounded,
            ),
          ),
        ],
      ),
    );
  }
}

class _SectionTabChip extends StatelessWidget {
  const _SectionTabChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        decoration: BoxDecoration(
          color: selected
              ? AppTheme.accent.withValues(alpha: 0.16)
              : AppTheme.bgSurface,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: selected ? AppTheme.accent : AppTheme.divider,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontFamily: 'Inter',
            fontSize: 13,
            fontWeight: FontWeight.w700,
            color: selected ? AppTheme.accent : AppTheme.textSecondary,
          ),
        ),
      ),
    );
  }
}

class _RemoteSeekBarSection extends StatefulWidget {
  const _RemoteSeekBarSection({
    required this.snapshotNotifier,
    required this.isReconnecting,
    required this.formatMs,
    required this.onSeek,
  });

  final ValueListenable<RemotePlaybackSnapshot?> snapshotNotifier;
  final bool isReconnecting;
  final String Function(int ms) formatMs;
  final Future<void> Function(int posMs) onSeek;

  @override
  State<_RemoteSeekBarSection> createState() => _RemoteSeekBarSectionState();
}

class _RemoteSeekBarSectionState extends State<_RemoteSeekBarSection> {
  double? _draggingSeekMs;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<RemotePlaybackSnapshot?>(
      valueListenable: widget.snapshotNotifier,
      builder: (context, snapshot, _) {
        final durMs = (snapshot?.durationMs ?? 0).clamp(0, 1 << 30);
        final posMs = (_draggingSeekMs?.round() ?? snapshot?.positionMs ?? 0)
            .clamp(0, durMs > 0 ? durMs : 1);

        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Slider(
              value: posMs.toDouble().clamp(0.0, durMs > 0 ? durMs.toDouble() : 1.0),
              min: 0,
              max: durMs > 0 ? durMs.toDouble() : 1.0,
              onChanged: durMs > 0 && !widget.isReconnecting
                  ? (v) => setState(() => _draggingSeekMs = v)
                  : null,
              onChangeEnd: durMs > 0 && !widget.isReconnecting
                  ? (v) {
                      setState(() => _draggingSeekMs = null);
                      unawaited(widget.onSeek(v.round()));
                    }
                  : null,
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    widget.formatMs(posMs),
                    style: const TextStyle(
                      fontFamily: 'JetBrainsMono',
                      fontSize: 11.5,
                      color: AppTheme.textSecondary,
                    ),
                  ),
                  Text(
                    widget.formatMs(durMs),
                    style: const TextStyle(
                      fontFamily: 'JetBrainsMono',
                      fontSize: 11.5,
                      color: AppTheme.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}
