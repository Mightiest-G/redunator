package com.redunator.redunator

import android.Manifest
import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.SystemClock
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import androidx.core.app.ActivityCompat
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

// Hands-free voice commands (Exclusive, 2026-12-15): tap-to-talk +
// wake word "hey Freda", ON-DEVICE ONLY. No Fish Audio, no cloud
// speech service of ours, no paid APIs. Recognition is Android's
// SpeechRecognizer, on-device where the phone supports it
// (createOnDeviceSpeechRecognizer, API 31+) and offline-preferred
// otherwise. Audio is never recorded or stored; transcripts exist
// only long enough to parse in Dart (voice_command_parser.dart).
//
// Wake-word honesty: Android reserves true always-on keyword
// spotting for system assistants; ordinary apps get no such API,
// and background microphone access is restricted. The viable
// shape built here is an OPT-IN foreground service (microphone
// type, persistent notification) looping short recognizer sessions
// and discarding every transcript without the wake phrase. It
// costs battery while on and can miss or false-accept in car
// noise. Default OFF; Settings explains before the toggle.
// ON-DEVICE VERIFICATION STILL NEEDED (no device on the build VM).
//
// Echo cancellation honesty: AEC CANNOT be attached here.
// SpeechRecognizer owns the microphone internally — the app gets
// no AudioRecord, no audio session id, and no reliable raw PCM
// (onBufferReceived is recognizer-dependent), so
// AcousticEchoCanceler.create(sessionId) has nothing to attach
// to and there is no TTS reference signal to cancel against.
// The working substitute is pause/duck, not cancellation:
// Dart calls setSpeaking(true) while TTS speaks, which suspends
// the wake loop so Freda cannot wake herself, and
// setSpeaking(false) resumes it. A command session Dart starts
// deliberately during TTS (the yes/no barge-in channel) can
// still hear the TTS prompt itself — partial/barge events carry
// elapsedMs and confidence so Dart can gate that self-hear.
//
// Method args (all optional; no-arg calls behave as before):
//   startCommand / startWake accept a Map:
//     "noiseProfile": "quiet" | "car" | "radio" | "road"
//       endpoint-silence preset (see NOISE_PROFILES). The last
//       profile given to either method sticks for later no-arg
//       calls, so wake -> command keeps one profile.
//     "biasingStrings": List<String> extra contextual phrases,
//       merged ahead of the built-in biasing list (API 33+;
//       capped, deduped — see mergedBiasing).
//     "completeSilenceMs" / "possiblyCompleteSilenceMs" /
//     "minimumLengthMs": Number, override the preset's
//       endpoint values individually (clamped).
//     "bargeWords": List<String> overrides the default
//       stop/yes/no barge phrases for this command session.
//   setSpeaking accepts a Boolean, or {"speaking": Boolean}.
// Events: partial now also carries alternatives + confidence +
// elapsedMs + RMS medians; a stop/yes/no phrase at the start of
// a partial additionally emits {"type": "barge", ...} once per
// word per session so Dart can act before endpoint silence.
// final additionally carries ambient/speech RMS median + max.

private const val WAKE_CHANNEL_ID = "redunator_wake_word"
private const val WAKE_NOTIFICATION_ID = 4711
const val EXTRA_VOICE_WAKE = "redunator_voice_wake"
const val EXTRA_VOICE_TRAILING = "redunator_voice_trailing"

// Wake phrases, mirrored from Dart kWakePhrases
// (voice_command_parser.dart) — keep in sync.
// Whole-token hey/okay/ok + freda only (plus "frida" as a
// recognizer variant): "already", "hey read that",
// "red light camera", "hey fred", and "alfreda" must not
// wake. Freda is coined-ish, so false triggers should be
// rarer than with the common word "red" — documented in
// Settings/VOICE_COMMANDS.md.
private val WAKE_PHRASES = listOf(
    listOf("hey", "freda"), listOf("okay", "freda"), listOf("ok", "freda"),
    listOf("hey", "frida"), listOf("okay", "frida"), listOf("ok", "frida"),
    // Car-noise variants, mirrored from Dart kWakePhrases.
    listOf("hey", "freida"), listOf("okay", "freida"), listOf("ok", "freida"),
    listOf("hey", "fredda"), listOf("okay", "fredda"), listOf("ok", "fredda"),
    listOf("hey", "freeda"), listOf("okay", "freeda"), listOf("ok", "freeda"),
    listOf("hey", "frieda"), listOf("okay", "frieda"), listOf("ok", "frieda"),
    listOf("hey", "free", "da"), listOf("okay", "free", "da"),
    listOf("ok", "free", "da"),
    listOf("hey", "fred", "ah"), listOf("okay", "fred", "ah"),
    listOf("ok", "fred", "ah"),
    listOf("hey", "free", "dah"), listOf("okay", "free", "dah"),
    listOf("ok", "free", "dah"),
)

private fun normalize(text: String): List<String> =
    text.lowercase()
        .replace(Regex("[^a-z0-9 ]"), " ")
        .split(Regex("\\s+"))
        .filter { it.isNotEmpty() }

