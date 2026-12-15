// Morning risk digest (Pro): a daily local notification at 07:00
// device-local time summarising today's predicted risk for the
// user's SAVED intersections, plus the safest time to leave (from
// the same hourly-curve math as the Route tab's safest-departure).
// All values are ESTIMATES and the text says so. Local only — no
// Firebase/FCM, no server push: the phone fetches the predictions
// itself and schedules the notification with flutter_local_notifications.
// Pro-gated: only scheduled while isPro (and the digest toggle) is
// on; cancelled when Pro turns off. No saved intersections -> the
// digest says so and suggests saving some (never an empty digest).
//
// The saved list is read from SharedPreferences (the persisted source
// of truth) so the same path works from the foreground app and from
// the WorkManager background task, which also refreshes the digest
// after a reboot.
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../api/client.dart';
import 'local_notifications.dart';
import 'route_risk.dart';
import 'saved_service.dart';
import 'trend_analysis.dart';
import 'weekly_report.dart';

/// Default digest time, device-local. The user can change it in
/// Settings (AppSettings.digestHour/digestMinute, same prefs keys);
/// every scheduling path reads the chosen time from prefs so the
/// background isolate honours it too.
const int kDigestHour = 7;
const int kDigestMinute = 0;

/// SharedPreferences keys for the user-chosen digest time.
/// AppSettings mirrors these keys.
const String kDigestHourKey = 'morning_digest_hour';
const String kDigestMinuteKey = 'morning_digest_minute';

/// The user-chosen digest time from prefs, validated; 07:00 default
/// when unset or out of range (a corrupt value must never break
/// scheduling — the v43-proven 07:00 path is the fallback).
({int hour, int minute}) digestTimeFromPrefs(SharedPreferences prefs) {
  final hour = prefs.getInt(kDigestHourKey);
  final minute = prefs.getInt(kDigestMinuteKey);
  return (
    hour: (hour != null && hour >= 0 && hour <= 23) ? hour : kDigestHour,
    minute: (minute != null && minute >= 0 && minute <= 59)
        ? minute
        : kDigestMinute,
  );
}

/// Next occurrence of [hour]:[minute] strictly after [now].
DateTime nextDigestTime(DateTime now, int hour, int minute) {
  var d = DateTime(now.year, now.month, now.day, hour, minute);
  if (!d.isAfter(now)) d = d.add(const Duration(days: 1));
  return d;
}

/// Backup-delivery window for a digest at [hour]:[minute]: the
/// WorkManager run may post the digest itself from 5 minutes after
/// the digest time until 2 hours after it (the old fixed 07:05-09:00
/// window, generalised). Returns the digest's own date when [at] is
/// inside the window — which may be yesterday for a late-night digest
/// time — else null. The date keys the one-backup-per-digest dedupe.
DateTime? backupDigestDate(DateTime at, int hour, int minute) {
  var digest = DateTime(at.year, at.month, at.day, hour, minute);
  if (at.isBefore(digest)) digest = digest.subtract(const Duration(days: 1));
  final since = at.difference(digest);
  if (since >= const Duration(minutes: kDigestBackupWindowStartMinutes) &&
      since < const Duration(hours: 2)) {
    return digest;
  }
  return null;
}

/// Weekly digest: Sunday at the user-chosen digest time (default
/// 07:00), so Sunday keeps its double digest (daily + weekly).
const int kWeeklyDigestWeekday = DateTime.sunday;
const int kWeeklyDigestHour = 7;

/// SharedPreferences key holding the date (yyyy-MM-dd, device-local)
/// of the Sunday the weekly digest was last scheduled for.
/// Scheduling is skipped while the stored date is the upcoming
/// Sunday, so app starts and background runs do not re-fetch every
/// time.
const String kWeeklyDigestScheduledDateKey = 'weekly_digest_scheduled_date';

/// SharedPreferences key for the weekly digest toggle (AppSettings
/// mirrors this key; the background isolate reads it directly).
const String kWeeklyDigestEnabledKey = 'weekly_digest_enabled';

