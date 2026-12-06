import 'dart:async';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/network/local_sync_client.dart';
import '../../core/network/local_sync_server.dart';
import '../../core/network/orpheus_beacon_service.dart';
import '../../core/network/remote_control_coordinator.dart';
import '../../core/services/app_navigation_coordinator.dart';
import '../../core/utils/platform_capabilities.dart';
import '../theme/app_theme.dart';
import '../widgets/app_toast.dart';
import '../widgets/sync_progress_panel.dart';
import 'remote_control_view.dart';

/// Screen and modal view providing discovery, manual connection, and library
/// browsing across Orpheus nodes on the local Wi-Fi / Ethernet network.
class NearbyDevicesView extends StatefulWidget {
  const NearbyDevicesView({
    super.key,
    this.beaconService,
    this.autoStartScan = true,
    this.syncClientBuilder,
    this.localIpsOverride,
  });

  final OrpheusBeaconService? beaconService;
  final bool autoStartScan;
  final LocalSyncClient Function(String baseUrl)? syncClientBuilder;
  final List<String>? localIpsOverride;

  @override
  State<NearbyDevicesView> createState() => _NearbyDevicesViewState();
}

class _NearbyDevicesViewState extends State<NearbyDevicesView> {
  late final OrpheusBeaconService _beacon;
  StreamSubscription<List<DiscoveredNode>>? _nodesSub;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  List<DiscoveredNode> _nodes = [];
  bool _isScanning = false;
  bool _holdsListeningLease = false;
  List<String> _localIps = [];
  bool _showAllLocalIps = false;
  bool _isServerToggling = false;

  final TextEditingController _ipController = TextEditingController();
  final TextEditingController _portController = TextEditingController(text: '50505');
  bool _isManualConnecting = false;

  @override
  void initState() {
    super.initState();
    _beacon = widget.beaconService ?? OrpheusBeaconService.instance;
    _nodes = _beacon.activeNodes;
    LocalSyncServer.instance.isRunningNotifier.addListener(_onServerStateChanged);
    _initLocalServicesAndIps();
    _listenToConnectivityChanges();

    if (widget.autoStartScan) {
      _startScan();
    } else {
      _nodesSub = _beacon.onNodesChanged.listen((updatedNodes) {
        if (mounted) {
          setState(() {
            _nodes = updatedNodes;
          });
        }
      });
    }
  }

  Future<List<String>> _resolveLocalIps() async {
    if (widget.localIpsOverride != null) {
      return LocalSyncServer.prioritizeLocalIpAddresses(widget.localIpsOverride!);
    }
    return LocalSyncServer.getLocalIpAddresses();
  }

  void _listenToConnectivityChanges() {
    try {
      _connectivitySub = Connectivity().onConnectivityChanged.listen(
        (_) async {
          final ips = await _resolveLocalIps();
          if (mounted) {
            setState(() => _localIps = ips);
          }
        },
        onError: (_) {},
      );
    } catch (_) {}
  }

  void _onServerStateChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _initLocalServicesAndIps() async {
    final ips = await _resolveLocalIps();
    if (!LocalSyncServer.instance.isRunning) {
      try {
        await LocalSyncServer.instance.start();
        if (!_beacon.isAnnouncing) {
          await _beacon.startAnnouncing();
        }
      } catch (_) {}
    }
    if (mounted) {
      setState(() {
        _localIps = ips;
      });
    }
  }

  Future<void> _toggleLocalServer() async {
    setState(() => _isServerToggling = true);
    try {
      if (LocalSyncServer.instance.isRunning) {
        await LocalSyncServer.instance.stop();
        _beacon.stopAnnouncing();
        if (mounted) {
          AppToast.showText(context, 'Servidor local pausado');
        }
      } else {
        await LocalSyncServer.instance.start();
        await _beacon.startAnnouncing();
        final ips = await _resolveLocalIps();
        if (mounted) {
          setState(() => _localIps = ips);
          AppToast.showText(
            context,
            'Servidor activo en el puerto ${LocalSyncServer.instance.port}',
            icon: Icons.check_circle_rounded,
          );
        }
      }
    } catch (e) {
      if (mounted) {
        AppToast.showText(
          context,
          'Error al alternar servidor: $e',
          icon: Icons.error_outline_rounded,
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isServerToggling = false);
      }
    }
  }

