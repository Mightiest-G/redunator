// "I got a ticket" screen (added 2026-12-15).
//
// Pick the camera, set the date/time on the ticket, pick the type,
// submit. The report helps calibrate the risk model against real
// tickets. Privacy copy is shown on the screen itself: only the
// camera, date/time, and type are sent — no name, plate, location,
// or device id (see services/ticket_feedback_service.dart).
//
// Entry point: the receipt icon in the home AppBar (main.dart).
import 'package:flutter/material.dart'; // ignore: deprecated_member_use

import '../api/client.dart';
import '../api/models.dart';
import '../services/ticket_feedback_service.dart';

class TicketFeedbackScreen extends StatefulWidget {
  const TicketFeedbackScreen({super.key, required this.client});

  final RedunatorApiClient client;

  @override
  State<TicketFeedbackScreen> createState() => _TicketFeedbackScreenState();
}

class _TicketFeedbackScreenState extends State<TicketFeedbackScreen> {
  late final TicketFeedbackService _service = TicketFeedbackService(
    baseUrl: widget.client.baseUrl,
    tokenProvider: () => widget.client.authToken,
  );

  List<Intersection> _cameras = const [];
  Intersection? _selected;
  TicketType _type = TicketType.redLight;
  DateTime _occurredAt = DateTime.now();
  String _query = '';
  bool _loadingCameras = true;
  bool _submitting = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _loadCameras();
  }

  Future<void> _loadCameras() async {
    try {
      final cameras = await widget.client.getIntersections(limit: 300);
      if (!mounted) return;
      setState(() {
        _cameras = cameras;
        _loadingCameras = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loadingCameras = false;
        _error = 'Could not load the camera list. Check your '
            'connection and reopen this screen.';
      });
    }
  }

  List<Intersection> get _matches {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return _cameras.take(20).toList();
    return _cameras
        .where((c) =>
            c.intersection.toLowerCase().contains(q) ||
            c.cameraId.contains(q))
        .take(20)
        .toList();
  }

  Future<void> _pickDateTime() async {
    final date = await showDatePicker(
      context: context,
      initialDate: _occurredAt,
      firstDate: DateTime.now().subtract(const Duration(days: 730)),
      lastDate: DateTime.now(),
      helpText: 'Date on the ticket',
    );
    if (date == null || !mounted) return;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(_occurredAt),
      helpText: 'Time on the ticket',
    );
    if (!mounted) return;
    setState(() {
      _occurredAt = DateTime(
        date.year,
        date.month,
        date.day,
        time?.hour ?? _occurredAt.hour,
        time?.minute ?? _occurredAt.minute,
      );
    });
  }

  Future<void> _submit() async {
    final selected = _selected;
    if (selected == null) {
      setState(() => _error = 'Pick the camera that ticketed you first.');
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      final result = await _service.submit(
        cameraId: selected.cameraId,
        occurredAt: _occurredAt,
        ticketType: _type,
      );
      if (!mounted) return;
      final message = result.deduped
          ? 'Already counted — that ticket was reported before, so '
              'it is in the calibration data once.'
          : 'Thank you. Your report helps make the risk numbers '
              'more accurate.';
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
      Navigator.of(context).pop();
    } on TicketFeedbackException catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _error = e.message;
      });
    }
  }

  String get _occurredLabel {
    final d = _occurredAt;
    final hour12 = d.hour % 12 == 0 ? 12 : d.hour % 12;
    final amPm = d.hour < 12 ? 'AM' : 'PM';
    final minute = d.minute.toString().padLeft(2, '0');
    return '${d.month}/${d.day}/${d.year} at $hour12:$minute $amPm';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('I got a ticket')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(
            'Report a camera ticket so the risk numbers can be '
            'checked against real tickets.',
            style: theme.textTheme.bodyLarge,
          ),
          const SizedBox(height: 8),
          const Text(
            'Only the camera, the date and time, and the ticket '
            'type are sent. No name, no license plate, no location, '
            'and nothing that identifies you or your phone.',
          ),
          const SizedBox(height: 24),
          Text('1. Which camera?', style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          if (_selected != null)
            Card(
              child: ListTile(
                leading: const Icon(Icons.videocam),
                title: Text(_selected!.intersection),
                subtitle: Text('Camera ${_selected!.cameraId}'),
                trailing: TextButton(
                  onPressed: () => setState(() => _selected = null),
                  child: const Text('Change'),
                ),
              ),
            )
          else ...[
            TextField(
              decoration: const InputDecoration(
                labelText: 'Search intersections',
                hintText: 'e.g. Cicero, Belmont, State',
                prefixIcon: Icon(Icons.search),
                border: OutlineInputBorder(),
              ),
              onChanged: (v) => setState(() => _query = v),
            ),
            const SizedBox(height: 8),
            if (_loadingCameras)
              const Padding(
                padding: EdgeInsets.all(16),
                child: Center(child: CircularProgressIndicator()),
              )
            else if (_matches.isEmpty)
              const Padding(
                padding: EdgeInsets.all(16),
                child: Text('No cameras match that search.'),
              )
            else
              for (final camera in _matches)
                ListTile(
                  leading: const Icon(Icons.videocam_outlined),
                  title: Text(camera.intersection),
                  subtitle: Text('Camera ${camera.cameraId}'),
                  onTap: () => setState(() {
                    _selected = camera;
                    _error = null;
                  }),
                ),
          ],
          const SizedBox(height: 24),
          Text('2. When did it happen?',
              style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: _pickDateTime,
            icon: const Icon(Icons.schedule),
            label: Text('Ticket date and time: $_occurredLabel'),
          ),
          const SizedBox(height: 24),
          Text('3. What kind of ticket?',
              style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          SegmentedButton<TicketType>(
            segments: const [
              ButtonSegment(
                value: TicketType.redLight,
                label: Text('Red-light'),
                icon: Icon(Icons.traffic),
              ),
              ButtonSegment(
                value: TicketType.speed,
                label: Text('Speed'),
                icon: Icon(Icons.speed),
              ),
              ButtonSegment(
                value: TicketType.other,
                label: Text('Other'),
                icon: Icon(Icons.receipt_long),
              ),
            ],
            selected: {_type},
            onSelectionChanged: (s) => setState(() => _type = s.first),
          ),
          if (_error != null) ...[
            const SizedBox(height: 12),
            Text(
              _error!,
              style: TextStyle(color: theme.colorScheme.error),
            ),
          ],
          const SizedBox(height: 24),
          FilledButton.icon(
            onPressed: _submitting ? null : _submit,
            icon: _submitting
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.send),
            label: Text(_submitting ? 'Sending…' : 'Send report'),
          ),
        ],
      ),
    );
  }
}
