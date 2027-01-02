// App settings, persisted with shared_preferences.
// These are LOCAL app settings (alert distance, threshold, base URL,
// units, theme). They are separate from the backend's /user_settings,
// which the app also reads/writes (see RedunatorApiClient) — the backend
// copy is the server-side record; this copy drives the app UI.
import 'package:flutter/material.dart'; // ignore: deprecated_member_use
import 'package:shared_preferences/shared_preferences.dart';

import '../config.dart';
import 'brain_client.dart';

class AppSettings extends ChangeNotifier {
  AppSettings._();

  static const String _kAlertDistanceM = 'alert_distance_m';
  static const String _kProAlertDistanceM = 'pro_alert_distance_m';
  static const String _kRiskThresholdPct = 'risk_threshold_pct';
  static const String _kBaseUrl = 'base_url';
  static const String _kUnits = 'units';
  static const String _kThemeMode = 'theme_mode';
  static const String _kMapMode = 'map_mode';
  static const String _kSoundEnabled = 'sound_enabled';
  static const String _kBackgroundAlertsEnabled = 'background_alerts_enabled';
  static const String _kMorningDigestEnabled = 'morning_digest_enabled';
  static const String _kSpokenAlertsEnabled = 'spoken_alerts_enabled';
  static const String _kWeeklyDigestEnabled = 'weekly_digest_enabled';
  static const String _kVoiceCommandsEnabled = 'voice_commands_enabled';
  static const String _kWakeWordEnabled = 'wake_word_enabled';
  static const String _kWhisperListening = 'whisper_listening_enabled';
  static const String _kBrainProvider = 'brain_provider';
  static const String _kBrainPreset = 'brain_preset';
  static const String _kBrainBaseUrl = 'brain_base_url';
  static const String _kBrainModel = 'brain_model';
  static const String _kBrainLocalModel = 'brain_local_model';
  static const String _kBrainLocalGpu = 'brain_local_gpu';
  // Same keys morning_digest.dart reads from the background isolate.
  static const String _kDigestHour = 'morning_digest_hour';
  static const String _kDigestMinute = 'morning_digest_minute';

  /// Default alert distance: 300 m.
  static const double defaultAlertDistanceM = 300;

  /// Pro alert distance: how far out proximity alerts warn Pro users.
  /// Options 100 m / 250 m / 500 m / 1 km; default 250 m. Stored
  /// separately from the free slider (alertDistanceM) so a lapsed Pro
  /// subscription does not clobber the free setting.
  static const List<double> proAlertDistanceOptions = [100, 250, 500, 1000];
  static const double defaultProAlertDistanceM = 250;

  /// Default risk threshold: 75% (risk_score > 0.75 triggers alerts).
  static const double defaultRiskThresholdPct = 75;

  double alertDistanceM = defaultAlertDistanceM;
  double proAlertDistanceM = defaultProAlertDistanceM;
  double riskThresholdPct = defaultRiskThresholdPct;
  String baseUrl = defaultBaseUrl;
  String units = 'metric'; // metric | imperial
  String themeMode = 'system'; // system | light | dark

  /// Map display: 'google' (online Google map) or 'offline'
  /// (downloaded Chicago pack; only takes effect when the pack
  /// is on the phone — the map falls back to Google and says so
  /// otherwise). Persisted so voice/brain changes stick.
  String mapMode = 'google';

  /// Tap sounds on/off (UI feedback clicks only — the proximity alert
  /// sound is separate and always plays when an alert fires).
  bool soundEnabled = true;

  /// Background alerts (Pro): the 15-minute WorkManager check that
  /// watches for HIGH-risk cameras while the app is closed. Default
  /// ON — Pro users get the perk without digging, and it does
  /// nothing until the notification + "Allow all the time" location
  /// permissions are granted. The background isolate reads the same
  /// key directly (see background_alerts.dart).
  bool backgroundAlertsEnabled = true;

  /// Morning digest (Pro): the daily 07:00 risk summary for saved
  /// intersections. Default ON; the digest service reads the same
  /// key from the background isolate.
  bool morningDigestEnabled = true;