  Future<void> _refreshAll() async {
    final ips = await _resolveLocalIps();
    if (!LocalSyncServer.instance.isRunning) {
      try {
        await LocalSyncServer.instance.start();
      } catch (_) {}
    }
    if (!_beacon.isAnnouncing) {
      try {
        await _beacon.startAnnouncing();
      } catch (_) {}
    } else {
      unawaited(_beacon.sendBeaconNow());
    }
    if (mounted) {
      setState(() {
        _localIps = ips;
      });
    }
    await _startScan();
  }

  @override
  void dispose() {
    _connectivitySub?.cancel();
    LocalSyncServer.instance.isRunningNotifier.removeListener(_onServerStateChanged);
    if (_holdsListeningLease) {
      _beacon.releaseListening();
      _holdsListeningLease = false;
    }
    _nodesSub?.cancel();
    _ipController.dispose();
    _portController.dispose();
    super.dispose();
  }

  Future<void> _startScan() async {
    setState(() => _isScanning = true);
    try {
      if (!_holdsListeningLease) {
        _holdsListeningLease = true;
        await _beacon.acquireListening();
      } else if (!_beacon.isListening) {
        await _beacon.startListening();
      }
      if (_beacon.isAnnouncing) {
        unawaited(_beacon.sendBeaconNow());
      }
      _nodesSub?.cancel();
      _nodesSub = _beacon.onNodesChanged.listen((updatedNodes) {
        if (mounted) {
          setState(() {
            _nodes = updatedNodes;
          });
        }
      });
    } catch (_) {
      _holdsListeningLease = false;
    }
  }

  Future<void> _toggleScan() async {
    if (_isScanning) {
      if (_holdsListeningLease) {
        _beacon.releaseListening();
        _holdsListeningLease = false;
      }
      setState(() => _isScanning = false);
    } else {
      await _startScan();
    }
  }

  Future<void> _testPingNode(DiscoveredNode node) async {
    final client = LocalSyncClient.fromNode(node);
    try {
      final ping = await client.pingNode();
      if (!mounted) return;
      AppToast.showText(
        context,
        'Nodo "${ping.deviceName}" conectado (${ping.platform})',
        icon: Icons.check_circle_rounded,
      );
    } catch (e) {
      if (!mounted) return;
      AppToast.showText(
        context,
        'No se pudo conectar con el nodo: $e',
        icon: Icons.error_outline_rounded,
      );
    } finally {
      client.close();
    }
  }

  Future<void> _connectManualIp() async {
    final ip = _ipController.text.trim();
    final portText = _portController.text.trim();
    final port = portText.isEmpty ? LocalSyncServer.kDefaultPort : int.tryParse(portText);

    if (ip.isEmpty) {
      AppToast.showText(context, 'Por favor introduce una dirección IP válida');
      return;
    }
    if (port == null || port <= 0 || port > 65535) {
      AppToast.showText(context, 'Por favor introduce un puerto válido (1-65535)');
      return;
    }

    setState(() => _isManualConnecting = true);
    final baseUrl = 'http://$ip:$port';
    final customClient = widget.syncClientBuilder?.call(baseUrl);

    try {
      final node = await _beacon.connectManualNode(
        ip,
        port: port,
        client: customClient,
      );
      if (!mounted) return;
      AppToast.showText(
        context,
        'Conectado a "${node.deviceName}" — Abriendo Modo Nexus',
        icon: Icons.check_circle_rounded,
      );
      AppNavigationCoordinator.instance.navigateToNexusWithNode(context, node);
    } catch (e) {
      if (!mounted) return;
      AppToast.showText(
        context,
        'Error al conectar con $baseUrl: $e',
        icon: Icons.error_outline_rounded,
      );
    } finally {
      customClient?.close();
      if (mounted) setState(() => _isManualConnecting = false);
    }
  }