/** Trailing command after the wake phrase, or null if absent. */
private fun trailingAfterWake(text: String): String? {
    val tokens = normalize(text)
    for (phrase in WAKE_PHRASES) {
        for (start in 0..tokens.size - phrase.size) {
            var match = true
            for (i in phrase.indices) {
                if (tokens[start + i] != phrase[i]) {
                    match = false
                    break
                }
            }
            if (match) {
                return tokens.subList(start + phrase.size, tokens.size)
                    .joinToString(" ")
            }
        }
    }
    return null
}

// Built-in biasing (API 33+ EXTRA_BIASING_STRINGS). Dart's
// contextual phrases merge AHEAD of these (see mergedBiasing).
private val BUILT_IN_BIASING = listOf(
    "hey Freda", "nearest camera", "risk at",
    "watch my route at 7 weekdays",
    "report this camera flashing",
    "safer route", "conditions", "traffic",
    "school zones", "camera status",
    "read my digest", "safest time to leave",
    "State and 79th", "Cicero and I55",
    "Chicago Heights", "West Pullman",
    "yes", "yeah", "yep", "sure", "do it", "go ahead",
    "no", "nope", "cancel", "stop", "undo that", "help",
    "save a route", "how is my route",
    "is there a safer route", "stop watching",
    "report this camera out", "weather",
    "turn on dark mode", "use the offline map",
    "use Google maps", "repeat that",
)

// Caps so a runaway Dart list cannot bloat the recognizer
// intent: at most 40 contextual phrases, 80 chars each, 100
// merged total. Overlong phrases are dropped, not truncated
// (a truncated street name biases toward the wrong words).
private const val MAX_EXTRA_BIASING = 40
private const val MAX_BIASING_LENGTH = 80
private const val MAX_MERGED_BIASING = 100

/** Dart phrases first (context wins the cap), then built-ins. */
private fun mergedBiasing(extra: List<String>): ArrayList<String> {
    val seen = mutableSetOf<String>()
    val merged = ArrayList<String>()
    val cleanedExtra = extra.asSequence()
        .map { it.trim() }
        .filter { it.isNotEmpty() && it.length <= MAX_BIASING_LENGTH }
        .take(MAX_EXTRA_BIASING)
    for (phrase in cleanedExtra + BUILT_IN_BIASING.asSequence()) {
        if (merged.size >= MAX_MERGED_BIASING) break
        if (seen.add(phrase.lowercase())) merged.add(phrase)
    }
    return merged
}

/**
 * Endpoint-silence presets. Recognizers may ignore these hints.
 * "car" is exactly the previous hard-coded tuning, so no-arg
 * and "car" calls are unchanged from before presets existed.
 *  quiet: snappy endpoint indoors; yes/no answers return fast
 *    and trailing room noise is not held open.
 *  car:   pauses between words must not clip the command.
 *  radio: speech-like interference (music/TV/passenger radio)
 *    causes false beginnings; a longer minimum length rides
 *    over short bursts instead of endpointing on them.
 *  road:  loud steady noise masks word gaps; longest silence
 *    tolerance so a shouted, paused command survives whole.
 */
private data class EndpointPreset(
    val completeSilenceMs: Long,
    val possiblyCompleteSilenceMs: Long,
    val minimumLengthMs: Long,
)

private val NOISE_PROFILES = mapOf(
    "quiet" to EndpointPreset(900L, 600L, 600L),
    "car" to EndpointPreset(1800L, 1100L, 1200L),
    "radio" to EndpointPreset(1600L, 1000L, 1500L),
    "road" to EndpointPreset(2400L, 1500L, 1500L),
)

private const val DEFAULT_PROFILE = "car"

// Barge phrases -> category. Whole-token match at the start of
// a partial (first or second token) so "stop watching" and
// "oh yes" count but "nonstop" / "yesterday" never do. Dart
// decides what a barge means in context (awaiting yes/no vs
// TTS speaking vs mid-command); Kotlin only reports it early.
private val DEFAULT_BARGE = listOf(
    "stop" to "stop", "cancel" to "stop",
    "never mind" to "stop", "quiet" to "stop",
    "yes" to "yes", "yeah" to "yes", "yep" to "yes",
    "sure" to "yes",
    "no" to "no", "nope" to "no",
)

/** One recognizer session's tuning, resolved from method args. */
internal data class RecognizerConfig(
    val profile: String = DEFAULT_PROFILE,
    val extraBiasing: List<String> = emptyList(),
    val completeSilenceMs: Long =
        NOISE_PROFILES.getValue(DEFAULT_PROFILE).completeSilenceMs,
    val possiblyCompleteSilenceMs: Long =
        NOISE_PROFILES.getValue(DEFAULT_PROFILE)
            .possiblyCompleteSilenceMs,
    val minimumLengthMs: Long =
        NOISE_PROFILES.getValue(DEFAULT_PROFILE).minimumLengthMs,
    val bargePhrases: List<Pair<String, String>> = DEFAULT_BARGE,
)

