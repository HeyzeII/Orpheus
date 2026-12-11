import 'dart:io';
import 'dart:async';
import 'dart:ui' as ui;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/models/track.dart';
import '../../core/network/local_sync_server.dart';
import '../../core/network/orpheus_beacon_service.dart';
import '../../core/network/remote_control_coordinator.dart';
import '../../core/network/remote_control_models.dart';
import '../../core/network/remote_host_controller.dart';
import '../../core/services/app_navigation_coordinator.dart';
import '../../core/services/audio_handler.dart';
import '../../core/services/audio_player_service.dart';
import '../../core/services/audio_scanner.dart';
import '../../core/services/permission_service.dart';
import '../../core/utils/platform_capabilities.dart';
import '../theme/app_theme.dart';
import '../views/expanded_player_view.dart';
import '../views/explore_view.dart';
import '../views/home_view.dart';
import '../views/library_view.dart';
import '../views/lyrics_view.dart';
import '../views/nexus_view.dart';
import '../views/remote_control_view.dart';
import '../views/settings_view.dart';
import '../widgets/app_toast.dart';
import '../../core/services/desktop_window_service.dart';
import '../widgets/desktop_title_bar.dart';
import '../widgets/marquee_text.dart';
import '../widgets/orb_reactor/orb_reactor_view.dart';
import '../widgets/player_bar.dart';
import '../widgets/remote_control_prompts.dart';
import '../widgets/sidebar.dart';
import '../widgets/track_cover_art.dart';


/// Root layout shell for Orpheus desktop.
///
/// Composes three fixed regions:
/// - [Sidebar] on the left (fixed 240px, drives navigation state).
/// - Dynamic main content area in the center.
/// - [PlayerBar] at the bottom (fixed 90px, full width).
class DesktopNavigationShell extends StatefulWidget {
  const DesktopNavigationShell({super.key});

  @override
  State<DesktopNavigationShell> createState() => _DesktopNavigationShellState();
}

class _DesktopNavigationShellState extends State<DesktopNavigationShell> with WidgetsBindingObserver {
  NavDestination _selected = AppNavigationCoordinator.instance.currentDestination.value;
  bool _showLyrics = AppNavigationCoordinator.instance.desktopLyricsOpen.value;
  StreamSubscription<String>? _playbackErrorSub;
  String? _shownPairingRequestId;
  bool _pairingDialogOpen = false;
  String? _shownDownloadRequestId;
  bool _downloadDialogOpen = false;