  void _openNodeInNexus(DiscoveredNode node) {
    AppNavigationCoordinator.instance.navigateToNexusWithNode(context, node);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppTheme.bgDeep,
      appBar: AppBar(
        backgroundColor: AppTheme.bgSurface,
        elevation: 0,
        title: const Text(
          'Red Local y Dispositivos',
          style: TextStyle(
            fontFamily: 'Inter',
            fontSize: 16,
            fontWeight: FontWeight.w700,
            color: AppTheme.textPrimary,
          ),
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.download_rounded, color: AppTheme.textSecondary),
            tooltip: 'Ver descargas offline',
            onPressed: () => SyncProgressPanel.showModal(context),
          ),
          IconButton(
            icon: const Icon(Icons.refresh_rounded, color: AppTheme.textSecondary),
            tooltip: 'Refrescar red y servidor',
            onPressed: _refreshAll,
          ),
          IconButton(
            icon: Icon(
              _isScanning ? Icons.sync_rounded : Icons.sync_disabled_rounded,
              color: _isScanning ? AppTheme.accent : AppTheme.textHint,
            ),
            tooltip: _isScanning ? 'Detener escaneo' : 'Iniciar escaneo',
            onPressed: _toggleScan,
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
        children: [
          // Local Node Host Status Card
          _buildLocalNodeCard(),
          const SizedBox(height: 24),

          // Discovered Nodes Header
          Row(
            children: [
              const Text(
                'Nodos Detectados',
                style: TextStyle(
                  fontFamily: 'Inter',
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  color: AppTheme.textPrimary,
                ),
              ),
              const SizedBox(width: 8),
              if (_isScanning)
                const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    valueColor: AlwaysStoppedAnimation<Color>(AppTheme.accent),
                  ),
                ),
              const Spacer(),
              Text(
                '${_nodes.length} encontrados',
                style: const TextStyle(
                  fontFamily: 'Inter',
                  fontSize: 12,
                  color: AppTheme.textSecondary,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),

          if (_nodes.isEmpty)
            _buildEmptyState()
          else
            for (final node in _nodes) ...[
              _buildNodeCard(node),
              const SizedBox(height: 12),
            ],

          const SizedBox(height: 28),

          // Manual IP Connection Card
          _buildManualConnectionCard(),
        ],
      ),
    );
  }

  void _copyUrl(String url) {
    Clipboard.setData(ClipboardData(text: url));
    AppToast.showText(
      context,
      'URL copiada: $url',
      icon: Icons.check_circle_rounded,
    );
  }

  List<String> _suggestedSubnetPrefixes() {
    final prefixes = <String>{};
    for (final ip in _localIps) {
      final parts = ip.split('.');
      if (parts.length == 4) {
        prefixes.add('${parts[0]}.${parts[1]}.${parts[2]}.');
      }
    }
    return prefixes.take(3).toList();
  }

  String _suggestedIpHint() {
    final prefixes = _suggestedSubnetPrefixes();
    if (prefixes.isNotEmpty) {
      return 'Ej. ${prefixes.first}1';
    }
    return 'Ej. 192.168.43.1';
  }