private const val MAX_BARGE_PHRASES = 20
private const val MAX_BARGE_LENGTH = 30

private fun parseBargePhrases(
    raw: List<String>?,
): List<Pair<String, String>> {
    if (raw == null) return DEFAULT_BARGE
    val cleaned = raw.asSequence()
        .map { normalize(it).joinToString(" ") }
        .filter { it.isNotEmpty() && it.length <= MAX_BARGE_LENGTH }
        .distinct()
        .take(MAX_BARGE_PHRASES)
        .toList()
    if (cleaned.isEmpty()) return DEFAULT_BARGE
    // A custom phrase keeps its default category when known,
    // else the phrase itself is the category Dart switches on.
    val known = DEFAULT_BARGE.toMap()
    return cleaned.map { it to (known[it] ?: it) }
}

/** Barge phrase starting at token 0 or 1, or null. */
private fun bargeMatch(
    text: String,
    phrases: List<Pair<String, String>>,
): Triple<String, String, Boolean>? {
    val tokens = normalize(text)
    if (tokens.isEmpty()) return null
    for ((phrase, category) in phrases) {
        val words = phrase.split(" ")
        for (start in 0..minOf(1, tokens.size - words.size)) {
            if (tokens.subList(start, start + words.size) == words) {
                return Triple(phrase, category, tokens == words)
            }
        }
    }
    return null
}

private fun longArg(args: Map<*, *>?, key: String): Long? =
    (args?.get(key) as? Number)?.toLong()

private fun stringListArg(args: Map<*, *>?, key: String): List<String>? =
    (args?.get(key) as? List<*>)?.filterIsInstance<String>()

/**
 * Resolve session tuning from Dart args. [fallbackProfile] is
 * the last profile either start method was given, so a no-arg
 * command after a "road" wake stays on "road". Explicit
 * silence values override the preset one by one and are
 * clamped to sane bounds; possibly-complete never exceeds
 * complete (recognizers treat that pair inconsistently).
 */
private fun parseConfig(
    arguments: Any?,
    fallbackProfile: String?,
): RecognizerConfig {
    val args = arguments as? Map<*, *>
    val requested = (args?.get("noiseProfile") as? String)
        ?.trim()?.lowercase()
    val profile = when {
        requested != null && NOISE_PROFILES.containsKey(requested) ->
            requested
        requested != null -> DEFAULT_PROFILE
        fallbackProfile != null &&
            NOISE_PROFILES.containsKey(fallbackProfile) ->
            fallbackProfile
        else -> DEFAULT_PROFILE
    }
    val preset = NOISE_PROFILES.getValue(profile)
    val complete = (longArg(args, "completeSilenceMs")
        ?: preset.completeSilenceMs).coerceIn(300L, 5000L)
    val possibly = (longArg(args, "possiblyCompleteSilenceMs")
        ?: preset.possiblyCompleteSilenceMs)
        .coerceIn(200L, complete)
    val minimum = (longArg(args, "minimumLengthMs")
        ?: preset.minimumLengthMs).coerceIn(0L, 5000L)
    return RecognizerConfig(
        profile = profile,
        extraBiasing = stringListArg(args, "biasingStrings")
            ?: emptyList(),
        completeSilenceMs = complete,
        possiblyCompleteSilenceMs = possibly,
        minimumLengthMs = minimum,
        bargePhrases = parseBargePhrases(
            stringListArg(args, "bargeWords"),
        ),
    )
}

/** Median of RMS samples, or null when none were reported. */
private fun medianDb(samples: List<Double>): Double? {
    if (samples.isEmpty()) return null
    val sorted = samples.sorted()
    val mid = sorted.size / 2
    return if (sorted.size % 2 == 1) {
        sorted[mid]
    } else {
        (sorted[mid - 1] + sorted[mid]) / 2.0
    }
}

private fun recognizerIntent(
    config: RecognizerConfig = RecognizerConfig(),
): Intent =
    Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
        putExtra(
            RecognizerIntent.EXTRA_LANGUAGE_MODEL,
            RecognizerIntent.LANGUAGE_MODEL_FREE_FORM,
        )
        putExtra(RecognizerIntent.EXTRA_LANGUAGE, "en-US")
        putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
        // On-device only: prefer offline recognition; the on-device
        // recognizer (when used) never leaves the phone at all.
        putExtra(RecognizerIntent.EXTRA_PREFER_OFFLINE, true)
        putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 8)
        // Endpoint silence from the noise-profile preset (or
        // Dart's per-value overrides); recognizers may ignore.
        putExtra(
            RecognizerIntent.EXTRA_SPEECH_INPUT_COMPLETE_SILENCE_LENGTH_MILLIS,
            config.completeSilenceMs,
        )
        putExtra(
            RecognizerIntent.EXTRA_SPEECH_INPUT_POSSIBLY_COMPLETE_SILENCE_LENGTH_MILLIS,
            config.possiblyCompleteSilenceMs,
        )
        putExtra(
            RecognizerIntent.EXTRA_SPEECH_INPUT_MINIMUM_LENGTH_MILLIS,
            config.minimumLengthMs,
        )
        if (Build.VERSION.SDK_INT >= 33) {
            putStringArrayListExtra(
                RecognizerIntent.EXTRA_BIASING_STRINGS,
                mergedBiasing(config.extraBiasing),
            )
        }
    }

