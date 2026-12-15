// Redunator — Chicago red-light-camera ticket-risk predictor.
// Tabs: Map (home), Query, Saved, Route (Pro), Settings.
// The backend client is rebuilt whenever the base URL / user ID
// changes in Settings. No mock data anywhere in the shipped app:
// every number comes from the backend or from the on-device cache
// (labelled as cached with its age).
import 'dart:async';

import 'package:flutter/material.dart'; // ignore: deprecated_member_use
import 'package:shared_preferences/shared_preferences.dart';

import 'api/client.dart';
import 'config.dart';
import 'screens/map_screen.dart';
import 'screens/query_screen.dart';
import 'screens/route_screen.dart';
import 'screens/saved_screen.dart';
import 'screens/settings_screen.dart';
import 'screens/ticket_feedback_screen.dart';
import 'services/area_watch_service.dart';
import 'services/auth_service.dart';
import 'services/background_alerts.dart';
import 'services/geofence_service.dart';
import 'services/local_notifications.dart';
import 'services/morning_digest.dart';
import 'services/proximity_service.dart';
import 'services/saved_service.dart';
import 'services/settings_service.dart';
import 'services/sound_service.dart';
import 'services/spoken_alert_service.dart';
import 'services/subscription_service.dart';
import 'services/update_service.dart';
import 'services/widget_service.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Settings are loaded before the app starts so the theme (dark mode)
  // is right on the very first frame — no light flash on a dark phone.
  final settings = await AppSettings.load();
  // Local notifications (Pro background alerts + morning digest):
  // timezone first (the 07:00 digest is device-local), then the
  // plugin, then WorkManager's background entry point. None of this
  // may block startup: if background scheduling fails here, the
  // foreground app still works and Settings shows the state.
  try {
    await LocalNotifications.initTimeZone();
    await LocalNotifications().init();
  } catch (_) {
    // Notifications are a Pro extra; the app works without them.
  }
  try {
    await BackgroundAlertsService.initializeWorkmanager();
  } catch (_) {
    // Background alerts simply stay unregistered until a later sync.
  }
  runApp(RedunatorApp(settings: settings));
}

class RedunatorApp extends StatelessWidget {
  const RedunatorApp({super.key, required this.settings});
  final AppSettings settings;

  @override
  Widget build(BuildContext context) {
    // Rebuilds the whole app (including the map style) whenever a
    // setting changes — the theme setting lives in AppSettings.
    return AnimatedBuilder(
      animation: settings,
      builder: (context, _) => MaterialApp(
        title: 'Redunator',
        theme: ThemeData(
          colorScheme: ColorScheme.fromSeed(seedColor: Colors.red),
          useMaterial3: true,
        ),
        darkTheme: ThemeData(
          colorScheme: ColorScheme.fromSeed(
            seedColor: Colors.red,
            brightness: Brightness.dark,
          ),
          useMaterial3: true,
        ),
        themeMode: settings.themeModeEnum,
        home: _HomePage(settings: settings),
      ),
    );
  }
}

class _HomePage extends StatefulWidget {
  const _HomePage({required this.settings});
  final AppSettings settings;