  /// Spoken alerts (Exclusive): a voice warning when the foreground
  /// proximity watcher fires. Default ON; only speaks for Exclusive
  /// users, and the toggle is Exclusive-gated in Settings.
  bool spokenAlertsEnabled = true;

  /// Weekly digest (Exclusive): the Sunday 07:00 week-in-review for
  /// saved intersections. Default ON; the digest service reads the
  /// same key from the background isolate.
  bool weeklyDigestEnabled = true;

  /// User-chosen digest time (device-local), default 07:00. Applies
  /// to the daily digest AND the Sunday weekly digest (Sunday keeps
  /// its double digest, both at this time). The digest service reads
  /// the same prefs keys directly, including from WorkManager.
  int digestHour = 7;
  int digestMinute = 0;

  /// Voice commands (Exclusive): tap-to-talk + spoken answers,
  /// on-device recognition only. Default ON for Exclusive users;
  /// the mic button still asks permission at first use.
  bool voiceCommandsEnabled = true;

  /// Wake word "hey Freda" (Exclusive): opt-in foreground-service
  /// listening. Default OFF — it costs battery and holds the mic
  /// while on, so the driver turns it on knowingly in Settings.
  bool wakeWordEnabled = false;

  /// Whisper base.en command listening (Exclusive A/B):
  /// optional on-device transcriber for the command stage;
  /// Android keeps wake duty. Default OFF; needs the 148 MB
  /// model download in Settings before it can take over.
  bool whisperListeningEnabled = false;

  /// AI brain (Exclusive, Phase 1): provider choice, preset,
  /// base URL, and model name. The API key is NOT here — it
  /// lives in platform secure storage (brain_client.dart
  /// SecureBrainKeyStore), never in SharedPreferences.
  /// Default provider none: the brain is off until the user
  /// configures their own provider and key.
  BrainProvider brainProvider = BrainProvider.none;
  String brainPresetId = 'gemini';
  String brainBaseUrl = '';
  String brainModel = '';

  /// Phase 3: selected on-device model catalog id (empty =
  /// the recommended model in brain_local.dart).
  String brainLocalModelId = '';

  /// Experimental GPU offload for the on-device brain.
  /// Default OFF: Vulkan speed/stability varies by phone;
  /// a GPU failure falls back to CPU once, spoken plainly.
  bool brainLocalGpuEnabled = false;

  BrainConfig get brainConfig => BrainConfig(
    provider: brainProvider,
    presetId: brainPresetId,
    baseUrl: brainBaseUrl,
    model: brainModel,
    localModelId: brainLocalModelId,
  );

  String get digestTimeLabel =>
      '${digestHour.toString().padLeft(2, '0')}:'
      '${digestMinute.toString().padLeft(2, '0')}';

  bool _loaded = false;
  bool get loaded => _loaded;