private fun createRecognizer(context: Context): SpeechRecognizer? {
    return try {
        if (Build.VERSION.SDK_INT >= 31 &&
            SpeechRecognizer.isOnDeviceRecognitionAvailable(context)
        ) {
            SpeechRecognizer.createOnDeviceSpeechRecognizer(context)
        } else if (SpeechRecognizer.isRecognitionAvailable(context)) {
            SpeechRecognizer.createSpeechRecognizer(context)
        } else {
            null
        }
    } catch (e: Exception) {
        android.util.Log.w("Redunator", "Recognizer create failed: ${e.message}")
        null
    }
}

private fun bestText(results: Bundle?): String {
    val list = results
        ?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
    return list?.firstOrNull { it.isNotBlank() } ?: ""
}

/** All alternatives with confidence (-1/absent = unknown). */
private fun alternatives(results: Bundle?): List<Map<String, Any>> {
    val list = results
        ?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
        ?: return emptyList()
    val scores = results.getFloatArray(SpeechRecognizer.CONFIDENCE_SCORES)
    return list.mapIndexedNotNull { i, text ->
        if (text.isBlank()) null else mapOf(
            "text" to text,
            "confidence" to (scores?.getOrNull(i)?.toDouble() ?: -1.0),
        )
    }
}

private fun topConfidence(results: Bundle?): Double =
    alternatives(results).firstOrNull()?.get("confidence") as? Double ?: -1.0

/**
 * Dart-facing plugin: channels redunator/voice (methods) and
 * redunator/voice_events (partial/final/wake/error events).
 */
class VoiceInputPlugin(private val activity: Activity) {
    private var eventSink: EventChannel.EventSink? = null
    private var commandRecognizer: SpeechRecognizer? = null
    private var speechBegan = false
    private var permissionResult: MethodChannel.Result? = null

    // Last noise profile either start method was given; no-arg
    // sessions inherit it instead of snapping back to "car".
    private var lastProfile: String? = null

    // RMS samples for the running command session, split at
    // speech onset: ambient (pre-speech) vs speech. Capped;
    // RMS callbacks are frequent but sessions are short.
    private val ambientRmsSamples = mutableListOf<Double>()
    private val speechRmsSamples = mutableListOf<Double>()

    // Barge words already emitted this session (once per word;
    // a correction yes -> no still emits the new word).
    private val bargeEmitted = mutableSetOf<String>()
    private var commandStartedAtMs = 0L

    // Wake event that arrived via notification intent before Dart
    // subscribed; delivered on listen.
    private var pendingWakeTrailing: String? = null

