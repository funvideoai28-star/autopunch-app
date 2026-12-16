import glob
import json
import os

PACKAGE = "com.example.attendance_app"
CONFIG = "google-services.json"
OUT = "lib/firebase_options.dart"

if os.path.exists(CONFIG):
    d = json.load(open(CONFIG, encoding="utf-8"))
    info = d["project_info"]
    clients = d["client"]
    client = clients[0]
    for c in clients:
        if c["client_info"]["android_client_info"]["package_name"] == PACKAGE:
            client = c
            break
    api_key = client["api_key"][0]["current_key"]
    app_id = client["client_info"]["mobilesdk_app_id"]
    code = (
        "import 'package:firebase_core/firebase_core.dart';\n\n"
        "const FirebaseOptions? firebaseOptions = FirebaseOptions(\n"
        "  apiKey: '%s',\n"
        "  appId: '%s',\n"
        "  messagingSenderId: '%s',\n"
        "  projectId: '%s',\n"
        "  storageBucket: '%s',\n"
        ");\n"
        % (
            api_key,
            app_id,
            info["project_number"],
            info["project_id"],
            info.get("storage_bucket", ""),
        )
    )
    print("Firebase options created from google-services.json")
else:
    code = (
        "import 'package:firebase_core/firebase_core.dart';\n\n"
        "const FirebaseOptions? firebaseOptions = null;\n"
    )
    print("google-services.json not found: building without online sync")

os.makedirs("lib", exist_ok=True)
open(OUT, "w", encoding="utf-8").write(code)

# Firebase needs Android minSdk 23 or higher
for path in glob.glob("android/app/build.gradle*"):
    text = open(path, encoding="utf-8").read()
    new = text.replace("minSdk = flutter.minSdkVersion", "minSdk = 23")
    new = new.replace("minSdkVersion flutter.minSdkVersion", "minSdkVersion 23")
    if new != text:
        open(path, "w", encoding="utf-8").write(new)
        print("minSdk set to 23 in", path)