  void _toggleLyrics() => AppNavigationCoordinator.instance.toggleDesktopLyrics();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    AppNavigationCoordinator.instance.currentDestination.addListener(_onNavCoordinatorChanged);
    AppNavigationCoordinator.instance.desktopLyricsOpen.addListener(_onLyricsCoordinatorChanged);
    if (PlatformCapabilities.canActAsRemoteHost) {
      RemoteHostController.instance.pendingRequestNotifier.addListener(_onPendingPairingChanged);
    }
    LocalSyncServer.instance.downloadController.pendingRequestNotifier
        .addListener(_onPendingDownloadChanged);
    _playbackErrorSub = AudioPlayerService.instance.playbackErrorStream.listen((msg) {
      if (!mounted) return;
      AppToast.showText(
        context,
        msg,
        icon: Icons.error_outline_rounded,
      );
    });
  }

  @override
  void dispose() {
    _playbackErrorSub?.cancel();
    LocalSyncServer.instance.downloadController.pendingRequestNotifier
        .removeListener(_onPendingDownloadChanged);
    if (PlatformCapabilities.canActAsRemoteHost) {
      RemoteHostController.instance.pendingRequestNotifier.removeListener(_onPendingPairingChanged);
    }
    AppNavigationCoordinator.instance.currentDestination.removeListener(_onNavCoordinatorChanged);
    AppNavigationCoordinator.instance.desktopLyricsOpen.removeListener(_onLyricsCoordinatorChanged);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _onPendingPairingChanged() {
    if (!mounted || !PlatformCapabilities.canActAsRemoteHost) return;
    final req = RemoteHostController.instance.pendingRequestNotifier.value;
    if (req == null) {
      if (_pairingDialogOpen) {
        _pairingDialogOpen = false;
        _shownPairingRequestId = null;
        Navigator.of(context, rootNavigator: true).maybePop();
      }
      return;
    }

    if (_shownPairingRequestId == req.requestId || _pairingDialogOpen) return;
    _shownPairingRequestId = req.requestId;
    _pairingDialogOpen = true;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => RemotePairingApprovalDialog(
          request: req,
          onAccept: () {
            RemoteHostController.instance.approvePairing(req.requestId);
            if (_pairingDialogOpen) {
              _pairingDialogOpen = false;
              Navigator.of(dialogContext).pop();
            }
          },
          onReject: () {
            RemoteHostController.instance.rejectPairing(req.requestId);
            if (_pairingDialogOpen) {
              _pairingDialogOpen = false;
              Navigator.of(dialogContext).pop();
            }
          },
        ),
      ).whenComplete(() {
        _pairingDialogOpen = false;
      });
    });
  }

  void _onPendingDownloadChanged() {
    if (!mounted) return;
    final req =
        LocalSyncServer.instance.downloadController.pendingRequestNotifier.value;
    if (req == null) {
      if (_downloadDialogOpen) {
        _downloadDialogOpen = false;
        _shownDownloadRequestId = null;
        Navigator.of(context, rootNavigator: true).maybePop();
      }
      return;
    }

    if (_shownDownloadRequestId == req.requestId || _downloadDialogOpen) return;
    _shownDownloadRequestId = req.requestId;
    _downloadDialogOpen = true;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => DownloadApprovalDialog(
          request: req,
          onAccept: () {
            LocalSyncServer.instance.downloadController.approve(req.requestId);
            if (_downloadDialogOpen) {
              _downloadDialogOpen = false;
              Navigator.of(dialogContext).pop();
            }
          },
          onReject: () {
            LocalSyncServer.instance.downloadController.reject(req.requestId);
            if (_downloadDialogOpen) {
              _downloadDialogOpen = false;
              Navigator.of(dialogContext).pop();
            }
          },
        ),
      ).whenComplete(() {
        _downloadDialogOpen = false;
      });
    });
  }

  void _onNavCoordinatorChanged() {
    if (mounted) {
      setState(() {
        _selected = AppNavigationCoordinator.instance.currentDestination.value;
      });
    }
  }

  void _onLyricsCoordinatorChanged() {
    if (mounted) {
      setState(() {
        _showLyrics = AppNavigationCoordinator.instance.desktopLyricsOpen.value;
      });
    }
  }

  /// Called by Flutter when the app lifecycle changes.
  ///
  /// On [AppLifecycleState.inactive] or [AppLifecycleState.paused] we fire
  /// an immediate state snapshot so that the position is captured even if
  /// the OS suspends the process milliseconds later (e.g. Command+Q on macOS,
  /// home button on Android, or screen lock).
  ///
  /// On [AppLifecycleState.resumed] we reset the position-throttle timestamp
  /// (P2) so that the first position event is forwarded immediately to
  /// audio_service without waiting for the 800 ms gate.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused) {
      if (OrpheusAudioHandler.hasInstance) {
        OrpheusAudioHandler.instance.savePlaybackStateNow();
      }
      if (state == AppLifecycleState.paused) {
        OrpheusBeaconService.instance.pause();
        if (PlatformCapabilities.canActAsRemoteController) {
          RemoteControlCoordinator.instance.sessionManager.onAppPaused();
        }
      }
    } else if (state == AppLifecycleState.resumed) {
      // P2: Reset position throttle so the first event after resume is emitted
      // immediately, preventing stale MediaSession state in audio_service.
      if (OrpheusAudioHandler.hasInstance) {
        OrpheusAudioHandler.instance.resetPositionThrottle();
      }
      unawaited(
        OrpheusBeaconService.instance
            .resume()
            .then((_) => OrpheusBeaconService.instance.sendBeaconNow()),
      );
      if (PlatformCapabilities.canActAsRemoteController &&
          RemoteControlCoordinator.instance.state !=
              RemoteSessionState.disconnected) {
        unawaited(
          RemoteControlCoordinator.instance.sessionManager.onAppResumed(),
        );
        if (mounted) {
          setState(() {});
        }
        WidgetsBinding.instance.scheduleFrame();
      }
    } else if (state == AppLifecycleState.detached) {
      if (PlatformCapabilities.canActAsRemoteHost) {
        RemoteHostController.instance.disconnectSession();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () {
          // 0. Close mini-player focus overlay if active
          if (DesktopWindowService.instance.isMiniPlayerActive) {
            DesktopWindowService.instance.exitMiniPlayer();
            return;
          }
          // 1. Close any open modal dialog or expanded player route
          final rootNav = Navigator.of(context, rootNavigator: true);
          if (rootNav.canPop()) {
            rootNav.maybePop();
            return;
          }
          // 2. Collapse desktop lyrics panel if open
          if (_showLyrics) {
            AppNavigationCoordinator.instance.setDesktopLyrics(false);
            return;
          }
          // 3. Return to Home tab if on another destination
          if (_selected != NavDestination.home) {
            AppNavigationCoordinator.instance.navigateTo(NavDestination.home);
            return;
          }
        },
      },
      child: Focus(
        autofocus: true,
        child: Scaffold(
          backgroundColor: AppTheme.bgDeep,
          body: Column(
            children: [
              if (Platform.isLinux || Platform.isMacOS || Platform.isWindows)
                const DesktopTitleBar(),
              // ── Top row: Sidebar + Main content ──────────────────────────────
              Expanded(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // Sidebar (hidden behind lyrics panel but always built)
                    ValueListenableBuilder<bool>(
                      valueListenable: AudioScannerService.isScanningNotifier,
                      builder: (context, isScanning, child) {
                        return AbsorbPointer(
                          absorbing: isScanning,
                          child: AnimatedOpacity(
                            duration: const Duration(milliseconds: 250),
                            opacity: isScanning ? 0.45 : 1.0,
                            child: child,
                          ),
                        );
                      },
                      child: Sidebar(
                        selected: _selected,
                        onSelect: (dest) {
                          AppNavigationCoordinator.instance.navigateTo(dest);
                        },
                      ),
                    ),
                    // Thin divider between sidebar and content
                    Container(width: 1, color: AppTheme.divider),
                    // Main content + Lyrics overlay
                    Expanded(
                      child: Stack(
                        children: [
                          _ContentArea(destination: _selected),
                          // Lyrics slide-up panel
                          AnimatedSlide(
                            duration: const Duration(milliseconds: 350),
                            curve: Curves.easeInOutCubic,
                            offset: _showLyrics
                                ? Offset.zero
                                : const Offset(0, 1),
                            child: AnimatedOpacity(
                              duration: const Duration(milliseconds: 300),
                              opacity: _showLyrics ? 1.0 : 0.0,
                              child: StreamBuilder<Track?>(
                                stream: OrpheusAudioHandler.hasInstance
                                    ? OrpheusAudioHandler.instance.currentTrackStream
                                    : const Stream.empty(),
                                initialData: OrpheusAudioHandler.hasInstance
                                    ? OrpheusAudioHandler.instance.currentTrack
                                    : null,
                                builder: (context, snap) {
                                  final track = snap.data;
                                  if (track == null) {
                                    return const _NoTrackLyricsPlaceholder();
                                  }
                                  return LyricsView(track: track);
                                },
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              // ── Bottom: Player bar ────────────────────────────────────────────
              ValueListenableBuilder<bool>(
                valueListenable: AudioScannerService.isScanningNotifier,
                builder: (context, isScanning, child) {
                  return AbsorbPointer(
                    absorbing: isScanning,
                    child: child,
                  );
                },
                child: PlayerBar(
                  lyricsActive: _showLyrics,
                  onToggleLyrics: _toggleLyrics,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Switches the center pane based on active [NavDestination].
///
/// Uses an [IndexedStack] so each view retains its scroll position when
/// the user navigates away and back.
class _ContentArea extends StatelessWidget {
  const _ContentArea({required this.destination});

  final NavDestination destination;

  @override
  Widget build(BuildContext context) {
    return IndexedStack(
      index: destination.index,
      children: const [
        HomeView(),
        ExploreView(),
        LibraryView(),
        NexusView(),
        SettingsView(),
      ],
    );
  }
}

/// Shown inside the lyrics panel when no track is loaded.
class _NoTrackLyricsPlaceholder extends StatelessWidget {
  const _NoTrackLyricsPlaceholder();

  @override
  Widget build(BuildContext context) {
    return Container(
      color: AppTheme.bgDeep,
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(
              Icons.lyrics_outlined,
              size: 48,
              color: AppTheme.textHint,
            ),
            const SizedBox(height: 16),
            Text(
              'Play a track to see lyrics',
              style: Theme.of(context)
                  .textTheme
                  .titleMedium
                  ?.copyWith(color: AppTheme.textSecondary),
            ),
          ],
        ),
      ),
    );
  }
}

/// Adaptive master selector breakpoint widget.
class MainLayout extends StatelessWidget {
  const MainLayout({super.key});

  @override
  Widget build(BuildContext context) {
    final isMobile = MediaQuery.sizeOf(context).width < 600;
    if (isMobile) {
      return const MobileNavigationShell();
    }

    return ValueListenableBuilder<bool>(
      valueListenable: DesktopWindowService.instance.isMiniPlayerNotifier,
      builder: (context, isMini, _) {
        if (isMini) {
          return const OrbReactorView();
        }
        return const DesktopNavigationShell();
      },
    );
  }
}

/// Navigation shell layout for mobile (Android).
///
/// Key design decisions:
/// - No [Scaffold.bottomNavigationBar]: navigation + mini-player are merged into
///   a single frosted-glass floating panel positioned at the bottom of a [Stack].
/// - [PopScope] intercepts the Android back button when the [ExpandedPlayerView]
///   is open; pressing back minimises the player instead of closing the app.
class MobileNavigationShell extends StatefulWidget {
  const MobileNavigationShell({super.key});

  @override
  State<MobileNavigationShell> createState() => _MobileNavigationShellState();
}

class _MobileNavigationShellState extends State<MobileNavigationShell>
    with WidgetsBindingObserver {
  int _currentIndex = AppNavigationCoordinator.instance.currentDestination.value.index;
  final List<int> _navigationHistory = [];
  bool _expandedPlayerOpen = false;
  StreamSubscription<bool>? _notificationSub;
  StreamSubscription<String>? _playbackErrorSub;
  StreamSubscription<List<DiscoveredNode>>? _beaconNodesSub;
  bool _holdsMobileListeningLease = false;
  final Set<String> _dismissedRemoteHostIds = {};
  DiscoveredNode? _detectedPlayingHost;
  String? _shownMobileDownloadRequestId;
  bool _mobileDownloadDialogOpen = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    AppNavigationCoordinator.instance.currentDestination.addListener(_onMobileNavChanged);
    if (PlatformCapabilities.canActAsRemoteController) {
      _initMobileRemoteDetection();
    }
    LocalSyncServer.instance.downloadController.pendingRequestNotifier
        .addListener(_onMobilePendingDownloadChanged);
    _playbackErrorSub = AudioPlayerService.instance.playbackErrorStream.listen((msg) {
      if (!mounted) return;
      AppToast.showText(
        context,
        msg,
        icon: Icons.error_outline_rounded,
      );
    });
    _notificationSub = AudioService.notificationClicked.listen((clicked) {
      if (clicked && !_expandedPlayerOpen && mounted) {
        _openExpandedPlayer();
      }
    });

    // Request runtime notification permission on Android 13+ (API 33+).
    // The onGranted callback fires only when the user taps "Allow" — at that
    // moment we force the AudioHandler to re-emit playbackState so audio_service
    // re-posts the media notification now that Android will accept it.
    PermissionService.requestNotificationPermission(
      onGranted: () {
        if (OrpheusAudioHandler.hasInstance && OrpheusAudioHandler.instance.isPlaying) {
          OrpheusAudioHandler.instance.play();
        }
      },
    );
  }

  @override
  void dispose() {
    _playbackErrorSub?.cancel();
    _beaconNodesSub?.cancel();
    LocalSyncServer.instance.downloadController.pendingRequestNotifier
        .removeListener(_onMobilePendingDownloadChanged);
    if (_holdsMobileListeningLease) {
      _holdsMobileListeningLease = false;
      OrpheusBeaconService.instance.releaseListening();
    }
    if (PlatformCapabilities.canActAsRemoteController) {
      RemoteControlCoordinator.instance.sessionManager.stateNotifier
          .removeListener(_onRemoteStateChanged);
    }
    AppNavigationCoordinator.instance.currentDestination.removeListener(_onMobileNavChanged);
    _notificationSub?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _initMobileRemoteDetection() {
    RemoteControlCoordinator.instance.sessionManager.stateNotifier
        .addListener(_onRemoteStateChanged);
    _beaconNodesSub = OrpheusBeaconService.instance.onNodesChanged.listen((nodes) {
      _refreshDetectedPlayingHost(nodes);
    });
    _refreshDetectedPlayingHost(OrpheusBeaconService.instance.activeNodes);

    if (!Platform.environment.containsKey('FLUTTER_TEST')) {
      _holdsMobileListeningLease = true;
      unawaited(OrpheusBeaconService.instance.acquireListening());
    }
  }

  void _onRemoteStateChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  void _onMobilePendingDownloadChanged() {
    if (!mounted) return;
    final req =
        LocalSyncServer.instance.downloadController.pendingRequestNotifier.value;
    if (req == null) {
      if (_mobileDownloadDialogOpen) {
        _mobileDownloadDialogOpen = false;
        _shownMobileDownloadRequestId = null;
        Navigator.of(context, rootNavigator: true).maybePop();
      }
      return;
    }

    if (_shownMobileDownloadRequestId == req.requestId ||
        _mobileDownloadDialogOpen) {
      return;
    }
    _shownMobileDownloadRequestId = req.requestId;
    _mobileDownloadDialogOpen = true;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => DownloadApprovalDialog(
          request: req,
          onAccept: () {
            LocalSyncServer.instance.downloadController.approve(req.requestId);
            if (_mobileDownloadDialogOpen) {
              _mobileDownloadDialogOpen = false;
              Navigator.of(dialogContext).pop();
            }
          },
          onReject: () {
            LocalSyncServer.instance.downloadController.reject(req.requestId);
            if (_mobileDownloadDialogOpen) {
              _mobileDownloadDialogOpen = false;
              Navigator.of(dialogContext).pop();
            }
          },
        ),
      ).whenComplete(() {
        _mobileDownloadDialogOpen = false;
      });
    });
  }

  void _refreshDetectedPlayingHost(List<DiscoveredNode> nodes) {
    DiscoveredNode? match;
    for (final node in nodes) {
      if (PlatformCapabilities.isEligibleRemoteHostPlatform(node.platform) &&
          node.canBeControlled &&
          node.isPlaying &&
          !_dismissedRemoteHostIds.contains(node.deviceId)) {
        match = node;
        break;
      }
    }
    if (mounted && match?.deviceId != _detectedPlayingHost?.deviceId) {
      setState(() => _detectedPlayingHost = match);
    }
  }

  void _onMobileNavChanged() {
    final newIndex = AppNavigationCoordinator.instance.currentDestination.value.index;
    if (mounted && _currentIndex != newIndex) {
      _navigationHistory.add(_currentIndex);
      if (_navigationHistory.length > 10) {
        _navigationHistory.removeAt(0);
      }
      setState(() => _currentIndex = newIndex);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused) {
      if (OrpheusAudioHandler.hasInstance) {
        OrpheusAudioHandler.instance.savePlaybackStateNow();
      }
      if (state == AppLifecycleState.paused) {
        OrpheusBeaconService.instance.pause();
        if (PlatformCapabilities.canActAsRemoteController) {
          RemoteControlCoordinator.instance.sessionManager.onAppPaused();
        }
      }
    } else if (state == AppLifecycleState.resumed) {
      // P2: Reset position throttle so the first event after resume is emitted
      // immediately, preventing stale MediaSession state in audio_service.
      if (OrpheusAudioHandler.hasInstance) {
        OrpheusAudioHandler.instance.resetPositionThrottle();
      }
      unawaited(
        OrpheusBeaconService.instance
            .resume()
            .then((_) => OrpheusBeaconService.instance.sendBeaconNow()),
      );
      if (PlatformCapabilities.canActAsRemoteController &&
          RemoteControlCoordinator.instance.state !=
              RemoteSessionState.disconnected) {
        unawaited(
          RemoteControlCoordinator.instance.sessionManager.onAppResumed(),
        );
        if (mounted) {
          setState(() {});
        }
        WidgetsBinding.instance.scheduleFrame();
      }
    } else if (state == AppLifecycleState.detached) {
      if (PlatformCapabilities.canActAsRemoteController) {
        unawaited(RemoteControlCoordinator.instance.disconnect());
      }
    }
  }

  // ── Expanded player ───────────────────────────────────────────────────────

  Future<void> _openExpandedPlayer() async {
    setState(() => _expandedPlayerOpen = true);
    try {
      await showGeneralDialog(
        context: context,
        barrierDismissible: true,
        barrierLabel: 'Dismiss',
        barrierColor: Colors.black.withAlpha(128),
        transitionDuration: const Duration(milliseconds: 220),
        pageBuilder: (ctx, _, __) => const ExpandedPlayerView(),
        transitionBuilder: (ctx, animation, _, child) {
          return SlideTransition(
            position: Tween<Offset>(
              begin: const Offset(0, 1),
              end: Offset.zero,
            ).animate(CurvedAnimation(
              parent: animation,
              curve: Curves.fastOutSlowIn,
            )),
            child: child,
          );
        },
      );
    } finally {
      if (mounted && _expandedPlayerOpen) {
        setState(() => _expandedPlayerOpen = false);
      } else {
        _expandedPlayerOpen = false;
      }
    }
  }

  // ── Build ─────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    const overlayStyle = SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.light,
      statusBarBrightness: Brightness.dark,
      systemNavigationBarColor: Colors.transparent,
      systemNavigationBarIconBrightness: Brightness.light,
      systemNavigationBarDividerColor: Colors.transparent,
      systemNavigationBarContrastEnforced: false,
    );

    // Height of the unified bottom panel (mini-player tile + nav bar row)
    const double miniH = 64;   // mini-player area
    const double navH  = 60;   // nav icons area
    const double panelH = miniH + navH;

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: overlayStyle,
      child: PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (didPop) return;

          // 0. Intercept if scanning
          if (AudioScannerService.isScanning) {
            AppToast.showText(
              context,
              'Escaneo de biblioteca en curso. Por favor espera a que finalice.',
              icon: Icons.sync_rounded,
            );
            return;
          }

          // 1. Close expanded player dialog if open
          if (_expandedPlayerOpen) {
            _expandedPlayerOpen = false;
            final nav = Navigator.of(context);
            if (nav.canPop()) {
              nav.pop();
            }
            return;
          }

          // 3. Pop tab history if we have previous tab visits
          if (_navigationHistory.isNotEmpty) {
            setState(() {
              _currentIndex = _navigationHistory.removeLast();
            });
            return;
          }

          // 4. At root level: send app to background by invoking our custom MethodChannel
          // to call moveTaskToBack(true) in MainActivity. This guarantees the activity context
          // is preserved and FFI callbacks (from media_kit or other plugins) don't crash.
          if (Platform.isAndroid) {
            const MethodChannel('com.heyzell.orpheus/app_control')
                .invokeMethod('minimizeApp')
                .catchError((e) {
              debugPrint('Error invoking minimizeApp: $e');
            });
          } else {
            SystemNavigator.pop(animated: true);
          }
        },
        child: Scaffold(
          extendBody: true,
          backgroundColor: AppTheme.bgDeep,
          // ── Content scrolls freely beneath the floating glass pill ──────────
          body: Stack(
            children: [
              Positioned.fill(
                child: IndexedStack(
                  index: _currentIndex,
                  children: const [
                    HomeView(),
                    ExploreView(),
                    LibraryView(),
                    NexusView(),
                    SettingsView(),
                  ],
                ),
              ),

              // ── Mobile LAN Remote Detection / Active Session Pill ───────────
              if (PlatformCapabilities.canActAsRemoteController)
                Positioned(
                  bottom: panelH + 22 + MediaQuery.of(context).padding.bottom,
                  left: 12,
                  right: 12,
                  child: ValueListenableBuilder<RemoteSessionState>(
                    valueListenable:
                        RemoteControlCoordinator.instance.sessionManager.stateNotifier,
                    builder: (context, remoteState, _) {
                      if (remoteState == RemoteSessionState.disconnected &&
                          _detectedPlayingHost != null) {
                        final host = _detectedPlayingHost!;
                        return RemoteHostDetectionBanner(
                          node: host,
                          onDismiss: () {
                            setState(() {
                              _dismissedRemoteHostIds.add(host.deviceId);
                              _detectedPlayingHost = null;
                            });
                          },
                          onConnect: () {
                            unawaited(
                              RemoteControlCoordinator.instance
                                  .connectToHost(host)
                                  .catchError((_) {}),
                            );
                            RemoteControlView.open(context, host: host);
                          },
                        );
                      }

                      if (remoteState == RemoteSessionState.connected ||
                          remoteState == RemoteSessionState.reconnecting ||
                          remoteState == RemoteSessionState.pendingApproval) {
                        final hostName = RemoteControlCoordinator
                                .instance.activeHost?.deviceName ??
                            'Escritorio';
                        return Align(
                          alignment: Alignment.centerRight,
                          child: ActionChip(
                            avatar: Icon(
                              remoteState == RemoteSessionState.reconnecting
                                  ? Icons.sync_problem_rounded
                                  : Icons.cast_connected_rounded,
                              size: 16,
                              color: AppTheme.accent,
                            ),
                            label: Text(
                              'Controlando: $hostName',
                              style: const TextStyle(
                                fontFamily: 'Inter',
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: AppTheme.textPrimary,
                              ),
                            ),
                            backgroundColor: AppTheme.bgSurface.withValues(alpha: 0.94),
                            side: BorderSide(
                              color: AppTheme.accent.withValues(alpha: 0.45),
                            ),
                            onPressed: () => RemoteControlView.open(context),
                          ),
                        );
                      }

                      return const SizedBox.shrink();
                    },
                  ),
                ),

              // ── Unified Glassmorphic Floating Pill Panel ────────────────────
              Positioned(
                bottom: 12 + MediaQuery.of(context).padding.bottom,
                left: 12,
                right: 12,
                child: _UnifiedBottomPanel(
                  panelHeight: panelH,
                  miniPlayerHeight: miniH,
                  navBarHeight: navH,
                  currentIndex: _currentIndex,
                  onNavTap: (i) {
                    if (_currentIndex != i) {
                      AppNavigationCoordinator.instance.navigateTo(NavDestination.values[i]);
                    }
                  },
                  onMiniPlayerTap: _openExpandedPlayer,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The unified glassmorphic pill panel: mini-player on top, navigation icons below,
/// both housed inside a single rounded pill capsule with BackdropFilter blur.
class _UnifiedBottomPanel extends StatelessWidget {
  const _UnifiedBottomPanel({
    required this.panelHeight,
    required this.miniPlayerHeight,
    required this.navBarHeight,
    required this.currentIndex,
    required this.onNavTap,
    required this.onMiniPlayerTap,
  });

  final double panelHeight;
  final double miniPlayerHeight;
  final double navBarHeight;
  final int currentIndex;
  final ValueChanged<int> onNavTap;
  final VoidCallback onMiniPlayerTap;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(32),
      child: BackdropFilter(
          filter: ui.ImageFilter.blur(sigmaX: 18, sigmaY: 18),
          child: Container(
            decoration: BoxDecoration(
              color: Colors.white.withOpacity(0.08),
              borderRadius: BorderRadius.circular(32),
              border: Border.all(
                color: Colors.white.withOpacity(0.12),
                width: 1,
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withOpacity(0.4),
                  blurRadius: 20,
                  offset: const Offset(0, 8),
                ),
              ],
            ),
            child: ValueListenableBuilder<bool>(
              valueListenable: AudioScannerService.isScanningNotifier,
              builder: (context, isScanning, child) {
                return AbsorbPointer(
                  absorbing: isScanning,
                  child: AnimatedOpacity(
                    duration: const Duration(milliseconds: 250),
                    opacity: isScanning ? 0.45 : 1.0,
                    child: child,
                  ),
                );
              },
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  // ── Mini-player strip (only when a track is loaded) ─────
                  StreamBuilder<Track?>(
                    stream: OrpheusAudioHandler.instance.currentTrackStream,
                    initialData: OrpheusAudioHandler.instance.currentTrack,
                    builder: (context, snap) {
                      final track = snap.data;
                      if (track == null || track.trackId.isEmpty) {
                        return const SizedBox.shrink();
                      }
                      return _MiniPlayerStrip(
                        track: track,
                        height: miniPlayerHeight,
                        onTap: onMiniPlayerTap,
                      );
                    },
                  ),

                  // ── Nav icons row ───────────────────────────────────────
                  SizedBox(
                    height: navBarHeight,
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceAround,
                      children: [
                        _NavBtn(icon: Icons.home_rounded,           label: 'Inicio',       index: 0, current: currentIndex, onTap: onNavTap),
                        _NavBtn(icon: Icons.explore_rounded,        label: 'Explorar',     index: 1, current: currentIndex, onTap: onNavTap),
                        _NavBtn(icon: Icons.library_music_rounded,  label: 'Biblioteca',   index: 2, current: currentIndex, onTap: onNavTap),
                        _NavBtn(icon: Icons.hub_rounded,            label: 'Nexus',        index: 3, current: currentIndex, onTap: onNavTap),
                        _NavBtn(icon: Icons.settings_rounded,       label: 'Ajustes',      index: 4, current: currentIndex, onTap: onNavTap),
                      ],
                    ),
                  ),

                  // System nav bar inset spacer if needed
                  SizedBox(height: MediaQuery.of(context).padding.bottom > 0 ? 4 : 0),
                ],
              ),
            ),
          ),
        ),
      );
  }
}

/// Compact mini-player strip — no individual card background, fits into the
/// blurred panel surface without double-layering colours.
class _MiniPlayerStrip extends StatelessWidget {
  const _MiniPlayerStrip({
    required this.track,
    required this.height,
    required this.onTap,
  });

  final Track track;
  final double height;
  final VoidCallback onTap;

  Widget _coverArt() {
    return TrackCoverArt(
      coverPath: track.customMetadata.customCoverPath,
      width: 40,
      height: 40,
      borderRadius: BorderRadius.circular(6),
      cacheWidth: 80,
      fallbackIconSize: 18,
    );
  }

  @override
  Widget build(BuildContext context) {
    final handler = OrpheusAudioHandler.instance;

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: SizedBox(
        height: height,
        child: Stack(
          children: [
            // Row content
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                children: [
                  _coverArt(),
                  const SizedBox(width: 12),
                  Expanded(
                    child: IgnorePointer(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          MarqueeText(
                            text: track.displayTitle,
                            style: const TextStyle(
                              color: AppTheme.textPrimary,
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 2),
                          MarqueeText(
                            text: track.displayArtist,
                            style: const TextStyle(
                              color: AppTheme.textSecondary,
                              fontSize: 11,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  // Play/Pause
                  StreamBuilder<bool>(
                    stream: handler.isPlayingStream,
                    initialData: handler.isPlaying,
                    builder: (context, snap) {
                      final playing = snap.data ?? false;
                      return IconButton(
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints.tightFor(width: 40, height: 40),
                        icon: Icon(
                          playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                          color: AppTheme.accent,
                          size: 28,
                        ),
                        onPressed: () => handler.togglePlayPause(),
                      );
                    },
                  ),
                  // Skip next
                  StreamBuilder<bool>(
                    stream: handler.canSkipNextStream,
                    initialData: handler.canSkipNext,
                    builder: (context, snap) {
                      final canNext = snap.data ?? handler.canSkipNext;
                      return IconButton(
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints.tightFor(width: 36, height: 40),
                        icon: Icon(
                          Icons.skip_next_rounded,
                          color: canNext ? AppTheme.textSecondary : AppTheme.textHint.withOpacity(0.3),
                          size: 24,
                        ),
                        onPressed: canNext ? () => handler.next() : null,
                      );
                    },
                  ),
                ],
              ),
            ),
            // Progress stripe — 1.5 px at bottom edge of the strip
            Positioned(
              left: 16,
              right: 16,
              bottom: 0,
              child: _MiniProgressStripe(handler: handler),
            ),
          ],
        ),
      ),
    );
  }
}

class _MiniProgressStripe extends StatelessWidget {
  const _MiniProgressStripe({required this.handler});
  final OrpheusAudioHandler handler;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<Duration>(
      stream: handler.positionStream,
      initialData: handler.position,
      builder: (_, posSnap) => StreamBuilder<Duration>(
        stream: handler.durationStream,
        initialData: handler.duration,
        builder: (_, durSnap) {
          final pos = posSnap.data ?? Duration.zero;
          final dur = durSnap.data ?? Duration.zero;
          final frac = dur.inMilliseconds > 0
              ? (pos.inMilliseconds / dur.inMilliseconds).clamp(0.0, 1.0)
              : 0.0;
          return LayoutBuilder(builder: (_, c) {
            return SizedBox(
              height: 1.5,
              child: Stack(children: [
                Container(color: AppTheme.divider),
                Container(
                    width: c.maxWidth * frac,
                    color: AppTheme.accent.withAlpha(200)),
              ]),
            );
          });
        },
      ),
    );
  }
}

/// Single navigation icon + label button inside the unified bottom panel.
class _NavBtn extends StatelessWidget {
  const _NavBtn({
    required this.icon,
    required this.label,
    required this.index,
    required this.current,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final int index;
  final int current;
  final ValueChanged<int> onTap;

  @override
  Widget build(BuildContext context) {
    final active = index == current;
    return Expanded(
      child: GestureDetector(
        onTap: () => onTap(index),
        behavior: HitTestBehavior.opaque,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon,
                color: active ? AppTheme.accent : AppTheme.textSecondary,
                size: 23),
            const SizedBox(height: 3),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 10,
                fontWeight: active ? FontWeight.bold : FontWeight.normal,
                color: active ? AppTheme.accent : AppTheme.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}



