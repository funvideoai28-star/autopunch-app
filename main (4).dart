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
  DateTime? lastFix;
  double? lastAccuracy;
  Timer? poller;
  String status = 'Starting...';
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

    await _initFirebase();

    if (events.isNotEmpty && events.last['type'] == 'IN') {
      currentSite = (events.last['factory'] as String?) ?? 'Factory';
    }

    // ask for location permission at first launch, even with no factory yet
    await ensurePermission();
    await refreshPerm();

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

  LocationPermission perm = LocationPermission.denied;
  bool gpsOn = true;

  Future<void> refreshPerm() async {
    gpsOn = await Geolocator.isLocationServiceEnabled();
    perm = await Geolocator.checkPermission();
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
    perm = p;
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

    // Backup: also ask for the location every 30 seconds while app is open
    poller?.cancel();
    poller = Timer.periodic(
        const Duration(seconds: 30), (_) => checkNow(silent: true));
    checkNow();
  }

  /// Ask the phone for the current GPS location right now.
  Future<void> checkNow({bool silent = false}) async {
    if (sites.isEmpty) {
      status = 'Add a factory first: Menu > Factories.';
      notifyListeners();
      return;
    }
    if (silent) {
      final p = await Geolocator.checkPermission();
      if (p == LocationPermission.denied ||
          p == LocationPermission.deniedForever) {
        return;
      }
    } else if (!await ensurePermission()) {
      return;
    }
    if (!silent) {
      status = 'Getting GPS location...';
      notifyListeners();
    }
    try {
      final pos = await Geolocator.getCurrentPosition(
          locationSettings: const LocationSettings(
              accuracy: LocationAccuracy.high,
              timeLimit: Duration(seconds: 25)));
      status = 'Tracking location...';
      _onPosition(pos);
    } catch (e) {
      if (!silent || lastFix == null) {
        status = 'No GPS fix yet. Go outside or near a window. ($e)';
      }
      notifyListeners();
    }
  }

  void _onPosition(Position pos) {
    lastFix = DateTime.now();
    lastAccuracy = pos.accuracy;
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

class _HomePageState extends State<HomePage> with WidgetsBindingObserver {
  bool ready = false;
  Timer? ticker;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    store.init().then((_) {
      if (mounted) setState(() => ready = true);
    });
    ticker = Timer.periodic(
        const Duration(seconds: 30), (_) => mounted ? setState(() {}) : null);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      store.refreshPerm().then((_) {
        if (store.sites.isNotEmpty &&
            (store.perm == LocationPermission.always ||
                store.perm == LocationPermission.whileInUse)) {
          store.startTracking();
        }
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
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
              if (!store.gpsOn)
                Card(
                  color: Colors.orange.shade100,
                  child: ListTile(
                    leading: const Icon(Icons.location_off),
                    title: const Text('Phone location (GPS) is OFF'),
                    subtitle: const Text('Turn it on from the phone quick settings.'),
                    trailing: TextButton(
                        onPressed: () => Geolocator.openLocationSettings(),
                        child: const Text('Open')),
                  ),
                ),
              if (store.perm != LocationPermission.always)
                Card(
                  color: Colors.orange.shade100,
                  child: ListTile(
                    leading: const Icon(Icons.warning_amber),
                    title: Text(store.perm == LocationPermission.whileInUse
                        ? 'Set location to "Allow all the time"'
                        : 'Location permission needed'),
                    subtitle: const Text(
                        'Needed for automatic check-in when the app is closed.'),
                    trailing: TextButton(
                        onPressed: () async {
                          if (store.perm == LocationPermission.denied) {
                            await store.ensurePermission();
                            await store.refreshPerm();
                          } else {
                            await Geolocator.openAppSettings();
                          }
                        },
                        child: const Text('Fix')),
                  ),
                ),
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
                    Text(
                        store.lastFix == null
                            ? 'GPS: no fix yet'
                            : 'GPS: last update ${DateFormat('hh:mm:ss a').format(store.lastFix!)}'
                                ' (accuracy ${store.lastAccuracy?.toStringAsFixed(0) ?? "?"} m)',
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
              const SizedBox(height: 8),
              OutlinedButton.icon(
                onPressed: () => store.checkNow(),
                icon: const Icon(Icons.my_location),
                label: const Text('Check location now'),
              ),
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
