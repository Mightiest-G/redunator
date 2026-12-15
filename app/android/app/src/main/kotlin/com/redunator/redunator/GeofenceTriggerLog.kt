package com.redunator.redunator

import android.content.Context

// On-device geofence trigger log (test prep): every ENTER the
// receiver sees (and every error) is appended to a small native
// SharedPreferences file so Gabriel can verify geofencing from the
// Settings screen — no logcat, no computer. Native prefs (not
// Flutter's) because the receiver runs without the Flutter engine;
// MainActivity reads the same file for the "redunator/geofence"
// channel's getGeofenceTriggerLog method.
//
// Format, one entry per line, newest last:
//   <epochMillis>|<kind>|<id1,id2,...>
// kind is "enter" or "error". Capped at MAX_ENTRIES lines.
object GeofenceTriggerLog {
    private const val PREFS_NAME = "redunator_geofence_log"
    private const val KEY_ENTRIES = "entries"
    private const val MAX_ENTRIES = 50

    fun append(context: Context, kind: String, ids: List<String>) {
        try {
            val prefs = context.getSharedPreferences(
                PREFS_NAME,
                Context.MODE_PRIVATE,
            )
            val existing = prefs.getString(KEY_ENTRIES, "") ?: ""
            val lines = existing.split("\n").filter { it.isNotEmpty() }
                .toMutableList()
            lines.add(
                "${System.currentTimeMillis()}|$kind|${ids.joinToString(",")}",
            )
            val capped = lines.takeLast(MAX_ENTRIES)
            prefs.edit()
                .putString(KEY_ENTRIES, capped.joinToString("\n"))
                .apply()
        } catch (_: Exception) {
            // Logging must never break the trigger path.
        }
    }

    fun read(context: Context): String {
        return try {
            context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .getString(KEY_ENTRIES, "") ?: ""
        } catch (_: Exception) {
            ""
        }
    }

    fun clear(context: Context) {
        try {
            context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .edit().remove(KEY_ENTRIES).apply()
        } catch (_: Exception) {
            // Best-effort.
        }
    }
}
