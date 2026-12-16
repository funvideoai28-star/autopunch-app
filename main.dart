import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:intl/intl.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'firebase_options.dart'; // created automatically at build time

// ---- Settings you can change ----
const double kExitBuffer = 20; // check-out only after radius + this buffer
const List<int> kRadiusOptions = [50, 100, 130, 150];

class FactorySite {
  String name;
  double lat;
  double lon;
  int radius;
  String company; // company code this location belongs to
  FactorySite(this.name, this.lat, this.lon, this.radius,
      [this.company = '']);

  Map<String, dynamic> toJson() => {
        'name': name,
        'lat': lat,
        'lon': lon,
        'radius': radius,
        'company': company,
      };

  factory FactorySite.fromJson(Map<String, dynamic> j) => FactorySite(
        j['name'] as String,
        (j['lat'] as num).toDouble(),
        (j['lon'] as num).toDouble(),
        (j['radius'] as num).toInt(),
        (j['company'] as String?) ?? '',
      );
}

class Store extends ChangeNotifier {
  late SharedPreferences prefs;
  List<FactorySite> sites = [];
  List<Map<String, dynamic>> events = [];
  String workerId = '';
  String workerName = '';
  String companyCode = '';
  bool firebaseReady = false;
  String syncStatus = '';
  String? currentSite; // name of the factory where worker is checked in
  double? lastDistance;
  String status = 'Starting...';

  // Payroll settings for the currently selected employee.
  double monthlySalary = 23000;
  int payrollDays = 26;
  double normalDutyHours = 8;
  double overtimeMultiplier = 1.5;
  double? fixedOvertimeRate; // optional direct ₹/hour override
  StreamSubscription<Position>? sub;

  Future<void> init() async {
    prefs = await SharedPreferences.getInstance();

    final rawSites = prefs.getString('sites');
    if (rawSites != null) {
      sites = (jsonDecode(rawSites) as List)
          .map((e) => FactorySite.fromJson(Map<String, dynamic>.from(e)))
          .toList();
    } else if (prefs.getDouble('fLat') != null) {
      // migrate from first version of the app
      sites = [
        FactorySite('Factory 1', prefs.getDouble('fLat')!,
            prefs.getDouble('fLon')!, 100)
      ];
      await _saveSites();
    }

    final rawEv = prefs.getString('events');
    if (rawEv != null) {
      events = (jsonDecode(rawEv) as List)
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
    }
    workerId = prefs.getString('workerId') ?? '';
    workerName = prefs.getString('workerName') ?? '';
    companyCode = prefs.getString('companyCode') ?? '';
    monthlySalary = prefs.getDouble('monthlySalary') ?? 23000;
    payrollDays = prefs.getInt('payrollDays') ?? 26;
    normalDutyHours = prefs.getDouble('normalDutyHours') ?? 8;
    overtimeMultiplier = prefs.getDouble('overtimeMultiplier') ?? 1.5;
    fixedOvertimeRate = prefs.getDouble('fixedOvertimeRate');

    await _initFirebase();

    if (events.isNotEmpty && events.last['type'] == 'IN') {
      currentSite = (events.last['factory'] as String?) ?? 'Factory';
    }

    if (sites.isNotEmpty) {
      await startTracking();
    } else {
      status = 'Add a factory: Menu > Factories.';
    }
    notifyListeners();
  }

  Future<void> _saveSites() async =>
      prefs.setString('sites', jsonEncode(sites.map((s) => s.toJson()).toList()));

  Future<void> _saveEvents() async =>
      prefs.setString('events', jsonEncode(events));

  Future<void> savePayrollSettings({
    required double salary,
    required int days,
    required double dutyHours,
    required double otMultiplier,
    double? fixedOtRate,
  }) async {
    monthlySalary = salary;
    payrollDays = days;
    normalDutyHours = dutyHours;
    overtimeMultiplier = otMultiplier;
    fixedOvertimeRate = fixedOtRate;
    await prefs.setDouble('monthlySalary', salary);
    await prefs.setInt('payrollDays', days);
    await prefs.setDouble('normalDutyHours', dutyHours);
    await prefs.setDouble('overtimeMultiplier', otMultiplier);
    if (fixedOtRate == null) {
      await prefs.remove('fixedOvertimeRate');
    } else {
      await prefs.setDouble('fixedOvertimeRate', fixedOtRate);
    }
    notifyListeners();
  }

