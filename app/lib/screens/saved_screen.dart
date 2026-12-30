// Saved intersections (tiered): the cameras the user saved from
// the detail sheet — Free 3, Pro 10, Exclusive unlimited — each
// with today's predicted risk and a SPIKE flag when today is >1.5x
// the camera's 7-day mean observed violations (see
// trend_analysis.dart for the rule). The weekly risk report is an
// Exclusive feature, reached from here. Data comes from the existing
// POST /predict_risk/batch and GET /violation_trends endpoints — no
// new backend calls.
import 'dart:async';

import 'package:flutter/material.dart'; // ignore: deprecated_member_use

import '../api/client.dart';
import '../api/geocoding.dart';
import '../api/models.dart';
import '../api/routing.dart';
import '../config.dart';
import '../services/route_risk.dart';
import '../services/route_watch_service.dart';
import '../services/saved_route_service.dart';
import '../services/saved_service.dart';
import '../services/settings_service.dart';
import '../services/sound_service.dart';
import '../services/subscription_service.dart';
import '../services/trend_analysis.dart';
import 'map_screen.dart';
import 'weekly_report_screen.dart';

class SavedScreen extends StatelessWidget {
  const SavedScreen({
    super.key,
    required this.client,
    required this.settings,
    required this.sound,
    required this.subscription,
    required this.saved,
    this.savedRoutes,
    this.routeWatch,
    this.onRouteWatchChanged,
  });

  final RedunatorApiClient client;
  final AppSettings settings;
  final SoundService sound;
  final SubscriptionService subscription;
  final SavedService saved;
  final SavedRouteService? savedRoutes;
  final RouteWatchService? routeWatch;

  /// Called after a watch is set/removed so the background task
  /// can re-register (a watch alone keeps it alive).
  final void Function()? onRouteWatchChanged;

  @override
  Widget build(BuildContext context) {
    // Saving is tiered (Free 3 / Pro 10 / Exclusive unlimited), so
    // every tier sees this tab. AnimatedBuilder rebuilds it when a
    // purchase completes (the tier flips).
    return AnimatedBuilder(
      animation: subscription,
      builder: (context, _) {
        return _SavedListView(
          client: client,
          settings: settings,
          sound: sound,
          subscription: subscription,
          saved: saved,
          savedRoutes: savedRoutes,
          routeWatch: routeWatch,
          onRouteWatchChanged: onRouteWatchChanged,
        );
      },
    );
  }
}

class _SavedRow {
  _SavedRow({required this.saved, this.prediction, this.mean7d});

  final SavedIntersection saved;
  final Prediction? prediction;

  /// Mean observed daily violations over the last 7 days of trend
  /// data, or null when trends were unavailable.
  final double? mean7d;

  /// The spike rule (see trend_analysis.dart): today's predicted
  /// daily violations are >1.5x the 7-day mean observed violations.
  bool get hasSpike =>
      prediction != null && isSpike(prediction!.dailyPrediction, mean7d);
}

class _SavedListView extends StatefulWidget {
  const _SavedListView({
    required this.client,
    required this.settings,
    required this.sound,
    required this.subscription,
    required this.saved,
    this.savedRoutes,
    this.routeWatch,
    this.onRouteWatchChanged,
  });

  final RedunatorApiClient client;
  final AppSettings settings;
  final SoundService sound;
  final SubscriptionService subscription;
  final SavedService saved;
  final SavedRouteService? savedRoutes;
  final RouteWatchService? routeWatch;
  final void Function()? onRouteWatchChanged;

  @override
  State<_SavedListView> createState() => _SavedListViewState();
}

class _SavedListViewState extends State<_SavedListView> {
  List<_SavedRow> _rows = [];
  bool _loading = true;
  String? _error;

  /// Live conditions for saved + route cameras (status merge).
  /// Null until loaded; unavailable when the backend has no
  /// /live/conditions yet — the screen then shows risk only.
  LiveConditions? _conditions;

  Future<void> _loadConditions() async {
    final ids = <String>{
      ...widget.saved.saved.map((s) => s.cameraId),
      for (final route in widget.savedRoutes?.routes ?? const <SavedRoute>[])
        ...route.cameras.map((c) => c.cameraId),
    }.toList();
    try {
      final conditions = await widget.client.getLiveConditions(cameraIds: ids);
      if (mounted) setState(() => _conditions = conditions);
    } catch (_) {
      // Conditions are additive; risk display stands alone.
    }
  }

