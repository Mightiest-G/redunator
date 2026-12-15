// Regression guard for the apk-42 digest-timing fix.
//
// Root cause of the late digests (07:21 instead of 07:00 on
// Dec 13, 2026, and no 07:00 digest at all on Nov 26-28):
// AndroidManifest.xml never declared flutter_local_notifications'
// ScheduledNotificationReceiver / ScheduledNotificationBootReceiver.
// Since plugin v16 those receivers must be declared in the app
// manifest or scheduled notifications never post — the exact
// AlarmManager alarm fired, its broadcast went to an undeclared
// receiver, and only the WorkManager backup (07:05-09:00 window,
// 15-minute periodic task) ever delivered the digest.
//
// This test reads the manifest as a file so the declarations can
// never silently disappear again. It also pins the exact-alarm and
// boot permissions the digest schedule depends on.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  group('AndroidManifest digest scheduling declarations', () {
    late String manifest;

    setUpAll(() {
      manifest = File(
        'android/app/src/main/AndroidManifest.xml',
      ).readAsStringSync();
    });

    test('declares ScheduledNotificationReceiver', () {
      expect(
        manifest,
        contains(
          'com.dexterous.flutterlocalnotifications.'
          'ScheduledNotificationReceiver',
        ),
      );
    });

    test('declares ScheduledNotificationBootReceiver with boot actions',
        () {
      expect(
        manifest,
        contains(
          'com.dexterous.flutterlocalnotifications.'
          'ScheduledNotificationBootReceiver',
        ),
      );
      expect(
        manifest,
        contains('android.intent.action.BOOT_COMPLETED'),
      );
      expect(
        manifest,
        contains('android.intent.action.MY_PACKAGE_REPLACED'),
      );
    });

    test('declares exact-alarm and boot permissions', () {
      expect(
        manifest,
        contains('android.permission.SCHEDULE_EXACT_ALARM'),
      );
      expect(
        manifest,
        contains('android.permission.RECEIVE_BOOT_COMPLETED'),
      );
      expect(manifest, contains('android.permission.POST_NOTIFICATIONS'));
    });

    // Voice commands (2026-12-15): mic permission + wake-word
    // foreground service must stay declared or tap-to-talk /
    // "hey Reduna" silently break.
    test('declares voice command mic + wake service', () {
      expect(manifest, contains('android.permission.RECORD_AUDIO'));
      expect(
        manifest,
        contains('android.permission.FOREGROUND_SERVICE_MICROPHONE'),
      );
      expect(manifest, contains('.WakeWordService'));
      expect(
        manifest,
        contains('android:foregroundServiceType="microphone"'),
      );
    });
  });
}
