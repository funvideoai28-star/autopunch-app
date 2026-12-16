AUTOPUNCH - FIRST PAYROLL MODULE UPDATE

Included:
- Updated main.dart with Salary & OT Calculator screen.
- Existing geofence attendance, factory list, profile and Firebase event upload retained.
- Monthly salary, paid working days, normal shift hours (supports 8.5), OT multiplier, and optional fixed OT/hour can be configured.
- Monthly report totals attendance sessions and OT from local IN/OUT event records. Overnight sessions are paired across midnight and attributed to check-in date.

IMPORTANT LIMITATIONS OF THIS FIRST UPDATE:
1. Payroll settings are currently stored locally on this device for the current profile. They are not yet stored per employee in Firestore and are not an Admin-managed cloud configuration.
2. The app still uses anonymous Firebase sign-in. Phone OTP and Google sign-in have NOT yet been added.
3. Salary estimate currently uses present days * daily rate + OT. It does not yet calculate deductions, paid leave, weekly-off rules, night allowance, holiday rates, shift-specific rules, or approved payroll.
4. The calculation treats each IN-to-OUT session as a shift and applies one normal-duty threshold per session. If an employee has multiple split shifts in one day, rules may need adjustment.
5. Attendance history must be complete and accurate. This is an estimate, not a legally validated payroll calculation.
6. Existing Codemagic workflow references add_permissions.py and add_firebase.py, but those scripts were not included in the supplied files. The build will fail until these are supplied or the workflow is revised.
7. main.dart imports firebase_options.dart. Keep the project's generated Firebase options file in lib/ or generate it with FlutterFire for the same Firebase project.

FILES:
- main.dart: replace your project's lib/main.dart with this file.
- pubspec.yaml: unchanged from the supplied project.
- codemagic.yaml: unchanged from the supplied project; see missing-script note above.

Before release:
- Run flutter pub get
- Run dart format lib/main.dart
- Run flutter analyze
- Test geofence permissions/background behavior on real Android devices.
- Verify payroll rules with the employer before using calculated totals for payment.
