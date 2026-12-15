package com.redunator.redunator

import android.app.PendingIntent
import android.content.Intent
import android.net.Uri
import androidx.core.content.FileProvider
import com.google.android.gms.common.ConnectionResult
import com.google.android.gms.common.GoogleApiAvailability
import com.google.android.gms.location.Geofence
import com.google.android.gms.location.GeofencingRequest
import com.google.android.gms.location.LocationServices
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity : FlutterActivity() {
    // Voice commands (Exclusive): tap-to-talk + "hey Reduna" wake
    // word, on-device only (see VoiceInput.kt).
    private var voiceInput: VoiceInputPlugin? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        logNotificationSoundIds()
        voiceInput = VoiceInputPlugin(this).also {
            it.register(flutterEngine.dartExecutor.binaryMessenger)
        }
        handleVoiceWakeIntent(intent)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "redunator/install",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "installApk" -> {
                    val path = call.argument<String>("path")
                    if (path == null) {
                        result.error("NO_PATH", "No APK path given.", null)
                    } else {
                        result.success(installApk(path))
                    }
                }
                else -> result.notImplemented()
            }
        }
        // Native geofencing (OS region monitoring — see
        // lib/services/geofence_service.dart). Additive channel next to
        // "redunator/install": no new plugin, no replacement of the
        // WorkManager background system. The Dart side registers one
        // geofence per saved intersection (Pro) and per watch area
        // (Exclusive); an ENTER transition lands in
        // GeofenceBroadcastReceiver, which enqueues a one-time run of
        // the existing background check.
        //
        // ON-DEVICE VERIFICATION STILL NEEDED (no device/emulator on
        // the build VM — this native code has never run): see the
        // checklist in GeofenceBroadcastReceiver.kt. Do NOT claim
        // geofencing works on-device until those steps pass.
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "redunator/geofence",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "isGeofencingAvailable" -> result.success(isGeofencingAvailable())
                "registerGeofences" -> {
                    val regions = call.argument<List<Map<String, Any>>>("regions")
                    if (regions == null) {
                        result.error("NO_REGIONS", "No regions given.", null)
                    } else {
                        registerGeofences(regions, result)
                    }
                }
                "removeGeofences" -> {
                    val ids = call.argument<List<String>>("ids")
                    if (ids == null) {
                        result.error("NO_IDS", "No geofence ids given.", null)
                    } else {
                        removeGeofences(ids, result)
                    }
                }
                "removeAllGeofences" -> removeAllGeofences(result)
                "getGeofenceTriggerLog" ->
                    result.success(GeofenceTriggerLog.read(this))
                "clearGeofenceTriggerLog" -> {
                    GeofenceTriggerLog.clear(this)
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun onNewIntent(intent: android.content.Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleVoiceWakeIntent(intent)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        voiceInput?.onPermissionResult(requestCode, grantResults)
    }

    // Wake-word notification/activity launch: forward the trailing
    // command (possibly empty) to Dart.
    private fun handleVoiceWakeIntent(intent: android.content.Intent?) {
        if (intent?.getBooleanExtra(EXTRA_VOICE_WAKE, false) == true) {
            voiceInput?.onWakeIntent(
                intent.getStringExtra(EXTRA_VOICE_TRAILING) ?: "",
            )
            intent.removeExtra(EXTRA_VOICE_WAKE)
        }
    }

    // Notification channel sounds are looked up by NAME at runtime
    // (flutter_local_notifications RawResourceAndroidNotificationSound),
    // so the resource shrinker cannot see any reference to them and
    // strips them from release builds — apk-16 and apk-17 both shipped
    // without them, and tools:keep in res/values/keep.xml did not stop
    // it. This live reference keeps all five in the APK: the IDs flow
    // into a log call R8 cannot fold away, and the line also proves at
    // startup (logcat) that the sounds resolved. Do not remove.
    private fun logNotificationSoundIds() {
        val ids = intArrayOf(
            R.raw.proximity_alert,
            R.raw.spike_alert,
            R.raw.area_alert,
            R.raw.digest_morning,
            R.raw.digest_weekly,
        )
        android.util.Log.d("Redunator", "Notification sounds: ${ids.contentToString()}")
    }

    // Shares the downloaded APK with the system installer through the
    // FileProvider declared in AndroidManifest.xml (authority
    // "<package>.fileprovider", paths in res/xml/filepaths.xml).
    // Returns "ok" when the installer opened, otherwise an error
    // string for the Dart side to show. Android 8+ shows a one-time
    // "allow installs from Redunator" prompt when the installer opens.
    private fun installApk(path: String): String {
        return try {
            val file = File(path)
            if (!file.exists()) return "The downloaded file is missing."
            val uri: Uri = FileProvider.getUriForFile(
                this,
                "${applicationContext.packageName}.fileprovider",
                file,
            )
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            startActivity(intent)
            "ok"
        } catch (e: Exception) {
            "Could not open the installer: ${e.message}"
        }
    }

    // ---- Native geofencing (OS region monitoring) ----

    // True when Play Services is present and up to date — the
    // GeofencingClient cannot run without it. Permission is checked
    // Dart-side (must be "Allow all the time" for background
    // delivery); this only answers "does the API exist here".
    private fun isGeofencingAvailable(): Boolean {
        return GoogleApiAvailability.getInstance()
            .isGooglePlayServicesAvailable(this) == ConnectionResult.SUCCESS
    }

    // The PendingIntent the GeofencingClient fires into
    // GeofenceBroadcastReceiver on a transition. FLAG_MUTABLE: the
    // system fills in the transition extras, so the intent must be
    // mutable (Android 12+ requires the mutability to be explicit).
    // FLAG_UPDATE_CURRENT: re-registration reuses the same intent, so
    // removeGeofences(PendingIntent) removes exactly our set.
    private fun geofencePendingIntent(): PendingIntent {
        val intent = Intent(this, GeofenceBroadcastReceiver::class.java)
        return PendingIntent.getBroadcast(
            this,
            0,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE,
        )
    }

    // Registers regions from the Dart side: each map is
    // {id, latitude, longitude, radius_m, kind, label} (see
    // GeofenceRegion.toJson). Malformed entries are skipped with a
    // log line, not a failure — one bad save must not kill the rest.
    // ENTER only: an entry is what the background check needs (the
    // check fetches live risk and notifies when HIGH). INITIAL_TRIGGER_ENTER
    // fires immediately for regions the user is ALREADY inside, so a
    // newly saved camera next door checks right away instead of
    // waiting for the next exit/re-entry. NEVER_EXPIRE: the app owns
    // the lifecycle (removal on unsave / tier drop / toggle off);
    // Android still drops all geofences on reboot — re-registration
    // happens on the next app launch (see geofence_service.dart).
    // addGeofences is async: the MethodChannel result completes in
    // the Task listeners, and a missing background-location permission
    // surfaces as a Task failure (the Dart side checks first, so this
    // is a race guard, not the main gate).
    private fun registerGeofences(
        regions: List<Map<String, Any>>,
        result: MethodChannel.Result,
    ) {
        try {
            val geofences = regions.mapNotNull { region ->
                val id = region["id"] as? String
                val lat = (region["latitude"] as? Number)?.toDouble()
                val lng = (region["longitude"] as? Number)?.toDouble()
                val radius = (region["radius_m"] as? Number)?.toFloat()
                if (id == null || lat == null || lng == null || radius == null) {
                    android.util.Log.w(
                        "Redunator",
                        "Skipping malformed geofence region: $region",
                    )
                    null
                } else {
                    Geofence.Builder()
                        .setRequestId(id)
                        .setCircularRegion(lat, lng, radius)
                        .setExpirationDuration(Geofence.NEVER_EXPIRE)
                        .setTransitionTypes(Geofence.GEOFENCE_TRANSITION_ENTER)
                        .build()
                }
            }
            if (geofences.isEmpty()) {
                result.success(false)
                return
            }
            val request = GeofencingRequest.Builder()
                .setInitialTrigger(GeofencingRequest.INITIAL_TRIGGER_ENTER)
                .addGeofences(geofences)
                .build()
            LocationServices.getGeofencingClient(this)
                .addGeofences(request, geofencePendingIntent())
                .addOnSuccessListener { result.success(true) }
                .addOnFailureListener { e ->
                    android.util.Log.w(
                        "Redunator",
                        "addGeofences failed: ${e.message}",
                    )
                    result.error("GEOFENCE_ADD_FAILED", e.message, null)
                }
        } catch (e: Exception) {
            result.error("GEOFENCE_ADD_FAILED", e.message, null)
        }
    }

    private fun removeGeofences(
        ids: List<String>,
        result: MethodChannel.Result,
    ) {
        try {
            LocationServices.getGeofencingClient(this)
                .removeGeofences(ids)
                .addOnSuccessListener { result.success(true) }
                .addOnFailureListener { e ->
                    result.error("GEOFENCE_REMOVE_FAILED", e.message, null)
                }
        } catch (e: Exception) {
            result.error("GEOFENCE_REMOVE_FAILED", e.message, null)
        }
    }

    private fun removeAllGeofences(result: MethodChannel.Result) {
        try {
            LocationServices.getGeofencingClient(this)
                .removeGeofences(geofencePendingIntent())
                .addOnSuccessListener { result.success(true) }
                .addOnFailureListener { e ->
                    result.error("GEOFENCE_REMOVE_FAILED", e.message, null)
                }
        } catch (e: Exception) {
            result.error("GEOFENCE_REMOVE_FAILED", e.message, null)
        }
    }
}