/// Date of the next [weekday] at [hour] (device-local), strictly
/// after [now].
DateTime nextWeekday(DateTime now, int weekday, int hour, [int minute = 0]) {
  var d = DateTime(now.year, now.month, now.day, hour, minute);
  final daysAhead = (weekday - d.weekday) % 7;
  d = d.add(Duration(days: daysAhead));
  if (!d.isAfter(now)) d = d.add(const Duration(days: 7));
  return d;
}

/// How many saved cameras the digest lists before collapsing the
/// rest into an "and N more" line (notification bodies are short).
const int kDigestMaxRows = 3;

/// SharedPreferences key holding the date (yyyy-MM-dd, device-local)
/// the digest was last scheduled for. Scheduling is skipped while
/// the stored date is today, so app starts and background runs do
/// not re-fetch every time.
const String kDigestScheduledDateKey = 'morning_digest_scheduled_date';

/// The "hour:minute" today's digest was scheduled for, so a digest
/// time change is noticed by the next ensureScheduled even without
/// force.
const String kDigestScheduledTimeKey = 'morning_digest_scheduled_time';

/// SharedPreferences key for the digest toggle (AppSettings mirrors
/// this key; the background isolate reads it directly).
const String kDigestEnabledKey = 'morning_digest_enabled';

/// SharedPreferences key holding the last digest-schedule attempt as
/// JSON (see [DigestScheduleAttempt]). Written on every
/// [MorningDigestService.ensureScheduled] call — including skips and
/// cancellations — so the Settings diagnostics can show what the
/// scheduler actually did, instead of guessing after a missed 07:00.
const String kDigestLastScheduleAttemptKey =
    'morning_digest_last_schedule_attempt';

/// SharedPreferences key holding the date (yyyy-MM-dd, device-local)
/// the backup delivery (v34) last posted the digest. One backup
/// post per day, ever — the delivered-date marker is what stops the
/// 15-minute WorkManager task posting the digest again on its next
/// run.
const String kDigestBackupDeliveredDateKey = 'morning_digest_delivered_date';

/// SharedPreferences key holding the date (yyyy-MM-dd, device-local)
/// the weekly backup delivery (v35) last posted the weekly digest.
/// One weekly backup post per Sunday, ever — same role as
/// [kDigestBackupDeliveredDateKey], for the weekly digest.
const String kWeeklyDigestBackupDeliveredDateKey =
    'weekly_digest_delivered_date';

/// Backup-delivery window (device-local, v34): the WorkManager run
/// posts the digest itself when it runs in this window and the 07:00
/// alarm missed. Starts 5 minutes after 07:00 (apk-42; was 15) so
/// the alarm has time to land first while a rescue still lands
/// close to 07:00; ends at 09:00 — a digest after that is stale,
/// not morning.
const int kDigestBackupWindowStartMinutes = 5;

/// One recorded digest-schedule attempt. [outcome] is 'scheduled',
/// 'skipped' (already scheduled today), 'cancelled' (not Pro or the
/// toggle is off) or 'failed' (the schedule call threw). [exact] is
/// true when the alarm went out exact, false when inexact, null when
/// no scheduling was attempted. [scheduledFor] is the next 07:00
/// device-local time the digest was scheduled for ('scheduled' and
/// 'failed' outcomes only). [error] carries the schedule failure,
/// if any.
class DigestScheduleAttempt {
  const DigestScheduleAttempt({
    required this.attemptedAt,
    required this.outcome,
    required this.exact,
    required this.scheduledFor,
    required this.error,
  });

  final DateTime attemptedAt;
  final String outcome;
  final bool? exact;
  final DateTime? scheduledFor;
  final String? error;

  Map<String, dynamic> toJson() => {
    'attemptedAt': attemptedAt.toIso8601String(),
    'outcome': outcome,
    'exact': exact,
    'scheduledFor': scheduledFor?.toIso8601String(),
    'error': error,
  };