    fun register(messenger: io.flutter.plugin.common.BinaryMessenger) {
        MethodChannel(messenger, "redunator/voice")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "isAvailable" -> result.success(isAvailable())
                    "requestPermission" -> requestPermission(result)
                    "startCommand" ->
                        result.success(startCommand(call.arguments))
                    "stopCommand" -> {
                        stopCommand()
                        result.success(true)
                    }
                    "startWake" ->
                        result.success(startWake(call.arguments))
                    "stopWake" -> {
                        stopWake()
                        result.success(true)
                    }
                    "setSpeaking" -> {
                        setSpeaking(call.arguments)
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
        EventChannel(messenger, "redunator/voice_events")
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, sink: EventChannel.EventSink?) {
                    eventSink = sink
                    WakeWordService.listener = { trailing, confidence ->
                        Handler(Looper.getMainLooper()).post {
                            emit(
                                mapOf(
                                    "type" to "wake",
                                    "text" to trailing,
                                    "confidence" to confidence,
                                ),
                            )
                        }
                    }
                    pendingWakeTrailing?.let { trailing ->
                        pendingWakeTrailing = null
                        emit(mapOf("type" to "wake", "text" to trailing))
                    }
                }

                override fun onCancel(arguments: Any?) {
                    eventSink = null
                    WakeWordService.listener = null
                }
            })
    }

    /** MainActivity forwards wake-notification intents here. */
    fun onWakeIntent(trailing: String) {
        if (eventSink != null) {
            emit(mapOf("type" to "wake", "text" to trailing))
        } else {
            pendingWakeTrailing = trailing
        }
    }

    fun onPermissionResult(requestCode: Int, grantResults: IntArray) {
        if (requestCode != PERMISSION_REQUEST) return
        val granted = grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        permissionResult?.success(granted)
        permissionResult = null
    }

    private fun emit(event: Map<String, Any>) {
        try {
            eventSink?.success(event)
        } catch (e: Exception) {
            android.util.Log.w("Redunator", "Voice event emit failed: ${e.message}")
        }
    }

    private fun hasMicPermission(): Boolean =
        ContextCompat.checkSelfPermission(
            activity,
            Manifest.permission.RECORD_AUDIO,
        ) == PackageManager.PERMISSION_GRANTED

    private fun isAvailable(): Boolean =
        SpeechRecognizer.isRecognitionAvailable(activity) ||
            (Build.VERSION.SDK_INT >= 31 &&
                SpeechRecognizer.isOnDeviceRecognitionAvailable(activity))

    private fun requestPermission(result: MethodChannel.Result) {
        if (hasMicPermission()) {
            result.success(true)
            return
        }
        permissionResult = result
        ActivityCompat.requestPermissions(
            activity,
            arrayOf(Manifest.permission.RECORD_AUDIO),
            PERMISSION_REQUEST,
        )
    }

    /**
     * Pause/resume the wake loop around TTS (see the AEC note
     * at the top: pause is the substitute for cancellation).
     * Only the wake loop is touched — a command session Dart
     * started for yes/no barge-in keeps listening, because
     * hearing the driver over the prompt is its whole job.
     * Resuming never resurrects a stopped wake service and
     * never fights a running command session; if either owns
     * the mic, the wake loop stays suspended until Dart's
     * next startWake.
     */
    private fun setSpeaking(arguments: Any?) {
        val speaking = when (arguments) {
            is Boolean -> arguments
            is Map<*, *> -> arguments["speaking"] as? Boolean
            else -> null
        } ?: return
        WakeWordService.setSpeaking(speaking)
    }

    private fun startCommand(arguments: Any?): Boolean {
        if (!hasMicPermission()) return false
        stopCommand()
        val config = parseConfig(arguments, lastProfile)
        lastProfile = config.profile
        // One recognizer at a time: pause the wake loop while a
        // command session runs (Dart resumes it afterwards).
        WakeWordService.pauseLoop()
        ambientRmsSamples.clear()
        speechRmsSamples.clear()
        bargeEmitted.clear()
        speechBegan = false
        commandStartedAtMs = SystemClock.elapsedRealtime()
        val recognizer = createRecognizer(activity) ?: return false
        commandRecognizer = recognizer
        recognizer.setRecognitionListener(object : RecognitionListener {
            // Identity guard: a cancelled session's late
            // callbacks must not emit into the next session.
            private fun current(): Boolean =
                commandRecognizer === recognizer

            override fun onReadyForSpeech(params: Bundle?) {
                if (!current()) return
                emit(mapOf("type" to "listening", "listening" to true))
            }

            override fun onBeginningOfSpeech() {
                if (current()) speechBegan = true
            }

            override fun onRmsChanged(rmsdB: Float) {
                if (!current()) return
                val samples = if (speechBegan) {
                    speechRmsSamples
                } else {
                    ambientRmsSamples
                }
                if (samples.size < MAX_RMS_SAMPLES) {
                    samples.add(rmsdB.toDouble())
                }
            }

            override fun onBufferReceived(buffer: ByteArray?) {}
            override fun onEndOfSpeech() {
                if (!current()) return
                emit(mapOf("type" to "listening", "listening" to false))
            }

            override fun onError(error: Int) {
                if (!current()) return
                emit(
                    mapOf(
                        "type" to "error",
                        "code" to errorCode(error),
                        "message" to errorMessage(error),
                    ),
                )
                destroyCommandRecognizer()
            }

            override fun onResults(results: Bundle?) {
                if (!current()) return
                val ambientMedian = medianDb(ambientRmsSamples)
                val speechMedian = medianDb(speechRmsSamples)
                emit(
                    mapOf(
                        "type" to "final",
                        "text" to bestText(results),
                        "alternatives" to alternatives(results),
                        "confidence" to topConfidence(results),
                        // Legacy field, unchanged semantics: the
                        // pre-speech MAX Dart's noisy threshold
                        // was tuned against. Prefer the median
                        // fields below for new decisions; a max
                        // is one door slam, a median is the room.
                        "ambientRmsDb" to
                            (ambientRmsSamples.maxOrNull() ?: -100.0),
                        "ambientRmsMedianDb" to (ambientMedian ?: -100.0),
                        "ambientRmsMaxDb" to
                            (ambientRmsSamples.maxOrNull() ?: -100.0),
                        "speechRmsMedianDb" to (speechMedian ?: -100.0),
                        "speechRmsMaxDb" to
                            (speechRmsSamples.maxOrNull() ?: -100.0),
                        "ambientRmsSampleCount" to ambientRmsSamples.size,
                        "speechRmsSampleCount" to speechRmsSamples.size,
                        "noiseProfile" to config.profile,
                        "elapsedMs" to elapsedMs(),
                    ),
                )
                destroyCommandRecognizer()
            }

            override fun onPartialResults(partialResults: Bundle?) {
                if (!current()) return
                val alts = alternatives(partialResults)
                val text = bestText(partialResults)
                if (text.isEmpty()) return
                // A partial proves speech began even when the
                // recognizer never fired onBeginningOfSpeech;
                // without this the ambient median fills with
                // the driver's own voice.
                speechBegan = true
                emitBargeIfMatched(alts, config)
                emit(
                    mapOf(
                        "type" to "partial",
                        "text" to text,
                        // Alternatives + confidence (often -1 on
                        // partials: unknown, not zero) so Dart
                        // can barge on a second-ranked "yes"
                        // instead of waiting for the final.
                        "alternatives" to alts,
                        "confidence" to
                            (alts.firstOrNull()?.get("confidence")
                                as? Double ?: -1.0),
                        "elapsedMs" to elapsedMs(),
                        "ambientRmsMedianDb" to
                            (medianDb(ambientRmsSamples) ?: -100.0),
                        "speechRmsMedianDb" to
                            (medianDb(speechRmsSamples) ?: -100.0),
                    ),
                )
            }

            override fun onEvent(eventType: Int, params: Bundle?) {}
        })
        return try {
            recognizer.startListening(recognizerIntent(config))
            true
        } catch (e: Exception) {
            android.util.Log.w("Redunator", "startListening failed: ${e.message}")
            destroyCommandRecognizer()
            false
        }
    }

    private fun elapsedMs(): Long =
        SystemClock.elapsedRealtime() - commandStartedAtMs

    /**
     * Early stop/yes/no from a partial, before endpoint
     * silence. Scans every alternative (in noise the real
     * answer often ranks second), emits once per word per
     * session, and carries isExact + confidence + elapsedMs
     * so Dart can demand an exact, confident, not-instant
     * match before accepting a yes it may have spoken itself.
     */
    private fun emitBargeIfMatched(
        alts: List<Map<String, Any>>,
        config: RecognizerConfig,
    ) {
        for (alt in alts) {
            val altText = alt["text"] as? String ?: continue
            val match = bargeMatch(altText, config.bargePhrases)
                ?: continue
            val (word, category, isExact) = match
            if (!bargeEmitted.add(word)) return
            emit(
                mapOf(
                    "type" to "barge",
                    "word" to word,
                    "category" to category,
                    "text" to altText,
                    "isExact" to isExact,
                    "confidence" to
                        (alt["confidence"] as? Double ?: -1.0),
                    "alternatives" to alts,
                    "elapsedMs" to elapsedMs(),
                ),
            )
            return
        }
    }

    private fun destroyCommandRecognizer() {
        val recognizer = commandRecognizer
        // Null first: late callbacks fail the identity guard.
        commandRecognizer = null
        try {
            recognizer?.destroy()
        } catch (_: Exception) {
        }
    }

    private fun stopCommand() {
        val recognizer = commandRecognizer
        commandRecognizer = null
        try {
            recognizer?.cancel()
        } catch (_: Exception) {
        }
        try {
            recognizer?.destroy()
        } catch (_: Exception) {
        }
    }

    private fun startWake(arguments: Any?): Boolean {
        if (!hasMicPermission()) return false
        // Same tuning args as startCommand. A no-arg resume
        // (the after-command path) keeps the service's stored
        // biasing/overrides, adopting only a profile a later
        // command session changed.
        val args = arguments as? Map<*, *>
        val config = if (args.isNullOrEmpty()) {
            val base = WakeWordService.config
            val profile = lastProfile ?: base.profile
            if (profile == base.profile) {
                base
            } else {
                val preset = NOISE_PROFILES.getValue(profile)
                base.copy(
                    profile = profile,
                    completeSilenceMs = preset.completeSilenceMs,
                    possiblyCompleteSilenceMs =
                        preset.possiblyCompleteSilenceMs,
                    minimumLengthMs = preset.minimumLengthMs,
                )
            }
        } else {
            parseConfig(arguments, lastProfile)
        }
        lastProfile = config.profile
        WakeWordService.config = config
        return try {
            val intent = Intent(activity, WakeWordService::class.java)
            if (Build.VERSION.SDK_INT >= 26) {
                activity.startForegroundService(intent)
            } else {
                activity.startService(intent)
            }
            true
        } catch (e: Exception) {
            android.util.Log.w("Redunator", "Wake service start failed: ${e.message}")
            false
        }
    }

    private fun stopWake() {
        try {
            activity.stopService(Intent(activity, WakeWordService::class.java))
        } catch (_: Exception) {
        }
    }

    companion object {
        private const val PERMISSION_REQUEST = 4712
        private const val MAX_RMS_SAMPLES = 1024
    }
}

