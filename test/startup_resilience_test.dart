import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:orpheus/core/models/track.dart';
import 'package:orpheus/core/services/audio_player_service.dart';
import 'package:orpheus/core/services/permission_service.dart';

void main() {
  group('Startup Resilience', () {
    test('PermissionService.requestNotificationPermission coalesces concurrent calls', () async {
      int requestInvocations = 0;
      int callbackCount = 0;
      final completer = Completer<bool>();

      Future<bool> fakeRequest() {
        requestInvocations++;
        return completer.future;
      }

      final f1 = PermissionService.requestNotificationPermission(
        onGranted: () => callbackCount++,
        requestOverride: fakeRequest,
      );
      final f2 = PermissionService.requestNotificationPermission(
        onGranted: () => callbackCount++,
        requestOverride: fakeRequest,
      );

      expect(requestInvocations, 1);

      completer.complete(true);
      final results = await Future.wait([f1, f2]);

      expect(results, [true, true]);
      expect(callbackCount, 2);
      expect(requestInvocations, 1);
    });

    test('AudioPlayerService suppresses playbackErrorStream during hydration', () async {
      final player = AudioPlayerService.instance;
      final errors = <String>[];
      final sub = player.playbackErrorStream.listen(errors.add);

      final track = Track()
        ..trackId = 'hydrated-track-1'
        ..filePath = '/storage/emulated/0/Music/test.flac'
        ..title = 'Test Track'
        ..artist = 'Test Artist';

      // While hydrating or in hydrated session, libmpv errors should clear state silently.
      player.setHydrationStateForTest(
        track: track,
        hydrating: true,
        isHydratedSession: true,
      );
      player.triggerLibmpvErrorForTest('Failed to open /storage/emulated/0/Music/test.flac: Permission denied');

      await Future<void>.delayed(Duration.zero);
      expect(errors, isEmpty);
      expect(player.currentTrack, isNull);

      // Even after _hydrating turns false, _isHydratedSession protects against delayed libmpv errors.
      player.setHydrationStateForTest(
        track: track,
        hydrating: false,
        isHydratedSession: true,
      );
      player.triggerLibmpvErrorForTest('Delayed permission error');

      await Future<void>.delayed(Duration.zero);
      expect(errors, isEmpty);
      expect(player.currentTrack, isNull);

      await sub.cancel();
    });
  });
}