  // Builds one work session for each IN -> OUT pair. Overnight shifts are
  // attributed to the date on which the employee checked in.
  List<Map<String, dynamic>> payrollSessions(DateTime month) {
    final sorted = [...events]..sort((a, b) =>
        DateTime.parse(a['time'] as String)
            .compareTo(DateTime.parse(b['time'] as String)));
    final result = <Map<String, dynamic>>[];
    Map<String, dynamic>? open;
    for (final event in sorted) {
      if (event['type'] == 'IN') {
        open ??= event;
      } else if (event['type'] == 'OUT' && open != null) {
        final start = DateTime.parse(open!['time'] as String);
        final end = DateTime.parse(event['time'] as String);
        if (start.year == month.year && start.month == month.month &&
            end.isAfter(start)) {
          result.add({'start': start, 'end': end,
            'hours': end.difference(start).inSeconds / 3600.0});
        }
        open = null;
      }
    }
    if (open != null) {
      final start = DateTime.parse(open!['time'] as String);
      final now = DateTime.now();
      if (start.year == month.year && start.month == month.month && now.isAfter(start)) {
        result.add({'start': start, 'end': now,
          'hours': now.difference(start).inSeconds / 3600.0});
      }
    }
    return result;
  }

  Future<void> saveProfile(String id, String name, String company) async {
    workerId = id;
    workerName = name;
    companyCode = company;
    await prefs.setString('workerId', id);
    await prefs.setString('workerName', name);
    await prefs.setString('companyCode', company);
    notifyListeners();
  }

  Future<void> _initFirebase() async {
    if (firebaseOptions == null) {
      syncStatus = 'Online setup not added yet.';
      return;
    }
    try {
      if (Firebase.apps.isEmpty) {
        await Firebase.initializeApp(options: firebaseOptions);
      }
      if (FirebaseAuth.instance.currentUser == null) {
        await FirebaseAuth.instance.signInAnonymously();
      }
      firebaseReady = true;
      syncStatus = 'Online sync ready';
    } catch (err) {
      syncStatus = 'Online error: $err';
    }
  }

  Future<void> _upload(Map<String, dynamic> e) async {
    final company = (e['company'] as String?) ?? '';
    if (company.isEmpty) {
      syncStatus =
          'Not synced: add a company code (in Factories, or My details).';
      notifyListeners();
      return;
    }
    if (!firebaseReady) await _initFirebase();
    if (!firebaseReady) {
      notifyListeners();
      return;
    }
    try {
      await FirebaseFirestore.instance
          .collection('companies')
          .doc(company)
          .collection('events')
          .add({
        'uid': FirebaseAuth.instance.currentUser?.uid,
        'workerId': workerId,
        'workerName': workerName,
        'factory': e['factory'],
        'type': e['type'],
        'source': e['source'],
        'deviceTime': e['time'],
        'serverTime': FieldValue.serverTimestamp(),
      });
      syncStatus = 'Synced online';
    } catch (err) {
      syncStatus = 'Sync error: $err';
    }
    notifyListeners();
  }

  Future<bool> ensurePermission() async {
    if (!await Geolocator.isLocationServiceEnabled()) {
      status = 'Please turn ON phone location (GPS).';
      notifyListeners();
      return false;
    }
    var p = await Geolocator.checkPermission();
    if (p == LocationPermission.denied) {
      p = await Geolocator.requestPermission();
    }
    if (p == LocationPermission.denied) {
      status = 'Location permission denied.';
      notifyListeners();
      return false;
    }
    if (p == LocationPermission.deniedForever) {
      status = 'Permission blocked. Open settings and allow location.';
      notifyListeners();
      await Geolocator.openAppSettings();
      return false;
    }
    return true;
  }

  Future<Position?> _currentPosition() async {
    if (!await ensurePermission()) return null;
    return Geolocator.getCurrentPosition(
        locationSettings:
            const LocationSettings(accuracy: LocationAccuracy.best));
  }

