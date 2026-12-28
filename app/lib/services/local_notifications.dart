// Local notifications for Redunator Pro: background alerts and the
// morning risk digest. LOCAL ONLY — no Firebase/FCM, no server push:
// the phone computes everything itself from data it fetches from the
// Redunator backend. Pro-gating lives in the callers
// (BackgroundAlertsService, MorningDigestService), never here.
//
// ONE CHANNEL PER ALERT KIND (apk-16): each kind has its own sound,
// so Gabriel can tell what happened without looking at the phone.
// Android fixes a channel's sound at creation, so a kind's sound
// can only change with a new channel id — these ids are versioned
// per kind for exactly that reason. The sound files live in
// android/app/src/main/res/raw/ (referenced by name, no extension)
// and in assets/ under the same name for in-app playback (see
// sound_service.dart — keep both copies in sync).
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:timezone/data/latest_all.dart' as tz;
import 'package:timezone/timezone.dart' as tz;

/// Proximity alert: a HIGH-risk camera within range. High
/// importance so it shows heads-up with sound.
const String kProximityChannelId = 'redunator_alert_proximity';

/// Spike digest: the daily digest, when it contains a spike
/// (>1.5x a saved camera's 7-day mean). High importance — a spike
/// day deserves the same urgency as a proximity alert.
const String kSpikeChannelId = 'redunator_alert_spike';

/// Area-watch alert: a HIGH camera inside a watched area
/// (Exclusive). High importance.
const String kAreaChannelId = 'redunator_alert_area';

/// Route-watch alert: a watched saved route got riskier (or
/// conditions turned) before the driver's departure. High
/// importance; reuses the spike sound file (the raw resources are
/// fixed at build time) on its own channel so it can be told apart
/// in system settings and re-sounded later with a new channel id.
const String kRouteWatchChannelId = 'redunator_alert_route_watch';

/// Morning digest: the daily 07:00 summary, default importance.
const String kDailyDigestChannelId = 'redunator_digest_daily';

/// Weekly digest: the Sunday 07:00 summary, default importance.
const String kWeeklyDigestChannelId = 'redunator_digest_weekly';

// Retired in apk-16 (replaced by the per-kind channels above).
// Deleted on init so stale channels do not linger in system
// settings on phones that already created them.
const String kLegacyAlertChannelId = 'redunator_alerts';
const String kLegacyDigestChannelId = 'redunator_digest';

/// Fixed id for the daily digest notification — rescheduling with
/// the same id replaces it. Background alerts use per-camera ids
/// (see showBackgroundAlert) so two cameras do not clobber each
/// other.
const int kDigestNotificationId = 1001;

/// Fixed id for the weekly (Sunday) digest notification.
const int kWeeklyDigestNotificationId = 1002;

/// Smallest Android notification id used for background alerts.
/// The id is this base + (cameraId.hashCode % 100000).
const int kBackgroundAlertIdBase = 2000;

/// Smallest Android notification id used for area-watch alerts.
/// The id is this base + (areaId.hashCode % 100000).
const int kAreaAlertIdBase = 3000;

/// Smallest Android notification id used for route-watch alerts.
/// The id is this base + (routeId.hashCode % 100000), so two
/// watched routes do not clobber each other.
const int kRouteWatchAlertIdBase = 5000;

/// One pending scheduled notification, as reported by the plugin.
/// The plugin does not report the scheduled fire time, so the
/// scheduled-for time comes from the last schedule-attempt record
/// (see MorningDigestService).
class PendingNotificationSummary {
  const PendingNotificationSummary({
    required this.id,
    required this.title,
    required this.body,
  });
  final int id;
  final String? title;
  final String? body;
}

/// Gateway seam so services and tests can fake notifications without
/// touching platform channels.
abstract class NotificationGateway {
  Future<void> showBackgroundAlert({
    required String cameraId,
    required String intersection,
    required double distanceM,
    required String band,
    required double dailyPrediction,
  });

