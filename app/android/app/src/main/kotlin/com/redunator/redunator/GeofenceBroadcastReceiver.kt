package com.redunator.redunator

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.util.Log
import androidx.work.Constraints
import androidx.work.Data
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import com.google.android.gms.location.Geofence
import com.google.android.gms.location.GeofencingEvent
import dev.fluttercommunity.workmanager.BackgroundWorker
import dev.fluttercommunity.workmanager.UNIQUE_NAME_KEY

// Geofence transition receiver (OS region monitoring).
//
// The GeofencingClient fires our PendingIntent into this receiver on
// an ENTER transition — even while the app is closed or killed. The
// receiver does NOT do the alert check itself (no backend client, no
// notification channels here): it enqueues a ONE-TIME WorkManager run
// of the EXISTING background check, reusing the workmanager plugin's
// own BackgroundWorker and the same Dart task name the 15-minute
// poll uses ("redunator.background-check", see kBackgroundTaskName in
// lib/services/background_alerts.dart). The Dart dispatcher ignores
// the task name and just runs runBackgroundCheck(), which fetches
// live risk at the current location, applies the HIGH-within-distance
// rule and the one-alert-per-camera-per-day dedupe, and notifies.
// The triggering geofence ids ride along as input payload
// (payload_geofence_ids) for logging/debugging only.
//
// The input-data keys are the workmanager plugin's own
// (workmanager_android 0.10.9: BackgroundWorker.DART_TASK_KEY,
// UNIQUE_NAME_KEY, payload_ prefix — see InputDataUtils.kt). Using
// the plugin's constants instead of string literals means a future
// plugin change breaks the compile loudly instead of silently
// enqueueing work the dispatcher never sees.
//
// ExistingWorkPolicy.REPLACE (deliberate): a KEEP policy would drop a
// re-trigger while an earlier one-time run is still queued or has
// already SUCCEEDED under the same unique name, and a geofence ENTER
// after the previous run finished must still schedule a fresh check.
// REPLACE always enqueues. The check itself is idempotent (daily
// dedupe), so a collapsed or duplicate trigger never double-alerts.
//
// The run carries a network constraint (the check is one backend
// call) and is best-effort prompt, not real-time: WorkManager may
// defer it under Doze/battery saver, same as the poll.
//
// ON-DEVICE VERIFICATION CHECKLIST — none of this has run on a
// device (no device/emulator on the build VM). Do NOT claim
// geofencing works until each step passes on a real phone:
//   1. `flutter build apk --debug` compiles (Kotlin + the explicit
//      play-services-location / work-runtime deps in build.gradle.kts).
//   2. Pro user, location "Allow all the time", background alerts on:
//      save an intersection, then `adb shell dumpsys activity
//      service com.google.android.gms/.location.GeofenceProvider`
//      (or logcat for the addGeofences success) shows the geofence
//      registered with requestId "saved:<cameraId>".
//   3. With the app closed, walk/drive into the saved radius:
//      logcat shows "Geofence ENTER" from this receiver AND a
//      WorkManager run of redunator.background-check starting.
//   4. When the entered camera is HIGH that day, the background alert
//      notification arrives — promptly, not at the next 15-min poll —
//      and only once that day (dedupe).
//   5. Unsaving the intersection removes its geofence (no ENTER on a
//      later visit); toggling background alerts off / dropping to
//      Free removes all of them.
//   6. Reboot the phone: geofences are gone (Android drops them) and
//      the 15-min poll still alerts; relaunching the app re-registers
//      them.
//   7. Deny background location (or revoke "Allow all the time"):
//      no crash, no geofence registration, and the 15-min poll keeps
//      alerting (fallback).
//   8. Battery: compare a day of geofence-only alerting against the
//      poll baseline — expect no 15-min wakeups attributable to the
//      alert path (the poll task itself still runs for digest/widget).
class GeofenceBroadcastReceiver : BroadcastReceiver() {
    companion object {
        private const val TAG = "Redunator"

        /// Unique name for the one-time trigger work. Shared with the
        /// WorkManager input data (UNIQUE_NAME_KEY) so progress/debug
        /// tooling keys it the same way.
        private const val TRIGGER_UNIQUE_NAME = "redunator-geofence-trigger"

        /// Must match kBackgroundTaskName in background_alerts.dart:
        /// the Dart dispatcher runs the background check for this task.
        private const val BACKGROUND_TASK_NAME = "redunator.background-check"
    }

    override fun onReceive(context: Context, intent: Intent) {
        val event = GeofencingEvent.fromIntent(intent)
        if (event == null) {
            Log.w(TAG, "Geofence intent carried no GeofencingEvent")
            return
        }
        if (event.hasError()) {
            Log.w(TAG, "Geofence event error: ${event.errorCode}")
            GeofenceTriggerLog.append(
                context, "error", listOf("code ${event.errorCode}"),
            )
            return
        }
        if (event.geofenceTransition != Geofence.GEOFENCE_TRANSITION_ENTER) {
            // Only ENTER is registered (see MainActivity); anything
            // else is unexpected — log and ignore.
            Log.d(TAG, "Ignoring geofence transition ${event.geofenceTransition}")
            return
        }
        val ids = event.triggeringGeofences?.map { it.requestId }.orEmpty()
        Log.d(TAG, "Geofence ENTER: $ids — enqueueing background check")
        // Visible in Settings -> Geofence test, so on-device
        // verification needs no logcat (see GEOFENCE_TEST_CHECKLIST.md).
        GeofenceTriggerLog.append(context, "enter", ids)
        enqueueBackgroundCheck(context, ids)
    }

    private fun enqueueBackgroundCheck(
        context: Context,
        geofenceIds: List<String>,
    ) {
        val input = Data.Builder()
            .putString(BackgroundWorker.DART_TASK_KEY, BACKGROUND_TASK_NAME)
            .putString(UNIQUE_NAME_KEY, TRIGGER_UNIQUE_NAME)
            .putStringArray(
                "payload_geofence_ids",
                geofenceIds.toTypedArray(),
            )
            .putString("payload_geofence_transition", "enter")
            .build()
        val request = OneTimeWorkRequestBuilder<BackgroundWorker>()
            .setInputData(input)
            .setConstraints(
                Constraints.Builder()
                    .setRequiredNetworkType(NetworkType.CONNECTED)
                    .build(),
            )
            .build()
        WorkManager.getInstance(context).enqueueUniqueWork(
            TRIGGER_UNIQUE_NAME,
            ExistingWorkPolicy.REPLACE,
            request,
        )
    }
}