  Future<void> setCompany(FactorySite s, String company) async {
    s.company = company.trim().toLowerCase();
    await _saveSites();
    notifyListeners();
  }

  Future<void> addSiteHere(String name, int radius, String company) async {
    final pos = await _currentPosition();
    if (pos == null) return;
    sites.add(
        FactorySite(name, pos.latitude, pos.longitude, radius, company));
    await _saveSites();
    status = 'Factory "$name" saved.';
    notifyListeners();
    await startTracking();
  }

  Future<void> resetSiteHere(FactorySite s) async {
    final pos = await _currentPosition();
    if (pos == null) return;
    s.lat = pos.latitude;
    s.lon = pos.longitude;
    await _saveSites();
    notifyListeners();
  }

  Future<void> setRadius(FactorySite s, int radius) async {
    s.radius = radius;
    await _saveSites();
    notifyListeners();
  }

  Future<void> deleteSite(FactorySite s) async {
    sites.remove(s);
    await _saveSites();
    notifyListeners();
  }

  Future<void> startTracking() async {
    if (sites.isEmpty) return;
    if (!await ensurePermission()) return;
    await sub?.cancel();

    late LocationSettings settings;
    if (Platform.isAndroid) {
      settings = AndroidSettings(
        accuracy: LocationAccuracy.high,
        distanceFilter: 15,
        foregroundNotificationConfig: const ForegroundNotificationConfig(
          notificationTitle: 'Attendance running',
          notificationText: 'Watching factory areas for auto check-in/out',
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
      status = 'Location error: $e';
      notifyListeners();
    });
    status = 'Tracking location...';
    notifyListeners();
  }

  void _onPosition(Position pos) {
    if (sites.isEmpty) return;

    if (currentSite != null) {
      final match = sites.where((s) => s.name == currentSite).toList();
      if (match.isNotEmpty) {
        final s = match.first;
        final d = Geolocator.distanceBetween(
            s.lat, s.lon, pos.latitude, pos.longitude);
        lastDistance = d;
        if (d > s.radius + kExitBuffer) {
          addEvent('OUT', s.name, 'auto');
          return;
        }
      }
    } else {
      FactorySite? best;
      double bestInside = double.infinity;
      double nearest = double.infinity;
      for (final s in sites) {
        final d = Geolocator.distanceBetween(
            s.lat, s.lon, pos.latitude, pos.longitude);
        if (d < nearest) nearest = d;
        if (d <= s.radius && d < bestInside) {
          bestInside = d;
          best = s;
        }
      }
      lastDistance = nearest;
      if (best != null) {
        addEvent('IN', best.name, 'auto');
        return;
      }
    }
    notifyListeners();
  }

  void addEvent(String type, String factory, String source) {
    final match = sites.where((s) => s.name == factory).toList();
    final company = (match.isNotEmpty && match.first.company.isNotEmpty)
        ? match.first.company
        : companyCode;
    final event = {
      'type': type,
      'time': DateTime.now().toIso8601String(),
      'source': source,
      'factory': factory,
      'workerId': workerId,
      'company': company,
    };
    events.add(event);
    currentSite = type == 'IN' ? factory : null;
    _saveEvents();
    notifyListeners();
    _upload(event); // send to online database (queued if phone is offline)
  }

  /// Hours worked today = sum of IN->OUT pairs (an open IN counts until now).
  Duration workedToday() {
    final now = DateTime.now();
    Duration total = Duration.zero;
    DateTime? start;
    for (final e in events) {
      final t = DateTime.parse(e['time'] as String);
      if (t.year != now.year || t.month != now.month || t.day != now.day) {
        continue;
      }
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
}

final store = Store();

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const AttendanceApp());
}

class AttendanceApp extends StatelessWidget {
  const AttendanceApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'AutoPunch',
      theme: ThemeData(colorSchemeSeed: Colors.indigo, useMaterial3: true),
      home: const HomePage(),
    );
  }
}