  @override
  State<_HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<_HomePage> {
  RedunatorApiClient? _client;
  final ProximityService _proximity = ProximityService();
  final SoundService _sound = SoundService();
  final TokenService _auth = TokenService();
  final LocalNotifications _notifications = LocalNotifications();
  late final BackgroundAlertsService _bgAlerts;
  late final MorningDigestService _digest;
  late final AreaWatchService _areaWatch;
  late final SpokenAlertService _spoken;
  late final WidgetService _widgetService;
  SubscriptionService? _subscription;
  SavedService? _saved;
  int _tab = 0;
  bool _updateChecked = false;

  @override
  void initState() {
    super.initState();
    _client = _buildClient(widget.settings);
    _wireAuth(_client!);
    _bgAlerts = BackgroundAlertsService(
      notifications: _notifications,
      geofenceService: GeofenceService(),
    );
    _digest = MorningDigestService(notifications: _notifications);
    _areaWatch = AreaWatchService();
    unawaited(_areaWatch.load());
    _spoken = SpokenAlertService(enabled: widget.settings.spokenAlertsEnabled);
    _widgetService = WidgetService();
    // Subscriptions: load cached tier, subscribe to the purchase
    // stream and query the store for the subscription products.
    _subscription = SubscriptionService(client: _client);
    unawaited(_subscription!.init());
    // Paid background features follow the tier: when Pro flips on,
    // the 15-minute background task registers and the 07:00 digest
    // is scheduled; when it flips off, both are cancelled. Exclusive
    // adds the weekly digest and the home-screen widget.
    _subscription!.addListener(_syncProFeatures);
    // Saved intersections (tiered: Free 3 / Pro 10 / Exclusive
    // unlimited): local list + server mirror.
    _saved = SavedService(client: _client);
    unawaited(_saved!.load());
    // A save/unsave changes what the digest covers, so re-schedule
    // it with fresh content.
    _saved!.addListener(_onSavedChanged);
    // A save/unsave or an added/removed watch area also changes the
    // OS geofence set, so re-sync that too (best-effort; the poll
    // covers alerts when geofencing is off).
    _areaWatch.addListener(_onWatchAreasChanged);
    // Device auth: load/create the device UUID, point the
    // subscription service at it, and mint the JWT in the background
    // (public endpoints work without it; user endpoints wait for it).
    unawaited(_initAuth());
    // One update check per launch, after the first frame (so the
    // dialog has a Navigator to show in).
    WidgetsBinding.instance.addPostFrameCallback((_) => _checkForUpdate());
    // Pro background features need the client + the loaded Pro state,
    // so sync once after the first frame too.
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => unawaited(_syncProFeatures()),
    );
    // Exact alarms make the 07:00 digest land on time: ask once, up
    // front, instead of leaving it behind a Settings button.
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => unawaited(_maybePromptExactAlarms()),
    );
  }

  /// (Un)registers the background alert task and (un)schedules the
  /// morning digest for the current tier. Exclusive also gets the
  /// weekly digest scheduled and the home-screen widget refreshed.
  /// Scheduling must never break the UI: failures are swallowed
  /// (Settings shows the permission state, and the next sync retries).
  Future<void> _syncProFeatures() async {
    final sub = _subscription;
    final client = _client;
    if (sub == null || client == null) return;
    try {
      await _bgAlerts.syncWithPro(
        isPro: sub.isPro,
        enabled: widget.settings.backgroundAlertsEnabled,
      );
    } catch (_) {}
    try {
      await _digest.ensureScheduled(
        client: client,
        isPro: sub.isPro,
        enabled: widget.settings.morningDigestEnabled,
      );
    } catch (_) {}
    try {
      await _digest.ensureWeeklyScheduled(
        client: client,
        isExclusive: sub.isExclusive,
        enabled: widget.settings.weeklyDigestEnabled,
      );
    } catch (_) {}
    try {
      if (sub.isExclusive) await _widgetService.refresh(client: client);
    } catch (_) {}
  }

  /// One-time prompt for the exact-alarm permission, the thing that
  /// makes the 07:00 digest land on time. Only when Pro is on and the
  /// digest toggle is on, only once per install, and never while the
  /// page is gone. A denial just falls back to inexact scheduling
  /// (Settings still has the button).
  Future<void> _maybePromptExactAlarms() async {
    final sub = _subscription;
    if (sub == null || !mounted) return;
    if (!sub.isPro || !widget.settings.morningDigestEnabled) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool('exact_alarm_prompt_shown') == true) return;
      if (await _notifications.canScheduleExactAlarms()) return;
      await prefs.setBool('exact_alarm_prompt_shown', true);
      if (!mounted) return;
      final allow = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Let the 7am digest land on time?'),
          content: const Text(
            'Redunator needs permission to set exact alarms, or the '
            'morning digest can arrive late. You can change this later '
            'in Settings.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Not now'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Allow'),
            ),
          ],
        ),
      );
      if (allow == true && mounted) {
        await _bgAlerts.requestExactAlarmsPermission();
      }
    } catch (_) {}
  }

  void _onSavedChanged() {
    final client = _client;
    final sub = _subscription;
    if (client == null || sub == null) return;
    unawaited(
      _digest.ensureScheduled(
        client: client,
        isPro: sub.isPro,
        enabled: widget.settings.morningDigestEnabled,
        force: true,
      ),
    );
    // A save/unsave changes the OS geofence set too.
    unawaited(_bgAlerts.syncGeofences());
    // A save/unsave changes what the weekly digest and the widget
    // cover, so refresh both (Exclusive only).
    if (sub.isExclusive) {
      unawaited(
        _digest.ensureWeeklyScheduled(
          client: client,
          isExclusive: true,
          enabled: widget.settings.weeklyDigestEnabled,
          force: true,
        ),
      );
      unawaited(_widgetService.refresh(client: client));
    }
  }

  /// A watch area was added or removed: the OS geofence set changes
  /// with it. Best-effort — syncGeofences never throws, and the poll
  /// covers alerts when geofencing is off.
  void _onWatchAreasChanged() {
    unawaited(_bgAlerts.syncGeofences());
  }

  /// Points a client at the token refresh: on a 401 the client asks
  /// here for a fresh token, then retries the request once.
  void _wireAuth(RedunatorApiClient c) {
    c.onUnauthorized = () async {
      await _auth.refreshToken(c);
    };
  }

  Future<void> _initAuth() async {
    final deviceId = await _auth.load();
    _subscription?.deviceId = deviceId;
    final client = _client;
    if (client != null) await _auth.ensureToken(client);
  }

  Future<void> _checkForUpdate() async {
    if (_updateChecked) return;
    _updateChecked = true;
    final client = _client;
    if (client == null || !mounted) return;
    final info = await UpdateService.checkForUpdate(client);
    if (info == null || !mounted) return;
    final wantsDownload = await UpdateService.showUpdateDialog(context, info);
    if (!wantsDownload || !mounted) return;
    await UpdateService.downloadAndInstall(context, info);
  }

  RedunatorApiClient _buildClient(AppSettings s) =>
      RedunatorApiClient(baseUrl: s.baseUrl);

  void _onSettingsChanged() {
    setState(() {
      _client = _buildClient(widget.settings);
      _wireAuth(_client!);
      _subscription?.client = _client;
      _saved?.client = _client;
      // The new client has no token yet; the cached one (if any) is
      // re-attached from storage.
      unawaited(_auth.ensureToken(_client!));
      // The digest was scheduled against the old client; re-sync it
      // (and the background task) with the new one.
      unawaited(_syncProFeatures());
    });
  }

  @override
  void dispose() {
    _subscription?.removeListener(_syncProFeatures);
    _saved?.removeListener(_onSavedChanged);
    _areaWatch.removeListener(_onWatchAreasChanged);
    _proximity.dispose();
    _sound.dispose();
    _subscription?.dispose();
    _saved?.dispose();
    _areaWatch.dispose();
    _client?.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final settings = widget.settings;
    // The tap-sound toggle lives in Settings; keep the shared service
    // in sync whenever settings change (AnimatedBuilder rebuilds us).
    // Same for the spoken-alerts toggle.
    _sound.enabled = settings.soundEnabled;
    _spoken.enabled = settings.spokenAlertsEnabled;
    final client = _client;
    if (client == null) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    final screens = <Widget>[
      MapScreen(
        key: ValueKey('map:${client.baseUrl}'),
        settings: settings,
        client: client,
        proximity: _proximity,
        sound: _sound,
        subscription: _subscription!,
        saved: _saved!,
        areaWatch: _areaWatch,
        spoken: _spoken,
        onBaseUrlChanged: _onSettingsChanged,
      ),
      QueryScreen(client: client, sound: _sound),
      SavedScreen(
        client: client,
        settings: settings,
        sound: _sound,
        subscription: _subscription!,
        saved: _saved!,
      ),
      RouteScreen(
        client: client,
        proximity: _proximity,
        sound: _sound,
        subscription: _subscription!,
      ),
      SettingsScreen(
        settings: settings,
        client: client,
        proximity: _proximity,
        sound: _sound,
        subscription: _subscription!,
        backgroundAlerts: _bgAlerts,
        digest: _digest,
        saved: _saved!,
        areaWatch: _areaWatch,
        spoken: _spoken,
        widgetService: _widgetService,
        onSettingsChanged: _onSettingsChanged,
      ),
    ];
    return Scaffold(
      appBar: AppBar(
        title: const Text('Redunator'),
        actions: [
          // "I got a ticket" report (2026-12-15): camera/date/time/
          // type only, for model calibration. One entry point here
          // so no tab/settings layout changes were needed.
          IconButton(
            icon: const Icon(Icons.receipt_long),
            tooltip: 'I got a ticket',
            onPressed: () {
              Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => TicketFeedbackScreen(client: client),
                ),
              );
            },
          ),
          if (!hasMapsApiKey)
            const Padding(
              padding: EdgeInsets.only(right: 12),
              child: Chip(label: Text('No Maps key')),
            ),
        ],
      ),
      body: IndexedStack(index: _tab, children: screens),
      bottomNavigationBar: BottomNavigationBar(
        currentIndex: _tab,
        type: BottomNavigationBarType.fixed,
        onTap: (i) {
          unawaited(_sound.playTap());
          setState(() => _tab = i);
        },
        items: const [
          BottomNavigationBarItem(icon: Icon(Icons.map), label: 'Map'),
          BottomNavigationBarItem(icon: Icon(Icons.search), label: 'Query'),
          BottomNavigationBarItem(icon: Icon(Icons.bookmark), label: 'Saved'),
          BottomNavigationBarItem(icon: Icon(Icons.route), label: 'Route'),
          BottomNavigationBarItem(
            icon: Icon(Icons.settings),
            label: 'Settings',
          ),
        ],
      ),
    );
  }
}
