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
import 'api/geocoding.dart';
import 'api/routing.dart';
import 'api/models.dart';
import 'config.dart';
import 'screens/map_screen.dart';
import 'screens/query_screen.dart';
import 'screens/route_screen.dart';
import 'screens/saved_screen.dart';
import 'screens/settings_screen.dart';
import 'screens/ticket_feedback_screen.dart';
import 'services/area_watch_service.dart';
import 'services/brain_client.dart';
import 'services/brain_executor.dart';
import 'services/brain_local.dart';
import 'services/brain_planner.dart';
import 'services/brain_service.dart';
import 'services/auth_service.dart';
import 'services/background_alerts.dart';
import 'services/geofence_service.dart';
import 'services/local_notifications.dart';
import 'services/morning_digest.dart';
import 'services/proximity_service.dart';
import 'services/offline_map_service.dart';
import 'services/saved_route_service.dart';
import 'services/saved_service.dart';
import 'services/settings_service.dart';
import 'services/sound_service.dart';
import 'services/spoken_alert_service.dart';
import 'services/subscription_service.dart';
import 'services/route_risk.dart';
import 'services/route_watch_service.dart';
import 'services/update_service.dart';
import 'services/voice_command_service.dart';
import 'services/whisper_voice_engine.dart';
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

class _HomePageState extends State<_HomePage> with WidgetsBindingObserver {
  RedunatorApiClient? _client;
  final ProximityService _proximity = ProximityService();
  final SoundService _sound = SoundService();
  final TokenService _auth = TokenService();
  final LocalNotifications _notifications = LocalNotifications();
  late final BackgroundAlertsService _bgAlerts;
  late final MorningDigestService _digest;
  late final AreaWatchService _areaWatch;
  final SavedRouteService _savedRoutes = SavedRouteService();
  final RouteWatchService _routeWatch = RouteWatchService();
  late final SpokenAlertService _spoken;
  late final VoiceCommandService _voice;
  late final BrainService _brain;
  final BrainKeyStore _brainKeyStore = SecureBrainKeyStore();
  // Phase 3 on-device brain: model files in app-private
  // storage, downloaded only from Settings, run locally.
  final LocalModelStore _localModelStore = LocalModelStore();
  late final LocalModelDownloader _localModelDownloader = LocalModelDownloader(
    store: _localModelStore,
  );
  final LocalInferenceEngine _localEngine = FllamaLocalEngine();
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
    unawaited(_savedRoutes.load());
    unawaited(_routeWatch.load());
    WidgetsBinding.instance.addObserver(this);
    _spoken = SpokenAlertService(enabled: widget.settings.spokenAlertsEnabled);
    // AI brain (Exclusive, Phase 1): planning/explaining/multi-
    // step requests propose validated actions; deterministic
    // commands never touch it. The user's own provider/key live
    // in Settings + secure storage. Tier synced in _syncVoice.
    _brain = BrainService(
      host: _BrainHost(
        data: _VoiceDataSource(
          client: () => _client!,
          savedList: () => _saved?.saved ?? const [],
          proximity: _proximity,
        ),
        settings: widget.settings,
        savedService: () => _saved,
        areaWatch: _areaWatch,
        savedRouteService: _savedRoutes,
        routeWatchService: _routeWatch,
        onRouteWatchChanged: () => unawaited(_syncBackgroundTask()),
        notifications: _notifications,
        brainKeyStore: _brainKeyStore,
        localModelStore: _localModelStore,
        onSettingsSideEffects: () async {
          await _syncProFeatures();
          await _syncVoice();
        },
        onDigestTimeChanged: () async {
          final client = _client;
          final sub = _subscription;
          if (client == null || sub == null) return;
          await _digest.ensureScheduled(
            client: client,
            isPro: sub.isPro,
            enabled: widget.settings.morningDigestEnabled,
            force: true,
          );
          await _digest.ensureWeeklyScheduled(
            client: client,
            isExclusive: sub.isExclusive,
            enabled: widget.settings.weeklyDigestEnabled,
            force: true,
          );
        },
        onReportTicket: () {
          final client = _client;
          if (client == null || !mounted) return;
          Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => TicketFeedbackScreen(client: client),
            ),
          );
        },
      ),
      configProvider: () => widget.settings.brainConfig,
      keyStore: _brainKeyStore,
      localClientProvider: () => LocalBrainClient(
        model: localBrainModelById(widget.settings.brainLocalModelId),
        store: _localModelStore,
        engine: _localEngine,
        useGpu: widget.settings.brainLocalGpuEnabled,
        onNotice: (text) => unawaited(_spoken.speakText(text)),
      ),
    );
    // Voice commands (Exclusive): tap-to-talk + "hey Freda" wake
    // word, on-device only. Tier + toggles synced in build/_syncVoice.
    _voice = VoiceCommandService(
      brain: _brain,
      engine: HybridVoiceInputEngine(
        platform: PlatformVoiceInputEngine(),
        whisperEnabled: () => widget.settings.whisperListeningEnabled,
      ),
      tts: FlutterTtsEngine(),
      data: _VoiceDataSource(
        client: () => _client!,
        savedList: () => _saved?.saved ?? const [],
        proximity: _proximity,
      ),
      onReportTicket: () {
        final client = _client;
        if (client == null || !mounted) return;
        Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => TicketFeedbackScreen(client: client),
          ),
        );
      },
    );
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
    _subscription!.addListener(_syncVoice);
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
    // Route watch on-open recheck: the background poll is
    // best-effort (15-minute WorkManager, Doze), so opening the
    // app inside a departure lead window rechecks immediately
    // and offers the safer route by voice and tap.
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => unawaited(_checkRouteWatchOnOpen()),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_checkRouteWatchOnOpen());
    }
  }

  /// Re-registers/cancels the background task for the current
  /// tier + route-watch state (a watch alone keeps it alive).
  Future<void> _syncBackgroundTask() async {
    final sub = _subscription;
    try {
      await _bgAlerts.syncWithPro(
        isPro: sub?.isPro ?? false,
        enabled: widget.settings.backgroundAlertsEnabled,
      );
    } catch (_) {}
  }

  bool _routeWatchCheckRunning = false;

  /// Due route-watch rechecks on open/resume. Silent when clear
  /// or not due (the checker dedupes per departure); an alert
  /// speaks (when spoken alerts are on) and shows a dialog whose
  /// tap choice opens Saved routes to switch to a safer route.
  Future<void> _checkRouteWatchOnOpen() async {
    if (_routeWatchCheckRunning || !mounted) return;
    _routeWatchCheckRunning = true;
    try {
      await _savedRoutes.load();
      await _routeWatch.load();
      final client = _client;
      if (client == null) return;
      final checker = RouteWatchChecker(
        client: client,
        saferComparison: (route) => saferComparisonForSavedRoute(
          route: route,
          cameras: () => client.getIntersections(limit: 400),
          routesBetween: (from, to) =>
              RouteService(googleMapsApiKey: googleMapsApiKey)
                  .getRoutes(from, to),
        ),
      );
      await checker.runDueChecks(
        onAlert: (assessment) async {
          await _routeWatch.load();
          if (!mounted) return;
          if (_spoken.enabled) {
            unawaited(_spoken.speakText(assessment.body));
          }
          final checkSafer = await showDialog<bool>(
            context: context,
            builder: (context) => AlertDialog(
              title: Text(assessment.title),
              content: SingleChildScrollView(child: Text(assessment.body)),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(context).pop(false),
                  child: const Text('Keep original route'),
                ),
                FilledButton(
                  onPressed: () => Navigator.of(context).pop(true),
                  child: const Text('Check safer route'),
                ),
              ],
            ),
          );
          if (checkSafer == true && mounted) {
            setState(() => _tab = 2); // Saved routes
          }
        },
      );
      await _routeWatch.load();
    } catch (_) {
      // Best-effort: the background run and Saved tab still cover it.
    } finally {
      _routeWatchCheckRunning = false;
    }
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

  /// Voice commands follow tier + Settings toggles: Exclusive and
  /// the voice toggle enable tap-to-talk; the wake-word foreground
  /// service runs only while its opt-in toggle is also on.
  Future<void> _syncVoice() async {
    final sub = _subscription;
    if (sub == null) return;
    _voice.enabled = sub.isExclusive && widget.settings.voiceCommandsEnabled;
    // Brain tier gate: Exclusive, same as voice commands.
    _brain.enabled = _voice.enabled;
    final wantWake = _voice.enabled && widget.settings.wakeWordEnabled;
    if (wantWake != _voice.wakeEnabled) {
      await _voice.setWakeEnabled(wantWake);
    }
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
      unawaited(_syncVoice());
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _routeWatch.dispose();
    _subscription?.removeListener(_syncProFeatures);
    _subscription?.removeListener(_syncVoice);
    _voice.dispose();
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
        savedRoutes: _savedRoutes,
        routeWatch: _routeWatch,
        onRouteWatchChanged: () => unawaited(_syncBackgroundTask()),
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
        voice: _voice,
        brainKeyStore: _brainKeyStore,
        localModelStore: _localModelStore,
        localModelDownloader: _localModelDownloader,
        localEngine: _localEngine,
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
      // Confirmation popup overlay: when a voice/brain yes/no
      // decision is pending, it sits over whichever tab is
      // showing, with a barrier that blocks taps behind it.
      // Answerable by tap here or by voice; no answer within
      // the timeout cancels (see VoiceCommandService).
      body: AnimatedBuilder(
        animation: _voice,
        builder: (context, _) {
          final request = _voice.confirmationRequest;
          return Stack(
            children: [
              // Behind the popup: no taps, and no screen-reader
              // traversal into the tab underneath.
              ExcludeSemantics(
                excluding: request != null,
                child: IgnorePointer(
                  ignoring: request != null,
                  child: IndexedStack(index: _tab, children: screens),
                ),
              ),
              if (request != null)
                Positioned.fill(
                  child: Stack(
                    children: [
                      const ModalBarrier(
                        color: Colors.black54,
                        dismissible: false,
                      ),
                      Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: ConstrainedBox(
                            constraints: BoxConstraints(
                              maxWidth: 560,
                              maxHeight:
                                  MediaQuery.sizeOf(context).height * 0.85,
                            ),
                            // Screen reader: the live region
                            // announces title + readback when the
                            // popup appears; the buttons stay
                            // separate, reachable nodes.
                            child: Semantics(
                              key: const ValueKey('voice-confirmation-popup'),
                              liveRegion: true,
                              container: true,
                              explicitChildNodes: true,
                              label: '${request.title} ${request.body}',
                              child: Card(
                                elevation: 8,
                                child: Padding(
                                  padding: const EdgeInsets.all(24),
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [
                                      Text(
                                        request.title,
                                        style: Theme.of(context)
                                            .textTheme
                                            .headlineSmall,
                                      ),
                                      const SizedBox(height: 16),
                                      Flexible(
                                        child: SingleChildScrollView(
                                          child: Text(
                                            request.body,
                                            style: Theme.of(context)
                                                .textTheme
                                                .bodyLarge,
                                          ),
                                        ),
                                      ),
                                      const SizedBox(height: 24),
                                      // Route choice: one big
                                      // button per saved route,
                                      // numbered as spoken, then
                                      // Cancel. Screen-reader
                                      // labels carry the number.
                                      if (request.options.isNotEmpty) ...[
                                        for (
                                          var i = 0;
                                          i < request.options.length;
                                          i++
                                        ) ...[
                                          FilledButton(
                                            key: ValueKey(
                                              'voice-route-choice-$i',
                                            ),
                                            style: FilledButton.styleFrom(
                                              minimumSize: const Size(0, 64),
                                              textStyle: const TextStyle(
                                                fontSize: 20,
                                              ),
                                            ),
                                            onPressed: () => unawaited(
                                              _voice.chooseRouteByTap(
                                                request.options[i],
                                              ),
                                            ),
                                            child: Text(
                                              '${i + 1}. ${request.options[i]}',
                                            ),
                                          ),
                                          const SizedBox(height: 12),
                                        ],
                                      ] else
                                        FilledButton(
                                          key: const ValueKey(
                                            'voice-confirmation-yes',
                                          ),
                                          style: FilledButton.styleFrom(
                                            minimumSize: const Size(0, 64),
                                            textStyle: const TextStyle(
                                              fontSize: 20,
                                            ),
                                          ),
                                          onPressed: () => unawaited(
                                            _voice.confirmByTap(true),
                                          ),
                                          child: Text(request.yesLabel),
                                        ),
                                      const SizedBox(height: 12),
                                      OutlinedButton(
                                        key: const ValueKey(
                                          'voice-confirmation-no',
                                        ),
                                        style: OutlinedButton.styleFrom(
                                          minimumSize: const Size(0, 64),
                                          textStyle: const TextStyle(
                                            fontSize: 20,
                                          ),
                                        ),
                                        onPressed: () => unawaited(
                                          _voice.confirmByTap(false),
                                        ),
                                        child: Text(request.noLabel),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          );
        },
      ),
      // Tap-to-talk (Exclusive voice commands): prominent mic
      // button on every tab. While listening it pulses via the
      // phase icon; while speaking a tap cuts the speech
      // (barge-in). Screen-reader labelled; voice is an addition,
      // never the only path.
      floatingActionButton: AnimatedBuilder(
        animation: _voice,
        builder: (context, _) {
          final phase = _voice.phase;
          final listening =
              phase == VoicePhase.listening || phase == VoicePhase.confirming;
          return Semantics(
            button: true,
            label: listening
                ? 'Listening. Tap to cancel voice command.'
                : phase == VoicePhase.speaking
                ? 'Speaking. Tap to stop.'
                : 'Tap to talk. Voice command.',
            child: FloatingActionButton.large(
              onPressed: () => unawaited(_voice.tapToTalk()),
              tooltip: 'Tap to talk',
              child: Icon(
                listening
                    ? Icons.mic
                    : phase == VoicePhase.speaking
                    ? Icons.stop
                    : Icons.mic_none,
              ),
            ),
          );
        },
      ),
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

/// Production data for voice commands: backend client (rebuilt on
/// settings change, hence the getter), saved intersections, and
/// the proximity service's location. Digest text reuses the same
/// builder the 07:00 notification uses, spoken instead of posted.
class _VoiceDataSource implements VoiceDataSource {
  _VoiceDataSource({
    required this.client,
    required this.savedList,
    required this.proximity,
  });

  final RedunatorApiClient Function() client;
  final List<SavedIntersection> Function() savedList;
  final ProximityService proximity;

  List<Intersection>? _cameraCache;
  DateTime? _cameraCacheAt;

  @override
  Future<List<Intersection>> cameras() async {
    final at = _cameraCacheAt;
    if (_cameraCache != null &&
        at != null &&
        DateTime.now().difference(at) < const Duration(minutes: 10)) {
      return _cameraCache!;
    }
    final redLight = await client().getIntersections(limit: 400);
    var speed = const <Intersection>[];
    try {
      speed = await client().getSpeedCameras(limit: 400);
    } catch (_) {
      // Red-light list alone still answers; speed is additive.
    }
    _cameraCache = [...redLight, ...speed];
    _cameraCacheAt = DateTime.now();
    return _cameraCache!;
  }

  @override
  Future<Prediction> predict(String cameraId) =>
      client().predictRisk(cameraId: cameraId);

  @override
  Future<({double latitude, double longitude})?> position() async {
    final pos = await proximity.currentPosition();
    if (pos == null) return null;
    return (latitude: pos.latitude, longitude: pos.longitude);
  }

  @override
  List<SavedIntersection> saved() => savedList();

  @override
  Future<String> digestText() async {
    final list = savedList();
    if (list.isEmpty) return buildNoSavedDigestText();
    final batch = await client().predictRiskBatch(
      list.map((s) => {'camera_id': s.cameraId}).toList(),
    );
    final preds = {for (final p in batch.results) p.cameraId: p};
    final rows = <DigestRow>[];
    for (final s in list) {
      final p = preds[s.cameraId];
      if (p == null) continue;
      rows.add(
        DigestRow(
          name: s.intersection,
          dailyPrediction: p.dailyPrediction,
          band: p.riskLevel,
          isSpike: false,
        ),
      );
    }
    if (rows.isEmpty) return fallbackDigestText();
    final safest = safestDepartureHour(
      predictions: preds,
      cameraIds: list.map((s) => s.cameraId).toList(),
      currentHour: DateTime.now().hour,
    );
    final body = buildDigestText(
      rows: rows,
      safest: safest,
    ).replaceAll('/day', ' tickets a day').replaceAll('\n', '. ');
    return 'Your digest. $body';
  }
}

/// Production [BrainHost]: maps validated brain actions onto the
/// existing services. Read paths reuse the voice data source
/// (same camera cache, digest builder, location); writes go to
/// the same services the touch UI uses, so a brain save/watch/
/// digest-time change is indistinguishable from a tapped one —
/// including digest re-scheduling and geofence re-sync via the
/// services' own listeners.
class _BrainHost implements BrainHost, ConditionsHost, RouteWatchHost {
  _BrainHost({
    required this.data,
    required this.settings,
    required this.savedService,
    required this.areaWatch,
    required this.savedRouteService,
    required this.routeWatchService,
    required this.onRouteWatchChanged,
    required this.notifications,
    required this.brainKeyStore,
    required this.localModelStore,
    required this.onSettingsSideEffects,
    required this.onDigestTimeChanged,
    required this.onReportTicket,
  });

  final _VoiceDataSource data;
  final AppSettings settings;
  final SavedService? Function() savedService;
  final AreaWatchService areaWatch;
  final SavedRouteService savedRouteService;
  final RouteWatchService routeWatchService;

  /// Re-syncs the background task after a watch change (a watch
  /// alone registers it; removing the last one may cancel it).
  final void Function() onRouteWatchChanged;
  final LocalNotifications notifications;
  final BrainKeyStore brainKeyStore;
  final LocalModelStore localModelStore;
  final Future<void> Function() onSettingsSideEffects;
  final Future<void> Function() onDigestTimeChanged;
  final void Function() onReportTicket;

  @override
  Future<List<Intersection>> cameras() => data.cameras();

  @override
  Future<Prediction> predict(String cameraId) => data.predict(cameraId);

  @override
  Future<({double latitude, double longitude})?> position() => data.position();

  @override
  List<SavedIntersection> saved() => data.saved();

  @override
  Future<void> saveCamera(Intersection camera) async {
    final service = savedService();
    if (service == null) throw StateError('saved service not ready');
    await service.save(camera);
  }

  @override
  Future<void> removeSavedCamera(String cameraId) async {
    final service = savedService();
    if (service == null) throw StateError('saved service not ready');
    await service.unsave(cameraId);
  }

  @override
  ({int hour, int minute}) digestTime() =>
      (hour: settings.digestHour, minute: settings.digestMinute);

  @override
  Future<void> setDigestTime(int hour, int minute) async {
    await settings.setDigestTime(hour, minute);
    await onDigestTimeChanged();
  }

  @override
  List<WatchArea> watchAreas() => areaWatch.areas;

  @override
  Future<WatchArea> addWatchArea({
    required String name,
    required double latitude,
    required double longitude,
    required double radiusM,
  }) => areaWatch.add(
    name: name,
    latitude: latitude,
    longitude: longitude,
    radiusM: radiusM,
  );

  @override
  Future<void> removeWatchArea(String id) => areaWatch.remove(id);

  @override
  Future<int> scheduleOneOffAlert({
    required String cameraName,
    required DateTime when,
  }) => notifications.scheduleOneOffAlert(cameraName: cameraName, when: when);

  @override
  Future<void> cancelOneOffAlert(int notificationId) =>
      notifications.cancelOneOffAlert(notificationId);

  @override
  Future<DepartureFactors> departureFactors(Intersection camera) async {
    // Closure/event/weather context from the backend audit
    // block, fetched with the CAMERA's public coordinates.
    // The driver's GPS is never sent for planning; the drive
    // estimate is computed on-device in the executor.
    if (camera.latitude == null || camera.longitude == null) {
      return const DepartureFactors(available: false);
    }
    final live = await data.client().getLiveRisk(
      latitude: camera.latitude!,
      longitude: camera.longitude!,
      maxDistanceM: 500,
    );
    return DepartureFactors(
      closures: live.closuresNearby,
      events: live.eventsActive,
      precipitationMm: live.allSignalsStale ? null : live.precipitationMm,
      snowfallCm: live.allSignalsStale ? null : live.snowfallCm,
      windKmh: live.allSignalsStale ? null : live.windKmh,
      // Backend audit multipliers only; serving numbers are
      // untouched (adjustment_applied stays false).
      riskMultiplier: live.eventSurgeFactor * live.liveWeatherMultiplier,
    );
  }

  @override
  Future<int> scheduleDepartureAlert({
    required String destinationName,
    required DateTime when,
  }) => notifications.scheduleDepartureAlert(
    destinationName: destinationName,
    when: when,
  );

  @override
  Future<String> digestText() => data.digestText();

  @override
  void openTicketReport() => onReportTicket();

  @override
  List<SavedRoute> savedRoutes() => savedRouteService.routes;

  @override
  Future<SavedRoute> addSavedRoute(SavedRoute route) => savedRouteService.add(
    name: route.name,
    destinationLabel: route.destinationLabel,
    originLabel: route.originLabel,
    destinationLat: route.destinationLat,
    destinationLng: route.destinationLng,
    originLat: route.originLat,
    originLng: route.originLng,
    distanceM: route.distanceM,
    durationS: route.durationS,
    source: route.source,
    cameras: route.cameras,
  );

  @override
  Future<void> removeSavedRoute(String id) => savedRouteService.remove(id);

  @override
  Future<void> renameSavedRoute(String id, String name) =>
      savedRouteService.rename(id, name);

  @override
  Future<void> restoreSavedRoute(SavedRoute route) =>
      savedRouteService.restore(route);

  // Live conditions scoped to public camera ids only — no GPS
  // is sent for conditions, route checks, or camera status.
  @override
  Future<LiveConditions> liveConditions({List<String> cameraIds = const []}) =>
      data.client().getLiveConditions(cameraIds: cameraIds);

  @override
  Future<CameraReportResult> reportCamera({
    required CameraStatusKind reportType,
    String? cameraId,
    String? intersection,
    double? cameraLatitude,
    double? cameraLongitude,
  }) => data.client().reportCamera(
    reportType: reportType,
    cameraId: cameraId,
    intersection: intersection,
    cameraLatitude: cameraLatitude,
    cameraLongitude: cameraLongitude,
  );

  @override
  RouteWatch? routeWatchFor(String routeId) =>
      routeWatchService.watchFor(routeId);

  @override
  Future<void> setRouteWatch(RouteWatch watch) async {
    await routeWatchService.setWatch(watch);
    onRouteWatchChanged();
  }

  @override
  Future<void> removeRouteWatch(String routeId) async {
    await routeWatchService.removeWatch(routeId);
    onRouteWatchChanged();
  }

  @override
  Future<GeocodeResult> geocodePlace(String place) async {
    final results = await GeocodeService().search(place);
    final picked = pickChicagoAreaResult(results);
    if (picked == null) {
      throw GeocodingException('I could not find $place in the Chicago area');
    }
    return picked;
  }

  @override
  Future<RouteResult> routeBetween(LatLngPoint from, LatLngPoint to) =>
      RouteService(googleMapsApiKey: googleMapsApiKey).getRoute(from, to);

  @override
  Future<List<RouteResult>> routesBetween(LatLngPoint from, LatLngPoint to) =>
      RouteService(googleMapsApiKey: googleMapsApiKey).getRoutes(from, to);

  static const _localTierIds = {
    'fastest': 'smollm2-360m-redunator-tuned',
    'fast': 'qwen25-05b-q4km',
    'balanced': 'qwen3-06b-q8',
    'smartest': 'qwen25-15b-q4km',
  };

  @override
  Map<String, String> settingsSnapshot() => {
    'theme': settings.themeMode,
    'units': settings.units,
    'map_mode': settings.mapMode,
    'tap_sounds': settings.soundEnabled ? 'on' : 'off',
    'spoken_alerts': settings.spokenAlertsEnabled ? 'on' : 'off',
    'morning_digest': settings.morningDigestEnabled ? 'on' : 'off',
    'weekly_digest': settings.weeklyDigestEnabled ? 'on' : 'off',
    'background_alerts': settings.backgroundAlertsEnabled ? 'on' : 'off',
    'voice_commands': settings.voiceCommandsEnabled ? 'on' : 'off',
    'wake_word': settings.wakeWordEnabled ? 'on' : 'off',
    'alert_distance_m': settings.proAlertDistanceM.round().toString(),
    'risk_threshold_pct': settings.riskThresholdPct.round().toString(),
    'brain_provider': brainProviderName(settings.brainProvider),
    'brain_preset': settings.brainPresetId,
    'brain_model': settings.brainModel,
    'brain_local_model': _localTierIds.entries
        .firstWhere(
          (e) => e.value == localBrainModelById(settings.brainLocalModelId).id,
          orElse: () => const MapEntry('fastest', ''),
        )
        .key,
    'brain_gpu': settings.brainLocalGpuEnabled ? 'on' : 'off',
    // Internal undo-only key: the validator never lets the
    // brain propose it; it exists so undoing a preset change
    // restores the exact prior base URL.
    'brain_base_url': settings.brainBaseUrl,
  };

  @override
  Future<String?> applySetting(String setting, String value) async {
    final on = value == 'on';
    String? note;
    switch (setting) {
      case 'theme':
        await settings.setThemeMode(value);
      case 'units':
        await settings.setUnits(value);
      case 'map_mode':
        if (value == 'offline' && !await OfflineMapService().isDownloaded()) {
          throw StateError(
            'the offline map is not downloaded yet; download it '
            'in Settings under Offline cache first',
          );
        }
        await settings.setMapMode(value);
      case 'tap_sounds':
        await settings.setSoundEnabled(on);
      case 'spoken_alerts':
        await settings.setSpokenAlertsEnabled(on);
      case 'morning_digest':
        await settings.setMorningDigestEnabled(on);
      case 'weekly_digest':
        await settings.setWeeklyDigestEnabled(on);
      case 'background_alerts':
        await settings.setBackgroundAlertsEnabled(on);
      case 'voice_commands':
        await settings.setVoiceCommandsEnabled(on);
        if (!on) {
          note =
              'Voice commands are off; turn them back on in '
              'Settings, under Voice.';
        }
      case 'wake_word':
        await settings.setWakeWordEnabled(on);
        if (on) {
          note =
              'Wake word holds the microphone and costs battery '
              'while it is on.';
        }
      case 'alert_distance_m':
        await settings.setProAlertDistanceM(double.parse(value));
        await settings.setAlertDistanceM(double.parse(value));
      case 'risk_threshold_pct':
        await settings.setRiskThresholdPct(double.parse(value));
      case 'brain_provider':
        if (value == 'api' &&
            brainPresetById(settings.brainPresetId).needsKey &&
            !await brainKeyStore.hasKey()) {
          throw StateError(
            'no brain API key is saved yet; add your key in '
            'Settings under Brain first',
          );
        }
        if (value == 'on_device' &&
            !await localModelStore.isReady(
              localBrainModelById(settings.brainLocalModelId),
            )) {
          throw StateError(
            'the on-device brain model is not downloaded yet; '
            'download it in Settings under Brain first',
          );
        }
        await settings.setBrainProvider(brainProviderFromName(value));
      case 'brain_preset':
        await settings.setBrainPreset(value);
        note =
            'Provider is ${brainPresetById(value).label}; your '
            'saved key is unchanged.';
      case 'brain_model':
        note = await settings.setBrainModel(value);
      case 'brain_local_model':
        final model = localBrainModelById(_localTierIds[value]);
        if (!await localModelStore.isReady(model)) {
          throw StateError(
            'the $value on-device tier is not downloaded yet; '
            'download it in Settings under Brain first',
          );
        }
        await settings.setBrainLocalModelId(model.id);
      case 'brain_gpu':
        // Validator allows 'off' only. Never enable by voice.
        await settings.setBrainLocalGpuEnabled(false);
      case 'brain_base_url':
        // Undo-restore only; never brain-proposed.
        await settings.setBrainBaseUrl(value);
      default:
        throw StateError('that setting cannot be changed by voice');
    }
    await onSettingsSideEffects();
    return note;
  }
}