// ------------------------------------------------------------------
// Home
// ------------------------------------------------------------------
class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  bool ready = false;
  Timer? ticker;

  @override
  void initState() {
    super.initState();
    store.init().then((_) {
      if (mounted) setState(() => ready = true);
    });
    ticker = Timer.periodic(
        const Duration(seconds: 30), (_) => mounted ? setState(() {}) : null);
  }

  @override
  void dispose() {
    ticker?.cancel();
    super.dispose();
  }

  Future<void> _manual(String type) async {
    if (store.sites.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Add a factory first (Menu > Factories).')));
      return;
    }
    if (type == 'OUT') {
      store.addEvent('OUT', store.currentSite ?? store.sites.first.name, 'manual');
      return;
    }
    if (store.sites.length == 1) {
      store.addEvent('IN', store.sites.first.name, 'manual');
      return;
    }
    final chosen = await showDialog<FactorySite>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('Check-in at which factory?'),
        children: store.sites
            .map((s) => SimpleDialogOption(
                  onPressed: () => Navigator.pop(ctx, s),
                  child: Text(s.name),
                ))
            .toList(),
      ),
    );
    if (chosen != null) store.addEvent('IN', chosen.name, 'manual');
  }

  String _fmtDur(Duration d) =>
      '${d.inHours}h ${(d.inMinutes % 60).toString().padLeft(2, '0')}m';

  @override
  Widget build(BuildContext context) {
    if (!ready) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        final isIn = store.currentSite != null;
        final df = DateFormat('dd MMM yyyy, hh:mm a');
        final events = store.events.reversed.toList();

        return Scaffold(
          appBar: AppBar(title: const Text('AutoPunch')),
          drawer: Drawer(
            child: SafeArea(
              child: ListView(
                children: [
                  DrawerHeader(
                    child: Align(
                      alignment: Alignment.bottomLeft,
                      child: Text(
                        store.workerName.isEmpty
                            ? 'Worker'
                            : '${store.workerName}\nID: ${store.workerId}',
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                    ),
                  ),
                  ListTile(
                    leading: const Icon(Icons.home),
                    title: const Text('Home'),
                    onTap: () => Navigator.pop(context),
                  ),
                  ListTile(
                    leading: const Icon(Icons.factory),
                    title: const Text('Factories and radius'),
                    onTap: () {
                      Navigator.pop(context);
                      Navigator.push(context,
                          MaterialPageRoute(builder: (_) => const FactoriesPage()));
                    },
                  ),
                  ListTile(
                    leading: const Icon(Icons.payments),
                    title: const Text('Salary and OT'),
                    onTap: () {
                      Navigator.pop(context);
                      Navigator.push(context,
                          MaterialPageRoute(builder: (_) => const PayrollPage()));
                    },
                  ),
                  ListTile(
                    leading: const Icon(Icons.person),
                    title: const Text('My details'),
                    onTap: () {
                      Navigator.pop(context);
                      Navigator.push(context,
                          MaterialPageRoute(builder: (_) => const ProfilePage()));
                    },
                  ),
                ],
              ),
            ),
          ),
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
                    if (isIn) Text('at ${store.currentSite}'),
                    const SizedBox(height: 8),
                    Text('Worked today: ${_fmtDur(store.workedToday())}'),
                    if (store.lastDistance != null)
                      Text(
                          'Distance: ${store.lastDistance!.toStringAsFixed(0)} m'),
                    const SizedBox(height: 8),
                    Text(store.status,
                        style: Theme.of(context).textTheme.bodySmall),
                    if (store.syncStatus.isNotEmpty)
                      Text(store.syncStatus,
                          style: Theme.of(context).textTheme.bodySmall),
                  ]),
                ),
              ),
              const SizedBox(height: 12),
              Row(children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: isIn ? null : () => _manual('IN'),
                    child: const Text('Manual Check-in'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton(
                    onPressed: isIn ? () => _manual('OUT') : null,
                    child: const Text('Manual Check-out'),
                  ),
                ),
              ]),
              const SizedBox(height: 16),
              Text('History (cannot be edited)',
                  style: Theme.of(context).textTheme.titleMedium),
              const Divider(),
              if (events.isEmpty) const Text('No entries yet.'),
              ...events.map((e) {
                final t = DateTime.parse(e['time'] as String);
                final isInEvt = e['type'] == 'IN';
                return ListTile(
                  dense: true,
                  leading: Icon(isInEvt ? Icons.login : Icons.logout,
                      color: isInEvt ? Colors.green : Colors.red),
                  title: Text(
                      '${isInEvt ? "Check-in" : "Check-out"}  •  ${df.format(t)}'),
                  subtitle: Text(
                      '${e['factory'] ?? ''}  •  Source: ${e['source']}'),
                );
              }),
            ],
          ),
        );
      },
    );
  }
}

