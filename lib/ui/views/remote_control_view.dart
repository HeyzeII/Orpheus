import 'dart:async';
import 'dart:typed_data';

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

  double? _draggingSeekMs;
  double? _draggingVolume;

  @override
  void initState() {
    super.initState();
    _manager =
        widget.sessionManager ?? RemoteControlCoordinator.instance.sessionManager;
    _artStore = widget.artStore ?? _manager.artStore;
  }

  Future<void> _send(RemoteCommand command) async {
    try {
      await _manager.sendCommand(command);
      if (widget.sessionManager == null) {
        unawaited(_manager.refreshSnapshot());
      }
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
      valueListenable: _manager.snapshotNotifier,
      builder: (context, snapshot, _) {
        final track = snapshot?.currentTrack;
        final durMs = (snapshot?.durationMs ?? 0).clamp(0, 1 << 30);
        final posMs = (_draggingSeekMs?.round() ?? snapshot?.positionMs ?? 0)
            .clamp(0, durMs > 0 ? durMs : 1);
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
              child: ValueListenableBuilder<Uint8List?>(
                valueListenable: _artStore.bytesNotifier,
                builder: (context, artBytes, _) {
                  return TrackCoverArt(
                    coverPath: null,
                    memoryBytes: artBytes,
                    width: 220,
                    height: 220,
                    borderRadius: BorderRadius.circular(16),
                    fallbackIconSize: 54,
                  );
                },
              ),
            ),
            const SizedBox(height: 20),

            // Track metadata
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
            const SizedBox(height: 18),

            // Seek bar
            Slider(
              value: posMs.toDouble().clamp(0.0, durMs > 0 ? durMs.toDouble() : 1.0),
              min: 0,
              max: durMs > 0 ? durMs.toDouble() : 1.0,
              onChanged: durMs > 0 && !isReconnecting
                  ? (v) => setState(() => _draggingSeekMs = v)
                  : null,
              onChangeEnd: durMs > 0 && !isReconnecting
                  ? (v) {
                      setState(() => _draggingSeekMs = null);
                      unawaited(_send(RemoteCommand.seek(v.round())));
                    }
                  : null,
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    _formatMs(posMs),
                    style: const TextStyle(
                      fontFamily: 'JetBrainsMono',
                      fontSize: 11.5,
                      color: AppTheme.textSecondary,
                    ),
                  ),
                  Text(
                    _formatMs(durMs),
                    style: const TextStyle(
                      fontFamily: 'JetBrainsMono',
                      fontSize: 11.5,
                      color: AppTheme.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),

            // Transport controls
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                IconButton(
                  iconSize: 34,
                  tooltip: 'Anterior',
                  color: AppTheme.textPrimary,
                  onPressed: isReconnecting
                      ? null
                      : () => _send(const RemoteCommand.previous()),
                  icon: const Icon(Icons.skip_previous_rounded),
                ),
                const SizedBox(width: 20),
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
                const SizedBox(width: 20),
                IconButton(
                  iconSize: 34,
                  tooltip: 'Siguiente',
                  color: AppTheme.textPrimary,
                  onPressed: isReconnecting
                      ? null
                      : () => _send(const RemoteCommand.next()),
                  icon: const Icon(Icons.skip_next_rounded),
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

            // Upcoming queue
            const Text(
              'Cola próxima',
              style: TextStyle(
                fontFamily: 'Inter',
                fontSize: 14,
                fontWeight: FontWeight.w700,
                color: AppTheme.textPrimary,
              ),
            ),
            const SizedBox(height: 8),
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
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  leading: Text(
                    '${i + 1}',
                    style: const TextStyle(
                      fontFamily: 'JetBrainsMono',
                      fontSize: 12,
                      color: AppTheme.textHint,
                    ),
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
          ],
        );
      },
    );
  }
}
