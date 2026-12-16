path = "android/app/src/main/AndroidManifest.xml"
text = open(path, encoding="utf-8").read()

perms = [
    "android.permission.INTERNET",
    "android.permission.ACCESS_NETWORK_STATE",
    "android.permission.ACCESS_FINE_LOCATION",
    "android.permission.ACCESS_COARSE_LOCATION",
    "android.permission.ACCESS_BACKGROUND_LOCATION",
    "android.permission.FOREGROUND_SERVICE",
    "android.permission.FOREGROUND_SERVICE_LOCATION",
    "android.permission.POST_NOTIFICATIONS",
]

block = "".join(
    '    <uses-permission android:name="%s"/>\n' % p
    for p in perms
    if p not in text
)

text = text.replace("<application", block + "    <application", 1)
open(path, "w", encoding="utf-8").write(text)
print("Permissions added")
