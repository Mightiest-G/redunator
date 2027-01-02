// Settings screen: alert distance (default 300 m), risk threshold
// (default 75%), backend base URL, Google Maps API key status, units,
// plus backend health, alert-sound test, feedback, Pro background
// alerts + morning digest, and the honest background-location note.
// Persisted locally with shared_preferences.
import 'dart:async';

import 'package:flutter/material.dart'; // ignore: deprecated_member_use
import 'package:geolocator/geolocator.dart';

import '../api/client.dart';
import '../api/models.dart';
import '../config.dart';
import '../services/area_watch_service.dart';
import '../services/background_alerts.dart';
import '../services/brain_client.dart';
import '../services/brain_local.dart';
import '../services/brain_local_eval.dart';
import '../services/cache_service.dart';
import '../services/geofence_service.dart';
import '../services/morning_digest.dart';
import '../services/offline_map_service.dart';
import '../services/proximity_service.dart';
import '../services/saved_service.dart';
import '../services/settings_service.dart';
import '../services/sound_service.dart';
import '../services/spoken_alert_service.dart';
import '../services/subscription_service.dart';
import '../services/voice_command_service.dart';
import '../services/whisper_voice_engine.dart';
import '../services/update_service.dart';
import '../services/widget_service.dart';
import '../widgets/pro_upsell.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({
    super.key,
    required this.settings,
    required this.client,
    required this.proximity,
    required this.sound,
    required this.subscription,
    required this.backgroundAlerts,
    required this.digest,
    required this.saved,
    required this.areaWatch,
    required this.spoken,
    required this.voice,
    this.brainKeyStore,
    this.localModelStore,
    this.localModelDownloader,
    this.localEngine,
    required this.widgetService,
    required this.onSettingsChanged,
  });
  final AppSettings settings;
  final RedunatorApiClient client;
  final ProximityService proximity;
  final SoundService sound;
  final SubscriptionService subscription;
  final BackgroundAlertsService backgroundAlerts;
  final MorningDigestService digest;
  final SavedService saved;
  final AreaWatchService areaWatch;
  final SpokenAlertService spoken;
  final VoiceCommandService voice;

  /// Secure storage for the brain API key (Phase 1). Optional so
  /// widget tests can build Settings without it; production
  /// always passes it. The key itself is never displayed.
  final BrainKeyStore? brainKeyStore;

  /// Phase 3 on-device brain pieces. Optional so widget tests
  /// can build Settings without them; production passes all.
  final LocalModelStore? localModelStore;
  final LocalModelDownloader? localModelDownloader;
  final LocalInferenceEngine? localEngine;
  final WidgetService widgetService;
  final VoidCallback onSettingsChanged;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  final _baseUrlController = TextEditingController();
  final _brainBaseUrlController = TextEditingController();
  final _brainModelController = TextEditingController();
  final _brainKeyController = TextEditingController();
  bool _brainHasKey = false;
  bool _brainKeyVisible = false;
  String? _brainKeyResult;
  bool _brainTesting = false;
  // Phase 3 on-device model download state.
  LocalModelState _localState = LocalModelState.notDownloaded;
  double? _localProgress;
  String? _localResult;
  bool _localEvalRunning = false;
  String? _localEvalResult;
  final _feedbackController = TextEditingController();
  int _feedbackRating = 5;
  String? _healthText;
  String? _feedbackResult;
  bool _checkingHealth = false;
  bool _sendingFeedback = false;
  bool _syncingSettings = false;
  String _versionLabel = '…';
  bool _checkingUpdate = false;
  String? _updateText;
  String? _bgStatusText;
  bool _bgNeedsSettings = false;
  bool _requestingBgPermissions = false;
  // Offline Chicago map pack state.
  final OfflineMapService _offlineMap = OfflineMapService();
  bool _packDownloaded = false;
  bool _packBusy = false;
  double? _packProgress;
  String? _packResult;
  bool _sendingTestDigest = false;
  String? _testDigestResult;
  bool _sendingTestWeeklyDigest = false;
  String? _testWeeklyDigestResult;
  String? _digestDiagnosticsText;
  bool _loadingDigestDiagnostics = false;
  bool _reschedulingDigest = false;
  final GeofenceService _geofence = GeofenceService();
  String? _geofenceStatusText;
  List<GeofenceTriggerEntry> _geofenceLog = [];
  bool _geofenceBusy = false;
  String? _rescheduleDigestResult;
  bool _updatingWidget = false;
  String? _widgetResult;

  @override
  void initState() {
    super.initState();
    _baseUrlController.text = widget.settings.baseUrl;
    _brainBaseUrlController.text = widget.settings.brainBaseUrl;
    _brainModelController.text = widget.settings.brainModel;
    unawaited(_loadBrainKeyState());
    unawaited(_refreshLocalModelState());
    _loadVersionLabel();
    _refreshBackgroundStatus();
    unawaited(_refreshDigestDiagnostics());
    unawaited(_refreshPackState());
  }

  Future<void> _refreshLocalModelState() async {
    final store = widget.localModelStore;
    if (store == null) return;
    final model = localBrainModelById(widget.settings.brainLocalModelId);
    final ready = await store.isReady(model);
    if (mounted && _localState != LocalModelState.downloading) {
      setState(
        () => _localState = ready
            ? LocalModelState.ready
            : LocalModelState.notDownloaded,
      );
    }
  }

  /// Download is explicit and size-first: the dialog states
  /// the size and storage cost before anything is fetched.
  /// Nothing downloads silently, ever.
  Future<void> _downloadLocalModel() async {
    final downloader = widget.localModelDownloader;
    if (downloader == null) return;
    final model = localBrainModelById(widget.settings.brainLocalModelId);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Download on-device brain?'),
        content: Text(
          '${model.label} is about ${model.approxSizeLabel} to '
          'download and stays on this phone until you delete it. '
          'Wi-Fi is strongly recommended. After the download, '
          'brain requests run on the phone and nothing about '
          'them leaves it. ${model.blurb}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Not now'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text('Download ${model.approxSizeLabel}'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _localState = LocalModelState.downloading;
      _localProgress = 0;
      _localResult = null;
    });
    try {
      await downloader.download(
        model,
        onProgress: (state, fraction) {
          if (mounted) {
            setState(() {
              _localState = state;
              _localProgress = fraction;
            });
          }
        },
      );
      if (mounted) {
        setState(() {
          _localState = LocalModelState.ready;
          _localResult =
              'Model downloaded and verified. Try: '
              '"Hey Freda, plan my morning." It thinks on the '
              'phone, so give it a few seconds.';
        });
      }
    } on LocalModelException catch (e) {
      if (mounted) {
        setState(() {
          _localState = LocalModelState.failed;
          _localResult = e.message;
        });
      }
    }
  }

  Future<void> _deleteLocalModel() async {
    final store = widget.localModelStore;
    if (store == null) return;
    final model = localBrainModelById(widget.settings.brainLocalModelId);
    await store.delete(model);
    if (mounted) {
      setState(() {
        _localState = LocalModelState.notDownloaded;
        _localResult = 'Model deleted from this phone.';
        _localEvalResult = null;
      });
    }
  }

  /// Test on-device brain: spoken end to end. One quick
  /// request first (pass/fail + seconds + real error), and
  /// only then the full 20-request score with spoken
  /// progress. Nothing executes; it only scores. No silent
  /// returns — every dead end is shown and spoken.
  Future<void> _runLocalEval() async {
    if (_localEvalRunning) return;
    final model = localBrainModelById(widget.settings.brainLocalModelId);
    setState(() {
      _localEvalRunning = true;
      _localEvalResult = 'Testing the on-device brain…';
    });

    Future<void> fail(String message) async {
      if (mounted) {
        setState(() {
          _localEvalRunning = false;
          _localEvalResult = message;
        });
      }
      await widget.spoken.speakText(message);
    }

    final store = widget.localModelStore;
    final engine = widget.localEngine;
    if (store == null || engine == null) {
      await fail(
        'The on-device brain test cannot run in this build: '
        'the local model pieces are missing. Nothing was '
        'changed; direct commands and the API brain still work.',
      );
      return;
    }
    if (!await store.isReady(model)) {
      await fail(
        'The on-device brain test cannot run yet: '
        '${model.label} is not downloaded on this phone. '
        'Download the model first, then test again.',
      );
      return;
    }
    // Quick request gets a 60 s bound; the full score keeps
    // the normal 90 s per-request bound.
    void notice(String text) {
      if (mounted) setState(() => _localEvalResult = text);
      unawaited(widget.spoken.speakText(text));
    }

    final quickClient = LocalBrainClient(
      model: model,
      store: store,
      engine: engine,
      timeout: const Duration(seconds: 60),
      useGpu: widget.settings.brainLocalGpuEnabled,
      onNotice: notice,
    );
    final evalClient = LocalBrainClient(
      model: model,
      store: store,
      engine: engine,
      useGpu: widget.settings.brainLocalGpuEnabled,
      onNotice: notice,
    );
    try {
      await runLocalBrainTest(
        modelLabel: model.label,
        proposeQuick: (request, context, problems) => quickClient.propose(
          request: request,
          context: context,
          repairProblems: problems,
        ),
        proposeEval: (request, context, problems) => evalClient.propose(
          request: request,
          context: context,
          repairProblems: problems,
        ),
        speak: widget.spoken.speakText,
        quickTiming: () => engine.lastTiming,
        onStatus: (text) {
          if (mounted) setState(() => _localEvalResult = text);
        },
      );
    } catch (e) {
      // runLocalBrainTest reports its own failures; this is
      // only for the unexpected — still never silent.
      await fail(
        e is BrainException
            ? 'The on-device brain test failed. ${e.spoken}'
            : 'The on-device brain test failed: $e',
      );
      return;
    }
    if (mounted) setState(() => _localEvalRunning = false);
  }

  /// Saves key + Advanced fields, returns any model-name
  /// correction note. One tap finishes key-only setup: preset
  /// already filled base URL + working default model.
  Future<String?> _saveBrainSettings(AppSettings s) async {
    final store = widget.brainKeyStore;
    final key = _brainKeyController.text.trim();
    await s.setBrainBaseUrl(_brainBaseUrlController.text);
    final note = await s.setBrainModel(_brainModelController.text);
    _brainModelController.text = s.brainModel;
    if (store != null && key.isNotEmpty) {
      await store.writeKey(key);
      _brainKeyController.clear();
      _brainKeyVisible = false;
    }
    await _loadBrainKeyState();
    return note;
  }

  /// Test brain: saves first, then one tiny request; result is
  /// shown and spoken plainly.
  Future<void> _testBrain(AppSettings s) async {
    setState(() => _brainTesting = true);
    final note = await _saveBrainSettings(s);
    final key = await widget.brainKeyStore?.readKey();
    final client = OpenAiBrainClient(config: s.brainConfig, apiKey: key);
    final result = await client.testConnection();
    if (!mounted) return;
    setState(() {
      _brainTesting = false;
      _brainKeyResult = note == null ? result : '$note $result';
    });
    await widget.spoken.speakText(result);
  }

  Future<void> _loadBrainKeyState() async {
    final store = widget.brainKeyStore;
    if (store == null) return;
    final has = await store.hasKey();
    if (mounted) setState(() => _brainHasKey = has);
  }

  /// Permission state for the background-alerts section. Failures
  /// just leave the status text empty (the section still works).
  Future<void> _refreshBackgroundStatus() async {
    try {
      final st = await widget.backgroundAlerts.permissionStatus();
      if (!mounted) return;
      setState(() {
        _bgStatusText = st.ready
            ? 'Ready: notifications allowed, location "Allow all the time".'
            : 'Notifications: ${st.notificationsGranted ? 'allowed' : 'not allowed'} • '
                  'Location: ${_locationLabel(st.location)}.';
        _bgNeedsSettings =
            st.location == LocationPermission.whileInUse ||
            st.location == LocationPermission.denied;
      });
    } catch (_) {
      // Status is informational only.
    }
  }

  static String _locationLabel(LocationPermission p) {
    switch (p) {
      case LocationPermission.always:
        return 'Allow all the time';
      case LocationPermission.whileInUse:
        return 'While using the app';
      case LocationPermission.deniedForever:
        return 'Denied permanently';
      case LocationPermission.denied:
        return 'Denied';
      case LocationPermission.unableToDetermine:
        return 'Unknown';
    }
  }

  Future<void> _requestBackgroundPermissions() async {
    setState(() => _requestingBgPermissions = true);
    try {
      await widget.backgroundAlerts.requestPermissions();
      // Exact alarms make the 07:00 digest land on time; a denial
      // just falls back to inexact scheduling.
      await widget.backgroundAlerts.requestExactAlarmsPermission();
    } catch (_) {
      // Permission flow failures are reported via the status text.
    } finally {
      if (mounted) setState(() => _requestingBgPermissions = false);
    }
    await _refreshBackgroundStatus();
  }

  /// Geofence test surface: status + trigger log, so on-device
  /// verification needs no computer (see GEOFENCE_TEST_CHECKLIST.md).
  Future<void> _refreshGeofenceStatus() async {
    setState(() => _geofenceBusy = true);
    try {
      final availability = await _geofence.checkAvailability();
      final ids = await _geofence.syncedIds();
      final log = await _geofence.triggerLog();
      if (!mounted) return;
      setState(() {
        _geofenceLog = log;
        _geofenceStatusText = switch (availability) {
          GeofenceAvailability.available =>
            'Geofencing available. ${ids.length} region(s) registered'
                '${ids.isEmpty ? '' : ': ${ids.join(', ')}'}.',
          GeofenceAvailability.permissionDenied =>
            'Location is not set to "Allow all the time", so the '
                'phone will not deliver geofence entries while the '
                'app is closed. The 15-minute check still covers '
                'alerts.',
          GeofenceAvailability.unavailable =>
            'Geofencing is not available on this phone (Play '
                'Services missing or off). The 15-minute check still '
                'covers alerts.',
        };
      });
    } catch (_) {
      if (mounted) {
        setState(() => _geofenceStatusText = 'Could not check geofencing.');
      }
    } finally {
      if (mounted) setState(() => _geofenceBusy = false);
    }
  }

  Future<void> _registerTestGeofence() async {
    setState(() => _geofenceBusy = true);
    try {
      final pos = await widget.proximity.currentPosition();
      if (pos == null) {
        if (mounted) {
          setState(
            () => _geofenceStatusText =
                'Could not get your location — allow location first.',
          );
        }
        return;
      }
      final ok = await _geofence.registerTestGeofence(
        latitude: pos.latitude,
        longitude: pos.longitude,
      );
      if (!mounted) return;
      setState(
        () => _geofenceStatusText = ok
            ? 'Test geofence registered here (150 m). You are inside '
                  'it, so an "entered: test:here" line should appear '
                  'in the trigger log within a minute or two — tap '
                  '"Refresh" to check. Walking out and back in should '
                  'add another line.'
            : 'Could not register the test geofence. Check that '
                  'location is "Allow all the time" and background '
                  'alerts are on.',
      );
    } finally {
      if (mounted) setState(() => _geofenceBusy = false);
    }
  }

  Future<void> _sendTestDigest() async {
    setState(() {
      _sendingTestDigest = true;
      _testDigestResult = null;
    });
    final ok = await widget.digest.sendTestDigest(client: widget.client);
    if (!mounted) return;
    setState(() {
      _sendingTestDigest = false;
      _testDigestResult = ok
          ? 'Test digest sent — check your notifications.'
          : 'Could not build the digest (are you online?).';
    });
  }

  Future<void> _sendTestWeeklyDigest() async {
    setState(() {
      _sendingTestWeeklyDigest = true;
      _testWeeklyDigestResult = null;
    });
    final ok = await widget.digest.sendTestWeeklyDigest(client: widget.client);
    if (!mounted) return;
    setState(() {
      _sendingTestWeeklyDigest = false;
      _testWeeklyDigestResult = ok
          ? 'Test weekly digest sent — check your notifications.'
          : 'Could not build the weekly digest (are you online?).';
    });
  }

  /// Loads the morning-digest diagnostics (pending scheduled
  /// notifications, last schedule attempt, exact-alarm state, stored
  /// scheduled date, last background run, last backup delivery, last
  /// weekly backup delivery) and renders them as plain text lines.
  /// Failures just leave a one-line note — the diagnostics must
  /// never break Settings.
  Future<void> _refreshDigestDiagnostics() async {
    if (!mounted) return;
    setState(() => _loadingDigestDiagnostics = true);
    try {
      final pending = await widget.digest.pendingDigestNotifications();
      final attempt = await widget.digest.lastScheduleAttempt();
      final exact = await widget.digest.exactAlarmsAllowed();
      final storedDate = await widget.digest.lastScheduledDate();
      final lastRun = await BackgroundAlertsService.lastBackgroundRun();
      final backupDate = await widget.digest.lastBackupDeliveredDate();
      final weeklyBackupDate = await widget.digest
          .lastWeeklyBackupDeliveredDate();
      if (!mounted) return;
      final lines = <String>[];
      lines.add('Pending scheduled notifications:');
      if (pending.isEmpty) {
        lines.add('  none — no digest alarm is currently scheduled.');
      } else {
        for (final p in pending) {
          final firstBodyLine = (p.body ?? '').split('\n').first;
          final body = firstBodyLine.isEmpty ? '' : ' — $firstBodyLine';
          lines.add('  • id ${p.id}: ${p.title ?? '(no title)'}$body');
        }
      }
      lines.add(
        'Last schedule attempt: ${attempt == null ? 'none recorded yet' : _formatDigestAttempt(attempt)}',
      );
      lines.add('Exact alarms allowed: ${exact ? 'yes' : 'no'}');
      lines.add('Stored scheduled date: ${storedDate ?? 'none'}');
      lines.add(
        'Last background run: ${lastRun == null ? 'never recorded — WorkManager has not run yet' : '$lastRun'}',
      );
      lines.add('Last backup delivery: ${backupDate ?? 'none'}');
      lines.add('Last weekly backup delivery: ${weeklyBackupDate ?? 'none'}');
      setState(() {
        _loadingDigestDiagnostics = false;
        _digestDiagnosticsText = lines.join('\n');
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loadingDigestDiagnostics = false;
        _digestDiagnosticsText = 'Could not load diagnostics.';
      });
    }
  }

  static String _formatDigestAttempt(DigestScheduleAttempt attempt) {
    final exact = attempt.exact == null
        ? ''
        : attempt.exact!
        ? ' (exact)'
        : ' (inexact)';
    final scheduledFor = attempt.scheduledFor == null
        ? ''
        : ' — scheduled for ${attempt.scheduledFor}';
    final error = attempt.error == null ? '' : ' — error: ${attempt.error}';
    return '${attempt.attemptedAt} — ${attempt.outcome}$exact$scheduledFor$error';
  }

  /// Forces a digest (re)schedule with fresh data, then refreshes
  /// the diagnostics so the recorded outcome is visible on screen
  /// immediately.
  Future<void> _rescheduleDigestNow() async {
    setState(() {
      _reschedulingDigest = true;
      _rescheduleDigestResult = null;
    });
    try {
      await widget.digest.ensureScheduled(
        client: widget.client,
        isPro: widget.subscription.isPro,
        enabled: widget.settings.morningDigestEnabled,
        force: true,
      );
    } catch (_) {
      // ensureScheduled swallows its own failures; the diagnostics
      // below show the recorded outcome either way.
    }
    if (!mounted) return;
    setState(() {
      _reschedulingDigest = false;
      _rescheduleDigestResult =
          'Re-schedule requested — see the diagnostics below.';
    });
    await _refreshDigestDiagnostics();
  }

  Future<void> _updateWidgetNow() async {
    setState(() {
      _updatingWidget = true;
      _widgetResult = null;
    });
    await widget.widgetService.refresh(client: widget.client);
    if (!mounted) return;
    setState(() {
      _updatingWidget = false;
      _widgetResult =
          'Widget updated — add it from your home screen: long-press '
          'the home screen, tap Widgets, find Redunator.';
    });
  }

  Future<void> _loadVersionLabel() async {
    final label = await UpdateService.currentVersionLabel();
    if (!mounted) return;
    setState(() => _versionLabel = label);
  }

  Future<void> _checkForUpdate() async {
    setState(() {
      _checkingUpdate = true;
      _updateText = null;
    });
    final info = await UpdateService.checkForUpdate(widget.client);
    if (!mounted) return;
    setState(() => _checkingUpdate = false);
    if (info == null) {
      setState(() => _updateText = 'You are up to date ($_versionLabel).');
      return;
    }
    final wantsDownload = await UpdateService.showUpdateDialog(context, info);
    if (!mounted) return;
    if (!wantsDownload) {
      setState(
        () => _updateText =
            'Update ${info.tag} is available — tap '
            'Check for updates again to download it.',
      );
      return;
    }
    // The download runs in the app with real progress (see
    // UpdateService.downloadAndInstall); the status line below only
    // reports its outcome — it never claims a download is running.
    final outcome = await UpdateService.downloadAndInstall(context, info);
    if (!mounted) return;
    setState(() {
      _updateText = switch (outcome) {
        UpdateDownloadOutcome.downloaded =>
          'Downloaded ${info.tag} — the installer should be open.',
        UpdateDownloadOutcome.failed =>
          'Download failed — tap Check for updates to retry.',
        UpdateDownloadOutcome.cancelled => 'Download cancelled.',
        UpdateDownloadOutcome.browserFallback =>
          'Opened ${info.tag} in your browser — check your Downloads.',
      };
    });
  }

  @override
  void dispose() {
    _baseUrlController.dispose();
    _brainBaseUrlController.dispose();
    _brainModelController.dispose();
    _brainKeyController.dispose();
    _feedbackController.dispose();
    super.dispose();
  }

  Future<void> _checkHealth() async {
    setState(() {
      _checkingHealth = true;
      _healthText = null;
    });
    try {
      final h = await widget.client.getHealth();
      if (!mounted) return;
      setState(() {
        _healthText =
            'OK — model v${h.modelVersion}, latest violation data ${h.latestViolationDate}.';
      });
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _healthText = 'Backend error: ${e.message}');
    } catch (e) {
      if (!mounted) return;
      setState(() => _healthText = 'Unreachable: $e');
    } finally {
      if (mounted) setState(() => _checkingHealth = false);
    }
  }

  Future<void> _refreshPackState() async {
    final downloaded = await _offlineMap.isDownloaded();
    if (mounted) setState(() => _packDownloaded = downloaded);
  }

  Future<void> _downloadPack() async {
    setState(() {
      _packBusy = true;
      _packProgress = 0;
      _packResult = null;
    });
    try {
      await _offlineMap.download(
        onProgress: (f) {
          if (mounted) setState(() => _packProgress = f);
        },
      );
      if (!mounted) return;
      setState(() {
        _packDownloaded = true;
        _packResult = 'Offline map downloaded and verified. '
            'It turns on by itself when you have no connection, '
            'or tap "Offline map" on the Map tab.';
      });
    } catch (e) {
      if (mounted) setState(() => _packResult = '$e');
    } finally {
      if (mounted) {
        setState(() {
          _packBusy = false;
          _packProgress = null;
        });
      }
    }
  }

  Future<void> _sendFeedback() async {
    final text = _feedbackController.text.trim();
    if (text.isEmpty) return;
    setState(() {
      _sendingFeedback = true;
      _feedbackResult = null;
    });
    try {
      await widget.client.sendFeedback(
        UserFeedback(text: text, rating: _feedbackRating, category: 'app'),
      );
      if (!mounted) return;
      setState(() {
        _feedbackResult = 'Feedback sent — thank you.';
        _feedbackController.clear();
      });
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _feedbackResult = 'Could not send: ${e.message}');
    } finally {
      if (mounted) setState(() => _sendingFeedback = false);
    }
  }

  Future<void> _syncToBackend() async {
    setState(() => _syncingSettings = true);
    try {
      await widget.client.updateUserSettings({
        'units': widget.settings.units,
        'alert_radius_m': widget.settings.alertDistanceM,
        'risk_threshold': widget.settings.riskThresholdPct >= 75
            ? 'HIGH'
            : widget.settings.riskThresholdPct >= 40
            ? 'MEDIUM'
            : 'LOW',
      });
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Settings saved to the backend.')),
      );
    } on ApiException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not save to backend: ${e.message}')),
      );
    } finally {
      if (mounted) setState(() => _syncingSettings = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.settings;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        const Text(
          'Proximity alerts',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        Text('Alert distance: ${s.formatDistance(s.alertDistanceM)}'),
        Slider(
          value: s.alertDistanceM,
          min: 50,
          max: 2000,
          divisions: 39,
          label: '${s.alertDistanceM.round()} m',
          onChanged: (v) async {
            await s.setAlertDistanceM(v);
            setState(() {});
            widget.onSettingsChanged();
          },
        ),
        Text(
          'Risk threshold: ${s.riskThresholdPct.round()}% '
          '(alert when a camera within range is above this risk)',
        ),
        Slider(
          value: s.riskThresholdPct,
          min: 10,
          max: 100,
          divisions: 18,
          label: '${s.riskThresholdPct.round()}%',
          onChanged: (v) async {
            await s.setRiskThresholdPct(v);
            setState(() {});
            widget.onSettingsChanged();
          },
        ),
        const SizedBox(height: 8),
        const Text(
          'Alerts work while the app is open. Pro users can also '
          'enable background alerts below, which keep watching while '
          'the app is closed.',
        ),
        const SizedBox(height: 8),
        const Text(
          'Sounds',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        const Text(
          'Every alert kind has its own sound, so you can tell what '
          'happened without looking at the phone — and every app '
          'function has its own tap sound. Play each one below.',
        ),
        const SizedBox(height: 4),
        ...AlertSound.values.map(
          (a) => Row(
            children: [
              Expanded(child: Text(a.label)),
              IconButton(
                tooltip: 'Play: ${a.label}',
                icon: const Icon(Icons.play_arrow),
                onPressed: () => unawaited(widget.sound.testAlert(a)),
              ),
            ],
          ),
        ),
        const SizedBox(height: 4),
        const Text('App sounds'),
        ...UiSound.values.map(
          (u) => Row(
            children: [
              Expanded(child: Text(u.label)),
              IconButton(
                tooltip: 'Play: ${u.label}',
                icon: const Icon(Icons.play_arrow),
                onPressed: () => unawaited(widget.sound.testUi(u)),
              ),
            ],
          ),
        ),
        const Divider(height: 32),
        const Text(
          'Pro alert distance',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        AnimatedBuilder(
          animation: widget.subscription,
          builder: (context, _) {
            if (!widget.subscription.isPro) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Choose how far out proximity alerts warn you — '
                    '100 m, 250 m, 500 m or 1 km. A Pro feature; free '
                    'users keep the slider above.',
                  ),
                  ProUpsellCard(
                    subscription: widget.subscription,
                    sound: widget.sound,
                    showTitle: false,
                  ),
                ],
              );
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'How far out proximity alerts warn you. Applies '
                  'immediately — the watcher restarts with the new '
                  'distance.',
                ),
                const SizedBox(height: 8),
                SegmentedButton<double>(
                  segments: AppSettings.proAlertDistanceOptions
                      .map(
                        (d) => ButtonSegment<double>(
                          value: d,
                          label: Text(s.formatDistance(d)),
                        ),
                      )
                      .toList(),
                  selected: {s.proAlertDistanceM},
                  onSelectionChanged: (sel) async {
                    unawaited(widget.sound.playTap());
                    await s.setProAlertDistanceM(sel.first);
                    setState(() {});
                    widget.onSettingsChanged();
                  },
                ),
              ],
            );
          },
        ),
        const Divider(height: 32),
        const Text(
          'Background alerts',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        AnimatedBuilder(
          animation: widget.subscription,
          builder: (context, _) {
            if (!widget.subscription.isPro) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Pro keeps watching even when the app is closed: '
                    'about every 15 minutes it checks whether you are '
                    'near a HIGH-risk camera and sends a local '
                    'notification — at most one per camera per day. '
                    'Needs the notification permission and location '
                    'set to "Allow all the time".',
                  ),
                  ProUpsellCard(
                    subscription: widget.subscription,
                    sound: widget.sound,
                    showTitle: false,
                  ),
                ],
              );
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Background alerts'),
                  subtitle: Text(_bgStatusText ?? 'Checking permissions…'),
                  value: s.backgroundAlertsEnabled,
                  onChanged: (v) async {
                    unawaited(widget.sound.playTap());
                    await s.setBackgroundAlertsEnabled(v);
                    try {
                      await widget.backgroundAlerts.syncWithPro(
                        isPro: widget.subscription.isPro,
                        enabled: v,
                      );
                    } catch (_) {
                      // A scheduling failure leaves the toggle saved;
                      // the next app start retries the registration.
                    }
                    setState(() {});
                  },
                ),
                const Text(
                  'Checks about every 15 minutes while Pro is active '
                  '(Android may defer a run in Doze / battery saver, '
                  'so a background alert can arrive late). Only the '
                  'same risk lookups the app already makes leave the '
                  'phone — no location is sent anywhere else.',
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  onPressed: _requestingBgPermissions
                      ? null
                      : () {
                          unawaited(widget.sound.playTap());
                          _requestBackgroundPermissions();
                        },
                  icon: const Icon(Icons.location_on),
                  label: Text(
                    _requestingBgPermissions
                        ? 'Requesting…'
                        : 'Enable notifications & location',
                  ),
                ),
                if (_bgNeedsSettings) ...[
                  const SizedBox(height: 8),
                  OutlinedButton.icon(
                    onPressed: () async {
                      unawaited(widget.sound.playTap());
                      await widget.backgroundAlerts.openAppSettings();
                      await _refreshBackgroundStatus();
                    },
                    icon: const Icon(Icons.settings),
                    label: const Text(
                      'Open app settings (allow location all the time)',
                    ),
                  ),
                ],
              ],
            );
          },
        ),
        const Divider(height: 32),
        const Text(
          'Geofence test',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        const Text(
          'Saved cameras and watch areas also register as phone '
          'geofences, so entering one triggers an alert check right '
          'away instead of waiting for the 15-minute check. Use this '
          'to verify that works on this phone.',
        ),
        const SizedBox(height: 8),
        if (_geofenceStatusText != null) Text(_geofenceStatusText!),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            OutlinedButton.icon(
              onPressed: _geofenceBusy
                  ? null
                  : () {
                      unawaited(widget.sound.playTap());
                      unawaited(_refreshGeofenceStatus());
                    },
              icon: const Icon(Icons.refresh),
              label: const Text('Check status & log'),
            ),
            OutlinedButton.icon(
              onPressed: _geofenceBusy
                  ? null
                  : () {
                      unawaited(widget.sound.playTap());
                      unawaited(_registerTestGeofence());
                    },
              icon: const Icon(Icons.my_location),
              label: const Text('Register test geofence here'),
            ),
            OutlinedButton.icon(
              onPressed: _geofenceBusy
                  ? null
                  : () async {
                      unawaited(widget.sound.playTap());
                      await _geofence.clearTriggerLog();
                      unawaited(_refreshGeofenceStatus());
                    },
              icon: const Icon(Icons.delete_outline),
              label: const Text('Clear log'),
            ),
          ],
        ),
        const SizedBox(height: 8),
        const Text(
          'Trigger log (newest first)',
          style: TextStyle(fontWeight: FontWeight.bold),
        ),
        if (_geofenceLog.isEmpty)
          const Text(
            'No entries yet. Register the test geofence, wait a '
            'minute, then tap "Check status & log".',
          )
        else
          ..._geofenceLog.take(20).map((e) => Text(e.label)),
        const Divider(height: 32),
        const Text(
          'Morning digest',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        AnimatedBuilder(
          animation: widget.subscription,
          builder: (context, _) {
            if (!widget.subscription.isPro) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Pro sends a daily 07:00 summary of today’s '
                    'predicted risk for your saved intersections, '
                    'plus the safest time to leave (estimates). '
                    'With nothing saved yet, the digest reminds you '
                    'to save some.',
                  ),
                  ProUpsellCard(
                    subscription: widget.subscription,
                    sound: widget.sound,
                    showTitle: false,
                  ),
                ],
              );
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Morning digest'),
                  subtitle: Text(
                    'Daily at ${s.digestTimeLabel}: today’s predicted risk for your '
                    'saved intersections, plus the safest time to '
                    'leave (estimates).',
                  ),
                  value: s.morningDigestEnabled,
                  onChanged: (v) async {
                    unawaited(widget.sound.playTap());
                    await s.setMorningDigestEnabled(v);
                    try {
                      await widget.digest.ensureScheduled(
                        client: widget.client,
                        isPro: widget.subscription.isPro,
                        enabled: v,
                        force: true,
                      );
                    } catch (_) {
                      // A scheduling failure leaves the toggle saved;
                      // the next app start retries.
                    }
                    setState(() {});
                  },
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.schedule),
                  title: const Text('Digest time'),
                  subtitle: Text(
                    'Currently ${s.digestTimeLabel}. The Sunday weekly '
                    'digest uses the same time.',
                  ),
                  trailing: const Icon(Icons.edit),
                  onTap: () async {
                    unawaited(widget.sound.playTap());
                    final picked = await showTimePicker(
                      context: context,
                      initialTime: TimeOfDay(
                        hour: s.digestHour,
                        minute: s.digestMinute,
                      ),
                    );
                    if (picked == null) return;
                    await s.setDigestTime(picked.hour, picked.minute);
                    // Replace both alarms at the new time now; the
                    // backup window follows the chosen time too.
                    try {
                      await widget.digest.ensureScheduled(
                        client: widget.client,
                        isPro: widget.subscription.isPro,
                        enabled: s.morningDigestEnabled,
                        force: true,
                      );
                      await widget.digest.ensureWeeklyScheduled(
                        client: widget.client,
                        isExclusive: widget.subscription.isExclusive,
                        enabled: s.weeklyDigestEnabled,
                        force: true,
                      );
                    } catch (_) {}
                    if (mounted) setState(() {});
                    unawaited(_refreshDigestDiagnostics());
    unawaited(_refreshPackState());
                  },
                ),
                const Text(
                  'Covers your saved intersections. With none saved, '
                  'the digest reminds you to save some instead of '
                  'sending an empty summary.',
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  onPressed: _sendingTestDigest
                      ? null
                      : () {
                          unawaited(widget.sound.playTap());
                          _sendTestDigest();
                        },
                  icon: const Icon(Icons.notifications),
                  label: Text(
                    _sendingTestDigest ? 'Sending…' : 'Send test digest now',
                  ),
                ),
                if (_testDigestResult != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(_testDigestResult!),
                  ),
                const SizedBox(height: 16),
                const Text(
                  'Morning digest diagnostics',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 4),
                const Text(
                  'If the digest misses, this shows whether '
                  'the alarm is actually scheduled and what the last '
                  'scheduling attempt did.',
                ),
                const SizedBox(height: 8),
                if (_digestDiagnosticsText != null)
                  Text(_digestDiagnosticsText!),
                if (_loadingDigestDiagnostics)
                  const Padding(
                    padding: EdgeInsets.only(top: 8),
                    child: Text('Loading diagnostics…'),
                  ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    OutlinedButton.icon(
                      onPressed: _loadingDigestDiagnostics
                          ? null
                          : () {
                              unawaited(widget.sound.playTap());
                              unawaited(_refreshDigestDiagnostics());
    unawaited(_refreshPackState());
                            },
                      icon: const Icon(Icons.refresh),
                      label: const Text('Refresh diagnostics'),
                    ),
                    OutlinedButton.icon(
                      onPressed: _reschedulingDigest
                          ? null
                          : () {
                              unawaited(widget.sound.playTap());
                              unawaited(_rescheduleDigestNow());
                            },
                      icon: const Icon(Icons.alarm),
                      label: Text(
                        _reschedulingDigest
                            ? 'Re-scheduling…'
                            : 'Re-schedule digest now',
                      ),
                    ),
                  ],
                ),
                if (_rescheduleDigestResult != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(_rescheduleDigestResult!),
                  ),
              ],
            );
          },
        ),
        const Divider(height: 32),
        const Text(
          'Watch areas',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        AnimatedBuilder(
          animation: Listenable.merge([widget.subscription, widget.areaWatch]),
          builder: (context, _) {
            if (!widget.subscription.isExclusive) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Exclusive watches a whole neighbourhood: '
                    'long-press the map to watch an area, and the '
                    'background check alerts you when ANY camera '
                    'inside it is HIGH today — even when you are not '
                    'there.',
                  ),
                  ProUpsellCard(
                    subscription: widget.subscription,
                    sound: widget.sound,
                    showTitle: false,
                  ),
                ],
              );
            }
            final areas = widget.areaWatch.areas;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Long-press the map to watch an area. The background '
                  'check alerts you (at most once per area per day) '
                  'when any camera inside it is HIGH today.',
                ),
                if (areas.isEmpty)
                  const Padding(
                    padding: EdgeInsets.only(top: 8),
                    child: Text('No watch areas yet.'),
                  ),
                ...areas.map(
                  (a) => ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.radar),
                    title: Text(a.name),
                    subtitle: Text(
                      a.radiusM >= 1000
                          ? '${(a.radiusM / 1000).toStringAsFixed(a.radiusM % 1000 == 0 ? 0 : 1)} km radius'
                          : '${a.radiusM.round()} m radius',
                    ),
                    trailing: IconButton(
                      tooltip: 'Remove watch area',
                      icon: const Icon(Icons.delete_outline),
                      onPressed: () async {
                        unawaited(widget.sound.playTap());
                        await widget.areaWatch.remove(a.id);
                      },
                    ),
                  ),
                ),
              ],
            );
          },
        ),
        const Divider(height: 32),
        const Text(
          'Spoken alerts',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        AnimatedBuilder(
          animation: widget.subscription,
          builder: (context, _) {
            if (!widget.subscription.isExclusive) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Exclusive speaks the warning out loud when a '
                    'proximity alert fires, so you hear it without '
                    'looking at the phone. Uses the device’s '
                    'text-to-speech voice.',
                  ),
                  ProUpsellCard(
                    subscription: widget.subscription,
                    sound: widget.sound,
                    showTitle: false,
                  ),
                ],
              );
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Spoken alerts'),
                  subtitle: const Text(
                    'A voice warning ("High risk camera ahead…") when '
                    'a proximity alert fires. Foreground only.',
                  ),
                  value: s.spokenAlertsEnabled,
                  onChanged: (v) async {
                    unawaited(widget.sound.playTap());
                    await s.setSpokenAlertsEnabled(v);
                    widget.spoken.enabled = v;
                    setState(() {});
                  },
                ),
                OutlinedButton.icon(
                  onPressed: () async {
                    unawaited(widget.sound.playTap());
                    await widget.spoken.testSpeak();
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('Spoken alert test played.'),
                      ),
                    );
                  },
                  icon: const Icon(Icons.record_voice_over),
                  label: const Text('Test spoken alert'),
                ),
              ],
            );
          },
        ),

        const Divider(height: 32),
        const Text(
          'Voice commands',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        AnimatedBuilder(
          animation: widget.subscription,
          builder: (context, _) {
            if (!widget.subscription.isExclusive) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Exclusive adds hands-free voice commands: tap '
                    'the microphone and ask "nearest camera" or '
                    '"risk at State and 79th", or turn on the '
                    '"hey Freda" wake word. Recognition runs '
                    'on-device; nothing is recorded or sent anywhere.',
                  ),
                  ProUpsellCard(
                    subscription: widget.subscription,
                    sound: widget.sound,
                    showTitle: false,
                  ),
                ],
              );
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Tap the microphone button on any tab and say: '
                  'nearest camera, risk at State and 79th, safest '
                  'time to leave, read my digest, report a ticket, '
                  'repeat that, stop, or help. Answers are spoken '
                  'back short. Recognition is on-device only — no '
                  'audio is recorded, stored, or sent anywhere. '
                  'Microphone permission is asked at first use.',
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Voice commands'),
                  subtitle: const Text(
                    'Tap-to-talk microphone button with spoken answers.',
                  ),
                  value: s.voiceCommandsEnabled,
                  onChanged: (v) async {
                    unawaited(widget.sound.playTap());
                    await s.setVoiceCommandsEnabled(v);
                    widget.voice.enabled = v;
                    if (!v && widget.voice.wakeEnabled) {
                      await widget.voice.setWakeEnabled(false);
                      await s.setWakeWordEnabled(false);
                    }
                    setState(() {});
                  },
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Wake word: "hey Freda"'),
                  subtitle: const Text(
                    'Off by default. While on, Redunator listens '
                    'on-device for the wake phrase with a persistent '
                    'notification showing. It uses extra battery, '
                    'holds the microphone, and can miss or mishear '
                    'in car noise. "Freda" is a made-up name, '
                    'so ordinary talk (radio, passengers) '
                    'should false-trigger it less than a common '
                    'word would, but it can still mishear. In noise, '
                    'Freda repeats back what she heard and asks '
                    'yes or no instead of guessing. '
                    'Transcripts without the wake phrase '
                    'are discarded immediately.',
                  ),
                  value: s.wakeWordEnabled,
                  onChanged: s.voiceCommandsEnabled
                      ? (v) async {
                          unawaited(widget.sound.playTap());
                          widget.voice.enabled = true;
                          final ok = await widget.voice.setWakeEnabled(v);
                          await s.setWakeWordEnabled(ok && v);
                          if (v && !ok && context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text(
                                  'Wake word could not start. '
                                  'Check microphone permission.',
                                ),
                              ),
                            );
                          }
                          setState(() {});
                        }
                      : null,
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Whisper listening (test)'),
                  subtitle: const Text(
                    'Optional on-device Whisper base transcribes '
                    'commands instead of Android. Wake word stays '
                    'Android. Needs a one-time 148 MB model '
                    'download below; answers come after you stop '
                    'talking and may be slower. Turn off anytime '
                    'to go back to Android listening.',
                  ),
                  value: s.whisperListeningEnabled,
                  onChanged: s.voiceCommandsEnabled
                      ? (v) async {
                          unawaited(widget.sound.playTap());
                          await s.setWhisperListeningEnabled(v);
                          setState(() {});
                        }
                      : null,
                ),
                FutureBuilder<bool>(
                  future: WhisperModelManager().isDownloaded(),
                  builder: (context, snap) {
                    final ready = snap.data == true;
                    return Row(
                      children: [
                        Expanded(
                          child: Text(
                            ready
                                ? 'Whisper model on this phone (148 MB).'
                                : 'Whisper model not downloaded yet.',
                          ),
                        ),
                        if (!ready)
                          OutlinedButton(
                            onPressed: () async {
                              unawaited(widget.sound.playTap());
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                  content: Text(
                                    'Downloading Whisper model (148 MB)…',
                                  ),
                                ),
                              );
                              try {
                                await WhisperModelManager().download();
                                if (context.mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(
                                      content: Text(
                                        'Whisper model ready. Turn on '
                                        'Whisper listening to try it.',
                                      ),
                                    ),
                                  );
                                }
                              } catch (_) {
                                if (context.mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(
                                      content: Text(
                                        'Whisper download failed. '
                                        'Check connection and retry.',
                                      ),
                                    ),
                                  );
                                }
                              }
                              setState(() {});
                            },
                            child: const Text('Download Whisper model'),
                          ),
                        if (ready)
                          OutlinedButton(
                            onPressed: () async {
                              await WhisperModelManager().delete();
                              await s.setWhisperListeningEnabled(false);
                              setState(() {});
                            },
                            child: const Text('Delete model'),
                          ),
                      ],
                    );
                  },
                ),
                OutlinedButton.icon(
                  onPressed: s.voiceCommandsEnabled
                      ? () async {
                          unawaited(widget.sound.playTap());
                          widget.voice.enabled = true;
                          await widget.voice.tapToTalk();
                        }
                      : null,
                  icon: const Icon(Icons.mic),
                  label: const Text('Try a voice command'),
                ),
              ],
            );
          },
        ),
        const Divider(height: 32),
        const Text(
          'Brain (AI planner)',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        AnimatedBuilder(
          animation: widget.subscription,
          builder: (context, _) {
            if (!widget.subscription.isExclusive) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Exclusive adds an optional AI brain for '
                    'planning and explaining: "plan my morning", '
                    '"why is State and 79th high", "watch Columbus '
                    'and Illinois". It uses your own AI provider '
                    'key, only ever proposes actions from a fixed '
                    'list, and asks before changing anything. '
                    'Direct voice commands stay instant and '
                    'on-device either way.',
                  ),
                  ProUpsellCard(
                    subscription: widget.subscription,
                    sound: widget.sound,
                    showTitle: false,
                  ),
                ],
              );
            }
            final preset = brainPresetById(s.brainPresetId);
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Optional. With a brain set up, Freda can plan '
                  'and explain: "plan my morning", "why is State '
                  'and 79th high", "watch Columbus and Illinois", '
                  '"get me to State and 79th by 9". For a drive, '
                  'she works out the leaving time on the phone '
                  'from hourly estimates, closures, events, and '
                  'weather, speaks the plan, and only sets a '
                  'departure alert after your yes. Redunator '
                  'advises departure and approach; Maps does the '
                  'navigation. The brain only '
                  'proposes actions from a fixed list — save or '
                  'remove a camera, set an alert, watch an area, '
                  'change the digest time, explain risk, plan a '
                  'departure. Every '
                  'action is checked on the phone, changes need '
                  'your spoken yes, and "undo that" takes the '
                  'last one back. It cannot spend money, send '
                  'messages, share your location, or delete '
                  'anything. Direct commands (nearest camera, '
                  'risk at, digest) never use the brain.',
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<BrainProvider>(
                  initialValue: s.brainProvider,
                  decoration: const InputDecoration(
                    labelText: 'Brain provider',
                    border: OutlineInputBorder(),
                  ),
                  items: const [
                    DropdownMenuItem(
                      value: BrainProvider.none,
                      child: Text('None (brain off)'),
                    ),
                    DropdownMenuItem(
                      value: BrainProvider.api,
                      child: Text('API (your own key)'),
                    ),
                    DropdownMenuItem(
                      value: BrainProvider.onDevice,
                      child: Text('On-device model (private, offline)'),
                    ),
                  ],
                  onChanged: (v) async {
                    if (v == null) return;
                    unawaited(widget.sound.playTap());
                    await s.setBrainProvider(v);
                    setState(() {});
                    unawaited(_refreshLocalModelState());
                  },
                ),
                if (s.brainProvider == BrainProvider.onDevice) ...[
                  const SizedBox(height: 12),
                  const Text(
                    'The brain runs on this phone. Nothing about a '
                    'brain request leaves the phone — no provider, '
                    'no key, no bill, works offline. The trade: it '
                    'thinks slower than an API brain (seconds to '
                    'tens of seconds), uses battery and memory '
                    'while it thinks, and a small model makes more '
                    'mistakes — invalid steps are dropped and '
                    'reported, same as the API brain, and changes '
                    'still need your spoken yes.',
                  ),
                  const SizedBox(height: 12),
                  DropdownButtonFormField<String>(
                    initialValue: localBrainModelById(s.brainLocalModelId).id,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: 'On-device model',
                      border: OutlineInputBorder(),
                    ),
                    items: [
                      for (final m in kLocalBrainModels)
                        DropdownMenuItem(
                          value: m.id,
                          child: Text('${m.label} — ${m.approxSizeLabel}'),
                        ),
                    ],
                    onChanged: _localState == LocalModelState.downloading
                        ? null
                        : (v) async {
                            if (v == null) return;
                            unawaited(widget.sound.playTap());
                            await s.setBrainLocalModelId(v);
                            setState(() => _localResult = null);
                            unawaited(_refreshLocalModelState());
                          },
                  ),
                  const SizedBox(height: 8),
                  Text(localBrainModelById(s.brainLocalModelId).blurb),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text(
                      'Use GPU for on-device brain (experimental)',
                    ),
                    subtitle: const Text(
                      'Off by default. May think faster on some '
                      'phones, may fail on others — a failure '
                      'retries on the CPU and tells you. Test '
                      'with the button below after turning it on. '
                      'If a test times out, close and reopen '
                      'Redunator before testing the CPU brain.',
                    ),
                    value: s.brainLocalGpuEnabled,
                    onChanged: (v) async {
                      unawaited(widget.sound.playTap());
                      await s.setBrainLocalGpuEnabled(v);
                      setState(() {});
                    },
                  ),
                  const SizedBox(height: 8),
                  Text(switch (_localState) {
                    LocalModelState.ready =>
                      'Status: downloaded and ready on this phone.',
                    LocalModelState.downloading =>
                      'Status: downloading… keep the app open.',
                    LocalModelState.verifying =>
                      'Status: verifying the download…',
                    LocalModelState.failed =>
                      'Status: not downloaded (last attempt failed).',
                    LocalModelState.notDownloaded =>
                      'Status: not downloaded yet. The brain '
                          'cannot run until you download it.',
                  }),
                  if (_localState == LocalModelState.downloading ||
                      _localState == LocalModelState.verifying) ...[
                    const SizedBox(height: 8),
                    LinearProgressIndicator(value: _localProgress),
                  ],
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      if (_localState != LocalModelState.ready &&
                          _localState != LocalModelState.downloading &&
                          _localState != LocalModelState.verifying)
                        FilledButton.icon(
                          onPressed: () {
                            unawaited(widget.sound.playTap());
                            unawaited(_downloadLocalModel());
                          },
                          icon: const Icon(Icons.download),
                          label: Text(
                            'Download model '
                            '(${localBrainModelById(s.brainLocalModelId).approxSizeLabel})',
                          ),
                        ),
                      if (_localState == LocalModelState.downloading)
                        OutlinedButton.icon(
                          onPressed: () {
                            widget.localModelDownloader?.cancel();
                          },
                          icon: const Icon(Icons.cancel),
                          label: const Text('Cancel download'),
                        ),
                      if (_localState == LocalModelState.ready) ...[
                        OutlinedButton.icon(
                          onPressed: _localEvalRunning
                              ? null
                              : () {
                                  unawaited(widget.sound.playTap());
                                  unawaited(_runLocalEval());
                                },
                          icon: const Icon(Icons.fact_check),
                          label: Text(
                            _localEvalRunning
                                ? 'Testing on-device brain…'
                                : 'Test on-device brain',
                          ),
                        ),
                        OutlinedButton.icon(
                          onPressed: () {
                            unawaited(widget.sound.playTap());
                            unawaited(_deleteLocalModel());
                          },
                          icon: const Icon(Icons.delete_outline),
                          label: const Text('Delete model'),
                        ),
                      ],
                    ],
                  ),
                  if (_localResult != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(_localResult!),
                    ),
                  if (_localEvalResult != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(_localEvalResult!),
                    ),
                  const SizedBox(height: 8),
                  Text(
                    'Privacy: with the on-device brain, your '
                    'request, saved cameras, and watch areas are '
                    'processed on the phone and sent nowhere. The '
                    'only download is the model file itself, from '
                    '${localBrainModelById(s.brainLocalModelId).downloadSourceText}. '
                    'Departure '
                    'plans still check closures, events, and '
                    'weather by asking the Redunator server about '
                    'the destination camera (its public '
                    'coordinates, not your GPS). If the phone '
                    'cannot run the model, Freda says so plainly '
                    'and direct commands keep working.',
                  ),
                ],
                if (s.brainProvider == BrainProvider.api) ...[
                  const SizedBox(height: 12),
                  const Text(
                    'Setup is just your key: pick the provider, '
                    'paste your API key, tap Save, then Test '
                    'brain. The address and a working model are '
                    'filled in for you (changeable under Advanced).',
                  ),
                  const SizedBox(height: 12),
                  DropdownButtonFormField<String>(
                    initialValue: s.brainPresetId,
                    decoration: const InputDecoration(
                      labelText: 'Provider',
                      border: OutlineInputBorder(),
                    ),
                    items: [
                      for (final p in kBrainPresets)
                        DropdownMenuItem(value: p.id, child: Text(p.label)),
                    ],
                    onChanged: (v) async {
                      if (v == null) return;
                      unawaited(widget.sound.playTap());
                      await s.setBrainPreset(v);
                      _brainBaseUrlController.text = s.brainBaseUrl;
                      _brainModelController.text = s.brainModel;
                      setState(() {});
                    },
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _brainKeyController,
                    obscureText: !_brainKeyVisible,
                    decoration: InputDecoration(
                      labelText: preset.needsKey
                          ? 'Your API key'
                          : 'API key (not needed for this provider)',
                      hintText: _brainHasKey
                          ? 'A key is saved. Paste a new one to replace it.'
                          : 'Paste your key, then tap Save.',
                      border: const OutlineInputBorder(),
                      suffixIcon: IconButton(
                        tooltip: _brainKeyVisible
                            ? 'Hide key'
                            : 'Show key while typing',
                        icon: Icon(
                          _brainKeyVisible
                              ? Icons.visibility_off
                              : Icons.visibility,
                        ),
                        onPressed: () => setState(
                          () => _brainKeyVisible = !_brainKeyVisible,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton.icon(
                        onPressed: _brainTesting
                            ? null
                            : () async {
                                unawaited(widget.sound.playTap());
                                final note = await _saveBrainSettings(s);
                                setState(() {
                                  _brainKeyResult =
                                      '${note == null ? '' : '$note '}'
                                      'Brain settings saved. '
                                      '${_brainHasKey ? 'Key stored securely on this phone.' : 'No key saved yet.'} '
                                      'Tap Test brain to check it, or '
                                      'try: "Hey Freda, plan my morning."';
                                });
                              },
                        icon: const Icon(Icons.save),
                        label: const Text('Save'),
                      ),
                      OutlinedButton.icon(
                        onPressed: _brainTesting
                            ? null
                            : () {
                                unawaited(widget.sound.playTap());
                                unawaited(_testBrain(s));
                              },
                        icon: const Icon(Icons.fact_check),
                        label: Text(_brainTesting ? 'Testing…' : 'Test brain'),
                      ),
                      if (_brainHasKey)
                        OutlinedButton.icon(
                          onPressed: () async {
                            unawaited(widget.sound.playTap());
                            await widget.brainKeyStore?.deleteKey();
                            await _loadBrainKeyState();
                            setState(() {
                              _brainKeyResult = 'Key removed from this phone.';
                            });
                          },
                          icon: const Icon(Icons.key_off),
                          label: const Text('Remove key'),
                        ),
                    ],
                  ),
                  if (_brainKeyResult != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(_brainKeyResult!),
                    ),
                  const SizedBox(height: 8),
                  ExpansionTile(
                    tilePadding: EdgeInsets.zero,
                    title: const Text('Advanced'),
                    subtitle: Text(
                      'Address and model (filled in for you: '
                      '${preset.label}, model '
                      '${s.brainConfig.effectiveModel.isEmpty ? 'not set' : s.brainConfig.effectiveModel})',
                    ),
                    children: [
                      TextField(
                        controller: _brainBaseUrlController,
                        decoration: const InputDecoration(
                          labelText: 'Base URL (OpenAI-compatible)',
                          border: OutlineInputBorder(),
                        ),
                        keyboardType: TextInputType.url,
                        onSubmitted: (v) async {
                          await s.setBrainBaseUrl(v);
                          setState(() {});
                        },
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: _brainModelController,
                        decoration: InputDecoration(
                          labelText: 'Model',
                          hintText: preset.defaultModel.isEmpty
                              ? preset.modelHint
                              : 'Leave empty for ${preset.defaultModel}',
                          border: const OutlineInputBorder(),
                        ),
                        onSubmitted: (v) async {
                          final note = await s.setBrainModel(v);
                          _brainModelController.text = s.brainModel;
                          setState(() => _brainKeyResult = note);
                        },
                      ),
                      const SizedBox(height: 8),
                      const Text(
                        'Model ids have no spaces or capitals. A '
                        'name typed like "3.5 flash" is corrected '
                        'to the real id when you save, and the '
                        'correction is shown above.',
                      ),
                      const SizedBox(height: 8),
                    ],
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    'Cost: the brain uses YOUR provider account. '
                    'Each brain request sends one short message '
                    '(plus one repair retry if its first plan is '
                    'invalid), so cost is whatever your provider '
                    'charges for a small chat request — Redunator '
                    'adds nothing and never sees your bill. '
                    'Direct voice commands are free and offline.',
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'Privacy: when the brain wakes, Redunator '
                    'sends your provider only your spoken request '
                    'as text, the time, your digest time, your '
                    'saved-camera and watch-area names, and a '
                    'short list of candidate camera names. It '
                    'never sends your GPS location, location '
                    'history, device ID, or audio — recognition '
                    'stays on the phone. Departure plans are '
                    'computed on the phone; closure/event/weather '
                    'checks ask the Redunator server about the '
                    'destination camera (its public coordinates, '
                    'not your GPS). Your key is stored '
                    'in the phone\'s secure storage and sent only '
                    'to the provider address above.',
                  ),
                ],
              ],
            );
          },
        ),
        const Divider(height: 32),
        const Text(
          'Weekly digest',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        AnimatedBuilder(
          animation: widget.subscription,
          builder: (context, _) {
            if (!widget.subscription.isExclusive) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Exclusive adds a Sunday 07:00 digest: one week '
                    'in review for each saved intersection — this '
                    'week’s mean vs the prior week’s, the worst day, '
                    'and spike days. The full report lives on the '
                    'Saved tab.',
                  ),
                  ProUpsellCard(
                    subscription: widget.subscription,
                    sound: widget.sound,
                    showTitle: false,
                  ),
                ],
              );
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Weekly digest'),
                  subtitle: Text(
                    'Sundays at ${s.digestTimeLabel} (your digest time): '
                    'one week in review for your saved intersections.',
                  ),
                  value: s.weeklyDigestEnabled,
                  onChanged: (v) async {
                    unawaited(widget.sound.playTap());
                    await s.setWeeklyDigestEnabled(v);
                    try {
                      await widget.digest.ensureWeeklyScheduled(
                        client: widget.client,
                        isExclusive: widget.subscription.isExclusive,
                        enabled: v,
                        force: true,
                      );
                    } catch (_) {}
                    setState(() {});
                  },
                ),
                OutlinedButton.icon(
                  onPressed: _sendingTestWeeklyDigest
                      ? null
                      : () {
                          unawaited(widget.sound.playTap());
                          _sendTestWeeklyDigest();
                        },
                  icon: const Icon(Icons.notifications),
                  label: Text(
                    _sendingTestWeeklyDigest
                        ? 'Sending…'
                        : 'Send test weekly digest now',
                  ),
                ),
                if (_testWeeklyDigestResult != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(_testWeeklyDigestResult!),
                  ),
              ],
            );
          },
        ),
        const Divider(height: 32),
        const Text(
          'Home-screen widget',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        AnimatedBuilder(
          animation: widget.subscription,
          builder: (context, _) {
            if (!widget.subscription.isExclusive) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Exclusive puts today’s risk for your saved '
                    'intersections on your home screen — no need to '
                    'open the app. It refreshes when the app opens '
                    'and from the background check.',
                  ),
                  ProUpsellCard(
                    subscription: widget.subscription,
                    sound: widget.sound,
                    showTitle: false,
                  ),
                ],
              );
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Shows today’s risk for your saved intersections. '
                  'Add it from your home screen: long-press the home '
                  'screen, tap Widgets, find Redunator.',
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  onPressed: _updatingWidget
                      ? null
                      : () {
                          unawaited(widget.sound.playTap());
                          _updateWidgetNow();
                        },
                  icon: const Icon(Icons.widgets),
                  label: Text(
                    _updatingWidget ? 'Updating…' : 'Update widget now',
                  ),
                ),
                if (_widgetResult != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(_widgetResult!),
                  ),
              ],
            );
          },
        ),
        const Divider(height: 32),
        const Text(
          'Backend',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _baseUrlController,
          decoration: const InputDecoration(
            labelText: 'Backend base URL',
            hintText: 'https://redunator-api-108691448805.us-central1.run.app',
            border: OutlineInputBorder(),
          ),
          onSubmitted: (v) async {
            await s.setBaseUrl(v);
            widget.onSettingsChanged();
            setState(() {});
          },
        ),
        const SizedBox(height: 4),
        const Text(
          'Default is the live Cloud Run backend. For local '
          'development use http://10.0.2.2:8000 (emulator) or the host '
          'LAN IP (physical device).',
          style: TextStyle(fontSize: 12, color: Colors.grey),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            ElevatedButton(
              onPressed: _checkingHealth
                  ? null
                  : () {
                      unawaited(widget.sound.playTap());
                      _checkHealth();
                    },
              child: Text(
                _checkingHealth ? 'Checking…' : 'Check backend health',
              ),
            ),
            const SizedBox(width: 8),
            ElevatedButton(
              onPressed: _syncingSettings
                  ? null
                  : () {
                      unawaited(widget.sound.playTap());
                      _syncToBackend();
                    },
              child: Text(
                _syncingSettings ? 'Saving…' : 'Save settings to backend',
              ),
            ),
          ],
        ),
        if (_healthText != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(_healthText!),
          ),
        const Divider(height: 32),
        const Text(
          'Map',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: Icon(
            hasMapsApiKey ? Icons.check_circle : Icons.error,
            color: hasMapsApiKey ? Colors.green : Colors.red,
          ),
          title: Text(
            hasMapsApiKey
                ? 'Google Maps API key configured'
                : 'Google Maps API key MISSING',
          ),
          subtitle: Text(
            hasMapsApiKey
                ? 'The map is enabled.'
                : 'Add the key in lib/config.dart and rebuild — see the '
                      'Map tab for step-by-step instructions.',
          ),
        ),
        const Divider(height: 32),
        const Text(
          'Units',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        SegmentedButton<String>(
          segments: const [
            ButtonSegment(value: 'metric', label: Text('Metric')),
            ButtonSegment(value: 'imperial', label: Text('Imperial')),
          ],
          selected: {s.units},
          onSelectionChanged: (sel) async {
            unawaited(widget.sound.playTap());
            await s.setUnits(sel.first);
            setState(() {});
          },
        ),
        const Divider(height: 32),
        const Text(
          'Appearance',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        SegmentedButton<String>(
          segments: const [
            ButtonSegment(value: 'system', label: Text('System')),
            ButtonSegment(value: 'light', label: Text('Light')),
            ButtonSegment(value: 'dark', label: Text('Dark')),
          ],
          selected: {s.themeMode},
          onSelectionChanged: (sel) async {
            unawaited(widget.sound.playTap());
            await s.setThemeMode(sel.first);
            setState(() {});
          },
        ),
        const SizedBox(height: 4),
        const Text(
          'System follows your phone. Dark also darkens the map.',
          style: TextStyle(fontSize: 12, color: Colors.grey),
        ),
        const Divider(height: 32),
        const Text(
          'Sound',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Tap sounds'),
          subtitle: const Text(
            'A short click when you tap buttons, tabs and map markers. '
            'The proximity alert sound is separate and is not affected.',
          ),
          value: s.soundEnabled,
          onChanged: (v) async {
            await s.setSoundEnabled(v);
            setState(() {});
            // Plays only when turning on (the service is disabled
            // the moment the toggle goes off).
            unawaited(widget.sound.playTap());
          },
        ),
        OutlinedButton.icon(
          onPressed: () async {
            unawaited(widget.sound.testTap());
            if (!context.mounted) return;
            ScaffoldMessenger.of(
              context,
            ).showSnackBar(const SnackBar(content: Text('Tap sound played.')));
          },
          icon: const Icon(Icons.volume_up),
          label: const Text('Test tap sound'),
        ),
        const Divider(height: 32),
        const Text(
          'Redunator plans',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        AnimatedBuilder(
          animation: widget.subscription,
          builder: (context, _) {
            final tier = widget.subscription.tier;
            if (tier == SubscriptionTier.exclusive) {
              return ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.workspace_premium, color: Colors.amber),
                title: Text('Exclusive is active — build $_versionLabel'),
                subtitle: const Text(
                  'Everything in Pro, plus unlimited saves, area '
                  'watch, route comparison, the weekly risk report '
                  'with Sunday digest, spoken alerts and the '
                  'home-screen widget.',
                ),
              );
            }
            if (tier == SubscriptionTier.pro) {
              return const ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(Icons.workspace_premium, color: Colors.amber),
                title: Text('Pro is active'),
                subtitle: Text(
                  'Route planning, proximity alerts, saved intersections '
                  'with spike alerts, risk trends, safest time to leave, '
                  'a custom alert distance, background alerts and the '
                  'morning digest are unlocked.',
                ),
              );
            }
            return ProUpsellCard(
              subscription: widget.subscription,
              sound: widget.sound,
              showTitle: false,
            );
          },
        ),
        const Divider(height: 32),
        const Text(
          'Offline cache',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        const Text(
          'Offline map: download Chicago once (61 MB, OpenStreetMap '
          'data) and the map keeps working with no connection. '
          'Without it, only camera data is cached and map tiles can '
          'go blank offline.',
        ),
        const SizedBox(height: 8),
        if (_packBusy) ...[
          LinearProgressIndicator(value: _packProgress),
          const SizedBox(height: 8),
          Text(
            'Downloading offline map… '
            '${((_packProgress ?? 0) * 100).round()}%',
          ),
          const SizedBox(height: 8),
        ],
        Row(
          children: [
            ElevatedButton.icon(
              onPressed: _packBusy
                  ? null
                  : () {
                      unawaited(widget.sound.playTap());
                      _downloadPack();
                    },
              icon: const Icon(Icons.download),
              label: Text(
                _packDownloaded
                    ? 'Re-download offline map'
                    : 'Download offline map (61 MB)',
              ),
            ),
            if (_packDownloaded) ...[
              const SizedBox(width: 8),
              OutlinedButton(
                onPressed: _packBusy
                    ? null
                    : () async {
                        await _offlineMap.delete();
                        if (!mounted) return;
                        setState(() {
                          _packDownloaded = false;
                          _packResult = 'Offline map deleted.';
                        });
                      },
                child: const Text('Delete'),
              ),
            ],
          ],
        ),
        if (_packDownloaded)
          const Padding(
            padding: EdgeInsets.only(top: 8),
            child: Text('Offline map is on this phone.'),
          ),
        if (_packResult != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(_packResult!),
          ),
        const SizedBox(height: 12),
        OutlinedButton(
          onPressed: () async {
            unawaited(widget.sound.playTap());
            await CacheService().clear();
            if (!context.mounted) return;
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('Cached data cleared.')),
            );
          },
          child: const Text('Clear cached intersections / predictions'),
        ),
        const Divider(height: 32),
        const Text(
          'App updates',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        // The semantics label carries the compile-time build-tier
        // marker (see SubscriptionService.buildTierMarker) so the
        // tier baked into this APK can be verified from the binary.
        Semantics(
          label:
              'Current version: $_versionLabel. Build tier marker: '
              '${SubscriptionService.buildTierMarker}',
          child: Text(
            'Current version: $_versionLabel'
            '${widget.subscription.isExclusive ? ' (exclusive build)' : ''}',
          ),
        ),
        const SizedBox(height: 8),
        ElevatedButton(
          onPressed: _checkingUpdate
              ? null
              : () {
                  unawaited(widget.sound.playTap());
                  _checkForUpdate();
                },
          child: Text(_checkingUpdate ? 'Checking…' : 'Check for updates'),
        ),
        if (_updateText != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(_updateText!),
          ),
        const SizedBox(height: 4),
        const Text(
          'The app also checks once when it opens. New versions come '
          'from the same place you installed this one.',
          style: TextStyle(fontSize: 12, color: Colors.grey),
        ),
        const Divider(height: 32),
        const Text(
          'Feedback',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _feedbackController,
          maxLines: 3,
          decoration: const InputDecoration(
            labelText: 'Tell us what worked or did not',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            const Text('Rating:'),
            const SizedBox(width: 8),
            DropdownButton<int>(
              value: _feedbackRating,
              items: List.generate(
                5,
                (i) => DropdownMenuItem(value: i + 1, child: Text('${i + 1}')),
              ),
              onChanged: (v) {
                if (v != null) setState(() => _feedbackRating = v);
              },
            ),
            const Spacer(),
            ElevatedButton(
              onPressed: _sendingFeedback
                  ? null
                  : () {
                      unawaited(widget.sound.playTap());
                      _sendFeedback();
                    },
              child: Text(_sendingFeedback ? 'Sending…' : 'Send feedback'),
            ),
          ],
        ),
        if (_feedbackResult != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(_feedbackResult!),
          ),
        const SizedBox(height: 24),
        Text(
          'Redunator $_versionLabel — hourly values are estimates from '
          'proxies, not observed hourly violations.',
          style: const TextStyle(fontSize: 12, color: Colors.grey),
        ),
      ],
    );
  }
}