// ------------------------------------------------------------------
// Factories page
// ------------------------------------------------------------------
class FactoriesPage extends StatelessWidget {
  const FactoriesPage({super.key});

  Future<void> _editCompany(BuildContext context, FactorySite s) async {
    final c = TextEditingController(text: s.company);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Company code for ${s.name}'),
        content: TextField(
          controller: c,
          decoration: const InputDecoration(labelText: 'Company code'),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Save')),
        ],
      ),
    );
    if (ok == true) await store.setCompany(s, c.text);
  }

  Future<void> _addFactory(BuildContext context) async {
    final nameC = TextEditingController();
    final companyC = TextEditingController();
    int radius = 100;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: const Text('Add factory at my current location'),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            TextField(
              controller: nameC,
              decoration: const InputDecoration(labelText: 'Factory name'),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: companyC,
              decoration: const InputDecoration(
                  labelText: 'Company code (for this factory)'),
            ),
            const SizedBox(height: 12),
            DropdownButtonFormField<int>(
              value: radius,
              decoration: const InputDecoration(labelText: 'Radius'),
              items: kRadiusOptions
                  .map((r) => DropdownMenuItem(value: r, child: Text('$r m')))
                  .toList(),
              onChanged: (v) => setS(() => radius = v ?? 100),
            ),
          ]),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Cancel')),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('Save here')),
          ],
        ),
      ),
    );
    if (ok == true && nameC.text.trim().isNotEmpty) {
      await store.addSiteHere(
          nameC.text.trim(), radius, companyC.text.trim().toLowerCase());
    }
  }

  Future<void> _confirmDelete(BuildContext context, FactorySite s) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Delete "${s.name}"?'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('No')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Delete')),
        ],
      ),
    );
    if (ok == true) await store.deleteSite(s);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) => Scaffold(
        appBar: AppBar(title: const Text('Factories and radius')),
        floatingActionButton: FloatingActionButton.extended(
          onPressed: () => _addFactory(context),
          icon: const Icon(Icons.add_location_alt),
          label: const Text('Add factory here'),
        ),
        body: store.sites.isEmpty
            ? const Center(
                child: Padding(
                  padding: EdgeInsets.all(24),
                  child: Text(
                      'No factories yet.\nStand at the factory and tap "Add factory here".',
                      textAlign: TextAlign.center),
                ),
              )
            : ListView(
                padding: const EdgeInsets.only(bottom: 90),
                children: store.sites
                    .map((s) => Card(
                          margin: const EdgeInsets.all(12),
                          child: Padding(
                            padding: const EdgeInsets.all(12),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(s.name,
                                    style:
                                        Theme.of(context).textTheme.titleMedium),
                                Row(children: [
                                  Expanded(
                                    child: Text(
                                        'Company: ${s.company.isEmpty ? "(default from My details)" : s.company}'),
                                  ),
                                  IconButton(
                                    onPressed: () => _editCompany(context, s),
                                    icon: const Icon(Icons.edit),
                                  ),
                                ]),
                                const SizedBox(height: 8),
                                DropdownButtonFormField<int>(
                                  value: kRadiusOptions.contains(s.radius)
                                      ? s.radius
                                      : 100,
                                  decoration:
                                      const InputDecoration(labelText: 'Radius'),
                                  items: kRadiusOptions
                                      .map((r) => DropdownMenuItem(
                                          value: r, child: Text('$r m')))
                                      .toList(),
                                  onChanged: (v) {
                                    if (v != null) store.setRadius(s, v);
                                  },
                                ),
                                const SizedBox(height: 8),
                                Row(children: [
                                  Expanded(
                                    child: OutlinedButton.icon(
                                      onPressed: () => store.resetSiteHere(s),
                                      icon: const Icon(Icons.my_location),
                                      label: const Text('Re-set to here'),
                                    ),
                                  ),
                                  IconButton(
                                    onPressed: () => _confirmDelete(context, s),
                                    icon: const Icon(Icons.delete,
                                        color: Colors.red),
                                  ),
                                ]),
                              ],
                            ),
                          ),
                        ))
                    .toList(),
              ),
      ),
    );
  }
}