  /// Shows a notification right now (used for the digest test send).
  /// [hasSpike] routes a daily digest containing a spike to the
  /// spike channel (its own sound); [weekly] routes a weekly digest
  /// to the weekly channel.
  Future<void> showNow({
    required String title,
    required String body,
    bool hasSpike = false,
    bool weekly = false,
  });

  /// Shows the weekly digest right now, with its own notification
  /// id (1002) — unlike [showNow], which always posts id 1001 even
  /// with [weekly] true. The weekly backup delivery (v35) must use
  /// this: posting the weekly through [showNow] would replace the
  /// daily digest in the shade.
  Future<void> showWeeklyNow({required String title, required String body});

  /// Schedules the daily digest at [hour]:00 device-local time,
  /// repeating every day. Replaces any previously scheduled digest.
  /// [hasSpike] routes it to the spike channel (its own sound).
  Future<void> scheduleDailyDigest({
    required String title,
    required String body,
    required int hour,
    int minute = 0,
    bool hasSpike = false,
  });

  Future<void> cancelDigest();

  /// Shows an area-watch alert right now (Exclusive): a HIGH camera
  /// inside one of the user's watched areas.
  Future<void> showAreaAlert({
    required String areaId,
    required String areaName,
    required String body,
  });

  /// Schedules the weekly digest on [weekday] at [hour]:00
  /// device-local time, repeating every week. Replaces any
  /// previously scheduled weekly digest.
  Future<void> scheduleWeeklyDigest({
    required String title,
    required String body,
    required int weekday,
    required int hour,
    int minute = 0,
  });

  Future<void> cancelWeeklyDigest();

  /// Android 13+ runtime notification permission. True when granted
  /// (or when the platform has no such permission).
  Future<bool> requestNotificationPermission();

  /// True when the app may schedule exact alarms (Android 12+).
  /// The digest falls back to inexact scheduling when false.
  Future<bool> canScheduleExactAlarms();

  /// Scheduled notifications still pending with the plugin, limited
  /// to the digest ids (daily 1001, weekly 1002). Empty when no
  /// digest alarm is currently scheduled — the key fact the Settings
  /// diagnostics needs after a missed 07:00.
  Future<List<PendingNotificationSummary>> pendingDigestNotifications();

  /// True when the daily digest notification (id 1001) is currently
  /// posted in the shade. The backup delivery path (v34) uses this
  /// as its primary dedupe: if the 07:00 alarm already delivered,
  /// the backup must not post a second copy. False on platforms
  /// without active-notification lookup, or when the lookup fails —
  /// the backup then falls back to its delivered-date marker (and
  /// posting with the same id 1001 replaces, never duplicates, the
  /// alarm's notification).
  Future<bool> isDigestNotificationActive();

  /// True when the weekly digest notification (id 1002) is currently
  /// posted in the shade. The weekly backup delivery path (v35) uses
  /// this as its primary dedupe, mirroring [isDigestNotificationActive].
  Future<bool> isWeeklyDigestNotificationActive();

  /// Asks Android 12+ for the exact-alarm permission. Best-effort:
  /// a denial just means the digest uses inexact scheduling.
  Future<void> requestExactAlarmsPermission();
}

/// Smallest Android notification id used for brain one-off
/// alerts (set_alert). Ids are allocated from a persisted
/// counter above this base so undo can cancel the exact alert.
const int kOneOffAlertIdBase = 4000;

/// One-off camera alerts (AI brain set_alert, Phase 1). A
/// separate seam from [NotificationGateway] so existing gateway
/// fakes and callers are untouched; [LocalNotifications]
/// implements both.
abstract class OneOffAlertScheduler {
  /// Schedules a single notification at [when] (device-local).
  /// Returns the notification id, for cancellation/undo.
  Future<int> scheduleOneOffAlert({
    required String cameraName,
    required DateTime when,
  });

