#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"
VERIFY="$REPO_ROOT/scripts/verify-upstream.sh"

export RESIGN_SKIP_APPLESCRIPT=1

RAW_TMP="$(mktemp -d)"
TMP_DIR="$(cd "$RAW_TMP" && pwd -P)"
TEST_MOUNTS=()

cleanup() {
    local rc=$?
    if [[ ${#TEST_MOUNTS[@]} -gt 0 ]]; then
        local mp
        for mp in "${TEST_MOUNTS[@]}"; do
            if [[ -n "$mp" ]]; then
                hdiutil detach "$mp" -quiet 2>/dev/null \
                    || hdiutil detach "$mp" -force -quiet 2>/dev/null \
                    || true
            fi
        done
    fi
    if hdiutil info | grep -Fq "$TMP_DIR"; then
        /usr/bin/python3 - "$TMP_DIR" <<'PY' || true
import plistlib, subprocess, sys
tmp_dir = sys.argv[1]
raw = subprocess.check_output(["hdiutil", "info", "-plist"])
info = plistlib.loads(raw)
for img in info.get("images", []):
    if tmp_dir in img.get("image-path", ""):
        for ent in img.get("system-entities", []):
            mp = ent.get("mount-point")
            if mp:
                subprocess.run(["hdiutil", "detach", mp, "-force"], check=False)
PY
    fi
    rm -rf "$TMP_DIR"
    exit "$rc"
}
trap cleanup EXIT

PASS_COUNT=0
fail() {
    echo "FAIL: $*" >&2
    exit 1
}

pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    echo "PASS: $*"
}

assert_no_leaked_mounts() {
    local context="$1"
    if hdiutil info | grep -Fq "$TMP_DIR"; then
        fail "$context leaked an hdiutil mount under $TMP_DIR"
    fi
}

# Build synthetic universal (arm64 + x86_64) mock Echolite.app with:
# - Contents/MacOS/Echolite (Mach-O 0755)
# - Contents/PlugIns/platforms/libqcocoa.dylib (Mach-O 0644 — non-executable mode)
# - Contents/Frameworks/QtCore.framework/Versions/A/QtCore + standard symlinks
# - Contents/Frameworks/QtWebEngineCore.framework/Versions/A/Helpers/QtWebEngineProcess.app/Contents/MacOS/QtWebEngineProcess
SRC_DIR="$TMP_DIR/src"
mkdir -p "$SRC_DIR"

cat > "$SRC_DIR/qtcore.c" <<'EOF'
int qtcore_version(void) {
    return 608;
}
EOF

cat > "$SRC_DIR/qtwebenginecore.c" <<'EOF'
extern int qtcore_version(void);
int qtwebengine_ready(void) {
    return qtcore_version() + 1;
}
EOF

cat > "$SRC_DIR/qcocoa.c" <<'EOF'
int qcocoa_plugin_entry(void) {
    return 1;
}
EOF

cat > "$SRC_DIR/webprocess.c" <<'EOF'
int main(void) {
    return 0;
}
EOF

cat > "$SRC_DIR/echolite.c" <<'EOF'
extern int qtcore_version(void);
extern int qtwebengine_ready(void);
int main(void) {
    return (qtwebengine_ready() - qtcore_version()) == 1 ? 0 : 1;
}
EOF

MOCK_APP="$TMP_DIR/stage-in/Echolite.app"
mkdir -p \
    "$MOCK_APP/Contents/MacOS" \
    "$MOCK_APP/Contents/Resources/qml" \
    "$MOCK_APP/Contents/PlugIns/platforms" \
    "$MOCK_APP/Contents/Frameworks/QtCore.framework/Versions/A/Resources" \
    "$MOCK_APP/Contents/Frameworks/QtWebEngineCore.framework/Versions/A/Resources" \
    "$MOCK_APP/Contents/Frameworks/QtWebEngineCore.framework/Versions/A/Helpers/QtWebEngineProcess.app/Contents/MacOS"

# 1) QtCore.framework
clang -arch arm64 -arch x86_64 -dynamiclib \
    -install_name "@rpath/QtCore.framework/Versions/A/QtCore" \
    "$SRC_DIR/qtcore.c" \
    -o "$MOCK_APP/Contents/Frameworks/QtCore.framework/Versions/A/QtCore"

cat > "$MOCK_APP/Contents/Frameworks/QtCore.framework/Versions/A/Resources/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>QtCore</string>
    <key>CFBundleIdentifier</key>
    <string>org.qt-project.QtCore</string>
    <key>CFBundleName</key>
    <string>QtCore</string>
    <key>CFBundlePackageType</key>
    <string>FMWK</string>
    <key>CFBundleVersion</key>
    <string>6.8</string>
</dict>
</plist>
EOF

ln -s A "$MOCK_APP/Contents/Frameworks/QtCore.framework/Versions/Current"
ln -s Versions/Current/QtCore "$MOCK_APP/Contents/Frameworks/QtCore.framework/QtCore"
ln -s Versions/Current/Resources "$MOCK_APP/Contents/Frameworks/QtCore.framework/Resources"

# 2) QtWebEngineProcess.app nested inside QtWebEngineCore.framework
clang -arch arm64 -arch x86_64 \
    "$SRC_DIR/webprocess.c" \
    -o "$MOCK_APP/Contents/Frameworks/QtWebEngineCore.framework/Versions/A/Helpers/QtWebEngineProcess.app/Contents/MacOS/QtWebEngineProcess"
chmod 0755 "$MOCK_APP/Contents/Frameworks/QtWebEngineCore.framework/Versions/A/Helpers/QtWebEngineProcess.app/Contents/MacOS/QtWebEngineProcess"

cat > "$MOCK_APP/Contents/Frameworks/QtWebEngineCore.framework/Versions/A/Helpers/QtWebEngineProcess.app/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>QtWebEngineProcess</string>
    <key>CFBundleIdentifier</key>
    <string>org.qt-project.Qt.QtWebEngineProcess</string>
    <key>CFBundleName</key>
    <string>QtWebEngineProcess</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleVersion</key>
    <string>6.8</string>
</dict>
</plist>
EOF

# 3) QtWebEngineCore.framework
clang -arch arm64 -arch x86_64 -dynamiclib \
    -F"$MOCK_APP/Contents/Frameworks" \
    -framework QtCore \
    -Wl,-rpath,@loader_path/../../../.. \
    -install_name "@rpath/QtWebEngineCore.framework/Versions/A/QtWebEngineCore" \
    "$SRC_DIR/qtwebenginecore.c" \
    -o "$MOCK_APP/Contents/Frameworks/QtWebEngineCore.framework/Versions/A/QtWebEngineCore"

cat > "$MOCK_APP/Contents/Frameworks/QtWebEngineCore.framework/Versions/A/Resources/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>QtWebEngineCore</string>
    <key>CFBundleIdentifier</key>
    <string>org.qt-project.Qt.QtWebEngineCore</string>
    <key>CFBundleName</key>
    <string>QtWebEngineCore</string>
    <key>CFBundlePackageType</key>
    <string>FMWK</string>
    <key>CFBundleVersion</key>
    <string>6.8</string>
</dict>
</plist>
EOF

ln -s A "$MOCK_APP/Contents/Frameworks/QtWebEngineCore.framework/Versions/Current"
ln -s Versions/Current/QtWebEngineCore "$MOCK_APP/Contents/Frameworks/QtWebEngineCore.framework/QtWebEngineCore"
ln -s Versions/Current/Resources "$MOCK_APP/Contents/Frameworks/QtWebEngineCore.framework/Resources"
ln -s Versions/Current/Helpers "$MOCK_APP/Contents/Frameworks/QtWebEngineCore.framework/Helpers"

# 4) libqcocoa.dylib with non-executable mode 0644 (and stripped linker signature so unsigned Mach-O is also tested)
clang -arch arm64 -arch x86_64 -dynamiclib \
    -install_name "@rpath/libqcocoa.dylib" \
    "$SRC_DIR/qcocoa.c" \
    -o "$MOCK_APP/Contents/PlugIns/platforms/libqcocoa.dylib"
codesign --remove-signature "$MOCK_APP/Contents/PlugIns/platforms/libqcocoa.dylib"
chmod 0644 "$MOCK_APP/Contents/PlugIns/platforms/libqcocoa.dylib"

# 5) Main Echolite executable (0755) + Info.plist + valid Icon.icns + QML resource
clang -arch arm64 -arch x86_64 \
    -F"$MOCK_APP/Contents/Frameworks" \
    -framework QtCore \
    -framework QtWebEngineCore \
    -Wl,-rpath,@executable_path/../Frameworks \
    "$SRC_DIR/echolite.c" \
    -o "$MOCK_APP/Contents/MacOS/Echolite"
chmod 0755 "$MOCK_APP/Contents/MacOS/Echolite"

cat > "$MOCK_APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>Echolite</string>
    <key>CFBundleIconFile</key>
    <string>Icon.icns</string>
    <key>CFBundleIdentifier</key>
    <string>org.echolite.Echolite</string>
    <key>CFBundleName</key>
    <string>Echolite</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>2.1.1</string>
    <key>CFBundleVersion</key>
    <string>2.1.1</string>
</dict>
</plist>
EOF

/usr/bin/python3 - "$MOCK_APP/Contents/Resources/Icon.icns" <<'PY'
import struct, sys, zlib

def chunk(tag: bytes, data: bytes) -> bytes:
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

raw_rows = b"".join(b"\x00" + (b"\x2d\x6a\x4f\xff" * 16) for _ in range(16))
png = (
    b"\x89PNG\r\n\x1a\n"
    + chunk(b"IHDR", struct.pack(">IIBBBBB", 16, 16, 8, 6, 0, 0, 0))
    + chunk(b"IDAT", zlib.compress(raw_rows, 9))
    + chunk(b"IEND", b"")
)
icp4 = b"icp4" + struct.pack(">I", 8 + len(png)) + png
icns = b"icns" + struct.pack(">I", 8 + len(icp4)) + icp4
with open(sys.argv[1], "wb") as fp:
    fp.write(icns)
PY

printf 'import QtQuick\nItem {}\n' > "$MOCK_APP/Contents/Resources/qml/Main.qml"

ln -s /Applications "$TMP_DIR/stage-in/Applications"

IN_DMG="$TMP_DIR/in.dmg"
OUT_DMG="$TMP_DIR/out.dmg"
hdiutil create -volname "Echolite" -srcfolder "$TMP_DIR/stage-in" -ov -format UDZO "$IN_DMG" >/dev/null

# Pre-create stale out.dmg to ensure resign-dmg.sh cleanly overwrites an existing output path
printf 'stale-dmg-placeholder\n' > "$OUT_DMG"

# Run scripts/resign-dmg.sh
set +e
RESIGN_OUT="$(
    cd "$REPO_ROOT" && bash scripts/resign-dmg.sh \
        --input-dmg "$IN_DMG" \
        --output-dmg "$OUT_DMG" \
        --identity "-" \
        --entitlements-dir entitlements 2>&1
)"
RESIGN_RC=$?
set -e
if [[ $RESIGN_RC -ne 0 ]]; then
    fail "scripts/resign-dmg.sh exited $RESIGN_RC: $RESIGN_OUT"
fi

if [[ ! -x "$REPO_ROOT/scripts/resign-dmg.sh" ]]; then
    fail "scripts/resign-dmg.sh must be executable (+x)"
fi
if [[ ! -f "$OUT_DMG" ]]; then
    fail "expected output DMG to exist at $OUT_DMG"
fi
assert_no_leaked_mounts "resign-dmg.sh execution"

if ! codesign --verify --verbose=2 "$OUT_DMG" >/dev/null 2>&1; then
    fail "expected $OUT_DMG disk image itself to be signed"
fi

# Mount out.dmg read-only to inspect the re-signed Echolite.app
MOUNT_ROOT="$TMP_DIR/mounts"
mkdir -p "$MOUNT_ROOT"
PLIST_OUT="$(hdiutil attach -nobrowse -readonly -mountrandom "$MOUNT_ROOT" -plist "$OUT_DMG")"
MOUNT_POINT="$(/usr/bin/python3 -c '
import plistlib, sys
doc = plistlib.loads(sys.stdin.buffer.read())
for ent in doc.get("system-entities", []):
    mp = ent.get("mount-point")
    if mp:
        print(mp)
        break
' <<< "$PLIST_OUT")"

if [[ -z "$MOUNT_POINT" || ! -d "$MOUNT_POINT/Echolite.app" ]]; then
    fail "mounted out.dmg does not contain Echolite.app"
fi
TEST_MOUNTS+=("$MOUNT_POINT")
if [[ ! -L "$MOUNT_POINT/Applications" ]]; then
    fail "mounted out.dmg does not contain Applications drop symlink"
fi
SIGNED_APP="$MOUNT_POINT/Echolite.app"

# Assertion 1: Mounted Echolite.app passes codesign --verify --deep --strict --verbose=2
set +e
VERIFY_SIG_OUT="$(codesign --verify --deep --strict --verbose=2 "$SIGNED_APP" 2>&1)"
VERIFY_SIG_RC=$?
set -e
if [[ $VERIFY_SIG_RC -ne 0 ]]; then
    fail "Assertion 1: codesign --verify --deep --strict --verbose=2 failed ($VERIFY_SIG_RC): $VERIFY_SIG_OUT"
fi
pass "Assertion 1: mounted Echolite.app passes codesign --verify --deep --strict --verbose=2"

# Assertion 2: libqcocoa.dylib (0644) is signed with hardened runtime flag 0x10000 (runtime)
QCOCOA="$SIGNED_APP/Contents/PlugIns/platforms/libqcocoa.dylib"
QCOCOA_MODE="$(stat -f '%Lp' "$QCOCOA")"
if [[ "$QCOCOA_MODE" != "644" ]]; then
    fail "Assertion 2: expected libqcocoa.dylib mode 644, got $QCOCOA_MODE"
fi
QCOCOA_SIG="$(codesign -dvvv "$QCOCOA" 2>&1)"
/usr/bin/python3 - "$QCOCOA_SIG" <<'PY' || fail "Assertion 2: expected libqcocoa.dylib to have hardened runtime flag 0x10000(runtime), got: $QCOCOA_SIG"
import re, sys
sig = sys.argv[1]
m = re.search(r"flags=0x([0-9a-fA-F]+)\(([^)]*)\)", sig)
if not m:
    raise SystemExit(1)
flags_val = int(m.group(1), 16)
flag_names = [t.strip() for t in m.group(2).split(",")]
if (flags_val & 0x10000) != 0x10000 or "runtime" not in flag_names or (flags_val & 0x20000) != 0:
    raise SystemExit(1)
PY
pass "Assertion 2: libqcocoa.dylib (mode 0644) signed with hardened runtime flag 0x10000 (runtime)"

# Assertion 3: Entitlements embedded on QtWebEngineProcess.app and Echolite.app
WEBPROC_APP="$SIGNED_APP/Contents/Frameworks/QtWebEngineCore.framework/Versions/A/Helpers/QtWebEngineProcess.app"
WEBPROC_ENT_XML="$(codesign -d --entitlements - --xml "$WEBPROC_APP" 2>/dev/null)"
APP_ENT_XML="$(codesign -d --entitlements - --xml "$SIGNED_APP" 2>/dev/null)"

/usr/bin/python3 - "$WEBPROC_ENT_XML" "$APP_ENT_XML" <<'PY'
import plistlib, sys

webproc_xml, app_xml = sys.argv[1], sys.argv[2]
if not webproc_xml.strip():
    raise SystemExit("QtWebEngineProcess.app has no embedded entitlements")
if not app_xml.strip():
    raise SystemExit("Echolite.app has no embedded entitlements")

webproc_ent = plistlib.loads(webproc_xml.encode("utf-8"))
app_ent = plistlib.loads(app_xml.encode("utf-8"))

expected_app = {
    "com.apple.security.cs.allow-jit": True,
    "com.apple.security.cs.allow-unsigned-executable-memory": True,
    "com.apple.security.cs.disable-library-validation": True,
}
expected_webproc = {
    **expected_app,
    "com.apple.security.cs.disable-executable-page-protection": True,
}

if webproc_ent != expected_webproc:
    raise SystemExit(f"QtWebEngineProcess.app entitlements mismatch: {webproc_ent!r} != {expected_webproc!r}")
if app_ent != expected_app:
    raise SystemExit(f"Echolite.app entitlements mismatch: {app_ent!r} != {expected_app!r}")
PY
pass "Assertion 3: QtWebEngineProcess.app embeds disable-executable-page-protection and Echolite.app embeds the 3 runtime entitlements"

# Unmount our test inspection mount before running verify-upstream.sh on in.dmg vs out.dmg
hdiutil detach "$MOUNT_POINT" -quiet
TEST_MOUNTS=()

# Assertion 4: Passes scripts/verify-upstream.sh in.dmg out.dmg with exit 0
set +e
VERIFY_UP_OUT="$("$VERIFY" "$IN_DMG" "$OUT_DMG" 2>&1)"
VERIFY_UP_RC=$?
set -e
assert_no_leaked_mounts "Assertion 4 (verify-upstream.sh)"
if [[ $VERIFY_UP_RC -ne 0 ]]; then
    fail "Assertion 4: expected scripts/verify-upstream.sh to exit 0, got $VERIFY_UP_RC: $VERIFY_UP_OUT"
fi
if [[ "$VERIFY_UP_OUT" != *"OK: verified"* ]]; then
    fail "Assertion 4: unexpected verify-upstream.sh output: $VERIFY_UP_OUT"
fi
pass "Assertion 4: scripts/verify-upstream.sh in.dmg out.dmg exited 0 ($VERIFY_UP_OUT)"

echo "All $PASS_COUNT test assertions passed."
