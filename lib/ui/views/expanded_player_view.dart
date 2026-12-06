import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/database/local_database.dart';
import '../../core/models/models.dart';
import '../../core/network/orpheus_beacon_service.dart';
import '../../core/network/remote_control_coordinator.dart';
import '../../core/network/remote_control_models.dart';
import '../../core/services/audio_handler.dart';
import '../../core/services/audio_player_service.dart';
import '../../core/services/audio_scanner.dart';
import '../../core/utils/platform_capabilities.dart';
import '../theme/app_theme.dart';
import 'nearby_devices_view.dart';
import 'remote_control_view.dart';
import '../widgets/add_to_playlist_sheet.dart';
import '../widgets/animated_equalizer.dart';
import '../widgets/app_toast.dart';
import '../widgets/marquee_text.dart';
import '../widgets/radio_launch_sheet.dart';
import '../widgets/similar_tracks_panel.dart';
import '../widgets/track_cover_art.dart';
import '../widgets/track_options_sheet.dart';
import '../widgets/video_canvas.dart';
import 'lyrics_view.dart';

/// The premium Now Playing "Theater View" (Expanded Player) replacing Explore.
///
/// - **Desktop (≥ 600 px):** two-column layout: artwork + controls on the left,
///   lyrics/queue tab panel on the right. Identical to the original design.
/// - **Mobile  (< 600 px):** full-screen vertical Tidal-style layout:
///   collapse button → square cover art → title/artist → progress slider →
///   playback controls → bottom swipeable tab bar (Letras / Cola).
class ExpandedPlayerView extends StatefulWidget {
  const ExpandedPlayerView({super.key});

  @override
  State<ExpandedPlayerView> createState() => _ExpandedPlayerViewState();
}