  static Future<AppSettings> load() async {
    final s = AppSettings._();
    final prefs = await SharedPreferences.getInstance();
    s.alertDistanceM =
        prefs.getDouble(_kAlertDistanceM) ?? defaultAlertDistanceM;
    final storedPro = prefs.getDouble(_kProAlertDistanceM);
    s.proAlertDistanceM =
        storedPro != null && proAlertDistanceOptions.contains(storedPro)
        ? storedPro
        : defaultProAlertDistanceM;
    s.riskThresholdPct =
        prefs.getDouble(_kRiskThresholdPct) ?? defaultRiskThresholdPct;
    s.baseUrl = prefs.getString(_kBaseUrl) ?? defaultBaseUrl;
    s.units = prefs.getString(_kUnits) ?? 'metric';
    s.themeMode = prefs.getString(_kThemeMode) ?? 'system';
    s.mapMode = prefs.getString(_kMapMode) == 'offline' ? 'offline' : 'google';
    s.soundEnabled = prefs.getBool(_kSoundEnabled) ?? true;
    s.backgroundAlertsEnabled =
        prefs.getBool(_kBackgroundAlertsEnabled) ?? true;
    s.morningDigestEnabled = prefs.getBool(_kMorningDigestEnabled) ?? true;
    s.spokenAlertsEnabled = prefs.getBool(_kSpokenAlertsEnabled) ?? true;
    s.weeklyDigestEnabled = prefs.getBool(_kWeeklyDigestEnabled) ?? true;
    s.voiceCommandsEnabled = prefs.getBool(_kVoiceCommandsEnabled) ?? true;
    s.wakeWordEnabled = prefs.getBool(_kWakeWordEnabled) ?? false;
    s.whisperListeningEnabled = prefs.getBool(_kWhisperListening) ?? false;
    s.brainProvider = brainProviderFromName(prefs.getString(_kBrainProvider));
    s.brainPresetId = prefs.getString(_kBrainPreset) ?? 'gemini';
    s.brainBaseUrl = prefs.getString(_kBrainBaseUrl) ?? '';
    s.brainModel = prefs.getString(_kBrainModel) ?? '';
    // Migration (2026-12-15, key-only setup): a hand-typed model
    // name that would 404 ("3.5 flash") is corrected to the real
    // id on load. The API key is in secure storage, untouched.
    final migrated = normalizeBrainModelName(
      s.brainModel,
      brainPresetById(s.brainPresetId),
    );
    if (migrated.model != s.brainModel) {
      s.brainModel = migrated.model;
      await prefs.setString(_kBrainModel, s.brainModel);
    }
    s.brainLocalModelId = prefs.getString(_kBrainLocalModel) ?? '';
    s.brainLocalGpuEnabled = prefs.getBool(_kBrainLocalGpu) ?? false;
    final dh = prefs.getInt(_kDigestHour);
    final dm = prefs.getInt(_kDigestMinute);
    s.digestHour = (dh != null && dh >= 0 && dh <= 23) ? dh : 7;
    s.digestMinute = (dm != null && dm >= 0 && dm <= 59) ? dm : 0;
    s._loaded = true;
    return s;
  }

  /// Test/dev helper: build settings without touching storage.
  static AppSettings withValues({
    double alertDistanceM = defaultAlertDistanceM,
    double proAlertDistanceM = defaultProAlertDistanceM,
    double riskThresholdPct = defaultRiskThresholdPct,
    String baseUrl = defaultBaseUrl,
    String units = 'metric',
    String themeMode = 'system',
    String mapMode = 'google',
    bool soundEnabled = true,
    bool backgroundAlertsEnabled = true,
    bool morningDigestEnabled = true,
    bool spokenAlertsEnabled = true,
    bool weeklyDigestEnabled = true,
    int digestHour = 7,
    int digestMinute = 0,
    bool voiceCommandsEnabled = true,
    bool wakeWordEnabled = false,
    bool whisperListeningEnabled = false,
    BrainProvider brainProvider = BrainProvider.none,
    String brainPresetId = 'gemini',
    String brainBaseUrl = '',
    String brainModel = '',
    String brainLocalModelId = '',
    bool brainLocalGpuEnabled = false,
  }) {
    final s = AppSettings._()
      ..alertDistanceM = alertDistanceM
      ..proAlertDistanceM = proAlertDistanceM
      ..riskThresholdPct = riskThresholdPct
      ..baseUrl = baseUrl
      ..units = units
      ..themeMode = themeMode
      ..mapMode = mapMode
      ..soundEnabled = soundEnabled
      ..backgroundAlertsEnabled = backgroundAlertsEnabled
      ..morningDigestEnabled = morningDigestEnabled
      ..spokenAlertsEnabled = spokenAlertsEnabled
      ..weeklyDigestEnabled = weeklyDigestEnabled
      ..digestHour = digestHour
      ..digestMinute = digestMinute
      ..voiceCommandsEnabled = voiceCommandsEnabled
      ..wakeWordEnabled = wakeWordEnabled
      ..whisperListeningEnabled = whisperListeningEnabled
      ..brainProvider = brainProvider
      ..brainPresetId = brainPresetId
      ..brainBaseUrl = brainBaseUrl
      ..brainModel = brainModel
      ..brainLocalModelId = brainLocalModelId
      ..brainLocalGpuEnabled = brainLocalGpuEnabled
      .._loaded = true;
    return s;
  }

  /// The Flutter ThemeMode for MaterialApp. Unknown stored values fall
  /// back to following the phone.
  ThemeMode get themeModeEnum {
    switch (themeMode) {
      case 'light':
        return ThemeMode.light;
      case 'dark':
        return ThemeMode.dark;
      default:
        return ThemeMode.system;
    }
  }