  Widget _buildLocalNodeCard() {
    final server = LocalSyncServer.instance;
    final isRunning = server.isRunning;
    final primaryIp = _localIps.isNotEmpty ? _localIps.first : '0.0.0.0';
    final serverUrl = 'http://$primaryIp:${server.port}';

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppTheme.bgSurface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: isRunning
              ? AppTheme.accent.withValues(alpha: 0.3)
              : AppTheme.divider,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: isRunning
                      ? AppTheme.accent.withValues(alpha: 0.15)
                      : AppTheme.textHint.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(
                  Icons.computer_rounded,
                  color: isRunning ? AppTheme.accent : AppTheme.textHint,
                  size: 22,
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            server.deviceName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontFamily: 'Inter',
                              fontSize: 14,
                              fontWeight: FontWeight.w700,
                              color: AppTheme.textPrimary,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: isRunning
                                ? Colors.greenAccent.withValues(alpha: 0.15)
                                : Colors.orangeAccent.withValues(alpha: 0.15),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(
                            isRunning ? 'SERVIDOR ACTIVO' : 'APAGADO',
                            style: TextStyle(
                              fontFamily: 'Inter',
                              fontSize: 9,
                              fontWeight: FontWeight.w700,
                              color: isRunning ? Colors.greenAccent : Colors.orangeAccent,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      isRunning
                          ? 'Enlazado a 0.0.0.0:${server.port} (Accesible en LAN)'
                          : 'Listo para compartir música en tu red local',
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
              if (_isServerToggling)
                const SizedBox(
                  width: 24,
                  height: 24,
                  child: CircularProgressIndicator(strokeWidth: 2, color: AppTheme.accent),
                )
              else
                Switch.adaptive(
                  value: isRunning,
                  activeColor: AppTheme.accent,
                  onChanged: (_) => _toggleLocalServer(),
                ),
            ],
          ),
          if (isRunning) ...[
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: AppTheme.bgDeep,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: AppTheme.divider.withValues(alpha: 0.5)),
              ),
              child: Row(
                children: [
                  const Icon(
                    Icons.link_rounded,
                    size: 16,
                    color: AppTheme.accent,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      serverUrl,
                      style: const TextStyle(
                        fontFamily: 'JetBrainsMono',
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: AppTheme.textPrimary,
                      ),
                    ),
                  ),
                  if (_localIps.length > 1) ...[
                    InkWell(
                      borderRadius: BorderRadius.circular(6),
                      onTap: () => setState(() => _showAllLocalIps = !_showAllLocalIps),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              '+${_localIps.length - 1}',
                              style: const TextStyle(
                                fontFamily: 'Inter',
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: AppTheme.accent,
                              ),
                            ),
                            const SizedBox(width: 2),
                            Icon(
                              _showAllLocalIps
                                  ? Icons.expand_less_rounded
                                  : Icons.expand_more_rounded,
                              size: 14,
                              color: AppTheme.accent,
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                  ],
                  IconButton(
                    icon: const Icon(Icons.copy_rounded, size: 16, color: AppTheme.textSecondary),
                    tooltip: 'Copiar URL del servidor',
                    splashRadius: 18,
                    constraints: const BoxConstraints(),
                    padding: const EdgeInsets.all(4),
                    onPressed: () => _copyUrl(serverUrl),
                  ),
                ],
              ),
            ),
            if (_showAllLocalIps && _localIps.length > 1) ...[
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                  color: AppTheme.bgDeep.withValues(alpha: 0.7),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: AppTheme.divider.withValues(alpha: 0.4)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Padding(
                      padding: EdgeInsets.only(bottom: 4),
                      child: Text(
                        'Todas las interfaces detectadas',
                        style: TextStyle(
                          fontFamily: 'Inter',
                          fontSize: 10.5,
                          fontWeight: FontWeight.w600,
                          color: AppTheme.textHint,
                        ),
                      ),
                    ),
                    for (final ip in _localIps.skip(1))
                      Builder(
                        builder: (context) {
                          final altUrl = 'http://$ip:${server.port}';
                          return Padding(
                            padding: const EdgeInsets.symmetric(vertical: 2),
                            child: Row(
                              children: [
                                const Icon(
                                  Icons.subdirectory_arrow_right_rounded,
                                  size: 14,
                                  color: AppTheme.textHint,
                                ),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    altUrl,
                                    style: const TextStyle(
                                      fontFamily: 'JetBrainsMono',
                                      fontSize: 11.5,
                                      color: AppTheme.textSecondary,
                                    ),
                                  ),
                                ),
                                IconButton(
                                  icon: const Icon(
                                    Icons.copy_rounded,
                                    size: 14,
                                    color: AppTheme.textSecondary,
                                  ),
                                  tooltip: 'Copiar $altUrl',
                                  splashRadius: 16,
                                  constraints: const BoxConstraints(),
                                  padding: const EdgeInsets.all(4),
                                  onPressed: () => _copyUrl(altUrl),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                  ],
                ),
              ),
            ],
          ],
        ],
      ),
    );
  }

  Widget _buildEmptyState() {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 40, horizontal: 20),
      decoration: BoxDecoration(
        color: AppTheme.bgSurface.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppTheme.divider.withValues(alpha: 0.5)),
      ),
      child: Column(
        children: [
          Icon(
            Icons.wifi_tethering_rounded,
            size: 42,
            color: AppTheme.textHint.withValues(alpha: 0.5),
          ),
          const SizedBox(height: 14),
          const Text(
            'Buscando dispositivos en la red...',
            style: TextStyle(
              fontFamily: 'Inter',
              fontSize: 14,
              fontWeight: FontWeight.w600,
              color: AppTheme.textPrimary,
            ),
          ),
          const SizedBox(height: 6),
          const Text(
            'Asegúrate de que tus computadoras o teléfonos estén conectados al mismo Wi-Fi con Orpheus abierto.',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontFamily: 'Inter',
              fontSize: 12,
              color: AppTheme.textHint,
            ),
          ),
        ],
      ),
    );
  }

  void _openRemoteControl(DiscoveredNode node) {
    unawaited(
      RemoteControlCoordinator.instance
          .connectToHost(node)
          .catchError((_) {}),
    );
    RemoteControlView.open(context, host: node);
  }

  Widget _buildNodeCard(DiscoveredNode node) {
    final showRemoteControlAction = PlatformCapabilities.canActAsRemoteController &&
        PlatformCapabilities.isEligibleRemoteHostPlatform(node.platform) &&
        node.canBeControlled;
    return Material(
      color: AppTheme.bgSurface,
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => _openNodeInNexus(node),
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: AppTheme.divider),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Container(
                    width: 38,
                    height: 38,
                    decoration: BoxDecoration(
                      color: Colors.cyanAccent.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Icon(
                      _platformIcon(node.platform),
                      color: Colors.cyanAccent,
                      size: 20,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          node.deviceName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontFamily: 'Inter',
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            color: AppTheme.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '${node.address.address}:${node.port} • ${node.platform}',
                          style: const TextStyle(
                            fontFamily: 'Inter',
                            fontSize: 11,
                            color: AppTheme.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (node.isPlaying) ...[
                    Container(
                      margin: const EdgeInsets.only(right: 6),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: AppTheme.accent.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: const Text(
                        'Reproduciendo',
                        style: TextStyle(
                          fontFamily: 'Inter',
                          fontSize: 10.5,
                          fontWeight: FontWeight.w600,
                          color: AppTheme.accent,
                        ),
                      ),
                    ),
                  ],
                  IconButton(
                    icon: const Icon(Icons.network_ping_rounded, size: 18),
                    tooltip: 'Probar conexión',
                    color: AppTheme.textHint,
                    onPressed: () => _testPingNode(node),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: ElevatedButton.icon(
                      onPressed: () => _openNodeInNexus(node),
                      icon: const Icon(Icons.library_music_rounded, size: 16),
                      label: const Text('Explorar Biblioteca'),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: AppTheme.accent,
                        foregroundColor: AppTheme.bgDeep,
                        padding: const EdgeInsets.symmetric(vertical: 10),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(8),
                        ),
                      ),
                    ),
                  ),
                  if (showRemoteControlAction) ...[
                    const SizedBox(width: 8),
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () => _openRemoteControl(node),
                        icon: const Icon(Icons.cast_connected_rounded, size: 16),
                        label: const Text('Controlar'),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: AppTheme.accent,
                          side: BorderSide(
                            color: AppTheme.accent.withValues(alpha: 0.6),
                          ),
                          padding: const EdgeInsets.symmetric(vertical: 10),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(8),
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildManualConnectionCard() {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppTheme.bgSurface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppTheme.divider),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Row(
            children: [
              Icon(Icons.router_rounded, color: AppTheme.textSecondary, size: 18),
              SizedBox(width: 8),
              Text(
                'Conexión Directa por IP',
                style: TextStyle(
                  fontFamily: 'Inter',
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: AppTheme.textPrimary,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                flex: 3,
                child: TextField(
                  controller: _ipController,
                  style: const TextStyle(
                    fontFamily: 'Inter',
                    fontSize: 13,
                    color: AppTheme.textPrimary,
                  ),
                  decoration: InputDecoration(
                    labelText: 'Dirección IP',
                    hintText: _suggestedIpHint(),
                    labelStyle: const TextStyle(color: AppTheme.textHint),
                    hintStyle: const TextStyle(color: AppTheme.textHint),
                    filled: true,
                    fillColor: AppTheme.bgHover,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                      borderSide: BorderSide.none,
                    ),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                flex: 2,
                child: TextField(
                  controller: _portController,
                  keyboardType: TextInputType.number,
                  style: const TextStyle(
                    fontFamily: 'Inter',
                    fontSize: 13,
                    color: AppTheme.textPrimary,
                  ),
                  decoration: InputDecoration(
                    labelText: 'Puerto',
                    labelStyle: const TextStyle(color: AppTheme.textHint),
                    filled: true,
                    fillColor: AppTheme.bgHover,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                      borderSide: BorderSide.none,
                    ),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                  ),
                ),
              ),
            ],
          ),
          if (_suggestedSubnetPrefixes().isNotEmpty) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final prefix in _suggestedSubnetPrefixes())
                  ActionChip(
                    label: Text(
                      prefix,
                      style: const TextStyle(
                        fontFamily: 'JetBrainsMono',
                        fontSize: 11,
                        color: AppTheme.textSecondary,
                      ),
                    ),
                    backgroundColor: AppTheme.bgHover,
                    side: BorderSide(color: AppTheme.divider.withValues(alpha: 0.6)),
                    visualDensity: VisualDensity.compact,
                    onPressed: () {
                      _ipController.text = prefix;
                      _ipController.selection = TextSelection.collapsed(
                        offset: prefix.length,
                      );
                    },
                  ),
              ],
            ),
          ],
          const SizedBox(height: 12),
          ElevatedButton.icon(
            onPressed: _isManualConnecting ? null : _connectManualIp,
            icon: _isManualConnecting
                ? const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.link_rounded, size: 16),
            label: Text(_isManualConnecting ? 'Conectando...' : 'Conectar al Nodo'),
            style: ElevatedButton.styleFrom(
              backgroundColor: AppTheme.bgHover,
              foregroundColor: AppTheme.textPrimary,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(8),
              ),
            ),
          ),
        ],
      ),
    );
  }

  IconData _platformIcon(String platform) {
    final lower = platform.toLowerCase();
    if (lower.contains('linux')) return Icons.laptop_chromebook_rounded;
    if (lower.contains('mac') || lower.contains('darwin')) return Icons.laptop_mac_rounded;
    if (lower.contains('android')) return Icons.phone_android_rounded;
    if (lower.contains('windows')) return Icons.desktop_windows_rounded;
    return Icons.devices_rounded;
  }
}