class _ExpandedPlayerViewState extends State<ExpandedPlayerView> {
  _MobileOverlayMode _mobileMode = _MobileOverlayMode.artwork;

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_mobileMode != _MobileOverlayMode.artwork) {
          setState(() => _mobileMode = _MobileOverlayMode.artwork);
        } else {
          Navigator.of(context).pop();
        }
      },
      child: StreamBuilder<Track?>(
        stream: OrpheusAudioHandler.instance.currentTrackStream,
        initialData: OrpheusAudioHandler.instance.currentTrack,
        builder: (context, snap) {
          final track = snap.data;
          final isMobile = MediaQuery.sizeOf(context).width < 600;
          final isVideo = track?.isVideo == true;

          return Scaffold(
            backgroundColor: isVideo ? const Color(0xFF000000) : const Color(0xFF0F0F0F),
            body: Stack(
              children: [
                // 1. Dynamic blurred background (shared between both layouts)
                if (track != null) _BlurredImageBackground(track: track),

                // 2. Layout switch
                if (track != null)
                  isMobile
                      ? _MobileVerticalLayout(
                          track: track,
                          mode: _mobileMode,
                          onModeChanged: (mode) => setState(() => _mobileMode = mode),
                        )
                      : _DesktopHorizontalLayout(track: track),

                // 3. Collapse button — top-right on desktop
                if (!isMobile)
                  Positioned(
                    top: 40,
                    right: 40,
                    child: const _CollapseButton(alignment: 'right'),
                  ),
              ],
            ),
          );
        },
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// SHARED: Background
// ─────────────────────────────────────────────────────────────────────────────

class _BlurredImageBackground extends StatelessWidget {
  const _BlurredImageBackground({required this.track});
  final Track track;

  @override
  Widget build(BuildContext context) {
    if (track.isVideo) {
      return const ColoredBox(color: Color(0xFF000000));
    }
    final coverPath = track.customMetadata.customCoverPath;
    return Stack(
      fit: StackFit.expand,
      children: [
        // Solid opaque base layer prevents BackdropFilter from bleeding into underlying routes
        const ColoredBox(color: Color(0xFF0F0F0F)),
        Transform.scale(
          scale: 1.15,
          child: TrackCoverArt(
            coverPath: coverPath,
            cacheWidth: 600,
            borderRadius: BorderRadius.zero,
            fallback: const ColoredBox(color: Color(0xFF141414)),
          ),
        ),
        BackdropFilter(
          filter: ui.ImageFilter.blur(sigmaX: 50.0, sigmaY: 50.0),
          child: Container(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  const Color(0xFF141414).withValues(alpha: 0.70),
                  const Color(0xFF141414).withValues(alpha: 0.96),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// DESKTOP: Two-column layout (original, untouched behaviour)
// ─────────────────────────────────────────────────────────────────────────────

class _DesktopHorizontalLayout extends StatelessWidget {
  const _DesktopHorizontalLayout({required this.track});
  final Track track;

  @override
  Widget build(BuildContext context) {
    if (track.isVideo) {
      return _DesktopVideoLayout(track: track);
    }
    return Row(
      children: [
        Expanded(flex: 5, child: _ExpandedArtisticCore(track: track)),
        Expanded(flex: 4, child: _ExpandedUtilityPanel(track: track)),
      ],
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// DESKTOP: Tidal-style Immersive Video Layout (100% width/height canvas)
// ─────────────────────────────────────────────────────────────────────────────

class _DesktopVideoLayout extends StatefulWidget {
  const _DesktopVideoLayout({required this.track});
  final Track track;

  @override
  State<_DesktopVideoLayout> createState() => _DesktopVideoLayoutState();
}

class _DesktopVideoLayoutState extends State<_DesktopVideoLayout> {
  bool _showQueueOverlay = false;

  void _closeQueueOverlay() {
    if (_showQueueOverlay) {
      setState(() => _showQueueOverlay = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () {
          if (_showQueueOverlay) {
            _closeQueueOverlay();
          }
        },
      },
      child: Focus(
        autofocus: _showQueueOverlay,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final overlayWidth = math.min(380.0, constraints.maxWidth * 0.38);

            return Stack(
              fit: StackFit.expand,
              children: [
                // Layer 0: 100% Cinema Canvas & Controls
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 40, vertical: 24),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 1200),
                      child: Column(
                        children: [
                          // Immersive 16:9 Video Canvas taking available height
                          Expanded(
                            child: Center(
                              child: AspectRatio(
                                aspectRatio: 16 / 9,
                                child: Container(
                                  decoration: BoxDecoration(
                                    color: const Color(0xFF000000),
                                    borderRadius: BorderRadius.circular(16.0),
                                  ),
                                  clipBehavior: Clip.antiAlias,
                                  child: AudioPlayerService.instance.videoController != null
                                      ? VideoCanvas(
                                          controller:
                                              AudioPlayerService.instance.videoController!,
                                          borderRadius: 16.0,
                                          track: widget.track,
                                        )
                                      : const Center(
                                          child: CircularProgressIndicator(
                                              color: AppTheme.accent),
                                        ),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(height: 20),

                          // Track Info & Options
                          Row(
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    MarqueeText(
                                      text: widget.track.displayTitle,
                                      style: const TextStyle(
                                        fontFamily: 'Inter',
                                        fontSize: 22,
                                        fontWeight: FontWeight.bold,
                                        color: Colors.white,
                                      ),
                                    ),
                                    const SizedBox(height: 4),
                                    MarqueeText(
                                      text: widget.track.displayArtist,
                                      style: TextStyle(
                                        fontFamily: 'Inter',
                                        fontSize: 15,
                                        fontWeight: FontWeight.w500,
                                        color: Colors.white.withValues(alpha: 0.70),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 16),
                              _FavoriteHeartButton(track: widget.track, size: 26),
                              const SizedBox(width: 8),
                              _TrackMoreMenu(track: widget.track, iconSize: 24),
                              const SizedBox(width: 8),
                              // Queue Toggle Button
                              IconButton(
                                icon: Icon(
                                  Icons.queue_music_rounded,
                                  color: _showQueueOverlay ? AppTheme.accent : Colors.white70,
                                  size: 24,
                                ),
                                tooltip: 'Cola de reproducción',
                                onPressed: () => setState(() => _showQueueOverlay = !_showQueueOverlay),
                              ),
                            ],
                          ),
                          const SizedBox(height: 16),

                          // Progress Bar
                          const _ExpandedProgressBar(),
                          const SizedBox(height: 12),

                          // Playback Controls
                          const _ExpandedPlaybackControls(),
                        ],
                      ),
                    ),
                  ),
                ),

                // Layer 1: Floating Glassmorphism Queue Overlay
                AnimatedPositioned(
                  duration: const Duration(milliseconds: 220),
                  curve: Curves.easeOutCubic,
                  top: 80.0,
                  right: _showQueueOverlay ? 24.0 : -(overlayWidth + 40.0),
                  bottom: 140.0,
                  width: overlayWidth,
                  child: AnimatedOpacity(
                    duration: const Duration(milliseconds: 180),
                    opacity: _showQueueOverlay ? 1.0 : 0.0,
                    child: IgnorePointer(
                      ignoring: !_showQueueOverlay,
                      child: RepaintBoundary(
                        child: ConstrainedBox(
                          constraints: BoxConstraints(
                            maxHeight: math.max(200.0, constraints.maxHeight - 220.0),
                          ),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(16),
                            child: BackdropFilter(
                            filter: ui.ImageFilter.blur(sigmaX: 25.0, sigmaY: 25.0),
                            child: Container(
                              decoration: BoxDecoration(
                                color: const Color(0xFF141414).withValues(alpha: 0.82),
                                borderRadius: BorderRadius.circular(16),
                                border: Border.all(
                                  color: Colors.white.withValues(alpha: 0.12),
                                  width: 1.0,
                                ),
                                boxShadow: [
                                  BoxShadow(
                                    color: Colors.black.withValues(alpha: 0.50),
                                    blurRadius: 32,
                                    offset: const Offset(0, 12),
                                  ),
                                ],
                              ),
                              child: Column(
                                children: [
                                  // Overlay Header
                                  Padding(
                                    padding: const EdgeInsets.fromLTRB(20, 14, 10, 10),
                                    child: Row(
                                      children: [
                                        const Icon(
                                          Icons.queue_music_rounded,
                                          color: AppTheme.accent,
                                          size: 20,
                                        ),
                                        const SizedBox(width: 10),
                                        const Expanded(
                                          child: Text(
                                            'Cola de reproducción',
                                            style: TextStyle(
                                              fontFamily: 'Inter',
                                              fontSize: 15,
                                              fontWeight: FontWeight.bold,
                                              color: Colors.white,
                                            ),
                                          ),
                                        ),
                                        IconButton(
                                          icon: const Icon(
                                            Icons.close_rounded,
                                            color: Colors.white70,
                                            size: 20,
                                          ),
                                          tooltip: 'Cerrar cola',
                                          onPressed: _closeQueueOverlay,
                                        ),
                                      ],
                                    ),
                                  ),
                                  const Divider(
                                    height: 1,
                                    color: Color(0x1FFFFFFF),
                                  ),
                                  // P7: Lateral padding inside glassmorphism overlay
                                  const Expanded(
                                    child: Padding(
                                      padding: EdgeInsets.symmetric(horizontal: 8),
                                      child: _QueueTab(),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
enum _MobileOverlayMode { artwork, lyrics, queue }

// Lyrics sub-state: peek (artwork still visible) vs. expanded (full-screen)
enum _LyricsPhase { hidden, peek, expanded }

class _MobileVerticalLayout extends StatefulWidget {
  const _MobileVerticalLayout({
    required this.track,
    required this.mode,
    required this.onModeChanged,
  });

  final Track track;
  final _MobileOverlayMode mode;
  final ValueChanged<_MobileOverlayMode> onModeChanged;

  @override
  State<_MobileVerticalLayout> createState() => _MobileVerticalLayoutState();
}

class _MobileVerticalLayoutState extends State<_MobileVerticalLayout> {
  // Phase only relevant when mode == lyrics
  _LyricsPhase _lyricsPhase = _LyricsPhase.hidden;
  Timer? _peekTimer;

  // ── Tidal-style artwork carousel ──────────────────────────────────────────
  late PageController _pageCtrl;
  bool _isTouchDriving = false;
  bool _isProgrammaticScroll = false;
  StreamSubscription<Track?>? _trackSub;
  /// Fix C: subscription to shuffleStream so we can defer carousel re-sync
  /// to the next frame (after the activeContextStream StreamBuilder has
  /// rebuilt contextTracks with the new shuffled/un-shuffled order).
  StreamSubscription<bool>? _shuffleSub;
  String? _lastTrackId;

  @override
  void initState() {
    super.initState();
    final svc = AudioPlayerService.instance;
    _lastTrackId = svc.currentTrack?.trackId ?? widget.track.trackId;
    final initialPage = svc.currentDisplayIndex >= 0 ? svc.currentDisplayIndex : 0;
    _pageCtrl = PageController(
      initialPage: initialPage,
      viewportFraction: 0.80,
    );
    _trackSub = svc.currentTrackStream.listen(_onTrackChanged);

    // Fix C: listen to shuffle state changes and re-sync the carousel one
    // frame later, after the activeContextStream StreamBuilder has received
    // and rebuilt contextTracks with the new (un)shuffled order.
    _shuffleSub = svc.shuffleStream.listen((_) {
      if (!mounted) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final targetPage = AudioPlayerService.instance.currentDisplayIndex >= 0
            ? AudioPlayerService.instance.currentDisplayIndex
            : 0;
        if (_pageCtrl.hasClients && _pageCtrl.page?.round() != targetPage) {
          _isProgrammaticScroll = true;
          _pageCtrl.jumpToPage(targetPage);
          if (mounted) setState(() => _isProgrammaticScroll = false);
        }
      });
    });
  }

  void _onTrackChanged(Track? track) {
    if (!mounted) return;
    final svc = AudioPlayerService.instance;
    final newPage = svc.currentDisplayIndex >= 0 ? svc.currentDisplayIndex : 0;
    final currentTrackId = track?.trackId ?? svc.currentTrack?.trackId;
    final trackChanged = currentTrackId != null && currentTrackId != _lastTrackId;
    _lastTrackId = currentTrackId;

    // Fix A: If the playing track identity has NOT changed, this event was
    // triggered by a context reorder (e.g. toggleShuffle) and NOT by an
    // actual track transition.  In that case, let _shuffleSub handle the
    // carousel re-sync via addPostFrameCallback (Fix C) so that
    // contextTracks is already updated before we call jumpToPage.
    // Jumping here would land on the old, stale contextTracks[0] (SPINE).
    if (!trackChanged) return;

    if (!_pageCtrl.hasClients) {
      setState(() {
        _pageCtrl.dispose();
        _pageCtrl = PageController(
          initialPage: newPage,
          viewportFraction: 0.80,
        );
      });
      return;
    }

    if (_isTouchDriving) {
      if (_pageCtrl.page?.round() != newPage) {
        _pageCtrl.jumpToPage(newPage);
      }
      setState(() => _isTouchDriving = false);
      return;
    }

    final currentPage = _pageCtrl.page?.round() ?? _pageCtrl.initialPage;
    if (currentPage == newPage) return;

    final delta = (newPage - currentPage).abs();

    if (!_isProgrammaticScroll) {
      if (delta > 1) {
        _pageCtrl.jumpToPage(newPage);
      } else if (delta == 1) {
        setState(() => _isProgrammaticScroll = true);
        _pageCtrl
            .animateToPage(
              newPage,
              duration: const Duration(milliseconds: 300),
              curve: Curves.easeOutCubic,
            )
            .then((_) {
              if (mounted) {
                setState(() => _isProgrammaticScroll = false);
              }
            });
      }
    }
  }

  @override
  void didUpdateWidget(_MobileVerticalLayout old) {
    super.didUpdateWidget(old);
    if (widget.track.trackId != old.track.trackId) {
      _lastTrackId = widget.track.trackId;
    }
    if (widget.mode == _MobileOverlayMode.artwork &&
        old.mode != _MobileOverlayMode.artwork) {
      final currentIdx = AudioPlayerService.instance.currentDisplayIndex >= 0
          ? AudioPlayerService.instance.currentDisplayIndex
          : 0;
      if (_pageCtrl.hasClients) {
        if (_pageCtrl.page?.round() != currentIdx) {
          _pageCtrl.jumpToPage(currentIdx);
        }
      } else {
        _pageCtrl.dispose();
        _pageCtrl = PageController(
          initialPage: currentIdx,
          viewportFraction: 0.80,
        );
      }
    }
    if (widget.mode == _MobileOverlayMode.lyrics &&
        old.mode != _MobileOverlayMode.lyrics) {
      // Just entered lyrics mode: start in peek, auto-expand smoothly after 1.1s
      setState(() => _lyricsPhase = _LyricsPhase.peek);
      _peekTimer?.cancel();
      _peekTimer = Timer(const Duration(milliseconds: 1100), () {
        if (mounted && widget.mode == _MobileOverlayMode.lyrics) {
          setState(() => _lyricsPhase = _LyricsPhase.expanded);
        }
      });
    } else if (widget.mode != _MobileOverlayMode.lyrics) {
      _peekTimer?.cancel();
      setState(() => _lyricsPhase = _LyricsPhase.hidden);
    }
  }

  @override
  void dispose() {
    _peekTimer?.cancel();
    _trackSub?.cancel();
    _shuffleSub?.cancel(); // Fix C: cancel shuffle listener
    _pageCtrl.dispose();
    super.dispose();
  }

  void _toggleMode(_MobileOverlayMode target) {
    if (widget.mode == target) {
      widget.onModeChanged(_MobileOverlayMode.artwork);
    } else {
      widget.onModeChanged(target);
    }
  }

  Future<void> _openRemoteControlQuickPicker(BuildContext context) async {
    final state = RemoteControlCoordinator.instance.state;
    if (state == RemoteSessionState.connected ||
        state == RemoteSessionState.reconnecting ||
        state == RemoteSessionState.pendingApproval) {
      await RemoteControlView.open(context);
      return;
    }

    final hosts = OrpheusBeaconService.instance.activeNodes
        .where(
          (n) =>
              PlatformCapabilities.isEligibleRemoteHostPlatform(n.platform) &&
              n.canBeControlled,
        )
        .toList();

    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: AppTheme.bgSurface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (sheetCtx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text(
                  'Control remoto LAN',
                  style: TextStyle(
                    fontFamily: 'Inter',
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    color: AppTheme.textPrimary,
                  ),
                ),
                const SizedBox(height: 6),
                const Text(
                  'Selecciona una computadora con Orpheus en tu red local.',
                  style: TextStyle(
                    fontFamily: 'Inter',
                    fontSize: 12.5,
                    color: AppTheme.textSecondary,
                  ),
                ),
                const SizedBox(height: 12),
                if (hosts.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 12),
                    child: Text(
                      'No se detectaron computadoras activas en este momento.',
                      style: TextStyle(
                        fontFamily: 'Inter',
                        fontSize: 12.5,
                        color: AppTheme.textHint,
                      ),
                    ),
                  )
                else
                  for (final host in hosts)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(
                        Icons.computer_rounded,
                        color: AppTheme.accent,
                      ),
                      title: Text(
                        host.deviceName,
                        style: const TextStyle(
                          fontFamily: 'Inter',
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: AppTheme.textPrimary,
                        ),
                      ),
                      subtitle: Text(
                        '${host.address.address}:${host.port} • ${host.platform}',
                        style: const TextStyle(
                          fontFamily: 'Inter',
                          fontSize: 11.5,
                          color: AppTheme.textSecondary,
                        ),
                      ),
                      trailing: const Icon(
                        Icons.chevron_right_rounded,
                        color: AppTheme.textSecondary,
                      ),
                      onTap: () {
                        Navigator.of(sheetCtx).pop();
                        unawaited(
                          RemoteControlCoordinator.instance
                              .connectToHost(host)
                              .catchError((_) {}),
                        );
                        RemoteControlView.open(context, host: host);
                      },
                    ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  onPressed: () {
                    Navigator.of(sheetCtx).pop();
                    Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => const NearbyDevicesView(),
                      ),
                    );
                  },
                  icon: const Icon(Icons.lan_rounded, size: 17),
                  label: const Text('Buscar dispositivos / Conectar por IP'),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final track = widget.track;
    final coverPath = track.customMetadata.customCoverPath;
    final isRemote = AudioPlayerService.isRemoteUri(coverPath);
    final hasArt = coverPath != null &&
        coverPath.isNotEmpty &&
        (isRemote || File(coverPath).existsSync());
    final topPad = MediaQuery.of(context).padding.top;
    final bottomPad = MediaQuery.of(context).padding.bottom;

    final isLyrics = widget.mode == _MobileOverlayMode.lyrics;
    final isQueue = widget.mode == _MobileOverlayMode.queue;
    final isArtwork = widget.mode == _MobileOverlayMode.artwork;
    final isOverlay = isLyrics || isQueue;

    final isLyricsExpanded = isLyrics && _lyricsPhase == _LyricsPhase.expanded;
    final isLyricsPeek = isLyrics && _lyricsPhase == _LyricsPhase.peek;

    String headerTitle = 'REPRODUCIENDO';
    if (isLyrics) headerTitle = 'LETRAS';
    if (isQueue) headerTitle = 'COLA DE REPRODUCCIÓN';

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: Brightness.light,
        statusBarBrightness: Brightness.dark,
        systemNavigationBarColor:
            track.isVideo ? const Color(0xFF000000) : Colors.transparent,
        systemNavigationBarDividerColor: Colors.transparent,
        systemNavigationBarIconBrightness: Brightness.light,
        systemNavigationBarContrastEnforced: false,
      ),
      child: Padding(
        padding: EdgeInsets.fromLTRB(0, topPad + 4, 0, bottomPad + 4),
        child: Column(
          children: [
            // ── Top Bar ───────────────────────────────────────────────────────
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  IconButton(
                    icon: const Icon(Icons.keyboard_arrow_down_rounded,
                        size: 32, color: Colors.white70),
                    onPressed: () {
                      if (isOverlay) {
                        widget.onModeChanged(_MobileOverlayMode.artwork);
                      } else {
                        Navigator.of(context).pop();
                      }
                    },
                    tooltip: isOverlay ? 'Cerrar' : 'Minimizar',
                  ),
                  AnimatedSwitcher(
                    duration: const Duration(milliseconds: 250),
                    child: Text(
                      headerTitle,
                      key: ValueKey(headerTitle),
                      style: const TextStyle(
                        fontFamily: 'Inter',
                        fontSize: 11,
                        fontWeight: FontWeight.bold,
                        letterSpacing: 1.5,
                        color: Colors.white54,
                      ),
                    ),
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (track.isVideo)
                        ValueListenableBuilder<bool>(
                          valueListenable: AudioScannerService.isScanningNotifier,
                          builder: (context, isScanning, _) {
                            final hasController =
                                AudioPlayerService.instance.videoController != null;
                            return IconButton(
                              icon: Icon(
                                Icons.fullscreen_rounded,
                                size: 26,
                                color: (isScanning || !hasController)
                                    ? Colors.white38
                                    : Colors.white,
                              ),
                              tooltip: isScanning
                                  ? 'Escaneando biblioteca...'
                                  : 'Pantalla completa',
                              onPressed: () {
                                if (isScanning) {
                                  AppToast.showText(
                                    context,
                                    'Escaneo en curso. Pantalla completa temporalmente deshabilitada.',
                                    icon: Icons.sync_rounded,
                                  );
                                  return;
                                }
                                if (hasController) {
                                  VideoCanvas.enterFullscreen(
                                    context,
                                    AudioPlayerService.instance.videoController!,
                                  );
                                }
                              },
                            );
                          },
                        ),
                      if (PlatformCapabilities.canActAsRemoteController)
                        ValueListenableBuilder<RemoteSessionState>(
                          valueListenable: RemoteControlCoordinator
                              .instance.sessionManager.stateNotifier,
                          builder: (context, remoteState, _) {
                            final isActive = remoteState ==
                                    RemoteSessionState.connected ||
                                remoteState == RemoteSessionState.reconnecting ||
                                remoteState ==
                                    RemoteSessionState.pendingApproval;
                            return IconButton(
                              icon: Icon(
                                Icons.cast_connected_rounded,
                                size: 21,
                                color:
                                    isActive ? AppTheme.accent : Colors.white70,
                              ),
                              tooltip: 'Control remoto LAN',
                              onPressed: () =>
                                  _openRemoteControlQuickPicker(context),
                            );
                          },
                        ),
                      _TrackMoreMenu(track: track, iconSize: 22),
                    ],
                  ),
                ],
              ),
            ),

            // ── Main Body Content with Tidal-style organic transitions ────────
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  // 1. Permanent Artwork Layer (State Preserved via Offstage & TickerMode)
                  Offstage(
                    offstage: !isArtwork,
                    child: TickerMode(
                      enabled: isArtwork,
                      child: Column(
                        key: ValueKey('mobile_${track.isVideo ? "video" : "artwork"}_view'),
                        children: [
                          const Spacer(flex: 1),
                          if (track.isVideo)
                            // ── Dedicated Native Semi-Screen Video View ──────
                            Container(
                              key: ValueKey('mobile_video_${track.trackId}'),
                              width: double.infinity,
                              color: const Color(0xFF000000),
                              child: AspectRatio(
                                aspectRatio: 16 / 9,
                                child: AudioPlayerService
                                            .instance.videoController !=
                                        null
                                    ? VideoCanvas(
                                        key: ValueKey('video_canvas_${track.trackId}'),
                                        controller: AudioPlayerService
                                            .instance.videoController!,
                                        borderRadius: 0.0,
                                        track: track,
                                      )
                                    : const Center(
                                        child: CircularProgressIndicator(
                                            color: AppTheme.accent),
                                      ),
                              ),
                            )
                          else
                            // ── Tidal-style artwork carousel (Audio only) ────
                            StreamBuilder<List<Track>>(
                              stream: AudioPlayerService.instance.playbackDisplayStream,
                              initialData: AudioPlayerService.instance.playbackDisplayTracks,
                              builder: (context, contextSnap) {
                                final displayTracks = (contextSnap.data != null &&
                                        contextSnap.data!.isNotEmpty)
                                    ? contextSnap.data!
                                    : (AudioPlayerService
                                            .instance.playbackDisplayTracks.isNotEmpty
                                        ? AudioPlayerService
                                            .instance.playbackDisplayTracks
                                        : [widget.track]);
                                final currentIdx =
                                    AudioPlayerService.instance.currentDisplayIndex >= 0
                                        ? AudioPlayerService.instance.currentDisplayIndex
                                        : 0;
                                final pageCount = displayTracks.length;

                                return SizedBox(
                                  height: 300,
                                  child: AnimatedBuilder(
                                    animation: _pageCtrl,
                                    builder: (context, _) {
                                      return PageView.builder(
                                        controller: _pageCtrl,
                                        itemCount: pageCount,
                                        onPageChanged: (page) {
                                          if (_isProgrammaticScroll) return;
                                          if (page < 0 || page >= displayTracks.length) return;

                                          final targetTrack = displayTracks[page];
                                          final currentTrack = AudioPlayerService.instance.currentTrack;

                                          // Guard de identidad estricta: si es la misma canción, abortar sin tocar el audio
                                          if (currentTrack != null && targetTrack.trackId == currentTrack.trackId) {
                                            return;
                                          }

                                          setState(() => _isTouchDriving = true);
                                          final svc = AudioPlayerService.instance;
                                          if (!svc.isTransientPlayback) {
                                            final currentCtxIdx = svc.currentContextIndex;
                                            if (currentCtxIdx >= 0 && page < currentCtxIdx) {
                                              svc.playContextPastItem(page);
                                            } else if (currentCtxIdx >= 0 && page > currentCtxIdx) {
                                              svc.playContextQueueItem(page - currentCtxIdx - 1);
                                            } else {
                                              svc.skipToIndex(page);
                                            }
                                          } else {
                                            final lockedCtxIdx = svc.currentContextIndex;
                                            if (page <= lockedCtxIdx) {
                                              svc.playContextPastItem(page);
                                            } else if (page > lockedCtxIdx + 1) {
                                              final userQueueLen = svc.userQueue.length;
                                              final userQueueStart = lockedCtxIdx + 2;
                                              if (page >= userQueueStart && page < userQueueStart + userQueueLen) {
                                                svc.playUserQueueItem(page - userQueueStart);
                                              } else {
                                                final upcomingRelIndex = page - (userQueueStart + userQueueLen);
                                                svc.playContextQueueItem(upcomingRelIndex);
                                              }
                                            }
                                          }
                                        },
                                        itemBuilder: (context, index) {
                                          final pageTrack = displayTracks.isNotEmpty
                                              ? displayTracks[index]
                                              : widget.track;
                                          final pageCover = pageTrack
                                              .customMetadata.customCoverPath;
                                          final isActivePage = index == currentIdx;

                                          // Perspective scale + opacity
                                          double scale = 0.88;
                                          double opacity = 0.55;
                                          if (_pageCtrl.hasClients &&
                                              _pageCtrl.page != null) {
                                            final dist =
                                                (_pageCtrl.page! - index).abs();
                                            scale = (1.0 - dist * 0.12)
                                                .clamp(0.84, 1.0);
                                            opacity = (1.0 - dist * 0.5)
                                                .clamp(0.45, 1.0);
                                          } else if (isActivePage) {
                                            scale = 1.0;
                                            opacity = 1.0;
                                          }

                                          return KeyedSubtree(
                                            key: ValueKey('carousel_${pageTrack.trackId}_$index'),
                                            child: Transform.scale(
                                              scale: scale,
                                              child: Opacity(
                                                opacity: opacity,
                                                child: Container(
                                                  margin:
                                                      const EdgeInsets.symmetric(
                                                          vertical: 8,
                                                          horizontal: 8),
                                                  decoration: BoxDecoration(
                                                    borderRadius:
                                                        BorderRadius.circular(18),
                                                    color: const Color(0xFF141414),
                                                    boxShadow: [
                                                      BoxShadow(
                                                        color: Colors.black
                                                            .withValues(
                                                                alpha: 0.60),
                                                        blurRadius: 36,
                                                        offset:
                                                            const Offset(0, 12),
                                                      ),
                                                    ],
                                                  ),
                                                  child: ClipRRect(
                                                    borderRadius:
                                                        BorderRadius.circular(18),
                                                    child: TrackCoverArt(
                                                      key: ValueKey(
                                                          'cover_${pageTrack.trackId}_${index}_$pageCover'),
                                                      coverPath: pageCover,
                                                      width: double.infinity,
                                                      height: double.infinity,
                                                      borderRadius:
                                                          BorderRadius.circular(18),
                                                      cacheWidth: 600,
                                                      fallback: const Center(
                                                        child: Icon(
                                                          Icons.music_note_rounded,
                                                          size: 72,
                                                          color: Colors.white24,
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                          );
                                        },
                                      );
                                    },
                                  ),
                                );
                              },
                            ),
                          const Spacer(flex: 1),
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 16),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      MarqueeText(
                                        text: track.displayTitle,
                                        style: const TextStyle(
                                          fontFamily: 'Inter',
                                          fontSize: 20,
                                          fontWeight: FontWeight.bold,
                                          color: Colors.white,
                                        ),
                                      ),
                                      const SizedBox(height: 4),
                                      MarqueeText(
                                        text: track.displayArtist,
                                        style: TextStyle(
                                          fontFamily: 'Inter',
                                          fontSize: 14,
                                          fontWeight: FontWeight.w400,
                                          color: Colors.white.withValues(alpha: 0.65),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 12),
                                _FavoriteHeartButton(track: track, size: 26),
                              ],
                            ),
                          ),
                          const SizedBox(height: 12),
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 16),
                            child: const _ExpandedProgressBar(),
                          ),
                          const SizedBox(height: 8),
                          const _ExpandedPlaybackControls(),
                          const SizedBox(height: 8),
                        ],
                      ),
                    ),
                  ),

                  // 2. Fullscreen Overlays (Lyrics / Queue)
                  if (isOverlay)
                    AnimatedSwitcher(
                      duration: const Duration(milliseconds: 300),
                      switchInCurve: Curves.easeInOutCubic,
                      switchOutCurve: Curves.easeInOutCubic,
                      transitionBuilder: (child, animation) {
                        return AnimatedBuilder(
                          animation: animation,
                          builder: (context, _) {
                            final isIncoming = animation.status == AnimationStatus.completed ||
                                animation.status == AnimationStatus.forward;
                            return AbsorbPointer(
                              absorbing: !isIncoming,
                              child: FadeTransition(
                                opacity: animation,
                                child: SlideTransition(
                                  position: Tween<Offset>(
                                    begin: const Offset(0, 0.02),
                                    end: Offset.zero,
                                  ).animate(animation),
                                  child: child,
                                ),
                              ),
                            );
                          },
                        );
                      },
                      child: isQueue
                          ? Padding(
                              key: const ValueKey('mobile_queue_fullscreen_pane'),
                              padding: const EdgeInsets.symmetric(horizontal: 16),
                              child: Container(
                                margin: const EdgeInsets.only(top: 4, bottom: 4),
                                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                                child: const _QueueTab(),
                              ),
                            )
                          : Padding(
                              key: const ValueKey('mobile_lyrics_container'),
                              padding: const EdgeInsets.symmetric(horizontal: 16),
                              child: LayoutBuilder(
                                builder: (context, lyricsConstraints) {
                                  const double peekHeaderH   = 80.0;
                                  const double peekControlsH = 124.0;
                                  final double totalH = lyricsConstraints.maxHeight;
                                  final double lyricsH = isLyricsPeek
                                      ? (totalH - peekHeaderH - peekControlsH)
                                          .clamp(80.0, double.infinity)
                                      : totalH;

                                  return Column(
                                    children: [
                                      AnimatedSize(
                                        duration: const Duration(milliseconds: 650),
                                        curve: Curves.easeInOutCubic,
                                        child: isLyricsPeek
                                            ? AnimatedOpacity(
                                                duration: const Duration(milliseconds: 500),
                                                curve: Curves.easeInOutCubic,
                                                opacity: 1.0,
                                                child: Padding(
                                                  padding: const EdgeInsets.fromLTRB(8, 4, 8, 8),
                                                  child: Row(
                                                    children: [
                                                      ClipRRect(
                                                        borderRadius: BorderRadius.circular(8),
                                                        child: SizedBox(
                                                          width: 56,
                                                          height: 56,
                                                          child: hasArt
                                                              ? Image.file(
                                                                  File(coverPath),
                                                                  fit: BoxFit.cover,
                                                                  cacheWidth: 112,
                                                                )
                                                              : const ColoredBox(
                                                                  color: Color(0xFF282828),
                                                                  child: Icon(
                                                                      Icons.music_note_rounded,
                                                                      size: 24,
                                                                      color: Colors.white24),
                                                                ),
                                                        ),
                                                      ),
                                                      const SizedBox(width: 12),
                                                      Expanded(
                                                        child: Column(
                                                          crossAxisAlignment:
                                                              CrossAxisAlignment.start,
                                                          mainAxisSize: MainAxisSize.min,
                                                          children: [
                                                            Text(
                                                              track.displayTitle,
                                                              maxLines: 1,
                                                              overflow: TextOverflow.ellipsis,
                                                              style: const TextStyle(
                                                                fontFamily: 'Inter',
                                                                fontSize: 15,
                                                                fontWeight: FontWeight.bold,
                                                                color: Colors.white,
                                                              ),
                                                            ),
                                                            const SizedBox(height: 2),
                                                            Text(
                                                              track.displayArtist,
                                                              maxLines: 1,
                                                              overflow: TextOverflow.ellipsis,
                                                              style: TextStyle(
                                                                fontFamily: 'Inter',
                                                                fontSize: 12,
                                                                fontWeight: FontWeight.w400,
                                                                color: Colors.white
                                                                    .withValues(alpha: 0.6),
                                                              ),
                                                            ),
                                                          ],
                                                        ),
                                                      ),
                                                      _FavoriteHeartButton(track: track, size: 22),
                                                    ],
                                                  ),
                                                ),
                                              )
                                            : const SizedBox.shrink(),
                                      ),
                                      SizedBox(
                                        height: lyricsH,
                                        child: AnimatedContainer(
                                          duration: const Duration(milliseconds: 650),
                                          curve: Curves.easeInOutCubic,
                                          key: const ValueKey('mobile_lyrics_pane'),
                                          margin: EdgeInsets.only(
                                            top: isLyricsExpanded ? 4 : 0,
                                            bottom: 4,
                                          ),
                                          child: ClipRRect(
                                            borderRadius: BorderRadius.circular(16),
                                            child: LyricsView(
                                              track: track,
                                              transparentBackground: true,
                                              showThumbnail: isLyricsExpanded,
                                              onUserScrollStart: () {
                                                if (_lyricsPhase == _LyricsPhase.peek) {
                                                  setState(() =>
                                                      _lyricsPhase = _LyricsPhase.expanded);
                                                }
                                              },
                                            ),
                                          ),
                                        ),
                                      ),
                                      AnimatedSize(
                                        duration: const Duration(milliseconds: 650),
                                        curve: Curves.easeInOutCubic,
                                        child: isLyricsPeek
                                            ? AnimatedOpacity(
                                                duration: const Duration(milliseconds: 500),
                                                curve: Curves.easeInOutCubic,
                                                opacity: 1.0,
                                                child: const Column(
                                                  mainAxisSize: MainAxisSize.min,
                                                  children: [
                                                    _ExpandedProgressBar(),
                                                    SizedBox(height: 4),
                                                    _ExpandedPlaybackControls(),
                                                    SizedBox(height: 4),
                                                  ],
                                                ),
                                              )
                                            : const SizedBox.shrink(),
                                      ),
                                    ],
                                  );
                                },
                              ),
                            ),
                    ),
                ],
              ),
            ),

            // ── Bottom Utility Row (100% transparent, floating over ambient background) ──
            _BottomUtilityRow(
              track: track,
              isLyrics: isLyrics,
              isQueue: isQueue,
              onLyricsTap: () => _toggleMode(_MobileOverlayMode.lyrics),
              onQueueTap: () => _toggleMode(_MobileOverlayMode.queue),
            ),
          ],
        ),
      ),
    );
  }
}

// ── Bottom utility row (100% transparent floating bar) ─────────────────────────
class _BottomUtilityRow extends StatelessWidget {
  const _BottomUtilityRow({
    required this.track,
    required this.isLyrics,
    required this.isQueue,
    required this.onLyricsTap,
    required this.onQueueTap,
  });

  final Track track;
  final bool isLyrics;
  final bool isQueue;
  final VoidCallback onLyricsTap;
  final VoidCallback onQueueTap;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 8),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          // Lyrics button — hidden for video tracks (no lyrics panel)
          if (!track.isVideo)
            IconButton(
              icon: Icon(
                Icons.lyrics_rounded,
                color: isLyrics ? AppTheme.accent : Colors.white70,
                size: 26,
              ),
              onPressed: onLyricsTap,
              tooltip: 'Letras',
            )
          else
            const SizedBox(width: 48),
          _AudioHdBadge(track: track),
          IconButton(
            icon: Icon(
              Icons.queue_music_rounded,
              color: isQueue ? AppTheme.accent : Colors.white70,
              size: 26,
            ),
            onPressed: onQueueTap,
            tooltip: 'Cola de reproducción',
          ),
        ],
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// SHARED WIDGETS (used by both layouts)
// ─────────────────────────────────────────────────────────────────────────────

/// Small pill-style collapse button (used on desktop in top-right position).
class _CollapseButton extends StatelessWidget {
  const _CollapseButton({required this.alignment});
  final String alignment;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      icon: const Icon(Icons.keyboard_arrow_down_rounded,
          size: 36, color: Colors.white),
      onPressed: () => Navigator.of(context).pop(),
      tooltip: 'Minimizar',
      hoverColor: Colors.white12,
    );
  }
}

// ── Left: Artistic Core (desktop only) ───────────────────────────────────────

class _ExpandedArtisticCore extends StatelessWidget {
  const _ExpandedArtisticCore({required this.track});
  final Track track;

  @override
  Widget build(BuildContext context) {
    final coverPath = track.customMetadata.customCoverPath;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 60, vertical: 40),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Huge Cover Art or Video Canvas
          Expanded(
            child: Center(
              child: AspectRatio(
                aspectRatio: track.isVideo ? (16 / 9) : 1,
                child: track.isVideo
                    ? (AudioPlayerService.instance.videoController != null
                        ? Container(
                            decoration: BoxDecoration(
                              color: const Color(0xFF000000),
                              borderRadius: BorderRadius.circular(16.0),
                            ),
                            clipBehavior: Clip.antiAlias,
                            child: VideoCanvas(
                              controller:
                                  AudioPlayerService.instance.videoController!,
                              borderRadius: 16.0,
                              track: track,
                            ),
                          )
                        : const Center(
                            child: CircularProgressIndicator(
                                color: AppTheme.accent),
                          ))
                    : GestureDetector(
                        onHorizontalDragEnd: (details) {
                          if (details.primaryVelocity != null) {
                            if (details.primaryVelocity! < -200 &&
                                AudioPlayerService.instance.canSkipNext) {
                              OrpheusAudioHandler.instance.skipToNext();
                            } else if (details.primaryVelocity! > 200 &&
                                AudioPlayerService.instance.canSkipPrevious) {
                              OrpheusAudioHandler.instance.skipToPrevious();
                            }
                          }
                        },
                        child: Container(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(16),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: 0.40),
                                blurRadius: 40,
                                offset: const Offset(0, 20),
                              ),
                            ],
                          ),
                          child: TrackCoverArt(
                            coverPath: coverPath,
                            width: double.infinity,
                            height: double.infinity,
                            borderRadius: BorderRadius.circular(16),
                            cacheWidth: 800,
                            fallbackIconSize: 80,
                          ),
                        ),
                      ),
              ),
            ),
          ),
          const SizedBox(height: 40),

          // Track Info
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    MarqueeText(
                      text: track.displayTitle,
                      style: const TextStyle(
                        fontFamily: 'Inter',
                        fontSize: 32,
                        fontWeight: FontWeight.bold,
                        color: Colors.white,
                      ),
                    ),
                    const SizedBox(height: 8),
                    MarqueeText(
                      text: track.displayArtist,
                      style: TextStyle(
                        fontFamily: 'Inter',
                        fontSize: 20,
                        fontWeight: FontWeight.w500,
                        color: Colors.white.withValues(alpha: 0.70),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 16),
              _FavoriteHeartButton(track: track, size: 28),
              const SizedBox(width: 8),
              _TrackMoreMenu(track: track, iconSize: 26),
            ],
          ),
          const SizedBox(height: 32),

          // Progress Bar
          const _ExpandedProgressBar(),
          const SizedBox(height: 24),

          // Playback Controls
          const _ExpandedPlaybackControls(),
          const SizedBox(height: 24),

          // Similar Tracks
          SimilarTracksPanel(currentTrack: track),
        ],
      ),
    );
  }
}

// ── Progress bar (shared) ─────────────────────────────────────────────────────

class _ExpandedProgressBar extends StatelessWidget {
  const _ExpandedProgressBar();

  @override
  Widget build(BuildContext context) {
    if (!OrpheusAudioHandler.hasInstance) return const SizedBox.shrink();
    final handler = OrpheusAudioHandler.instance;

    return StreamBuilder<Duration>(
      stream: handler.positionStream,
      builder: (context, posSnap) {
        return StreamBuilder<Duration>(
          stream: handler.durationStream,
          builder: (context, durSnap) {
            final pos = posSnap.data ?? handler.position;
            final dur = durSnap.data ?? handler.duration;
            final maxVal = dur.inMilliseconds.toDouble();
            final curVal = (pos.inMilliseconds.toDouble()).clamp(
              0.0,
              maxVal > 0 ? maxVal : 1.0,
            );

            return Row(
              children: [
                SizedBox(
                  width: 45,
                  child: Text(
                    _fmt(pos),
                    style: TextStyle(
                      fontFamily: 'Inter',
                      fontSize: 12,
                      color: Colors.white.withValues(alpha: 0.60),
                      fontFeatures: const [ui.FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                Expanded(
                  child: SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      trackHeight: 6.0,
                      thumbShape: const RoundSliderThumbShape(
                          enabledThumbRadius: 8.0, elevation: 4),
                      overlayShape:
                          const RoundSliderOverlayShape(overlayRadius: 16.0),
                      activeTrackColor: AppTheme.accent,
                      inactiveTrackColor: Colors.white.withValues(alpha: 0.20),
                      thumbColor: Colors.white,
                    ),
                    child: Slider(
                      value: curVal,
                      min: 0,
                      max: maxVal > 0 ? maxVal : 1.0,
                      onChanged: maxVal > 0
                          ? (val) => OrpheusAudioHandler.instance
                              .seek(Duration(milliseconds: val.toInt()))
                          : null,
                    ),
                  ),
                ),
                SizedBox(
                  width: 45,
                  child: Text(
                    _fmt(dur),
                    textAlign: TextAlign.right,
                    style: TextStyle(
                      fontFamily: 'Inter',
                      fontSize: 12,
                      color: Colors.white.withValues(alpha: 0.60),
                      fontFeatures: const [ui.FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }

  String _fmt(Duration d) {
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$m:$s';
  }
}

// ── Playback controls (shared) ────────────────────────────────────────────────

class _ExpandedPlaybackControls extends StatelessWidget {
  const _ExpandedPlaybackControls();

  @override
  Widget build(BuildContext context) {
    if (!OrpheusAudioHandler.hasInstance) return const SizedBox.shrink();
    final handler = OrpheusAudioHandler.instance;

    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        // Shuffle
        StreamBuilder<bool>(
          stream: handler.shuffleStream,
          builder: (_, snap) {
            final on = snap.data ?? handler.shuffleEnabled;
            return IconButton(
              icon: Icon(Icons.shuffle_rounded,
                  color: on ? AppTheme.accent : Colors.white54, size: 26),
              onPressed: handler.toggleShuffle,
            );
          },
        ),
        const SizedBox(width: 16),
        // Previous
        StreamBuilder<Track?>(
          stream: handler.currentTrackStream,
          builder: (context, _) {
            final canPrev = handler.canSkipPrevious;
            return IconButton(
              icon: Icon(
                Icons.skip_previous_rounded,
                color: canPrev ? Colors.white : Colors.white24,
                size: 38,
              ),
              onPressed: canPrev ? handler.skipToPrevious : null,
            );
          },
        ),
        const SizedBox(width: 16),
        // Play / Pause (prominent circle)
        StreamBuilder<bool>(
          stream: handler.isPlayingStream,
          builder: (_, snap) {
            final playing = snap.data ?? handler.isPlaying;
            return GestureDetector(
              onTap: handler.togglePlayPause,
              child: Container(
                width: 64,
                height: 64,
                decoration: const BoxDecoration(
                  color: Colors.white,
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                  color: Colors.black,
                  size: 36,
                ),
              ),
            );
          },
        ),
        const SizedBox(width: 16),
        // Next — uses canSkipNextStream for accurate disabled state
        StreamBuilder<bool>(
          stream: handler.canSkipNextStream,
          initialData: handler.canSkipNext,
          builder: (_, snap) {
            final canNext = snap.data ?? handler.canSkipNext;
            return Opacity(
              opacity: canNext ? 1.0 : 0.3,
              child: IconButton(
                icon: const Icon(
                  Icons.skip_next_rounded,
                  color: Colors.white,
                  size: 38,
                ),
                onPressed: canNext ? handler.skipToNext : null,
              ),
            );
          },
        ),
        const SizedBox(width: 16),
        // Repeat
        StreamBuilder<PlayerRepeatMode>(
          stream: handler.repeatStream,
          builder: (_, snap) {
            final mode = snap.data ?? handler.repeatMode;
            final on = mode != PlayerRepeatMode.off;
            final isSingle = mode == PlayerRepeatMode.single;
            return IconButton(
              icon: Icon(
                isSingle ? Icons.repeat_one_rounded : Icons.repeat_rounded,
                color: on ? AppTheme.accent : Colors.white54,
                size: 26,
              ),
              onPressed: handler.toggleRepeat,
            );
          },
        ),
      ],
    );
  }
}

// ── Right: Utility Panel (desktop only — tabs Letras / Cola) ──────────────────

class _ExpandedUtilityPanel extends StatefulWidget {
  const _ExpandedUtilityPanel({required this.track});
  final Track track;

  @override
  State<_ExpandedUtilityPanel> createState() => _ExpandedUtilityPanelState();
}

class _ExpandedUtilityPanelState extends State<_ExpandedUtilityPanel>
    with SingleTickerProviderStateMixin {
  late TabController _tabController;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
  }

  @override
  void dispose() {
    _tabController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 80, bottom: 40, right: 40, left: 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TabBar(
            controller: _tabController,
            isScrollable: true,
            indicatorColor: AppTheme.accent,
            labelColor: Colors.white,
            unselectedLabelColor: Colors.white54,
            labelStyle: const TextStyle(
                fontFamily: 'Inter', fontSize: 18, fontWeight: FontWeight.bold),
            unselectedLabelStyle: const TextStyle(
                fontFamily: 'Inter', fontSize: 18, fontWeight: FontWeight.w500),
            dividerColor: Colors.transparent,
            tabAlignment: TabAlignment.start,
            tabs: const [Tab(text: 'Letras'), Tab(text: 'Cola')],
          ),
          const SizedBox(height: 20),
          Expanded(
            child: TabBarView(
              controller: _tabController,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(16),
                  child: LyricsView(
                    track: widget.track,
                    transparentBackground: true,
                  ),
                ),
                const _QueueTab(),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// ── Queue Tab (Dual Queue — Three Sections) ───────────────────────────────────

class _QueueTab extends StatefulWidget {
  const _QueueTab();

  @override
  State<_QueueTab> createState() => _QueueTabState();
}

class _QueueTabState extends State<_QueueTab> {
  // P5: GlobalKey for exact scroll-to-active using Scrollable.ensureVisible
  final GlobalKey _currentTrackKey = GlobalKey();

  final ScrollController _scrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    // P5: Scroll after first frame using ensureVisible for pixel-perfect positioning
    WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToCurrentTrack());
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  /// P5: Scrolls so the active track card is at the top of the visible area
  /// using [Scrollable.ensureVisible] instead of arithmetic estimation.
  void _scrollToCurrentTrack() {
    final ctx = _currentTrackKey.currentContext;
    if (ctx == null) return;
    Scrollable.ensureVisible(
      ctx,
      alignment: 0.0,
      duration: Duration.zero,
      curve: Curves.linear,
    );
  }

  Widget _buildCover(Track track, {double size = 40, bool dimmed = false}) {
    return Opacity(
      opacity: dimmed ? 0.5 : 1.0,
      child: TrackCoverArt(
        coverPath: track.customMetadata.customCoverPath,
        width: size,
        height: size,
        borderRadius: BorderRadius.circular(6),
        cacheWidth: (size * 2).toInt(),
        fallbackIconSize: 20,
      ),
    );
  }

  Widget _buildDragHandle(int index, String keyPrefix) {
    // P4: Widened horizontal padding from 8→12 px for a 44 px hit target
    return ReorderableDragStartListener(
      index: index,
      child: const Padding(
        padding: EdgeInsets.symmetric(horizontal: 12),
        child: Icon(Icons.drag_handle_rounded, color: Colors.white38, size: 20),
      ),
    );
  }

  Widget _buildTrackTile({
    required Track track,
    required bool isCurrentTrack,
    required VoidCallback onTap,
    required Widget trailing,
    VoidCallback? onLongPress,
    bool dimmed = false,
  }) {
    // P4: contentPadding h:4→h:12 for comfortable lateral spacing
    // P4: subtitle fontSize 11→12 (Material 3 minimum)
    return SizedBox(
      height: 60.0,
      child: ListTile(
        dense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 0),
        onTap: onTap,
        onLongPress: onLongPress,
        leading: _buildCover(track, dimmed: dimmed),
        title: Text(
          track.displayTitle,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: isCurrentTrack ? AppTheme.accent : Colors.white,
            fontSize: isCurrentTrack ? 14 : 13,
            fontWeight: isCurrentTrack ? FontWeight.bold : FontWeight.w500,
          ),
        ),
        subtitle: Text(
          track.displayArtist,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: dimmed
                ? Colors.white.withValues(alpha: 0.3)
                : Colors.white.withValues(alpha: 0.5),
            fontSize: 12,
          ),
        ),
        trailing: trailing,
      ),
    );
  }

  Widget _sectionHeader(String label, {Widget? action}) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 8, 4, 6),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            label,
            style: const TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.bold,
              color: AppTheme.textHint,
              letterSpacing: 1.2,
            ),
          ),
          // ignore: use_null_aware_elements
          if (action != null) action,
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!OrpheusAudioHandler.hasInstance) return const SizedBox.shrink();
    final handler = OrpheusAudioHandler.instance;

    return StreamBuilder<List<Track>>(
      stream: handler.queueTracksStream,
      initialData: handler.queueTracks,
      builder: (context, qSnap) {
        final currentTrack = handler.currentTrack;
        final userQueue = handler.userQueue;
        final contextQueue = handler.contextQueue;

        if (currentTrack == null && userQueue.isEmpty && contextQueue.isEmpty) {
          return const Center(
            child: Text('La cola está vacía',
                style: TextStyle(color: Colors.white54, fontSize: 15)),
          );
        }

        return StreamBuilder<List<Track>>(
          stream: handler.pastContextStream,
          initialData: handler.pastContext,
          builder: (context, pastSnap) {
            final pastContext = pastSnap.data ?? handler.pastContext;

            return CustomScrollView(
              controller: _scrollController,
              physics: const BouncingScrollPhysics(),
              slivers: [
                // ── 0. CONTEXTO ANTERIOR — pivot Tidal ────────────────────────
                if (pastContext.isNotEmpty) ...[
                  SliverToBoxAdapter(
                    child: StreamBuilder<String>(
                      stream: handler.contextNameStream,
                      initialData: handler.contextName,
                      builder: (_, nameSnap) {
                        final name = nameSnap.data ?? 'Biblioteca';
                        return _sectionHeader(name.toUpperCase());
                      },
                    ),
                  ),
                  // P6: Single-layer attenuation — outer Opacity(0.55) removed.
                  // _buildTrackTile(dimmed:true) already applies cover Opacity(0.5)
                  // and subtitle alpha:0.3, giving a clean ~50% visual dimming.
                  SliverList(
                    delegate: SliverChildBuilderDelegate(
                      (context, index) {
                        final track = pastContext[index];
                        return _buildTrackTile(
                          track: track,
                          isCurrentTrack: false,
                          dimmed: true,
                          onTap: () => handler.playContextPastItem(index),
                          onLongPress: () =>
                              TrackOptionsSheet.show(context, track: track),
                          trailing: const SizedBox.shrink(),
                        );
                      },
                      childCount: pastContext.length,
                    ),
                  ),
                  const SliverToBoxAdapter(
                    child: Padding(
                      padding: EdgeInsets.symmetric(vertical: 6),
                      child: Divider(color: AppTheme.divider, height: 1),
                    ),
                  ),
                ],

                // ── 1. REPRODUCIENDO ACTUALMENTE ──────────────────────────────
                if (currentTrack != null) ...[
                  SliverToBoxAdapter(
                    child: _sectionHeader('REPRODUCIENDO ACTUALMENTE'),
                  ),
                  // P3 + P5: Accent-bordered card with GlobalKey for Scrollable.ensureVisible
                  SliverToBoxAdapter(
                    child: Container(
                      key: _currentTrackKey,
                      margin: const EdgeInsets.symmetric(
                          horizontal: 4, vertical: 2),
                      decoration: BoxDecoration(
                        color: AppTheme.accent.withValues(alpha: 0.10),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: AppTheme.accent.withValues(alpha: 0.28),
                          width: 1,
                        ),
                      ),
                      child: SizedBox(
                        height: 64,
                        child: ListTile(
                          dense: true,
                          contentPadding: const EdgeInsets.symmetric(
                              horizontal: 12, vertical: 0),
                          onLongPress: () =>
                              TrackOptionsSheet.show(context, track: currentTrack),
                          leading: _buildCover(currentTrack),
                          title: Text(
                            currentTrack.displayTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: AppTheme.accent,
                              fontSize: 14,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          subtitle: Text(
                            currentTrack.displayArtist,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                color: AppTheme.textSecondary, fontSize: 12),
                          ),
                          trailing: StreamBuilder<bool>(
                            stream: handler.isPlayingStream,
                            initialData: handler.isPlaying,
                            builder: (_, snap) => AnimatedEqualizer(
                              isPlaying: snap.data ?? false,
                              barCount: 3,
                              barWidth: 2.8,
                              maxHeight: 16.0,
                              minHeight: 4.0,
                              spacing: 2.5,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SliverToBoxAdapter(
                    child: Padding(
                      padding: EdgeInsets.symmetric(vertical: 6),
                      child: Divider(color: AppTheme.divider, height: 1),
                    ),
                  ),
                ],

            // ── 2. TU COLA DE REPRODUCCIÓN (userQueue - solo si no está vacía) ──
            if (userQueue.isNotEmpty) ...[
              SliverToBoxAdapter(
                child: _sectionHeader(
                  'TU COLA DE REPRODUCCIÓN',
                  // P4: "Limpiar" now has a proper 72×36 minimum hit target
                  action: TextButton.icon(
                    onPressed: handler.clearUserQueue,
                    icon: const Icon(Icons.playlist_remove_rounded,
                        size: 15, color: Colors.white60),
                    label: const Text('Limpiar',
                        style: TextStyle(
                            color: Colors.white60,
                            fontSize: 11,
                            fontFamily: 'Inter')),
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 6),
                      minimumSize: const Size(72, 36),
                    ),
                  ),
                ),
              ),
              // P2: Dismissible swipe-to-delete on every userQueue item
              SliverReorderableList(
                itemCount: userQueue.length,
                onReorder: handler.reorderUserQueue,
                itemBuilder: (context, index) {
                  final track = userQueue[index];
                  return Material(
                    key: ValueKey('user_${track.trackId}_$index'),
                    color: Colors.transparent,
                    child: Dismissible(
                      key: ValueKey('dismiss_user_${track.trackId}_$index'),
                      direction: DismissDirection.endToStart,
                      onDismissed: (_) => handler.removeFromUserQueue(index),
                      background: Container(
                        alignment: Alignment.centerRight,
                        padding: const EdgeInsets.only(right: 20),
                        decoration: BoxDecoration(
                          color: Colors.redAccent.withValues(alpha: 0.80),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: const Icon(
                          Icons.delete_sweep_rounded,
                          color: Colors.white,
                          size: 22,
                        ),
                      ),
                      child: _buildTrackTile(
                        track: track,
                        isCurrentTrack: false,
                        onTap: () => handler.playUserQueueItem(index),
                        onLongPress: () =>
                            TrackOptionsSheet.show(context, track: track),
                        trailing: _buildDragHandle(index, 'user'),
                      ),
                    ),
                  );
                },
              ),
              const SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.symmetric(vertical: 6),
                  child: Divider(color: AppTheme.divider, height: 1),
                ),
              ),
            ],

            // ── 3. A CONTINUACIÓN: [Origen] (contextQueue) ────────────────
            SliverToBoxAdapter(
              child: StreamBuilder<String>(
                stream: handler.contextNameStream,
                initialData: handler.contextName,
                builder: (context, nameSnap) {
                  final name = nameSnap.data ?? 'Biblioteca';
                  return _sectionHeader('A CONTINUACIÓN: ${name.toUpperCase()}');
                },
              ),
            ),

            if (contextQueue.isEmpty)
              const SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.symmetric(vertical: 24),
                  child: Center(
                    child: Text('No hay canciones a continuación',
                        style: TextStyle(color: Colors.white38, fontSize: 13)),
                  ),
                ),
              )
            else
              SliverReorderableList(
                itemCount: contextQueue.length,
                onReorder: handler.reorderContextQueue,
                itemBuilder: (context, index) {
                  final track = contextQueue[index];
                  return Material(
                    key: ValueKey('ctx_${track.trackId}_$index'),
                    color: Colors.transparent,
                    child: Dismissible(
                      key: ValueKey('dismiss_ctx_${track.trackId}_$index'),
                      direction: DismissDirection.endToStart,
                      onDismissed: (_) =>
                          handler.removeFromContextQueue(index),
                      background: Container(
                        alignment: Alignment.centerRight,
                        padding: const EdgeInsets.only(right: 20),
                        decoration: BoxDecoration(
                          color: Colors.redAccent.withValues(alpha: 0.80),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: const Icon(
                          Icons.delete_sweep_rounded,
                          color: Colors.white,
                          size: 22,
                        ),
                      ),
                      child: _buildTrackTile(
                        track: track,
                        isCurrentTrack: false,
                        onTap: () => handler.playContextQueueItem(index),
                        onLongPress: () =>
                            TrackOptionsSheet.show(context, track: track),
                        trailing: _buildDragHandle(index, 'ctx'),
                      ),
                    ),
                  );
                },
              ),

            const SliverToBoxAdapter(child: SizedBox(height: 32)),
          ],
        );
          },  // end pastContextStream builder
        );    // end pastContextStream StreamBuilder
      },
    );
  }
}

class _FavoriteHeartButton extends StatefulWidget {
  const _FavoriteHeartButton({required this.track, this.size = 26});

  final Track track;
  final double size;

  @override
  State<_FavoriteHeartButton> createState() => _FavoriteHeartButtonState();
}

class _FavoriteHeartButtonState extends State<_FavoriteHeartButton>
    with SingleTickerProviderStateMixin {
  late AnimationController _animController;
  late Animation<double> _scaleAnimation;

  @override
  void initState() {
    super.initState();
    _animController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
    );
    _scaleAnimation = TweenSequence<double>([
      TweenSequenceItem(
        tween: Tween<double>(begin: 1.0, end: 1.32).chain(CurveTween(curve: Curves.easeOutBack)),
        weight: 45,
      ),
      TweenSequenceItem(
        tween: Tween<double>(begin: 1.32, end: 1.0).chain(CurveTween(curve: Curves.easeInOut)),
        weight: 55,
      ),
    ]).animate(_animController);
  }

  @override
  void didUpdateWidget(_FavoriteHeartButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.track.trackId != oldWidget.track.trackId) {
      _animController.value = 0.0;
    }
  }

  @override
  void dispose() {
    _animController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<Set<String>>(
      valueListenable: LocalDatabase.instance.likedTrackIdsNotifier,
      builder: (context, likedIds, _) {
        final isLiked = likedIds.contains(widget.track.trackId);

        return ScaleTransition(
          scale: _scaleAnimation,
          child: IconButton(
            padding: EdgeInsets.zero,
            constraints: BoxConstraints.tightFor(
              width: widget.size + 14,
              height: widget.size + 14,
            ),
            icon: Icon(
              isLiked ? Icons.favorite : Icons.favorite_border,
              size: widget.size,
              color: isLiked ? Colors.redAccent : Colors.white70,
            ),
            onPressed: () {
              _animController.forward(from: 0.0);
              LocalDatabase.instance.toggleLikeOptimistic(widget.track.trackId);
            },
          ),
        );
      },
    );
  }
}

class _TrackMoreMenu extends StatelessWidget {
  const _TrackMoreMenu({required this.track, this.iconSize = 22});

  final Track track;
  final double iconSize;

  @override
  Widget build(BuildContext context) {
    return PopupMenuButton<String>(
      icon: Icon(
        Icons.more_vert_rounded,
        size: iconSize,
        color: Colors.white70,
      ),
      color: AppTheme.bgSurface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: const BorderSide(color: AppTheme.divider),
      ),
      onSelected: (value) {
        if (value == 'play_next') {
          OrpheusAudioHandler.instance.playNext(track);
          AppToast.showText(context, 'Se reproducirá a continuación');
        } else if (value == 'add_to_queue') {
          OrpheusAudioHandler.instance.addToQueue(track);
          AppToast.showText(context, 'Añadida a la cola');
        } else if (value == 'start_radio') {
          RadioLaunchSheet.show(context, track);
        } else if (value == 'add_to_playlist') {
          AddToPlaylistSheet.show(context, tracks: [track]);
        }
      },
      itemBuilder: (context) => const [
        PopupMenuItem(
          value: 'play_next',
          child: Row(
            children: [
              Icon(Icons.playlist_play_rounded, size: 18, color: AppTheme.textSecondary),
              SizedBox(width: 12),
              Text('Reproducir siguiente', style: TextStyle(color: AppTheme.textPrimary, fontSize: 13)),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'add_to_queue',
          child: Row(
            children: [
              Icon(Icons.queue_music_rounded, size: 18, color: AppTheme.textSecondary),
              SizedBox(width: 12),
              Text('Añadir a la cola', style: TextStyle(color: AppTheme.textPrimary, fontSize: 13)),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'start_radio',
          child: Row(
            children: [
              Icon(Icons.radio_rounded, size: 18, color: AppTheme.accent),
              SizedBox(width: 12),
              Text('Iniciar Radio', style: TextStyle(color: AppTheme.textPrimary, fontSize: 13)),
            ],
          ),
        ),
        PopupMenuDivider(),
        PopupMenuItem(
          value: 'add_to_playlist',
          child: Row(
            children: [
              Icon(Icons.playlist_add_rounded, size: 18, color: AppTheme.accent),
              SizedBox(width: 12),
              Text('Añadir a playlist', style: TextStyle(color: AppTheme.textPrimary, fontSize: 13)),
            ],
          ),
        ),
      ],
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// AUDIO HD / Quality Badge (interactive)
// ─────────────────────────────────────────────────────────────────────────────

/// Tappable quality badge (e.g. "AUDIO HD" / "HI-FI" / "HQ") that opens a
/// bottom sheet with a breakdown of the track's audio format and quality tier.
class _AudioHdBadge extends StatelessWidget {
  const _AudioHdBadge({required this.track});
  final Track track;

  /// Returns (badgeLabel, accentColor) based on audioQuality field.
  (String, Color) get _badgeInfo {
    switch (track.audioQuality.toUpperCase()) {
      case 'HI-FI':
      case 'HIFI':
        return ('HI-FI', const Color(0xFF00D4FF));
      case 'HQ':
        return ('AUDIO HD', const Color(0xFF7C6AF7));
      case 'VIDEO':
        return ('VIDEO', const Color(0xFFF7A26A));
      case 'STREAM':
        return ('STREAM', Colors.white38);
      default:
        return ('AUDIO HD', const Color(0xFF7C6AF7));
    }
  }

  String get _formatLabel {
    switch (track.fileType) {
      case FileType.flac:
        return 'FLAC';
      case FileType.mp3:
        return 'MP3';
      case FileType.wav:
        return 'WAV';
      case FileType.m4a:
        return 'M4A / AAC';
      case FileType.mp4:
        return 'MP4';
      default:
        return track.fileType.name.toUpperCase();
    }
  }

  String get _qualityDescription {
    switch (track.audioQuality.toUpperCase()) {
      case 'HI-FI':
      case 'HIFI':
        return 'Calidad sin pérdidas (Lossless). Fidelidad máxima con compresión '
            'sin pérdida de datos — ideal para audiófilos y equipos de alta gama.';
      case 'HQ':
        return 'Alta calidad (HD). Compresión con alta tasa de bits, '
            'adecuada para la gran mayoría de sistemas de escucha.';
      case 'VIDEO':
        return 'Pista de audio extraída de vídeo. La calidad depende del '
            'bitrate del contenedor de vídeo original.';
      case 'STREAM':
        return 'Calidad estándar de streaming. Optimizada para ancho de banda '
            'reducido; puede presentar ligeras pérdidas perceptibles.';
      default:
        return 'Formato de audio local importado desde tu biblioteca.';
    }
  }

  void _showInfoSheet(BuildContext context) {
    final (label, accent) = _badgeInfo;
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (_) {
        return Container(
          margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
          padding: const EdgeInsets.fromLTRB(24, 28, 24, 32),
          decoration: BoxDecoration(
            color: const Color(0xFF1A1A2E),
            borderRadius: BorderRadius.circular(24),
            border: Border.all(color: Colors.white10),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Handle pill
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 24),
                  decoration: BoxDecoration(
                    color: Colors.white24,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),

              // Badge + Title row
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      border: Border.all(color: accent.withValues(alpha: 0.7), width: 1.2),
                      borderRadius: BorderRadius.circular(6),
                      color: accent.withValues(alpha: 0.08),
                    ),
                    child: Text(
                      label,
                      style: TextStyle(
                        fontFamily: 'Inter',
                        fontSize: 10,
                        fontWeight: FontWeight.bold,
                        letterSpacing: 1.4,
                        color: accent,
                      ),
                    ),
                  ),
                  const SizedBox(width: 14),
                  const Text(
                    'Información de Audio',
                    style: TextStyle(
                      fontFamily: 'Inter',
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                      color: Colors.white,
                    ),
                  ),
                ],
              ),

              const SizedBox(height: 20),
              const Divider(color: Colors.white10),
              const SizedBox(height: 16),

              // Format row
              _InfoRow(
                icon: Icons.audiotrack_rounded,
                label: 'Formato',
                value: _formatLabel,
                accent: accent,
              ),
              const SizedBox(height: 12),
              _InfoRow(
                icon: Icons.high_quality_rounded,
                label: 'Calidad',
                value: track.audioQuality,
                accent: accent,
              ),

              const SizedBox(height: 20),
              const Divider(color: Colors.white10),
              const SizedBox(height: 14),

              // Description
              Text(
                _qualityDescription,
                style: const TextStyle(
                  fontFamily: 'Inter',
                  fontSize: 13,
                  color: Colors.white60,
                  height: 1.6,
                ),
              ),

              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final (label, accent) = _badgeInfo;
    return GestureDetector(
      onTap: () => _showInfoSheet(context),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          border: Border.all(color: accent.withValues(alpha: 0.5), width: 1),
          borderRadius: BorderRadius.circular(4),
          color: accent.withValues(alpha: 0.06),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontFamily: 'Inter',
            fontSize: 9,
            fontWeight: FontWeight.bold,
            letterSpacing: 1.2,
            color: accent.withValues(alpha: 0.85),
          ),
        ),
      ),
    );
  }
}

/// Simple two-column info row for the audio quality sheet.
class _InfoRow extends StatelessWidget {
  const _InfoRow({
    required this.icon,
    required this.label,
    required this.value,
    required this.accent,
  });
  final IconData icon;
  final String label;
  final String value;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Icon(icon, size: 16, color: accent.withValues(alpha: 0.7)),
        const SizedBox(width: 10),
        Text(
          '$label:',
          style: const TextStyle(
            fontFamily: 'Inter',
            fontSize: 13,
            color: Colors.white54,
          ),
        ),
        const SizedBox(width: 8),
        Text(
          value,
          style: const TextStyle(
            fontFamily: 'Inter',
            fontSize: 13,
            fontWeight: FontWeight.w600,
            color: Colors.white,
          ),
        ),
      ],
    );
  }
}
