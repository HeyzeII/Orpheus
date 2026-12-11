import 'package:flutter/material.dart';

import '../../core/network/download_concurrency_controller.dart';
import '../../core/network/orpheus_beacon_service.dart';
import '../../core/network/remote_control_models.dart';
import '../theme/app_theme.dart';

/// Subtle, dismissible banner shown on mobile when an eligible desktop Orpheus
/// player is detected actively playing music on the LAN.
class RemoteHostDetectionBanner extends StatelessWidget {
  const RemoteHostDetectionBanner({
    super.key,
    required this.node,
    required this.onConnect,
    required this.onDismiss,
  });

  final DiscoveredNode node;
  final VoidCallback onConnect;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: AppTheme.bgSurface.withValues(alpha: 0.96),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AppTheme.accent.withValues(alpha: 0.4)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.35),
            blurRadius: 16,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: Row(
        children: [
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              color: AppTheme.accent.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(10),
            ),
            child: const Icon(
              Icons.speaker_group_rounded,
              color: AppTheme.accent,
              size: 18,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              'Se ha detectado ${node.deviceName} reproduciendo música, ¿desea conectarse?',
              style: const TextStyle(
                fontFamily: 'Inter',
                fontSize: 12.5,
                fontWeight: FontWeight.w500,
                color: AppTheme.textPrimary,
              ),
            ),
          ),
          const SizedBox(width: 6),
          TextButton(
            onPressed: onDismiss,
            style: TextButton.styleFrom(
              foregroundColor: AppTheme.textSecondary,
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: const Text(
              'Descartar',
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
            ),
          ),
          const SizedBox(width: 4),
          ElevatedButton(
            onPressed: onConnect,
            style: ElevatedButton.styleFrom(
              backgroundColor: AppTheme.accent,
              foregroundColor: AppTheme.bgDeep,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
            ),
            child: const Text(
              'Conectar',
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ),
    );
  }
}

/// Dialog shown on desktop when a mobile controller requests LAN remote-control
/// pairing.
class RemotePairingApprovalDialog extends StatelessWidget {
  const RemotePairingApprovalDialog({
    super.key,
    required this.request,
    required this.onAccept,
    required this.onReject,
  });

  final RemotePairingRequest request;
  final VoidCallback onAccept;
  final VoidCallback onReject;

  @override
  Widget build(BuildContext context) {
    final platformLabel = request.controllerPlatform.trim().isNotEmpty
        ? request.controllerPlatform
        : 'móvil';

    return AlertDialog(
      backgroundColor: AppTheme.bgSurface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: const BorderSide(color: AppTheme.divider),
      ),
      title: const Row(
        children: [
          Icon(Icons.phonelink_rounded, color: AppTheme.accent, size: 22),
          SizedBox(width: 10),
          Expanded(
            child: Text(
              'Solicitud de control remoto',
              style: TextStyle(
                fontFamily: 'Inter',
                fontSize: 16,
                fontWeight: FontWeight.w700,
                color: AppTheme.textPrimary,
              ),
            ),
          ),
        ],
      ),
      content: Text(
        '${request.controllerDeviceName} ($platformLabel) desea conectarse para controlar la reproducción de Orpheus.',
        style: const TextStyle(
          fontFamily: 'Inter',
          fontSize: 13.5,
          color: AppTheme.textSecondary,
        ),
      ),
      actions: [
        TextButton(
          onPressed: onReject,
          style: TextButton.styleFrom(foregroundColor: AppTheme.textSecondary),
          child: const Text('Rechazar'),
        ),
        ElevatedButton(
          onPressed: onAccept,
          style: ElevatedButton.styleFrom(
            backgroundColor: AppTheme.accent,
            foregroundColor: AppTheme.bgDeep,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(8),
            ),
          ),
          child: const Text('Aceptar'),
        ),
      ],
    );
  }
}

/// Dialog shown on the host device when a 2nd or 3rd peer requests to download
/// concurrently while another device is already downloading.
class DownloadApprovalDialog extends StatelessWidget {
  const DownloadApprovalDialog({
    super.key,
    required this.request,
    required this.onAccept,
    required this.onReject,
  });

  final DownloadApprovalRequest request;
  final VoidCallback onAccept;
  final VoidCallback onReject;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: AppTheme.bgSurface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: const BorderSide(color: AppTheme.divider),
      ),
      title: const Row(
        children: [
          Icon(Icons.downloading_rounded, color: AppTheme.accent, size: 22),
          SizedBox(width: 10),
          Expanded(
            child: Text(
              'Solicitud de descarga',
              style: TextStyle(
                fontFamily: 'Inter',
                fontSize: 16,
                fontWeight: FontWeight.w700,
                color: AppTheme.textPrimary,
              ),
            ),
          ),
        ],
      ),
      content: Text(
        'El dispositivo ${request.clientAddress} quiere descargar "${request.trackTitle}" '
        'mientras ya hay ${request.activeDownloads} descarga(s) activa(s). ¿Permitir?',
        style: const TextStyle(
          fontFamily: 'Inter',
          fontSize: 13.5,
          color: AppTheme.textSecondary,
        ),
      ),
      actions: [
        TextButton(
          onPressed: onReject,
          style: TextButton.styleFrom(foregroundColor: AppTheme.textSecondary),
          child: const Text('Rechazar'),
        ),
        ElevatedButton(
          onPressed: onAccept,
          style: ElevatedButton.styleFrom(
            backgroundColor: AppTheme.accent,
            foregroundColor: AppTheme.bgDeep,
          ),
          child: const Text('Permitir'),
        ),
      ],
    );
  }
}