  /// Phase 2 departure reminder ("time to leave for ...").
  /// Same id counter and channel as one-off alerts, so undo
  /// cancels it through [cancelOneOffAlert].
  Future<int> scheduleDepartureAlert({
    required String destinationName,
    required DateTime when,
  });

  Future<void> cancelOneOffAlert(int notificationId);
}

/// Route-watch alerts. A separate seam from [NotificationGateway]
/// so existing gateway fakes and callers are untouched;
/// [LocalNotifications] implements it, and the background run
/// checks for it before delivering.
abstract class RouteWatchNotifier {
  Future<void> showRouteWatchAlert({
    required String routeId,
    required String title,
    required String body,
  });
}

class LocalNotifications
    implements NotificationGateway, OneOffAlertScheduler, RouteWatchNotifier {
  LocalNotifications([FlutterLocalNotificationsPlugin? plugin])
    : _plugin = plugin ?? FlutterLocalNotificationsPlugin();

  final FlutterLocalNotificationsPlugin _plugin;
  bool _timeZoneInitialized = false;

  /// Loads the IANA timezone database and sets the device-local zone.
  /// Must run before any zoned scheduling, in the foreground app and
  /// in the background isolate alike (each isolate initialises once).
  /// Failures are swallowed: scheduling then falls back to UTC, which
  /// is still a daily 07:00 — just in the wrong zone — rather than
  /// crashing the caller.
  static Future<void> initTimeZone() async {
    try {
      tz.initializeTimeZones();
      final info = await FlutterTimezone.getLocalTimezone();
      tz.setLocalLocation(tz.getLocation(info.identifier));
    } catch (_) {
      // Leave tz.local at its default; scheduling still works.
    }
  }

  /// Idempotent per instance: safe to call before scheduling from
  /// any isolate that has not initialised the timezone yet.
  Future<void> ensureTimeZone() async {
    if (_timeZoneInitialized) return;
    await initTimeZone();
    _timeZoneInitialized = true;
  }

  /// Creates the channels and registers the plugin. Does NOT request
  /// any permission — that happens from Settings, on a user gesture.
  Future<void> init() async {
    const androidSettings = AndroidInitializationSettings(
      '@mipmap/ic_launcher',
    );
    const settings = InitializationSettings(android: androidSettings);
    await _plugin.initialize(settings: settings);
    final android = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    // One channel per alert kind, each with its own sound file
    // (res/raw, name without extension).
    const channels = [
      (
        kProximityChannelId,
        'High-risk camera nearby',
        'A HIGH-risk camera is within range',
        Importance.high,
        'proximity_alert',
      ),
      (
        kSpikeChannelId,
        'Spike in the morning digest',
        'A saved camera is spiking above its 7-day mean',
        Importance.high,
        'spike_alert',
      ),
      (
        kAreaChannelId,
        'High-risk camera in a watched area',
        'A HIGH camera is inside a watched area',
        Importance.high,
        'area_alert',
      ),
      (
        kRouteWatchChannelId,
        'Route watch alert',
        'A watched route got riskier before departure',
        Importance.high,
        'spike_alert',
      ),
      (
        kDailyDigestChannelId,
        'Redunator morning digest',
        'Daily risk summary for saved intersections',
        Importance.defaultImportance,
        'digest_morning',
      ),
      (
        kWeeklyDigestChannelId,
        'Redunator weekly digest',
        'Sunday review of the saved intersections’ week',
        Importance.defaultImportance,
        'digest_weekly',
      ),
    ];
    for (final (id, name, description, importance, sound) in channels) {
      await android?.createNotificationChannel(
        AndroidNotificationChannel(
          id,
          name,
          description: description,
          importance: importance,
          sound: RawResourceAndroidNotificationSound(sound),
        ),
      );
    }
    // Retire the pre-apk-16 shared channels so they stop showing in
    // system settings. Safe to call when they were never created.
    await android?.deleteNotificationChannel(channelId: kLegacyAlertChannelId);
    await android?.deleteNotificationChannel(channelId: kLegacyDigestChannelId);
  }

  AndroidFlutterLocalNotificationsPlugin? get _android => _plugin
      .resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin
      >();

  @override
  Future<void> showBackgroundAlert({
    required String cameraId,
    required String intersection,
    required double distanceM,
    required String band,
    required double dailyPrediction,
  }) async {
    final id = kBackgroundAlertIdBase + (cameraId.hashCode.abs() % 100000);
    await _plugin.show(
      id: id,
      title: 'High-risk camera nearby',
      body:
          '$intersection — ${dailyPrediction.toStringAsFixed(1)}/day '
          '($band), ${_formatDistance(distanceM)} away. Estimates.',
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(
          kProximityChannelId,
          'High-risk camera nearby',
          channelDescription: 'A HIGH-risk camera is within range',
          importance: Importance.high,
          priority: Priority.high,
          sound: const RawResourceAndroidNotificationSound('proximity_alert'),
        ),
      ),
    );
  }

  @override
  Future<void> showNow({
    required String title,
    required String body,
    bool hasSpike = false,
    bool weekly = false,
  }) async {
    // Route the test digest to the channel matching its kind, so
    // the sound heard is the sound the real digest will make.
    var channelId = kDailyDigestChannelId;
    var channelName = 'Redunator morning digest';
    var channelDescription = 'Daily risk summary for saved intersections';
    var sound = 'digest_morning';
    var importance = Importance.defaultImportance;
    if (weekly) {
      channelId = kWeeklyDigestChannelId;
      channelName = 'Redunator weekly digest';
      channelDescription = 'Sunday review of the saved intersections’ week';
      sound = 'digest_weekly';
    } else if (hasSpike) {
      channelId = kSpikeChannelId;
      channelName = 'Spike in the morning digest';
      channelDescription = 'A saved camera is spiking above its 7-day mean';
      sound = 'spike_alert';
      importance = Importance.high;
    }
    await _plugin.show(
      id: kDigestNotificationId,
      title: title,
      body: body,
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(
          channelId,
          channelName,
          channelDescription: channelDescription,
          importance: importance,
          priority: Priority.defaultPriority,
          sound: RawResourceAndroidNotificationSound(sound),
          // BigText so the multi-line digest is fully readable when
          // the notification is expanded.
          styleInformation: BigTextStyleInformation(body),
        ),
      ),
    );
  }

  @override
  Future<void> showWeeklyNow({
    required String title,
    required String body,
  }) async {
    // Own id (1002) and own channel: unlike showNow(weekly: true),
    // this never touches the daily digest (id 1001) in the shade.
    await _plugin.show(
      id: kWeeklyDigestNotificationId,
      title: title,
      body: body,
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(
          kWeeklyDigestChannelId,
          'Redunator weekly digest',
          channelDescription: 'Sunday review of the saved intersections’ week',
          importance: Importance.defaultImportance,
          priority: Priority.defaultPriority,
          sound: const RawResourceAndroidNotificationSound('digest_weekly'),
          styleInformation: BigTextStyleInformation(body),
        ),
      ),
    );
  }

  @override
  Future<void> scheduleDailyDigest({
    required String title,
    required String body,
    required int hour,
    int minute = 0,
    bool hasSpike = false,
  }) async {
    await ensureTimeZone();
    final now = tz.TZDateTime.now(tz.local);
    var scheduled = tz.TZDateTime(
      tz.local,
      now.year,
      now.month,
      now.day,
      hour,
      minute,
    );
    if (!scheduled.isAfter(now)) {
      scheduled = scheduled.add(const Duration(days: 1));
    }
    final exact = await canScheduleExactAlarms();
    final channelId = hasSpike ? kSpikeChannelId : kDailyDigestChannelId;
    final channelName = hasSpike
        ? 'Spike in the morning digest'
        : 'Redunator morning digest';
    final channelDescription = hasSpike
        ? 'A saved camera is spiking above its 7-day mean'
        : 'Daily risk summary for saved intersections';
    final sound = hasSpike ? 'spike_alert' : 'digest_morning';
    await _plugin.zonedSchedule(
      id: kDigestNotificationId,
      title: title,
      body: body,
      scheduledDate: scheduled,
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(
          channelId,
          channelName,
          channelDescription: channelDescription,
          importance: hasSpike ? Importance.high : Importance.defaultImportance,
          priority: Priority.defaultPriority,
          sound: RawResourceAndroidNotificationSound(sound),
          // BigText so the multi-line digest is fully readable when
          // the notification is expanded.
          styleInformation: BigTextStyleInformation(body),
        ),
      ),
      androidScheduleMode: exact
          ? AndroidScheduleMode.exactAllowWhileIdle
          : AndroidScheduleMode.inexactAllowWhileIdle,
      matchDateTimeComponents: DateTimeComponents.time,
    );
  }

  @override
  Future<void> cancelDigest() => _plugin.cancel(id: kDigestNotificationId);

  @override
  Future<void> showAreaAlert({
    required String areaId,
    required String areaName,
    required String body,
  }) async {
    final id = kAreaAlertIdBase + (areaId.hashCode.abs() % 100000);
    await _plugin.show(
      id: id,
      title: 'High-risk camera in $areaName',
      body: body,
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(
          kAreaChannelId,
          'High-risk camera in a watched area',
          channelDescription: 'A HIGH camera is inside a watched area',
          importance: Importance.high,
          priority: Priority.high,
          sound: const RawResourceAndroidNotificationSound('area_alert'),
          styleInformation: BigTextStyleInformation(body),
        ),
      ),
    );
  }

  @override
  Future<void> showRouteWatchAlert({
    required String routeId,
    required String title,
    required String body,
  }) async {
    final id = kRouteWatchAlertIdBase + (routeId.hashCode.abs() % 100000);
    await _plugin.show(
      id: id,
      title: title,
      body: body,
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(
          kRouteWatchChannelId,
          'Route watch alert',
          channelDescription: 'A watched route got riskier before departure',
          importance: Importance.high,
          priority: Priority.high,
          sound: const RawResourceAndroidNotificationSound('spike_alert'),
          styleInformation: BigTextStyleInformation(body),
        ),
      ),
    );
  }

  @override
  Future<void> scheduleWeeklyDigest({
    required String title,
    required String body,
    required int weekday,
    required int hour,
    int minute = 0,
  }) async {
    await ensureTimeZone();
    final now = tz.TZDateTime.now(tz.local);
    var scheduled = tz.TZDateTime(
      tz.local,
      now.year,
      now.month,
      now.day,
      hour,
      minute,
    );
    // Advance to the next occurrence of the requested weekday.
    var daysAhead = (weekday - scheduled.weekday) % 7;
    scheduled = scheduled.add(Duration(days: daysAhead));
    if (!scheduled.isAfter(now)) {
      scheduled = scheduled.add(const Duration(days: 7));
    }
    final exact = await canScheduleExactAlarms();
    await _plugin.zonedSchedule(
      id: kWeeklyDigestNotificationId,
      title: title,
      body: body,
      scheduledDate: scheduled,
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(
          kWeeklyDigestChannelId,
          'Redunator weekly digest',
          channelDescription: 'Sunday review of the saved intersections’ week',
          importance: Importance.defaultImportance,
          priority: Priority.defaultPriority,
          sound: const RawResourceAndroidNotificationSound('digest_weekly'),
          styleInformation: BigTextStyleInformation(body),
        ),
      ),
      androidScheduleMode: exact
          ? AndroidScheduleMode.exactAllowWhileIdle
          : AndroidScheduleMode.inexactAllowWhileIdle,
      matchDateTimeComponents: DateTimeComponents.dayOfWeekAndTime,
    );
  }

  @override
  Future<void> cancelWeeklyDigest() =>
      _plugin.cancel(id: kWeeklyDigestNotificationId);

  @override
  Future<bool> requestNotificationPermission() async {
    final android = _android;
    if (android == null) return true;
    try {
      return await android.requestNotificationsPermission() ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Whether notifications are currently allowed (Android 13+).
  Future<bool> notificationsEnabled() async {
    final android = _android;
    if (android == null) return true;
    try {
      return await android.areNotificationsEnabled() ?? false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> canScheduleExactAlarms() async {
    final android = _android;
    if (android == null) return false;
    try {
      return await android.canScheduleExactNotifications() ?? false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<List<PendingNotificationSummary>> pendingDigestNotifications() async {
    try {
      final pending = await _plugin.pendingNotificationRequests();
      return pending
          .where(
            (r) =>
                r.id == kDigestNotificationId ||
                r.id == kWeeklyDigestNotificationId,
          )
          .map(
            (r) => PendingNotificationSummary(
              id: r.id,
              title: r.title,
              body: r.body,
            ),
          )
          .toList();
    } catch (_) {
      return [];
    }
  }

  @override
  Future<bool> isDigestNotificationActive() async {
    try {
      final active = await _plugin.getActiveNotifications();
      return active.any((n) => n.id == kDigestNotificationId);
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> isWeeklyDigestNotificationActive() async {
    try {
      final active = await _plugin.getActiveNotifications();
      return active.any((n) => n.id == kWeeklyDigestNotificationId);
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> requestExactAlarmsPermission() async {
    try {
      await _android?.requestExactAlarmsPermission();
    } catch (_) {
      // Denial just means inexact scheduling (see scheduleDailyDigest).
    }
  }

  @override
  Future<int> scheduleOneOffAlert({
    required String cameraName,
    required DateTime when,
  }) => _scheduleOneOff(
    title: 'Camera alert: $cameraName',
    body:
        'You asked to be alerted about $cameraName now. '
        'Open Redunator for today\'s risk estimate.',
    when: when,
  );

  @override
  Future<int> scheduleDepartureAlert({
    required String destinationName,
    required DateTime when,
  }) => _scheduleOneOff(
    title: 'Time to leave for $destinationName',
    body:
        'Your departure plan says leave now for $destinationName. '
        'Redunator advised the timing; Maps does the navigation.',
    when: when,
  );

  Future<int> _scheduleOneOff({
    required String title,
    required String body,
    required DateTime when,
  }) async {
    await ensureTimeZone();
    // Persisted counter: ids must not collide across restarts,
    // or undo could cancel the wrong alert.
    final prefs = await SharedPreferences.getInstance();
    final next =
        (prefs.getInt('one_off_alert_next_id') ?? kOneOffAlertIdBase) + 1;
    await prefs.setInt('one_off_alert_next_id', next);
    final exact = await canScheduleExactAlarms();
    await _plugin.zonedSchedule(
      id: next,
      title: title,
      body: body,
      scheduledDate: tz.TZDateTime.from(when, tz.local),
      notificationDetails: const NotificationDetails(
        android: AndroidNotificationDetails(
          kProximityChannelId,
          'High-risk camera nearby',
          channelDescription: 'A HIGH-risk camera is within range',
          importance: Importance.high,
          priority: Priority.high,
          sound: RawResourceAndroidNotificationSound('proximity_alert'),
        ),
      ),
      androidScheduleMode: exact
          ? AndroidScheduleMode.exactAllowWhileIdle
          : AndroidScheduleMode.inexactAllowWhileIdle,
    );
    return next;
  }

  @override
  Future<void> cancelOneOffAlert(int notificationId) =>
      _plugin.cancel(id: notificationId);

  static String _formatDistance(double metres) {
    if (metres >= 1000) return '${(metres / 1000).toStringAsFixed(2)} km';
    return '${metres.round()} m';
  }
}