// ------------------------------------------------------------------
// Profile page
// ------------------------------------------------------------------
class ProfilePage extends StatefulWidget {
  const ProfilePage({super.key});

  @override
  State<ProfilePage> createState() => _ProfilePageState();
}

class _ProfilePageState extends State<ProfilePage> {
  late final TextEditingController idC =
      TextEditingController(text: store.workerId);
  late final TextEditingController nameC =
      TextEditingController(text: store.workerName);
  late final TextEditingController companyC =
      TextEditingController(text: store.companyCode);

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('My details')),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(children: [
          TextField(
            controller: nameC,
            decoration: const InputDecoration(labelText: 'My name'),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: idC,
            decoration: const InputDecoration(labelText: 'Worker ID'),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: companyC,
            decoration: const InputDecoration(
                labelText: 'Default company code (used if a factory has none)'),
          ),
          const SizedBox(height: 20),
          FilledButton(
            onPressed: () async {
              await store.saveProfile(idC.text.trim(), nameC.text.trim(),
                  companyC.text.trim().toLowerCase());
              if (context.mounted) Navigator.pop(context);
            },
            child: const Text('Save'),
          ),
        ]),
      ),
    );
  }
}


// ------------------------------------------------------------------
// Salary & overtime page (employee-specific settings on this device)
// ------------------------------------------------------------------
class PayrollPage extends StatefulWidget {
  const PayrollPage({super.key});
  @override
  State<PayrollPage> createState() => _PayrollPageState();
}

class _PayrollPageState extends State<PayrollPage> {
  late final salaryC = TextEditingController(text: store.monthlySalary.toStringAsFixed(0));
  late final daysC = TextEditingController(text: store.payrollDays.toString());
  late final dutyC = TextEditingController(text: store.normalDutyHours.toString());
  late final multiplierC = TextEditingController(text: store.overtimeMultiplier.toString());
  late final fixedOtC = TextEditingController(text: store.fixedOvertimeRate?.toString() ?? '');
  DateTime month = DateTime.now();

