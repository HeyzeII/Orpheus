import 'dart:io';

import 'package:flutter/foundation.dart';

/// Centralized platform capability and role helper for LAN Remote Control.
///
/// Enforces the architectural rule that:
/// - **Desktop** (`linux`, `macos`, `windows`) may act as a remote-control host.
/// - **Mobile** (`android`, `ios`) may act only as a remote controller.
class PlatformCapabilities {
  PlatformCapabilities._();

  static String? _operatingSystemOverride;

  /// Overrides the detected operating system for unit tests.
  /// Pass `null` to restore real `Platform.operatingSystem` detection.
  @visibleForTesting
  static void setOperatingSystemOverride(String? operatingSystem) {
    _operatingSystemOverride = operatingSystem?.trim().toLowerCase();
  }

  /// Normalized current operating system name (`android`, `ios`, `linux`,
  /// `macos`, `windows`, etc.).
  static String get operatingSystem {
    final override = _operatingSystemOverride;
    if (override != null && override.isNotEmpty) {
      return override;
    }
    return Platform.operatingSystem.trim().toLowerCase();
  }

  /// Whether the current device is running on a desktop OS.
  static bool get isDesktopPlatform => isEligibleRemoteHostPlatform(operatingSystem);

  /// Whether the current device is running on a mobile OS.
  static bool get isMobilePlatform => isMobilePlatformName(operatingSystem);

  /// Whether this device can advertise and accept incoming LAN remote control.
  static bool get canActAsRemoteHost => isDesktopPlatform;

  /// Whether this device can pair with and control a remote desktop player.
  static bool get canActAsRemoteController => isMobilePlatform;

  /// Returns `true` if [platform] belongs to a desktop OS eligible to act as
  /// a remote-control host (`macos`, `windows`, `linux`).
  ///
  /// Explicitly rejects mobile platforms (`android`, `ios`) and unknown values.
  static bool isEligibleRemoteHostPlatform(String platform) {
    switch (platform.trim().toLowerCase()) {
      case 'macos':
      case 'windows':
      case 'linux':
        return true;
      default:
        return false;
    }
  }

  /// Returns `true` if [platform] belongs to a mobile OS (`android`, `ios`).
  static bool isMobilePlatformName(String platform) {
    switch (platform.trim().toLowerCase()) {
      case 'android':
      case 'ios':
        return true;
      default:
        return false;
    }
  }
}