  /// Null when the stored JSON is missing, malformed, or lacks the
  /// required fields — a corrupt record must never break the
  /// diagnostics.
  static DigestScheduleAttempt? fromJson(String raw) {
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      final attemptedAt = DateTime.tryParse(
        map['attemptedAt'] as String? ?? '',
      );
      final outcome = map['outcome'] as String?;
      if (attemptedAt == null || outcome == null) return null;
      return DigestScheduleAttempt(
        attemptedAt: attemptedAt,
        outcome: outcome,
        exact: map['exact'] as bool?,
        scheduledFor: map['scheduledFor'] == null
            ? null
            : DateTime.tryParse(map['scheduledFor'] as String),
        error: map['error'] as String?,
      );
    } catch (_) {
      return null;
    }
  }
}

/// Device-local calendar date as yyyy-MM-dd. Shared with the
/// background-alert dedupe (one alert per camera per day).
String dateKey(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

class DigestRow {
  DigestRow({
    required this.name,
    required this.dailyPrediction,
    required this.band,
    required this.isSpike,
  });

  final String name;
  final double dailyPrediction;

  /// Daily band: LOW / MEDIUM / HIGH.
  final String band;

  /// Today is >1.5x this camera's 7-day mean observed violations
  /// (see trend_analysis.isSpike).
  final bool isSpike;
}

/// Pure digest-body builder (unit-tested). Rows are in saved order;
/// only the first [kDigestMaxRows] are listed. The safest-departure
/// line and the estimates label are always present when the inputs
/// allow them.
String buildDigestText({
  required List<DigestRow> rows,
  required SafestDeparture? safest,
}) {
  final lines = <String>[];
  for (final row in rows.take(kDigestMaxRows)) {
    lines.add(
      '${row.name}: ${row.dailyPrediction.toStringAsFixed(1)}/day '
      '${row.band}${row.isSpike ? ' — SPIKE' : ''}',
    );
  }
  if (rows.length > kDigestMaxRows) {
    lines.add('…and ${rows.length - kDigestMaxRows} more saved cameras');
  }
  if (safest != null) {
    lines.add(
      'Safest to leave: ${safest.hour.toString().padLeft(2, '0')}:00 '
      '(estimates)',
    );
  }
  lines.add('Daily risk is an estimate.');
  return lines.join('\n');
}

/// The digest body when the user has no saved intersections: a
/// prompt, not an empty digest.
String buildNoSavedDigestText() =>
    'No saved intersections yet — save the cameras on your route and '
    'tomorrow’s digest will show their risk for the day.';

/// The digest body when today's predictions could not be fetched:
/// honest about the miss, never an empty digest, and never stale
/// numbers presented as today's.
String fallbackDigestText() =>
    'Couldn’t fetch today’s risk — open the app to check your saved cameras.';

class MorningDigestService {
  MorningDigestService({NotificationGateway? notifications})
    : _notifications = notifications ?? LocalNotifications();

  final NotificationGateway _notifications;

  /// (Re)schedules the 07:00 digest when Pro is on and the digest
  /// toggle is on; cancels it otherwise. Fetches today's predictions
  /// for the saved cameras and builds the body, so the scheduled
  /// notification carries fresh data. Skips the fetch when today's
  /// digest is already scheduled, unless [force] is set (e.g. after
  /// a save/unsave changes the list). Failures are swallowed: a
  /// missed refresh just leaves yesterday's scheduled digest in
  /// place (or none), it never crashes the app or the background
  /// task. Every call records an attempt (see
  /// [DigestScheduleAttempt]) so a missed 07:00 is diagnosable from
  /// the Settings screen instead of a guess.
  Future<void> ensureScheduled({
    required RedunatorApiClient client,
    required bool isPro,
    required bool enabled,
    DateTime? now,
    bool force = false,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final at = now ?? DateTime.now();
    final today = dateKey(at);
    if (!isPro || !enabled) {
      await _cancel(prefs);
      await _recordAttempt(
        prefs,
        DigestScheduleAttempt(
          attemptedAt: at,
          outcome: 'cancelled',
          exact: null,
          scheduledFor: null,
          error: null,
        ),
      );
      return;
    }
    final time = digestTimeFromPrefs(prefs);
    // Skip only when today's digest was scheduled for the CURRENT
    // chosen time — after a time change the old alarm must be
    // replaced even without force.
    if (!force &&
        prefs.getString(kDigestScheduledDateKey) == today &&
        prefs.getString(kDigestScheduledTimeKey) ==
            '${time.hour}:${time.minute}') {
      await _recordAttempt(
        prefs,
        DigestScheduleAttempt(
          attemptedAt: at,
          outcome: 'skipped',
          exact: null,
          scheduledFor: null,
          error: null,
        ),
      );
      return;
    }
    // Fetch first: a failed fetch must not leave tomorrow with no
    // digest at all, so the schedule below runs either way — with
    // fresh numbers when the fetch worked, with the honest fallback
    // body when it did not. The next app start / background run
    // retries with fresh data.
    ({String body, bool hasSpike})? built;
    try {
      final saved = _readSaved(prefs);
      built = saved.isEmpty
          ? (body: buildNoSavedDigestText(), hasSpike: false)
          : await _buildDigestBody(client, saved, at);
    } catch (_) {
      built = null;
    }
    // The next 07:00 device-local — what scheduleDailyDigest aims
    // at — so the attempt record carries the scheduled-for time the
    // plugin itself does not report back.
    final scheduledFor = nextDigestTime(at, time.hour, time.minute);
    bool? exact;
    try {
      exact = await _notifications.canScheduleExactAlarms();
    } catch (_) {
      exact = null;
    }
    try {
      await _notifications.scheduleDailyDigest(
        title: 'Redunator morning digest',
        body: built?.body ?? fallbackDigestText(),
        hour: time.hour,
        minute: time.minute,
        // A digest containing a spike sounds the spike alert
        // instead of the gentle morning one.
        hasSpike: built?.hasSpike ?? false,
      );
      await prefs.setString(kDigestScheduledDateKey, today);
      await prefs.setString(
        kDigestScheduledTimeKey,
        '${time.hour}:${time.minute}',
      );
      await _recordAttempt(
        prefs,
        DigestScheduleAttempt(
          attemptedAt: at,
          outcome: 'scheduled',
          exact: exact,
          scheduledFor: scheduledFor,
          error: null,
        ),
      );
    } catch (e) {
      // Leave any previously scheduled digest alone; retry on the
      // next app start / background run. The failure is recorded so
      // the Settings diagnostics can show it.
      await _recordAttempt(
        prefs,
        DigestScheduleAttempt(
          attemptedAt: at,
          outcome: 'failed',
          exact: exact,
          scheduledFor: scheduledFor,
          error: e.toString(),
        ),
      );
    }
  }

  /// Persists one schedule attempt for the Settings diagnostics.
  /// Best-effort only: a diagnostics write must never break
  /// scheduling.
  Future<void> _recordAttempt(
    SharedPreferences prefs,
    DigestScheduleAttempt attempt,
  ) async {
    try {
      await prefs.setString(
        kDigestLastScheduleAttemptKey,
        jsonEncode(attempt.toJson()),
      );
    } catch (_) {}
  }

  /// The last recorded schedule attempt, if any. Null when nothing
  /// has been recorded yet or the stored JSON is unreadable.
  Future<DigestScheduleAttempt?> lastScheduleAttempt() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(kDigestLastScheduleAttemptKey);
    if (raw == null) return null;
    return DigestScheduleAttempt.fromJson(raw);
  }

  /// The date (yyyy-MM-dd, device-local) the digest was last
  /// scheduled for, if any.
  Future<String?> lastScheduledDate() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(kDigestScheduledDateKey);
  }

  /// Digest notifications still pending with the plugin (daily 1001,
  /// weekly 1002), for the Settings diagnostics.
  Future<List<PendingNotificationSummary>> pendingDigestNotifications() =>
      _notifications.pendingDigestNotifications();

  /// Exact-alarm permission state, for the Settings diagnostics.
  Future<bool> exactAlarmsAllowed() =>
      _notifications.canScheduleExactAlarms();

  /// Backup delivery for the 07:00 digest (v34): the exact
  /// AlarmManager alarm never posted on Gabriel's phone (scheduled
  /// + exact + allowed, phone on and charged, still no 07:00
  /// notification on Nov 26, 27 or 28, and both digests arrived
  /// only via this backup at 07:21 on Dec 13, 2026). Root cause
  /// found in apk-42: AndroidManifest.xml never declared the
  /// plugin's ScheduledNotificationReceiver (required since
  /// flutter_local_notifications v16), so the alarm's broadcast
  /// went nowhere. The receiver is declared now; this backup
  /// stays as the safety net for OEM battery policies. Dedupe —
  /// no duplicate by design:
  /// - only inside the 07:05–09:00 window (the alarm has had 5
  ///   minutes to land; a digest after 09:00 is stale, not morning);
  /// - skipped when notification id 1001 is already active in the
  ///   shade (the alarm delivered, or a previous backup did);
  /// - skipped when today's date is already recorded as delivered.
  /// Posts with the same id (1001) and title as the scheduled
  /// digest, so even a late alarm would replace this notification,
  /// never duplicate it. Returns true when the backup posted.
  /// Failures are swallowed: a missed backup just means no digest
  /// this morning, it never breaks the background run.
  Future<bool> deliverBackupIfMissed({
    required RedunatorApiClient client,
    required bool enabled,
    DateTime? now,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final at = now ?? DateTime.now();
    if (!enabled) return false;
    final time = digestTimeFromPrefs(prefs);
    final digestDate = backupDigestDate(at, time.hour, time.minute);
    if (digestDate == null) return false;
    final today = dateKey(digestDate);
    if (prefs.getString(kDigestBackupDeliveredDateKey) == today) {
      return false;
    }
    try {
      if (await _notifications.isDigestNotificationActive()) return false;
    } catch (_) {
      // The lookup failed; fall through to the delivered-date
      // marker — posting with the same id replaces, never
      // duplicates, the alarm's notification.
    }
    ({String body, bool hasSpike})? built;
    try {
      final saved = _readSaved(prefs);
      built = saved.isEmpty
          ? (body: buildNoSavedDigestText(), hasSpike: false)
          : await _buildDigestBody(client, saved, at);
    } catch (_) {
      built = null;
    }
    try {
      await _notifications.showNow(
        title: 'Redunator morning digest',
        body: built?.body ?? fallbackDigestText(),
        hasSpike: built?.hasSpike ?? false,
      );
      await prefs.setString(kDigestBackupDeliveredDateKey, today);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// The date (yyyy-MM-dd, device-local) the backup delivery last
  /// posted the digest, if any — for the Settings diagnostics.
  Future<String?> lastBackupDeliveredDate() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(kDigestBackupDeliveredDateKey);
  }

  /// Backup delivery for the Sunday 07:00 weekly digest (v35): the
  /// same story as the daily backup (v34) — the 07:00 AlarmManager
  /// alarm is proven not to fire on Gabriel's phone, and on Sun Nov
  /// 29, 2026 the daily arrived at 07:18 through the backup while
  /// the weekly never arrived at all, because v34's backup only
  /// posts the daily (id 1001). Same dedupe as the daily backup,
  /// plus a Sunday-only gate:
  /// - only on Sundays, inside the 07:05–09:00 window;
  /// - skipped when notification id 1002 is already active in the
  ///   shade (the alarm delivered, or a previous backup did);
  /// - skipped when this Sunday's date is already recorded as
  ///   delivered.
  /// Posts with id 1002 (via showWeeklyNow) and the weekly title,
  /// so it never replaces the daily digest in the shade. Returns
  /// true when the backup posted. Failures are swallowed: a missed
  /// backup just means no weekly digest this Sunday, it never
  /// breaks the background run.
  Future<bool> deliverWeeklyBackupIfMissed({
    required RedunatorApiClient client,
    required bool isExclusive,
    required bool enabled,
    DateTime? now,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final at = now ?? DateTime.now();
    if (!isExclusive || !enabled) return false;
    final time = digestTimeFromPrefs(prefs);
    final digestDate = backupDigestDate(at, time.hour, time.minute);
    if (digestDate == null || digestDate.weekday != DateTime.sunday) {
      return false;
    }
    final today = dateKey(digestDate);
    if (prefs.getString(kWeeklyDigestBackupDeliveredDateKey) == today) {
      return false;
    }
    try {
      if (await _notifications.isWeeklyDigestNotificationActive()) {
        return false;
      }
    } catch (_) {
      // The lookup failed; fall through to the delivered-date
      // marker — posting with the same id replaces, never
      // duplicates, the alarm's notification.
    }
    String? body;
    try {
      final saved = _readSaved(prefs);
      body = saved.isEmpty
          ? 'No saved intersections yet — save the cameras on your '
                'route and the Sunday digest will review their week.'
          : await _buildWeeklyBody(client, saved);
    } catch (_) {
      body = null;
    }
    try {
      await _notifications.showWeeklyNow(
        title: 'Redunator weekly digest',
        body:
            body ??
            'Couldn’t fetch this week’s review — open the app to check your saved cameras.',
      );
      await prefs.setString(kWeeklyDigestBackupDeliveredDateKey, today);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// The date (yyyy-MM-dd, device-local) the weekly backup delivery
  /// last posted the weekly digest, if any — for the Settings
  /// diagnostics.
  Future<String?> lastWeeklyBackupDeliveredDate() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(kWeeklyDigestBackupDeliveredDateKey);
  }

  /// Builds the digest with live data and shows it immediately
  /// (Settings "Send test digest" button). Returns false when the
  /// predictions could not be fetched (e.g. offline).
  Future<bool> sendTestDigest({
    required RedunatorApiClient client,
    DateTime? now,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = _readSaved(prefs);
      final built = saved.isEmpty
          ? (body: buildNoSavedDigestText(), hasSpike: false)
          : await _buildDigestBody(client, saved, now ?? DateTime.now());
      await _notifications.showNow(
        title: 'Redunator morning digest (test)',
        body: built.body,
        hasSpike: built.hasSpike,
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  /// (Re)schedules the Sunday 07:00 weekly digest when Exclusive is
  /// on and the weekly toggle is on; cancels it otherwise. Same
  /// pattern as the daily digest: fetch once per week (the stored
  /// Sunday date guards it), build the body from the saved cameras'
  /// trends, and schedule the repeating weekly notification.
  Future<void> ensureWeeklyScheduled({
    required RedunatorApiClient client,
    required bool isExclusive,
    required bool enabled,
    DateTime? now,
    bool force = false,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final at = now ?? DateTime.now();
    if (!isExclusive || !enabled) {
      await _cancelWeekly(prefs);
      return;
    }
    final time = digestTimeFromPrefs(prefs);
    final nextSunday = nextWeekday(
      at,
      kWeeklyDigestWeekday,
      time.hour,
      time.minute,
    );
    final key = '${dateKey(nextSunday)} ${time.hour}:${time.minute}';
    if (!force && prefs.getString(kWeeklyDigestScheduledDateKey) == key) {
      return;
    }
    // Same pattern as the daily digest: a failed fetch schedules the
    // honest fallback instead of leaving the Sunday digest unscheduled.
    String? body;
    try {
      final saved = _readSaved(prefs);
      body = saved.isEmpty
          ? 'No saved intersections yet — save the cameras on your '
                'route and the Sunday digest will review their week.'
          : await _buildWeeklyBody(client, saved);
    } catch (_) {
      body = null;
    }
    try {
      await _notifications.scheduleWeeklyDigest(
        title: 'Redunator weekly digest',
        body: body ?? 'Couldn’t fetch this week’s review — open the app to check your saved cameras.',
        weekday: kWeeklyDigestWeekday,
        hour: time.hour,
        minute: time.minute,
      );
      await prefs.setString(kWeeklyDigestScheduledDateKey, key);
    } catch (_) {
      // Leave any previously scheduled weekly digest alone.
    }
  }

  /// Builds the weekly digest with live data and shows it
  /// immediately (Settings "Send test weekly digest" button).
  Future<bool> sendTestWeeklyDigest({
    required RedunatorApiClient client,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = _readSaved(prefs);
      final body = saved.isEmpty
          ? 'No saved intersections yet — save the cameras on your '
                'route and the Sunday digest will review their week.'
          : await _buildWeeklyBody(client, saved);
      await _notifications.showNow(
        title: 'Redunator weekly digest (test)',
        body: body,
        weekly: true,
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _cancelWeekly(SharedPreferences prefs) async {
    try {
      await _notifications.cancelWeeklyDigest();
    } catch (_) {}
    await prefs.remove(kWeeklyDigestScheduledDateKey);
  }

  /// One trends fetch per saved camera, summarised into the weekly
  /// digest body (see weekly_report.dart).
  Future<String> _buildWeeklyBody(
    RedunatorApiClient client,
    List<SavedIntersection> saved,
  ) async {
    final summaries = <WeeklyCameraSummary>[];
    await Future.wait(
      saved.map((s) async {
        try {
          final trends = await client.getViolationTrends(cameraId: s.cameraId);
          final summary = weeklySummary(
            name: s.intersection,
            days: trends.days,
          );
          if (summary != null) summaries.add(summary);
        } catch (_) {
          // One camera failing must not kill the digest.
        }
      }),
    );
    return buildWeeklyDigestText(summaries: summaries);
  }

  Future<void> _cancel(SharedPreferences prefs) async {
    try {
      await _notifications.cancelDigest();
    } catch (_) {
      // Cancelling is best-effort; the stored date is cleared
      // regardless so the next ensureScheduled re-schedules.
    }
    await prefs.remove(kDigestScheduledDateKey);
  }

  List<SavedIntersection> _readSaved(SharedPreferences prefs) {
    final raw = prefs.getString(SavedService.prefsKey);
    if (raw == null) return [];
    try {
      return (jsonDecode(raw) as List)
          .map((e) => SavedIntersection.fromJson(e as Map<String, dynamic>))
          .where((s) => s.cameraId.isNotEmpty)
          .toList();
    } catch (_) {
      return [];
    }
  }

  /// One batch prediction for all saved cameras, spike flags from
  /// each listed camera's 7-day trend (best-effort, skipped on
  /// failure), and the safest departure hour across the saved
  /// cameras' hourly curves (reuse of route_risk.dart). Returns the
  /// body plus whether any listed row is a spike — the scheduler
  /// uses that to pick the spike alert sound.
  Future<({String body, bool hasSpike})> _buildDigestBody(
    RedunatorApiClient client,
    List<SavedIntersection> saved,
    DateTime now,
  ) async {
    final batch = await client.predictRiskBatch(
      saved.map((s) => {'camera_id': s.cameraId}).toList(),
    );
    final preds = {for (final p in batch.results) p.cameraId: p};
    final rows = <DigestRow>[];
    for (final s in saved) {
      final p = preds[s.cameraId];
      if (p == null) continue;
      var spike = false;
      // Spike flags only matter for the rows actually shown.
      if (rows.length < kDigestMaxRows) {
        try {
          final trends = await client.getViolationTrends(cameraId: s.cameraId);
          spike = isSpike(
            p.dailyPrediction,
            meanObservedWindow(trends.days, 7),
          );
        } catch (_) {
          // Best-effort: no spike flag rather than no digest.
        }
      }
      rows.add(
        DigestRow(
          name: s.intersection,
          dailyPrediction: p.dailyPrediction,
          band: p.riskLevel,
          isSpike: spike,
        ),
      );
    }
    final prefs = await SharedPreferences.getInstance();
    final safest = safestDepartureHour(
      predictions: preds,
      cameraIds: saved.map((s) => s.cameraId).toList(),
      currentHour: digestTimeFromPrefs(prefs).hour,
    );
    return (
      body: buildDigestText(rows: rows, safest: safest),
      hasSpike: rows.any((r) => r.isSpike),
    );
  }
}