private fun errorCode(error: Int): String = when (error) {
    SpeechRecognizer.ERROR_NO_MATCH -> "no_match"
    SpeechRecognizer.ERROR_SPEECH_TIMEOUT -> "speech_timeout"
    SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS -> "permission"
    SpeechRecognizer.ERROR_RECOGNIZER_BUSY -> "busy"
    SpeechRecognizer.ERROR_NETWORK,
    SpeechRecognizer.ERROR_NETWORK_TIMEOUT,
    SpeechRecognizer.ERROR_SERVER,
    -> "network"
    else -> "unknown"
}

private fun errorMessage(error: Int): String = when (error) {
    SpeechRecognizer.ERROR_NO_MATCH -> "No speech recognized."
    SpeechRecognizer.ERROR_SPEECH_TIMEOUT -> "No speech heard."
    SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS ->
        "Microphone permission is off."
    SpeechRecognizer.ERROR_RECOGNIZER_BUSY -> "Recognizer busy."
    SpeechRecognizer.ERROR_NETWORK,
    SpeechRecognizer.ERROR_NETWORK_TIMEOUT,
    SpeechRecognizer.ERROR_SERVER,
    -> "On-device recognition unavailable right now."
    else -> "Voice input error $error."
}

/**
 * Opt-in wake-word foreground service. Loops short on-device
 * recognizer sessions; every transcript without "hey Freda" is
 * discarded immediately. Persistent notification while running —
 * the battery/mic cost is visible, never hidden.
 */