  /// Whether the UI (including the map) should render dark right now:
  /// explicit light/dark wins, otherwise the phone's system setting.
  bool isDark(BuildContext context) {
    if (themeMode == 'dark') return true;
    if (themeMode == 'light') return false;
    return MediaQuery.platformBrightnessOf(context) == Brightness.dark;
  }

  double get riskThresholdScore => riskThresholdPct / 100;

  Future<void> _save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_kAlertDistanceM, alertDistanceM);
    await prefs.setDouble(_kProAlertDistanceM, proAlertDistanceM);
    await prefs.setDouble(_kRiskThresholdPct, riskThresholdPct);
    await prefs.setString(_kBaseUrl, baseUrl);
    await prefs.setString(_kUnits, units);
    await prefs.setString(_kThemeMode, themeMode);
    await prefs.setString(_kMapMode, mapMode);
    await prefs.setBool(_kSoundEnabled, soundEnabled);
    await prefs.setBool(_kBackgroundAlertsEnabled, backgroundAlertsEnabled);
    await prefs.setBool(_kMorningDigestEnabled, morningDigestEnabled);
    await prefs.setBool(_kSpokenAlertsEnabled, spokenAlertsEnabled);
    await prefs.setBool(_kWeeklyDigestEnabled, weeklyDigestEnabled);
    await prefs.setInt(_kDigestHour, digestHour);
    await prefs.setInt(_kDigestMinute, digestMinute);
    await prefs.setBool(_kVoiceCommandsEnabled, voiceCommandsEnabled);
    await prefs.setBool(_kWakeWordEnabled, wakeWordEnabled);
    await prefs.setBool(_kWhisperListening, whisperListeningEnabled);
    await prefs.setString(_kBrainProvider, brainProviderName(brainProvider));
    await prefs.setString(_kBrainPreset, brainPresetId);
    await prefs.setString(_kBrainBaseUrl, brainBaseUrl);
    await prefs.setString(_kBrainModel, brainModel);
    await prefs.setString(_kBrainLocalModel, brainLocalModelId);
    await prefs.setBool(_kBrainLocalGpu, brainLocalGpuEnabled);
  }

  Future<void> setAlertDistanceM(double v) async {
    alertDistanceM = v.clamp(50, 5000);
    await _save();
    notifyListeners();
  }

  /// Pro alert distance. Only the four offered values stick; anything
  /// else is ignored (the stored value never becomes invalid).
  Future<void> setProAlertDistanceM(double v) async {
    if (!proAlertDistanceOptions.contains(v)) return;
    proAlertDistanceM = v;
    await _save();
    notifyListeners();
  }

  /// The alert distance the proximity watcher should use right now:
  /// the Pro distance for Pro users, the free slider otherwise.
  double alertDistanceFor(bool isPro) =>
      isPro ? proAlertDistanceM : alertDistanceM;

  Future<void> setRiskThresholdPct(double v) async {
    riskThresholdPct = v.clamp(10, 100);
    await _save();
    notifyListeners();
  }

  Future<void> setBaseUrl(String v) async {
    baseUrl = v.trim().isEmpty ? defaultBaseUrl : v.trim();
    await _save();
    notifyListeners();
  }

  Future<void> setUnits(String v) async {
    units = v == 'imperial' ? 'imperial' : 'metric';
    await _save();
    notifyListeners();
  }

  /// Theme preference: 'system' (follow the phone), 'light', 'dark'.
  /// Anything else falls back to 'system'.
  Future<void> setThemeMode(String v) async {
    themeMode = (v == 'light' || v == 'dark') ? v : 'system';
    await _save();
    notifyListeners();
  }

  Future<void> setMapMode(String v) async {
    mapMode = v == 'offline' ? 'offline' : 'google';
    await _save();
    notifyListeners();
  }

  /// Tap sounds on/off. Applies immediately to the shared SoundService
  /// via the widget tree (the service reads settings.soundEnabled).
  Future<void> setSoundEnabled(bool v) async {
    soundEnabled = v;
    await _save();
    notifyListeners();
  }

  /// Background alerts toggle (Pro). The WorkManager task is
  /// (un)registered by the caller after this saves.
  Future<void> setBackgroundAlertsEnabled(bool v) async {
    backgroundAlertsEnabled = v;
    await _save();
    notifyListeners();
  }

  /// Morning digest toggle (Pro). The digest is (un)scheduled by
  /// the caller after this saves.
  Future<void> setMorningDigestEnabled(bool v) async {
    morningDigestEnabled = v;
    await _save();
    notifyListeners();
  }

  /// Spoken alerts toggle (Exclusive). The foreground watcher reads
  /// it via the widget tree after this saves.
  Future<void> setSpokenAlertsEnabled(bool v) async {
    spokenAlertsEnabled = v;
    await _save();
    notifyListeners();
  }

  /// Weekly digest toggle (Exclusive). The digest is (un)scheduled
  /// by the caller after this saves.
  Future<void> setWeeklyDigestEnabled(bool v) async {
    weeklyDigestEnabled = v;
    await _save();
    notifyListeners();
  }

  /// Digest time. Out-of-range values are ignored (the stored time
  /// never becomes invalid). The caller re-schedules both digests
  /// after this saves.
  Future<void> setDigestTime(int hour, int minute) async {
    if (hour < 0 || hour > 23 || minute < 0 || minute > 59) return;
    digestHour = hour;
    digestMinute = minute;
    await _save();
    notifyListeners();
  }

  /// Voice commands toggle (Exclusive).
  Future<void> setVoiceCommandsEnabled(bool v) async {
    voiceCommandsEnabled = v;
    await _save();
    notifyListeners();
  }

  /// Wake word toggle (Exclusive, opt-in). The caller starts/stops
  /// the foreground service after this saves.
  Future<void> setWakeWordEnabled(bool v) async {
    wakeWordEnabled = v;
    await _save();
    notifyListeners();
  }

  Future<void> setWhisperListeningEnabled(bool v) async {
    whisperListeningEnabled = v;
    await _save();
    notifyListeners();
  }

  /// Brain provider: none / api (your key) / on-device
  /// (downloaded model, Phase 3).
  Future<void> setBrainProvider(BrainProvider v) async {
    brainProvider = v;
    await _save();
    notifyListeners();
  }

  /// Brain provider preset. Picking a preset fills the base URL
  /// AND the working default model (key-only setup); both stay
  /// editable under Advanced. A model the user customized for
  /// the old preset is kept only if it is not that preset's
  /// default.
  Future<void> setBrainPreset(String presetId) async {
    final oldPreset = brainPresetById(brainPresetId);
    brainPresetId = presetId;
    final preset = brainPresetById(presetId);
    brainBaseUrl = preset.baseUrl;
    if (brainModel.trim().isEmpty ||
        brainModel.trim() == oldPreset.defaultModel) {
      brainModel = preset.defaultModel;
    }
    await _save();
    notifyListeners();
  }

  Future<void> setBrainBaseUrl(String v) async {
    brainBaseUrl = v.trim();
    await _save();
    notifyListeners();
  }

  /// Saves the model name after normalization; returns a plain
  /// correction note when the typed name would not have worked
  /// ("3.5 flash" -> gemini-3.5-flash-lite), else null.
  Future<String?> setBrainModel(String v) async {
    final normalized = normalizeBrainModelName(
      v,
      brainPresetById(brainPresetId),
    );
    brainModel = normalized.model;
    await _save();
    notifyListeners();
    return normalized.note;
  }

  Future<void> setBrainLocalModelId(String v) async {
    brainLocalModelId = v;
    await _save();
    notifyListeners();
  }

  Future<void> setBrainLocalGpuEnabled(bool v) async {
    brainLocalGpuEnabled = v;
    await _save();
    notifyListeners();
  }

  String formatDistance(double metres) {
    if (units == 'imperial') {
      final miles = metres / 1609.344;
      return miles >= 0.1
          ? '${miles.toStringAsFixed(2)} mi'
          : '${(metres * 3.28084).round()} ft';
    }
    return metres >= 1000
        ? '${(metres / 1000).toStringAsFixed(2)} km'
        : '${metres.round()} m';
  }
}