  CameraStatusInfo? _statusFor(String cameraId) =>
      _conditions?.statusFor(cameraId);

  @override
  void initState() {
    super.initState();
    widget.saved.addListener(_reload);
    _load();
  }

  @override
  void dispose() {
    widget.saved.removeListener(_reload);
    super.dispose();
  }

  void _reload() {
    if (mounted) _load();
  }

  Future<void> _load() async {
    unawaited(_loadConditions());
    final saved = widget.saved.saved;
    if (saved.isEmpty) {
      if (!mounted) return;
      setState(() {
        _rows = [];
        _loading = false;
        _error = null;
      });
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    // Today's predictions for every saved camera in one batch call.
    final predictions = <String, Prediction>{};
    try {
      final batch = await widget.client.predictRiskBatch(
        saved.map((s) => {'camera_id': s.cameraId}).toList(),
      );
      for (final p in batch.results) {
        predictions[p.cameraId] = p;
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = 'Could not load today’s risk: $e';
        _loading = false;
      });
    }
    // 7-day mean observed violations per camera, from the default
    // 90-day trends window (sliced locally — no date math, so it
    // cannot 404 on the data lag).
    final means = <String, double?>{};
    await Future.wait(
      saved.map((s) async {
        try {
          final trends = await widget.client.getViolationTrends(
            cameraId: s.cameraId,
          );
          means[s.cameraId] = meanObservedWindow(trends.days, 7);
        } catch (_) {
          means[s.cameraId] = null;
        }
      }),
    );
    if (!mounted) return;
    setState(() {
      _rows = saved
          .map(
            (s) => _SavedRow(
              saved: s,
              prediction: predictions[s.cameraId],
              mean7d: means[s.cameraId],
            ),
          )
          .toList();
      _loading = false;
    });
  }

