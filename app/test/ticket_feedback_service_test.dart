// Ticket feedback service tests (2026-12-15): the report body is
// camera + date/time + type ONLY, the timestamp carries its UTC
// offset, and backend outcomes map to user-readable results.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:redunator/services/ticket_feedback_service.dart';

void main() {
  group('TicketFeedbackService.formatOccurredAt', () {
    test('includes the local UTC offset', () {
      final dt = DateTime(2026, 12, 15, 14, 30, 5);
      final formatted = TicketFeedbackService.formatOccurredAt(dt);
      // Offset sign/hours depend on the test machine's zone; the
      // shape must always end in ±HH:MM (the backend requires it).
      expect(formatted, matches(r'^2026-12-15T14:30:05[+-]\d{2}:\d{2}$'));
    });
  });

  group('TicketFeedbackService.submit', () {
    test('sends exactly camera_id, occurred_at, ticket_type', () async {
      Map<String, dynamic>? seenBody;
      Map<String, String>? seenHeaders;
      final service = TicketFeedbackService(
        baseUrl: 'http://10.0.2.2:8000/',
        tokenProvider: () => 'test-token',
        httpClient: MockClient((req) async {
          expect(req.url.path, '/ticket_feedback');
          seenHeaders = req.headers;
          seenBody = jsonDecode(req.body) as Map<String, dynamic>;
          return http.Response(
            jsonEncode({
              'id': 1,
              'camera_id': '1413',
              'ticket_type': 'red_light',
              'occurred_at': seenBody!['occurred_at'],
              'known_camera': true,
              'deduped': false,
            }),
            201,
          );
        }),
      );
      final result = await service.submit(
        cameraId: '1413',
        occurredAt: DateTime(2026, 12, 15, 14, 30),
        ticketType: TicketType.redLight,
      );
      expect(result.deduped, isFalse);
      expect(result.knownCamera, isTrue);
      // Privacy contract: no extra fields, ever.
      expect(seenBody!.keys.toSet(),
          {'camera_id', 'occurred_at', 'ticket_type'});
      expect(seenBody!['ticket_type'], 'red_light');
      expect(seenHeaders!['Authorization'], 'Bearer test-token');
    });

    test('deduped 200 is a success result, not an error', () async {
      final service = TicketFeedbackService(
        baseUrl: 'http://10.0.2.2:8000',
        httpClient: MockClient((req) async => http.Response(
              jsonEncode({'deduped': true, 'known_camera': true}),
              200,
            )),
      );
      final result = await service.submit(
        cameraId: '1413',
        occurredAt: DateTime(2026, 12, 15, 14, 30),
        ticketType: TicketType.speed,
      );
      expect(result.deduped, isTrue);
    });

    test('backend error message surfaces to the user', () async {
      final service = TicketFeedbackService(
        baseUrl: 'http://10.0.2.2:8000',
        httpClient: MockClient((req) async => http.Response(
              jsonEncode({
                'error': 'rate_limited',
                'message': 'Too many ticket reports from this client.',
              }),
              429,
            )),
      );
      expect(
        () => service.submit(
          cameraId: '1413',
          occurredAt: DateTime(2026, 12, 15, 14, 30),
          ticketType: TicketType.other,
        ),
        throwsA(isA<TicketFeedbackException>().having(
          (e) => e.message,
          'message',
          contains('Too many ticket reports'),
        )),
      );
    });

    test('no token provider means no Authorization header', () async {
      Map<String, String>? seenHeaders;
      final service = TicketFeedbackService(
        baseUrl: 'http://10.0.2.2:8000',
        httpClient: MockClient((req) async {
          seenHeaders = req.headers;
          return http.Response(
              jsonEncode({'deduped': false, 'known_camera': false}), 201);
        }),
      );
      await service.submit(
        cameraId: '9999',
        occurredAt: DateTime(2026, 12, 15, 14, 30),
        ticketType: TicketType.other,
      );
      expect(seenHeaders!.containsKey('Authorization'), isFalse);
    });
  });
}