class WakeWordService : Service() {
    private var recognizer: SpeechRecognizer? = null
    private val handler = Handler(Looper.getMainLooper())
    private var running = false
    private var backoffMs = 400L

    // Suspension is separate from running: the service stays
    // foreground with its notification while a command session
    // or TTS owns the moment, and resumes without Dart having
    // to restart the service. running=false only on destroy.
    private var suspendedForCommand = false
    private var suspendedForSpeech = false
    private var listening = false

    // Bumped on every session start and every suspension, so
    // a cancelled recognizer's late error/result callback
    // cannot resurrect or double-drive the loop.
    private var sessionGeneration = 0

    private val suspended: Boolean
        get() = suspendedForCommand || suspendedForSpeech

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        ensureChannel()
        val notification = buildNotification()
        if (Build.VERSION.SDK_INT >= 29) {
            startForeground(
                WAKE_NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE,
            )
        } else {
            startForeground(WAKE_NOTIFICATION_ID, notification)
        }
        instance = this
        running = true
        // A (re)start is Dart saying the wake loop may run:
        // clear the command suspension. The speech suspension
        // follows the live TTS state, so starting wake during
        // a spoken reply stays idle until setSpeaking(false).
        suspendedForCommand = false
        suspendedForSpeech = ttsSpeaking
        if (!suspended && !listening) {
            handler.post { listenOnce() }
        }
        return START_STICKY
    }

    override fun onDestroy() {
        running = false
        listening = false
        sessionGeneration++
        handler.removeCallbacksAndMessages(null)
        destroyRecognizer()
        if (instance === this) instance = null
        super.onDestroy()
    }

    private fun ensureChannel() {
        if (Build.VERSION.SDK_INT < 26) return
        val manager = getSystemService(NotificationManager::class.java)
        if (manager.getNotificationChannel(WAKE_CHANNEL_ID) == null) {
            manager.createNotificationChannel(
                NotificationChannel(
                    WAKE_CHANNEL_ID,
                    "Wake word listening",
                    NotificationManager.IMPORTANCE_LOW,
                ).apply {
                    description =
                        "Shown while Redunator listens for \"hey Freda\"."
                },
            )
        }
    }

    private fun buildNotification(): Notification {
        val openIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP
        }
        val pending = PendingIntent.getActivity(
            this,
            0,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        return NotificationCompat.Builder(this, WAKE_CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_btn_speak_now)
            .setContentTitle("Listening for \"hey Freda\"")
            .setContentText(
                "On-device only. Nothing is recorded. " +
                    "Turn off in Redunator Settings.",
            )
            .setOngoing(true)
            .setContentIntent(pending)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .build()
    }

    private fun destroyRecognizer() {
        try {
            recognizer?.destroy()
        } catch (_: Exception) {
        }
        recognizer = null
    }

    /** Cancel the live session and invalidate its callbacks. */
    private fun suspendSession() {
        sessionGeneration++
        listening = false
        handler.removeCallbacksAndMessages(null)
        try {
            recognizer?.cancel()
        } catch (_: Exception) {
        }
        destroyRecognizer()
    }

    /** One recognizer session; restarts itself while running. */
    private fun listenOnce() {
        if (!running || suspended || listening) return
        destroyRecognizer()
        val rec = createRecognizer(this)
        if (rec == null) {
            scheduleRestart(5000)
            return
        }
        recognizer = rec
        val generation = ++sessionGeneration
        rec.setRecognitionListener(object : RecognitionListener {
            private fun current(): Boolean =
                generation == sessionGeneration

            override fun onReadyForSpeech(params: Bundle?) {}
            override fun onBeginningOfSpeech() {}
            override fun onRmsChanged(rmsdB: Float) {}
            override fun onBufferReceived(buffer: ByteArray?) {}
            override fun onEndOfSpeech() {}

            override fun onError(error: Int) {
                if (!current()) return
                listening = false
                // No-match/timeout is the normal idle outcome; busy
                // backs off longer. Never crash the loop.
                val delay = when (error) {
                    SpeechRecognizer.ERROR_RECOGNIZER_BUSY -> 2000L
                    SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS -> {
                        running = false
                        stopSelf()
                        return
                    }
                    else -> backoffMs
                }
                scheduleRestart(delay)
            }

            override fun onResults(results: Bundle?) {
                if (!current()) return
                listening = false
                // Scan every alternative: in noise the wake
                // phrase often ranks second behind a garble.
                var trailing: String? = null
                var confidence = -1.0
                for (alt in alternatives(results)) {
                    val t = trailingAfterWake(alt["text"] as String)
                    if (t != null) {
                        trailing = t
                        confidence = alt["confidence"] as Double
                        break
                    }
                }
                if (trailing != null) {
                    backoffMs = 400L
                    onWake(trailing, confidence)
                    // Pause briefly so the command session (or the
                    // spoken reply) is not re-heard as a wake phrase.
                    // If Dart suspends meanwhile (command/TTS),
                    // scheduleRestart drops this and the resume
                    // path restarts the loop instead.
                    scheduleRestart(6000)
                } else {
                    scheduleRestart(250)
                }
            }

            override fun onPartialResults(partialResults: Bundle?) {
                if (!current()) return
                // Early wake on partials makes "hey Freda, nearest
                // camera" feel responsive; require a trailing word
                // or a full phrase so fragments do not trip it.
                var trailing: String? = null
                var confidence = -1.0
                for (alt in alternatives(partialResults)) {
                    val t = trailingAfterWake(alt["text"] as String)
                    if (t != null && t.isNotEmpty()) {
                        trailing = t
                        confidence = alt["confidence"] as Double
                        break
                    }
                }
                if (trailing != null) {
                    listening = false
                    sessionGeneration++
                    try {
                        recognizer?.cancel()
                    } catch (_: Exception) {
                    }
                    backoffMs = 400L
                    onWake(trailing, confidence)
                    scheduleRestart(6000)
                }
            }

            override fun onEvent(eventType: Int, params: Bundle?) {}
        })
        try {
            rec.startListening(recognizerIntent(config))
            listening = true
        } catch (e: Exception) {
            listening = false
            android.util.Log.w("Redunator", "Wake listen failed: ${e.message}")
            scheduleRestart(2000)
        }
    }

    private fun scheduleRestart(delayMs: Long) {
        if (!running || suspended) return
        // One pending restart at most.
        handler.removeCallbacksAndMessages(null)
        handler.postDelayed({ listenOnce() }, delayMs)
    }

    private fun onWake(trailing: String, confidence: Double = -1.0) {
        val current = listener
        if (current != null) {
            current(trailing, confidence)
            return
        }
        // App UI not listening (backgrounded/killed): bring
        // Redunator forward with the trailing command attached.
        // Android may defer this; the notification is the fallback
        // the driver can tap.
        val intent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_SINGLE_TOP
            putExtra(EXTRA_VOICE_WAKE, true)
            putExtra(EXTRA_VOICE_TRAILING, trailing)
        }
        try {
            startActivity(intent)
        } catch (e: Exception) {
            android.util.Log.w("Redunator", "Wake activity launch failed: ${e.message}")
        }
        val manager = getSystemService(NotificationManager::class.java)
        val pending = PendingIntent.getActivity(
            this,
            1,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        manager.notify(
            WAKE_NOTIFICATION_ID + 1,
            NotificationCompat.Builder(this, WAKE_CHANNEL_ID)
                .setSmallIcon(android.R.drawable.ic_btn_speak_now)
                .setContentTitle("Redunator is listening")
                .setContentText("Tap to give a voice command.")
                .setContentIntent(pending)
                .setAutoCancel(true)
                .setPriority(NotificationCompat.PRIORITY_HIGH)
                .build(),
        )
    }

    companion object {
        /** Set by VoiceInputPlugin while Dart is subscribed. */
        var listener: ((String, Double) -> Unit)? = null

        /** Wake-loop tuning from the last startWake/startCommand. */
        internal var config: RecognizerConfig = RecognizerConfig()

        // Live TTS state, kept even while the service is
        // stopped so a wake start mid-speech begins suspended.
        private var ttsSpeaking = false

        private var instance: WakeWordService? = null

        /**
         * Command sessions take the recognizer; the wake loop
         * suspends (service stays foreground) until Dart calls
         * startWake again after the command, as before.
         */
        fun pauseLoop() {
            instance?.let { service ->
                service.suspendedForCommand = true
                service.suspendSession()
            }
        }

        /**
         * TTS pause/resume: setSpeaking(true) suspends the
         * wake loop so Freda cannot hear her own voice as a
         * wake phrase; setSpeaking(false) resumes it — unless
         * a command session still owns the mic or the service
         * was stopped, in which case nothing is resurrected.
         */
        fun setSpeaking(speaking: Boolean) {
            ttsSpeaking = speaking
            val service = instance ?: return
            if (speaking) {
                if (!service.suspendedForSpeech) {
                    service.suspendedForSpeech = true
                    service.suspendSession()
                }
            } else {
                service.suspendedForSpeech = false
                if (service.running && !service.suspended &&
                    !service.listening
                ) {
                    service.scheduleRestart(250)
                }
            }
        }
    }
}