  Future<void> _showDetail(_SavedRow row) async {
    final pred = row.prediction;
    final cam = Intersection(
      cameraId: row.saved.cameraId,
      intersection: row.saved.intersection,
      latitude: row.saved.latitude,
      longitude: row.saved.longitude,
      typicalWeekdayPred: pred?.dailyPrediction ?? 0,
      typicalWeekendPred: pred?.dailyPrediction ?? 0,
      typicalWeekdayBand: pred?.riskLevel ?? '',
      typicalWeekendBand: pred?.riskLevel ?? '',
      typicalWeekdayScore: pred?.riskScore ?? 0,
      typicalWeekendScore: pred?.riskScore ?? 0,
      actualTestMean: null,
      camMeanPreTest: null,
    );
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (context) => IntersectionDetailSheet(
        camera: cam,
        prediction: pred,
        client: widget.client,
        settings: widget.settings,
        sound: widget.sound,
        subscription: widget.subscription,
        saved: widget.saved,
      ),
    );
  }

  Future<void> _renameRoute(SavedRoute route) async {
    final controller = TextEditingController(text: route.name);
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Rename route'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(labelText: 'Route name'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(controller.text.trim()),
            child: const Text('Rename'),
          ),
        ],
      ),
    );
    if (name != null && name.isNotEmpty && name != route.name) {
      await widget.savedRoutes?.rename(route.id, name);
    }
  }

  Future<void> _removeRoute(SavedRoute route) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Remove ${route.name} route?'),
        content: const Text(
          'Its saved camera intersections will be removed from '
          'this phone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Keep route'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await widget.savedRoutes?.remove(route.id);
      await widget.routeWatch?.removeWatch(route.id);
      widget.onRouteWatchChanged?.call();
    }
  }

  /// Route-watch editor: departure time, days, lead time. Saving
  /// registers the background recheck; stopping removes it.
  Future<void> _editWatch(SavedRoute route) async {
    final service = widget.routeWatch;
    if (service == null) return;
    final existing = service.watchFor(route.id);
    final messenger = ScaffoldMessenger.of(context);
    final result = await showDialog<RouteWatch?>(
      context: context,
      builder: (context) => _RouteWatchDialog(route: route, existing: existing),
    );
    if (result == null) return; // cancelled (dialog returns watch or sentinel)
    if (result.routeId.isEmpty) {
      await service.removeWatch(route.id);
      messenger.showSnackBar(
        SnackBar(content: Text('Stopped watching your ${route.name} route.')),
      );
    } else {
      await service.setWatch(result);
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            'Departure schedule saved for ${route.name}: '
            'leave ${result.scheduleLabel}, recheck '
            '${result.leadMinutes} minutes before.',
          ),
        ),
      );
    }
    widget.onRouteWatchChanged?.call();
    if (mounted) setState(() {});
  }

  /// Tap safer-route check: same materially-safer rule as voice.
  /// Offered, never silently swapped; saving transfers the watch.
  Future<void> _checkSaferRoute(SavedRoute route) async {
    final messenger = ScaffoldMessenger.of(context);
    messenger.showSnackBar(
      const SnackBar(content: Text('Checking alternative routes…')),
    );
    try {
      final cameras = await widget.client.getIntersections(limit: 400);
      final routes = await RouteService(googleMapsApiKey: googleMapsApiKey)
          .getRoutes(
            LatLngPoint(route.originLat, route.originLng),
            LatLngPoint(route.destinationLat, route.destinationLng),
          );
      final original = RouteRiskOption(
        route: RouteResult(
          points: const [],
          distanceM: route.distanceM,
          durationS: route.durationS,
          source: route.source,
        ),
        cameras: [
          for (final c in route.cameras)
            cameras.firstWhere(
              (cam) => cam.cameraId == c.cameraId,
              orElse: () => Intersection(
                cameraId: c.cameraId,
                intersection: c.name,
                latitude: null,
                longitude: null,
                typicalWeekdayPred: 0,
                typicalWeekendPred: 0,
                typicalWeekdayBand: c.band,
                typicalWeekendBand: c.band,
                typicalWeekdayScore: c.score,
                typicalWeekendScore: c.score,
                actualTestMean: null,
                camMeanPreTest: null,
              ),
            ),
        ],
        highCount: route.cameras
            .where((c) => c.band.toUpperCase() == 'HIGH')
            .length,
        totalScore: route.cameras.fold(0.0, (s, c) => s + c.score),
      );
      final safer = recommendSaferRoute(original, [
        for (final alt in routes) scoreRouteOption(alt, cameras),
      ]);
      if (!mounted) return;
      if (safer == null) {
        messenger.showSnackBar(
          SnackBar(
            content: Text(
              'Checked ${routes.length} alternative'
              '${routes.length == 1 ? '' : 's'} for ${route.name}; '
              'none is materially safer.',
            ),
          ),
        );
        return;
      }
      final save = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text('Safer route for ${route.name}'),
          content: Text(
            '${saferRouteComparison(original, safer)} '
            'Typical risk shown. Save the safer route instead of '
            'your original?',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Keep original'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Save safer route'),
            ),
          ],
        ),
      );
      if (save != true || !mounted) return;
      final saved = await widget.savedRoutes!.add(
        name: route.name,
        destinationLabel: route.destinationLabel,
        originLabel: route.originLabel,
        destinationLat: route.destinationLat,
        destinationLng: route.destinationLng,
        originLat: route.originLat,
        originLng: route.originLng,
        distanceM: safer.route.distanceM,
        durationS: safer.route.durationS,
        source: safer.route.source,
        cameras: [
          for (final c in safer.cameras)
            SavedRouteCamera(
              cameraId: c.cameraId,
              name: c.intersection,
              band: c.typicalWeekdayBand,
              score: c.typicalWeekdayScore,
            ),
        ],
      );
      await widget.savedRoutes!.remove(route.id);
      await widget.routeWatch?.transferWatch(route.id, saved.id);
      widget.onRouteWatchChanged?.call();
      if (mounted) {
        messenger.showSnackBar(
          SnackBar(
            content: Text(
              'Saved the safer route as ${saved.name}, replacing '
              'your original.',
            ),
          ),
        );
        setState(() {});
      }
    } catch (_) {
      if (mounted) {
        messenger.showSnackBar(
          const SnackBar(
            content: Text(
              'Could not check alternative routes right now — '
              'you may be offline.',
            ),
          ),
        );
      }
    }
  }

  /// Report a camera that is not in the list yet. Only the
  /// intersection text (and its public geocoded point) is sent —
  /// never the driver's location.
  Future<void> _reportNewCamera() async {
    final controller = TextEditingController();
    final place = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Report a new camera'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Which intersection? Only the intersection is sent, '
              'not your location.',
            ),
            const SizedBox(height: 12),
            TextField(
              controller: controller,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: 'Intersection',
                hintText: 'State and 79th',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(controller.text.trim()),
            child: const Text('Report camera'),
          ),
        ],
      ),
    );
    if (place == null || place.isEmpty || !mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    double? lat;
    double? lng;
    try {
      final results = await GeocodeService().search(place);
      final picked = pickChicagoAreaResult(results);
      if (picked != null) {
        lat = picked.lat;
        lng = picked.lng;
      }
    } catch (_) {
      // Text-only report still goes out.
    }
    try {
      await widget.client.reportCamera(
        reportType: CameraStatusKind.newlyReported,
        intersection: place,
        cameraLatitude: lat,
        cameraLongitude: lng,
      );
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            'New camera reported at $place — thank you. Only the '
            'intersection was sent.',
          ),
        ),
      );
      unawaited(_loadConditions());
    } catch (_) {
      messenger.showSnackBar(
        const SnackBar(content: Text('Could not send that report right now.')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    // Saved routes are local data: never block them (or their
    // departure time/days editor) behind saved-intersection
    // network loading (Gabriel, apk92: Saved tab schedule did
    // not work — the whole tab was a spinner).
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (widget.savedRoutes != null) ...[
            const SizedBox(height: 0),
            const Text(
              'Saved routes',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
            ),
            if (_conditions != null)
              Padding(
                padding: const EdgeInsets.only(top: 4, bottom: 4),
                child: Text(
                  _conditions!.available
                      ? 'Live conditions: '
                            '${_conditions!.spokenSummary()}'
                      : 'Live conditions are not available from the '
                            'backend yet — route risk still works.',
                  style: const TextStyle(fontSize: 13),
                ),
              ),
            AnimatedBuilder(
              animation: Listenable.merge([
                widget.savedRoutes!,
                if (widget.routeWatch != null) widget.routeWatch!,
              ]),
              builder: (context, _) {
                final routes = widget.savedRoutes!.routes;
                if (routes.isEmpty) {
                  return const Padding(
                    padding: EdgeInsets.only(top: 8),
                    child: Text(
                      'No saved routes yet. With the brain set up, say '
                      '"save a route to Chicago Heights" — Freda will '
                      'read the camera intersections it crosses and '
                      'ask before saving. Saved routes work offline.',
                    ),
                  );
                }
                return Column(
                  children: [
                    for (final route in routes)
                      Card(
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  const Icon(Icons.route),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: Text(
                                      route.name,
                                      style: const TextStyle(
                                        fontSize: 16,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ),
                                  PopupMenuButton<String>(
                                    tooltip: 'Route options',
                                    onSelected: (choice) async {
                                      if (choice == 'rename') {
                                        await _renameRoute(route);
                                      } else if (choice == 'remove') {
                                        await _removeRoute(route);
                                      }
                                    },
                                    itemBuilder: (context) => const [
                                      PopupMenuItem(
                                        value: 'rename',
                                        child: Text('Rename route'),
                                      ),
                                      PopupMenuItem(
                                        value: 'remove',
                                        child: Text('Remove route'),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                              Text(
                                '${route.originLabel} to '
                                '${route.destinationLabel} · '
                                '${route.cameras.length} camera '
                                'intersection${route.cameras.length == 1 ? '' : 's'}'
                                '${route.cameras.isEmpty ? '' : ': ${route.cameras.map((c) {
                                        final status = _statusFor(c.cameraId);
                                        final label = status != null && status.kind.needsAttention ? ' (${status.kind.label})' : '';
                                        return '${c.name}$label';
                                      }).join(', ')}'}',
                              ),
                              if (widget.routeWatch != null) ...[
                                const SizedBox(height: 8),
                                Builder(
                                  builder: (context) {
                                    final watch = widget.routeWatch!.watchFor(
                                      route.id,
                                    );
                                    if (watch == null || !watch.enabled) {
                                      return const Text(
                                        'Route watch is off. Turn it on '
                                        'to get a warning before you '
                                        'leave if this route gets '
                                        'riskier.',
                                        style: TextStyle(fontSize: 13),
                                      );
                                    }
                                    return Text(
                                      'Watching: leave '
                                      '${watch.scheduleLabel}, recheck '
                                      '${watch.leadMinutes} minutes '
                                      'before.'
                                      '${watch.lastSummary == null ? '' : '\n${watch.lastSummary}'}',
                                      style: const TextStyle(fontSize: 13),
                                    );
                                  },
                                ),
                              ],
                              const SizedBox(height: 8),
                              Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                children: [
                                  if (widget.routeWatch != null) ...[
                                    OutlinedButton.icon(
                                      style: OutlinedButton.styleFrom(
                                        minimumSize: const Size(0, 56),
                                      ),
                                      onPressed: () {
                                        unawaited(widget.sound.playTap());
                                        unawaited(_editWatch(route));
                                      },
                                      icon: const Icon(Icons.schedule),
                                      label: Text(
                                        'Set departure time for '
                                        '${route.name}',
                                      ),
                                    ),
                                    OutlinedButton.icon(
                                      style: OutlinedButton.styleFrom(
                                        minimumSize: const Size(0, 56),
                                      ),
                                      onPressed: () {
                                        unawaited(widget.sound.playTap());
                                        unawaited(_editWatch(route));
                                      },
                                      icon: const Icon(
                                        Icons.calendar_month_outlined,
                                      ),
                                      label: Text(
                                        'Set departure days for '
                                        '${route.name}',
                                      ),
                                    ),
                                  ] else
                                    const Text(
                                      'Departure schedule is not '
                                      'available in this build.',
                                    ),
                                  OutlinedButton.icon(
                                    onPressed: () {
                                      unawaited(widget.sound.playTap());
                                      unawaited(_checkSaferRoute(route));
                                    },
                                    icon: const Icon(Icons.alt_route),
                                    label: const Text('Check safer route'),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                  ],
                );
              },
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: () {
                  unawaited(widget.sound.playTap());
                  unawaited(_reportNewCamera());
                },
                icon: const Icon(Icons.add_a_photo_outlined),
                label: const Text('Report a new camera'),
              ),
            ),
          ],
          const SizedBox(height: 24),
          Row(
            children: [
              const Expanded(
                child: Text(
                  'Saved intersections',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                ),
              ),
              IconButton(
                tooltip: 'Refresh',
                icon: const Icon(Icons.refresh),
                onPressed: () {
                  unawaited(widget.sound.playTap());
                  _load();
                },
              ),
            ],
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(_error!, style: const TextStyle(color: Colors.red)),
            ),
          if (_loading)
            const Padding(
              padding: EdgeInsets.only(top: 16),
              child: Text('Loading saved intersection risk…'),
            ),
          if (!_loading && _rows.isEmpty)
            const Padding(
              padding: EdgeInsets.only(top: 24),
              child: Text(
                'No saved intersections yet.\n\nTap a camera on the '
                'Map tab and save it — it will show up here with '
                'today’s risk and a spike flag when today looks much '
                'worse than its recent normal.',
                textAlign: TextAlign.center,
              ),
            ),
          ..._rows.map((row) {
            final pred = row.prediction;
            return Card(
              child: ListTile(
                leading: Icon(
                  row.hasSpike ? Icons.warning_amber : Icons.bookmark,
                  color: row.hasSpike
                      ? Colors.red
                      : (pred == null
                            ? Colors.grey
                            : _riskColor(pred.riskScore)),
                ),
                title: Text(row.saved.intersection),
                subtitle: Text(
                  '${pred == null ? 'Today’s risk unavailable.' : 'Today: ${pred.dailyPrediction.toStringAsFixed(1)}/day (${pred.riskLevel})${row.mean7d == null ? '' : ' · 7-day mean ${row.mean7d!.toStringAsFixed(1)}/day'}'}'
                  '${_statusFor(row.saved.cameraId)?.kind.needsAttention == true ? '\nReported ${_statusFor(row.saved.cameraId)!.kind.label}.' : ''}',
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (row.hasSpike)
                      const Chip(
                        label: Text('SPIKE'),
                        backgroundColor: Colors.red,
                        labelStyle: TextStyle(color: Colors.white),
                      ),
                    IconButton(
                      tooltip: 'Remove from saved',
                      icon: const Icon(Icons.delete_outline),
                      onPressed: () async {
                        unawaited(widget.sound.playTap());
                        await widget.saved.unsave(row.saved.cameraId);
                      },
                    ),
                  ],
                ),
                onTap: () {
                  unawaited(widget.sound.playTap());
                  _showDetail(row);
                },
              ),
            );
          }),
          const SizedBox(height: 8),
          // Weekly risk report (Exclusive): one week in review per
          // saved intersection, plus the Sunday digest.
          if (widget.subscription.isExclusive)
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: () {
                  unawaited(widget.sound.playTap());
                  unawaited(
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (context) => WeeklyReportScreen(
                          client: widget.client,
                          sound: widget.sound,
                          saved: widget.saved,
                        ),
                      ),
                    ),
                  );
                },
                icon: const Icon(Icons.assessment),
                label: const Text('Weekly risk report'),
              ),
            )
          else
            const ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(Icons.lock_outline),
              title: Text('Weekly risk report'),
              subtitle: Text(
                'One week in review per saved intersection, plus a '
                'Sunday digest — an Exclusive feature.',
              ),
            ),
          const Text(
            'A spike means today’s predicted violations are more than '
            '1.5x this camera’s mean observed violations over the last '
            '7 days of city data.',
            style: TextStyle(fontSize: 12, color: Colors.grey),
          ),
        ],
      ),
    );
  }

  Color _riskColor(double score) {
    if (score < 0.4) return Colors.green;
    if (score <= 0.7) return Colors.amber;
    return Colors.red;
  }
}

