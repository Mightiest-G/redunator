// "I got a ticket" reporting (added 2026-12-15).
//
// Privacy: a report is camera + date/time + ticket type ONLY. This
// service sends exactly those three fields to POST /ticket_feedback
// — no name, no plate, no location, no device id. The backend
// rejects any extra field, so personal data cannot be stored even
// if this code changes later. The device token is attached when one
// exists (needed once backend auth enforcement flips on; see
// docs/auth-rollout.md) but the backend never stores it with the
// report.
//
// Kept as its own service file (not folded into api/client.dart) so
// the ticket flow can land without touching the shared client.
import 'dart:convert';

import 'package:http/http.dart' as http;

/// Ticket kinds the backend accepts.
enum TicketType {
  redLight('red_light', 'Red-light camera'),
  speed('speed', 'Speed camera'),
  other('other', 'Other camera ticket');

  const TicketType(this.wireValue, this.label);

  /// Value sent to the backend.
  final String wireValue;

  /// Human-readable label for the UI.
  final String label;
}

/// Outcome of a submitted report.
class TicketFeedbackResult {
  const TicketFeedbackResult({
    required this.deduped,
    required this.knownCamera,
  });

  /// True when the backend already had this camera+type+minute and
  /// counted the report once (double-tap / retry protection).
  final bool deduped;

  /// True when the camera is in the backend's profiled list.
  final bool knownCamera;
}

/// A report could not be submitted; [message] is safe to show.
class TicketFeedbackException implements Exception {
  TicketFeedbackException(this.message);
  final String message;

  @override
  String toString() => message;
}

class TicketFeedbackService {
  TicketFeedbackService({
    required this.baseUrl,
    http.Client? httpClient,
    this.tokenProvider,
  }) : _http = httpClient ?? http.Client();

  /// Backend base URL without a trailing slash.
  final String baseUrl;
  final http.Client _http;

  /// Returns the current device token, if any. Optional: while
  /// backend enforcement is off the report works without one.
  final String? Function()? tokenProvider;

  /// ISO-8601 with the local UTC offset, e.g.
  /// `2026-12-15T14:30:00-06:00`. Dart's toIso8601String() omits
  /// the offset for local times, and the backend requires it so the
  /// reported local hour (the calibration signal) is unambiguous.
  static String formatOccurredAt(DateTime local) {
    final offset = local.timeZoneOffset;
    final sign = offset.isNegative ? '-' : '+';
    final abs = offset.abs();
    final hh = abs.inHours.toString().padLeft(2, '0');
    final mm = (abs.inMinutes % 60).toString().padLeft(2, '0');
    String two(int v) => v.toString().padLeft(2, '0');
    return '${local.year.toString().padLeft(4, '0')}-${two(local.month)}-'
        '${two(local.day)}T${two(local.hour)}:${two(local.minute)}:'
        '${two(local.second)}$sign$hh:$mm';
  }

  /// Submits one report. Throws [TicketFeedbackException] with a
  /// user-readable message on any failure; never retries on its own
  /// (the backend dedupes, so a manual retry is safe).
  Future<TicketFeedbackResult> submit({
    required String cameraId,
    required DateTime occurredAt,
    required TicketType ticketType,
  }) async {
    final base = baseUrl.endsWith('/')
        ? baseUrl.substring(0, baseUrl.length - 1)
        : baseUrl;
    final headers = <String, String>{'Content-Type': 'application/json'};
    final token = tokenProvider?.call();
    if (token != null && token.isNotEmpty) {
      headers['Authorization'] = 'Bearer $token';
    }
    final http.Response resp;
    try {
      resp = await _http.post(
        Uri.parse('$base/ticket_feedback'),
        headers: headers,
        body: jsonEncode({
          'camera_id': cameraId,
          'occurred_at': formatOccurredAt(occurredAt),
          'ticket_type': ticketType.wireValue,
        }),
      );
    } catch (_) {
      throw TicketFeedbackException(
        'Could not reach the Redunator server. Check your connection '
        'and try again.',
      );
    }
    Map<String, dynamic> body = const {};
    try {
      final decoded = jsonDecode(resp.body);
      if (decoded is Map<String, dynamic>) body = decoded;
    } catch (_) {
      // Non-JSON body: fall through to the status-based message.
    }
    if (resp.statusCode == 200 || resp.statusCode == 201) {
      return TicketFeedbackResult(
        deduped: body['deduped'] == true,
        knownCamera: body['known_camera'] == true,
      );
    }
    final serverMessage = body['message'];
    throw TicketFeedbackException(
      serverMessage is String && serverMessage.isNotEmpty
          ? serverMessage
          : 'The report was not accepted (server error '
              '${resp.statusCode}). Please try again later.',
    );
  }
}
