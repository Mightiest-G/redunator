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

private fun recognizerIntent(): Intent =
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
        // Noise robustness hints (recognizers may ignore):
        // longer endpoint silence so road noise / pauses do
        // not clip commands; focused biasing on API 33+.
        putExtra(
            RecognizerIntent.EXTRA_SPEECH_INPUT_COMPLETE_SILENCE_LENGTH_MILLIS,
            1800L,
        )
        putExtra(
            RecognizerIntent.EXTRA_SPEECH_INPUT_POSSIBLY_COMPLETE_SILENCE_LENGTH_MILLIS,
            1100L,
        )
        putExtra(
            RecognizerIntent.EXTRA_SPEECH_INPUT_MINIMUM_LENGTH_MILLIS,
            1200L,
        )
        if (Build.VERSION.SDK_INT >= 33) {
            putStringArrayListExtra(
                RecognizerIntent.EXTRA_BIASING_STRINGS,
                arrayListOf(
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
                ),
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
    private var ambientRmsDb: Double? = null
    private var speechBegan = false
    private var permissionResult: MethodChannel.Result? = null

    // Wake event that arrived via notification intent before Dart
    // subscribed; delivered on listen.
    private var pendingWakeTrailing: String? = null

    fun register(messenger: io.flutter.plugin.common.BinaryMessenger) {
        MethodChannel(messenger, "redunator/voice")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "isAvailable" -> result.success(isAvailable())
                    "requestPermission" -> requestPermission(result)
                    "startCommand" -> result.success(startCommand())
                    "stopCommand" -> {
                        stopCommand()
                        result.success(true)
                    }
                    "startWake" -> result.success(startWake())
                    "stopWake" -> {
                        stopWake()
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

    private fun startCommand(): Boolean {
        if (!hasMicPermission()) return false
        stopCommand()
        // One recognizer at a time: pause the wake loop while a
        // command session runs (Dart resumes it afterwards).
        WakeWordService.pauseLoop()
        ambientRmsDb = null
        speechBegan = false
        val recognizer = createRecognizer(activity) ?: return false
        commandRecognizer = recognizer
        recognizer.setRecognitionListener(object : RecognitionListener {
            override fun onReadyForSpeech(params: Bundle?) {
                emit(mapOf("type" to "listening", "listening" to true))
            }

            override fun onBeginningOfSpeech() { speechBegan = true }
            override fun onRmsChanged(rmsdB: Float) {
                // Pre-speech RMS = rough ambient noise gauge.
                if (!speechBegan) {
                    val v = rmsdB.toDouble()
                    ambientRmsDb = maxOf(ambientRmsDb ?: v, v)
                }
            }
            override fun onBufferReceived(buffer: ByteArray?) {}
            override fun onEndOfSpeech() {
                emit(mapOf("type" to "listening", "listening" to false))
            }

            override fun onError(error: Int) {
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
                emit(
                    mapOf(
                        "type" to "final",
                        "text" to bestText(results),
                        "alternatives" to alternatives(results),
                        "confidence" to topConfidence(results),
                        "ambientRmsDb" to (ambientRmsDb ?: -100.0),
                    ),
                )
                destroyCommandRecognizer()
            }

            override fun onPartialResults(partialResults: Bundle?) {
                val text = bestText(partialResults)
                if (text.isNotEmpty()) {
                    emit(mapOf("type" to "partial", "text" to text))
                }
            }

            override fun onEvent(eventType: Int, params: Bundle?) {}
        })
        return try {
            recognizer.startListening(recognizerIntent())
            true
        } catch (e: Exception) {
            android.util.Log.w("Redunator", "startListening failed: ${e.message}")
            destroyCommandRecognizer()
            false
        }
    }

    private fun destroyCommandRecognizer() {
        try {
            commandRecognizer?.destroy()
        } catch (_: Exception) {
        }
        commandRecognizer = null
    }

    private fun stopCommand() {
        try {
            commandRecognizer?.cancel()
        } catch (_: Exception) {
        }
        destroyCommandRecognizer()
    }

    private fun startWake(): Boolean {
        if (!hasMicPermission()) return false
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
        if (!running) {
            running = true
            instance = this
            handler.post { listenOnce() }
        }
        return START_STICKY
    }

    override fun onDestroy() {
        running = false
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

    /** One recognizer session; restarts itself while running. */
    private fun listenOnce() {
        if (!running) return
        destroyRecognizer()
        val rec = createRecognizer(this)
        if (rec == null) {
            scheduleRestart(5000)
            return
        }
        recognizer = rec
        rec.setRecognitionListener(object : RecognitionListener {
            override fun onReadyForSpeech(params: Bundle?) {}
            override fun onBeginningOfSpeech() {}
            override fun onRmsChanged(rmsdB: Float) {}
            override fun onBufferReceived(buffer: ByteArray?) {}
            override fun onEndOfSpeech() {}

            override fun onError(error: Int) {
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
                    scheduleRestart(6000)
                } else {
                    scheduleRestart(250)
                }
            }

            override fun onPartialResults(partialResults: Bundle?) {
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
            rec.startListening(recognizerIntent())
        } catch (e: Exception) {
            android.util.Log.w("Redunator", "Wake listen failed: ${e.message}")
            scheduleRestart(2000)
        }
    }

    private fun scheduleRestart(delayMs: Long) {
        if (!running) return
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

        private var instance: WakeWordService? = null

        /** Command sessions take the recognizer; wake loop pauses
         *  its current session (Dart restarts the service after). */
        fun pauseLoop() {
            instance?.let { service ->
                service.handler.removeCallbacksAndMessages(null)
                try {
                    service.recognizer?.cancel()
                } catch (_: Exception) {
                }
                service.destroyRecognizer()
                // Stay foreground (notification up) but idle until
                // Dart calls startWake again, which re-enters
                // onStartCommand; running flag must reset so the
                // loop restarts there.
                service.running = false
            }
        }
    }
}