  @override
  void dispose() {
    salaryC.dispose(); daysC.dispose(); dutyC.dispose(); multiplierC.dispose(); fixedOtC.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        final sessions = store.payrollSessions(month);
        final presentDays = <String>{};
        double totalHours = 0;
        double totalOt = 0;
        for (final session in sessions) {
          final start = session['start'] as DateTime;
          presentDays.add(DateFormat('yyyy-MM-dd').format(start));
          final hours = session['hours'] as double;
          totalHours += hours;
          totalOt += (hours - store.normalDutyHours).clamp(0.0, double.infinity).toDouble();
        }
        final dailyRate = store.payrollDays > 0 ? store.monthlySalary / store.payrollDays : 0.0;
        final hourlyRate = store.normalDutyHours > 0 ? dailyRate / store.normalDutyHours : 0.0;
        final otRate = store.fixedOvertimeRate ?? hourlyRate * store.overtimeMultiplier;
        final earned = dailyRate * presentDays.length + totalOt * otRate;
        final money = NumberFormat.currency(locale: 'en_IN', symbol: '₹', decimalDigits: 2);
        return Scaffold(
          appBar: AppBar(title: const Text('Salary & OT Calculator')),
          body: ListView(padding: const EdgeInsets.all(16), children: [
            Card(child: Padding(padding: const EdgeInsets.all(16), child: Column(
              crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('Employee: ${store.workerName.isEmpty ? 'Worker' : store.workerName}  •  ID: ${store.workerId.isEmpty ? 'Not set' : store.workerId}', style: Theme.of(context).textTheme.titleSmall),
                const SizedBox(height: 12),
                TextField(controller: salaryC, keyboardType: const TextInputType.numberWithOptions(decimal: true), decoration: const InputDecoration(labelText: 'Monthly salary (₹)')),
                TextField(controller: daysC, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'Paid working days per month (e.g. 26)')),
                TextField(controller: dutyC, keyboardType: const TextInputType.numberWithOptions(decimal: true), decoration: const InputDecoration(labelText: 'Normal duty hours per shift (e.g. 8 or 8.5)')),
                TextField(controller: multiplierC, keyboardType: const TextInputType.numberWithOptions(decimal: true), decoration: const InputDecoration(labelText: 'OT multiplier (e.g. 1.5 or 2.0)')),
                TextField(controller: fixedOtC, keyboardType: const TextInputType.numberWithOptions(decimal: true), decoration: const InputDecoration(labelText: 'Fixed OT rate ₹/hour (optional; leave blank to calculate)')),
                const SizedBox(height: 12),
                FilledButton.icon(onPressed: () async {
                  final salary = double.tryParse(salaryC.text.trim());
                  final days = int.tryParse(daysC.text.trim());
                  final duty = double.tryParse(dutyC.text.trim());
                  final mult = double.tryParse(multiplierC.text.trim());
                  final fixed = fixedOtC.text.trim().isEmpty ? null : double.tryParse(fixedOtC.text.trim());
                  if (salary == null || salary < 0 || days == null || days < 1 || duty == null || duty <= 0 || mult == null || mult < 0 || (fixedOtC.text.trim().isNotEmpty && (fixed == null || fixed < 0))) {
                    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Please enter valid salary, days, duty hours and OT rate.')));
                    return;
                  }
                  await store.savePayrollSettings(salary: salary, days: days, dutyHours: duty, otMultiplier: mult, fixedOtRate: fixed);
                  if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Payroll settings saved.')));
                }, icon: const Icon(Icons.save), label: const Text('Save payroll settings')),
              ]))),
            const SizedBox(height: 12),
            Card(child: Padding(padding: const EdgeInsets.all(16), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Expanded(child: Text(DateFormat('MMMM yyyy').format(month), style: Theme.of(context).textTheme.titleLarge)),
                IconButton(onPressed: () => setState(() => month = DateTime(month.year, month.month - 1)), icon: const Icon(Icons.chevron_left)),
                IconButton(onPressed: () => setState(() => month = DateTime(month.year, month.month + 1)), icon: const Icon(Icons.chevron_right)),
              ]),
              const Divider(),
              _payRow('Present days', '${presentDays.length}'),
              _payRow('Total recorded hours', '${totalHours.toStringAsFixed(2)} hrs'),
              _payRow('Total overtime', '${totalOt.toStringAsFixed(2)} hrs'),
              _payRow('Daily salary', money.format(dailyRate)),
              _payRow('Hourly basic rate', money.format(hourlyRate)),
              _payRow('OT rate', money.format(otRate)),
              const Divider(),
              _payRow('Attendance salary', money.format(dailyRate * presentDays.length)),
              _payRow('OT amount', money.format(totalOt * otRate)),
              const Divider(),
              _payRow('Estimated earned salary', money.format(earned), bold: true),
              const SizedBox(height: 8),
              Text('Calculated from saved IN/OUT records on this device. Incomplete shifts and missing punches can change the result. Confirm company payroll rules before using this as the payable amount.', style: Theme.of(context).textTheme.bodySmall),
            ]))),
            const SizedBox(height: 8),
            Text('Shift records', style: Theme.of(context).textTheme.titleMedium),
            ...sessions.map((s) => ListTile(dense: true, title: Text(DateFormat('dd MMM, hh:mm a').format(s['start'] as DateTime)), subtitle: Text('Duration: ${(s['hours'] as double).toStringAsFixed(2)} hrs  •  OT: ${((s['hours'] as double) - store.normalDutyHours).clamp(0.0, double.infinity).toStringAsFixed(2)} hrs'))),
            if (sessions.isEmpty) const Text('No completed attendance sessions for this month.'),
          ]),
        );
      },
    );
  }

  Widget _payRow(String label, String value, {bool bold = false}) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 5),
    child: Row(children: [Expanded(child: Text(label, style: bold ? const TextStyle(fontWeight: FontWeight.bold) : null)), Text(value, style: bold ? const TextStyle(fontWeight: FontWeight.bold, fontSize: 18) : null)]),
  );
}
