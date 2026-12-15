import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:intl/intl.dart';
import 'package:shared_preferences/shared_preferences.dart';

// ---- Settings you can change ----
const double kRadiusMeters = 100; // check-in when inside this distance
const double kExitBuffer = 20; // check-out only after radius + buffer (avoids flicker)

void main() => runApp(const AttendanceApp());

class AttendanceApp extends StatelessWidget {
  const AttendanceApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Attendance',
      theme: ThemeData(colorSchemeSeed: Colors.indigo, useMaterial3: true),
      home: const HomePage(),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  late SharedPreferences prefs;
  bool ready = false;

  double? fLat, fLon; // factory location
  List<Map<String, dynamic>> events = []; // {type, time, source}
  bool? inside; // current state
  double? distance;
  String status = 'Starting...';
  StreamSubscription<Position>? sub;
  Timer? ticker;

  @override
  void initState() {
    super.initState();
    _init();
  }

  @override
  void dispose() {
    sub?.cancel();
    ticker?.cancel();
    super.dispose();
  }

  Future<void> _init() async {
    prefs = await SharedPreferences.getInstance();
    fLat = prefs.getDouble('fLat');
    fLon = prefs.getDouble('fLon');
    final raw = prefs.getString('events');
    if (raw != null) {
      events = (jsonDecode(raw) as List).cast<Map<String, dynamic>>();
    }
    if (events.isNotEmpty) inside = events.last['type'] == 'IN';
    ticker = Timer.periodic(const Duration(seconds: 30), (_) => setState(() {}));
    setState(() => ready = true);
    if (fLat != null) await _startTracking();
    else setState(() => status = 'Set the factory location first.');
  }

  Future<void> _save() async {
    await prefs.setString('events', jsonEncode(events));
  }

  Future<bool> _ensurePermission() async {
    if (!await Geolocator.isLocationServiceEnabled()) {
      setState(() => status = 'Please turn ON phone location (GPS).');
      return false;
    }
    var p = await Geolocator.checkPermission();
    if (p == LocationPermission.denied) {
      p = await Geolocator.requestPermission();
    }
    if (p == LocationPermission.denied) {
      setState(() => status = 'Location permission denied.');
      return false;
    }
    if (p == LocationPermission.deniedForever) {
      setState(() => status = 'Permission blocked. Open settings and allow location.');
      await Geolocator.openAppSettings();
      return false;
    }
    return true;
  }

  Future<void> _setFactoryHere() async {
    if (!await _ensurePermission()) return;
    final pos = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(accuracy: LocationAccuracy.best));
    fLat = pos.latitude;
    fLon = pos.longitude;
    await prefs.setDouble('fLat', fLat!);
    await prefs.setDouble('fLon', fLon!);
    setState(() => status = 'Factory location saved.');
    await _startTracking();
  }

  Future<void> _startTracking() async {
    if (!await _ensurePermission()) return;
    await sub?.cancel();

    late LocationSettings settings;
    if (Platform.isAndroid) {
      settings = AndroidSettings(
        accuracy: LocationAccuracy.high,
        distanceFilter: 15,
        foregroundNotificationConfig: const ForegroundNotificationConfig(
          notificationTitle: 'Attendance running',
          notificationText: 'Watching factory area for auto check-in/out',
          enableWakeLock: true,
        ),
      );
    } else if (Platform.isIOS) {
      settings = AppleSettings(
        accuracy: LocationAccuracy.high,
        activityType: ActivityType.other,
        distanceFilter: 15,
        pauseLocationUpdatesAutomatically: false,
        showBackgroundLocationIndicator: true,
        allowBackgroundLocationUpdates: true,
      );
    } else {
      settings = const LocationSettings(
          accuracy: LocationAccuracy.high, distanceFilter: 15);
    }

    sub = Geolocator.getPositionStream(locationSettings: settings)
        .listen(_onPosition, onError: (e) {
      setState(() => status = 'Location error: $e');
    });
    setState(() => status = 'Tracking location...');
  }

  void _onPosition(Position pos) {
    if (fLat == null || fLon == null) return;
    final d = Geolocator.distanceBetween(fLat!, fLon!, pos.latitude, pos.longitude);
    setState(() => distance = d);

    if (d <= kRadiusMeters && inside != true) {
      _addEvent('IN', 'auto');
    } else if (d > kRadiusMeters + kExitBuffer && inside == true) {
      _addEvent('OUT', 'auto');
    }
  }

  void _addEvent(String type, String source) {
    events.add({
      'type': type,
      'time': DateTime.now().toIso8601String(),
      'source': source,
    });
    inside = type == 'IN';
    _save();
    setState(() {});
  }

  /// Hours worked today = sum of IN->OUT pairs (open IN counts until now).
  Duration _workedToday() {
    final now = DateTime.now();
    Duration total = Duration.zero;
    DateTime? start;
    for (final e in events) {
      final t = DateTime.parse(e['time'] as String);
      if (t.year != now.year || t.month != now.month || t.day != now.day) continue;
      if (e['type'] == 'IN') {
        start ??= t;
      } else if (start != null) {
        total += t.difference(start);
        start = null;
      }
    }
    if (start != null) total += now.difference(start);
    return total;
  }

  String _fmtDur(Duration d) =>
      '${d.inHours}h ${(d.inMinutes % 60).toString().padLeft(2, '0')}m';

  @override
  Widget build(BuildContext context) {
    if (!ready) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    final isIn = inside == true;
    final df = DateFormat('dd MMM yyyy, hh:mm a');

    return Scaffold(
      appBar: AppBar(title: const Text('Attendance')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            color: isIn ? Colors.green.shade100 : Colors.red.shade100,
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(children: [
                Text(isIn ? 'CHECKED IN' : 'CHECKED OUT',
                    style: Theme.of(context).textTheme.headlineMedium),
                const SizedBox(height: 8),
                Text('Worked today: ${_fmtDur(_workedToday())}'),
                if (distance != null)
                  Text('Distance from factory: ${distance!.toStringAsFixed(0)} m'),
                const SizedBox(height: 8),
                Text(status, style: Theme.of(context).textTheme.bodySmall),
              ]),
            ),
          ),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: _setFactoryHere,
            icon: const Icon(Icons.location_on),
            label: Text(fLat == null
                ? 'Set factory location (stand at factory)'
                : 'Re-set factory location to here'),
          ),
          const SizedBox(height: 8),
          Row(children: [
            Expanded(
              child: OutlinedButton(
                onPressed: isIn ? null : () => _addEvent('IN', 'manual'),
                child: const Text('Manual Check-in'),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: OutlinedButton(
                onPressed: isIn ? () => _addEvent('OUT', 'manual') : null,
                child: const Text('Manual Check-out'),
              ),
            ),
          ]),
          const SizedBox(height: 16),
          Text('History', style: Theme.of(context).textTheme.titleMedium),
          const Divider(),
          if (events.isEmpty) const Text('No entries yet.'),
          ...events.reversed.map((e) {
            final t = DateTime.parse(e['time'] as String);
            final isInEvt = e['type'] == 'IN';
            return ListTile(
              dense: true,
              leading: Icon(isInEvt ? Icons.login : Icons.logout,
                  color: isInEvt ? Colors.green : Colors.red),
              title: Text('${isInEvt ? "Check-in" : "Check-out"}  •  ${df.format(t)}'),
              subtitle: Text('Source: ${e['source']}'),
            );
          }),
        ],
      ),
    );
  }
}