/// Route-watch editor dialog. Pops with the watch to save, a
/// sentinel watch with an empty routeId to stop watching, or
/// null on cancel. Large tap targets + plain labels for the
/// screen reader; voice can set the same watch ("watch my route
/// at 7 on weekdays").
class _RouteWatchDialog extends StatefulWidget {
  const _RouteWatchDialog({required this.route, this.existing});

  final SavedRoute route;
  final RouteWatch? existing;

  @override
  State<_RouteWatchDialog> createState() => _RouteWatchDialogState();
}

class _RouteWatchDialogState extends State<_RouteWatchDialog> {
  late TimeOfDay _time;
  late Set<int> _days;
  late int _lead;

  @override
  void initState() {
    super.initState();
    final existing = widget.existing;
    _time = TimeOfDay(
      hour: existing?.departureHour ?? 7,
      minute: existing?.departureMinute ?? 0,
    );
    _days = {
      ...(existing?.weekdays ?? const {1, 2, 3, 4, 5}),
    };
    _lead = existing?.leadMinutes ?? 30;
    if (!kRouteWatchLeadOptions.contains(_lead)) _lead = 30;
  }

  @override
  Widget build(BuildContext context) {
    const dayNames = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
    return AlertDialog(
      title: Text('Departure schedule for ${widget.route.name}'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Redunator rechecks this route before you leave and '
              'alerts you only if risk spikes, high-risk cameras '
              'increase, or conditions turn — with a safer route '
              'offer. The schedule stays on this phone.',
            ),
            const SizedBox(height: 16),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(0, 56),
                  alignment: Alignment.centerLeft,
                ),
                icon: const Icon(Icons.schedule),
                label: Text('Set departure time: ${_time.format(context)}'),
                onPressed: () async {
                  final picked = await showTimePicker(
                    context: context,
                    initialTime: _time,
                  );
                  if (picked != null) setState(() => _time = picked);
                },
              ),
            ),
            const SizedBox(height: 8),
            const Text('Set departure days'),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (var day = 1; day <= 7; day++)
                  FilterChip(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 12,
                    ),
                    label: Text(dayNames[day - 1]),
                    selected: _days.contains(day),
                    onSelected: (selected) {
                      setState(() {
                        if (selected) {
                          _days.add(day);
                        } else if (_days.length > 1) {
                          _days.remove(day);
                        }
                      });
                    },
                  ),
              ],
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                const Expanded(child: Text('Recheck before leaving')),
                DropdownButton<int>(
                  value: _lead,
                  items: [
                    for (final option in kRouteWatchLeadOptions)
                      DropdownMenuItem(
                        value: option,
                        child: Text('$option minutes'),
                      ),
                  ],
                  onChanged: (value) {
                    if (value != null) setState(() => _lead = value);
                  },
                ),
              ],
            ),
          ],
        ),
      ),
      actions: [
        if (widget.existing?.enabled == true)
          TextButton(
            onPressed: () =>
                Navigator.of(context)
                    .pop(const RouteWatch(routeId: '', departureHour: 0)),
            child: const Text('Stop watching'),
          ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(
            RouteWatch(
              routeId: widget.route.id,
              departureHour: _time.hour,
              departureMinute: _time.minute,
              weekdays: _days,
              leadMinutes: _lead,
            ),
          ),
          child: const Text('Save departure schedule'),
        ),
      ],
    );
  }
}
