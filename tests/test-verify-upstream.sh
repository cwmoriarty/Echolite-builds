#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"
VERIFY="$REPO_ROOT/scripts/verify-upstream.sh"
ENTITLEMENTS="$REPO_ROOT/entitlements/Echolite.entitlements"

RAW_TMP="$(mktemp -d)"
TMP_DIR="$(cd "$RAW_TMP" && pwd -P)"

cleanup() {
    # Safety cleanup in case any mount from TMP_DIR was leaked by a failing test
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

# Build minimal synthetic universal (arm64 + x86_64) .app bundle with:
# - fat Mach-O main executable (Contents/MacOS/Echolite)
# - resource file (Contents/Resources/data.txt)
# - nested framework with version symlink (Contents/Frameworks/TestLib.framework/Versions/Current -> A)
SRC_DIR="$TMP_DIR/src"
mkdir -p "$SRC_DIR"

cat > "$SRC_DIR/main.c" <<'EOF'
extern int testlib_value(void);
int main(void) {
    return testlib_value() - 42;
}
EOF

cat > "$SRC_DIR/testlib.c" <<'EOF'
int testlib_value(void) {
    return 42;
}
EOF

UPSTREAM_APP="$TMP_DIR/upstream/Echolite.app"
mkdir -p \
    "$UPSTREAM_APP/Contents/MacOS" \
    "$UPSTREAM_APP/Contents/Resources" \
    "$UPSTREAM_APP/Contents/Frameworks/TestLib.framework/Versions/A/Resources"

clang -arch arm64 -arch x86_64 -dynamiclib \
    -install_name "@rpath/TestLib.framework/Versions/A/TestLib" \
    "$SRC_DIR/testlib.c" \
    -o "$UPSTREAM_APP/Contents/Frameworks/TestLib.framework/Versions/A/TestLib"

ln -s A "$UPSTREAM_APP/Contents/Frameworks/TestLib.framework/Versions/Current"
ln -s Versions/Current/TestLib "$UPSTREAM_APP/Contents/Frameworks/TestLib.framework/TestLib"
ln -s Versions/Current/Resources "$UPSTREAM_APP/Contents/Frameworks/TestLib.framework/Resources"

clang -arch arm64 -arch x86_64 \
    -F"$UPSTREAM_APP/Contents/Frameworks" \
    -framework TestLib \
    -Wl,-rpath,@executable_path/../Frameworks \
    "$SRC_DIR/main.c" \
    -o "$UPSTREAM_APP/Contents/MacOS/Echolite"

cat > "$UPSTREAM_APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>Echolite</string>
    <key>CFBundleIdentifier</key>
    <string>org.echolite.synthetic</string>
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

cat > "$UPSTREAM_APP/Contents/Frameworks/TestLib.framework/Versions/A/Resources/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>TestLib</string>
    <key>CFBundleIdentifier</key>
    <string>org.echolite.synthetic.testlib</string>
    <key>CFBundleName</key>
    <string>TestLib</string>
    <key>CFBundlePackageType</key>
    <string>FMWK</string>
    <key>CFBundleVersion</key>
    <string>1.0</string>
</dict>
</plist>
EOF

printf 'upstream resource payload\n' > "$UPSTREAM_APP/Contents/Resources/data.txt"

# Create re-signed copy using hardened runtime + Echolite entitlements
SIGNED_APP="$TMP_DIR/signed/Echolite.app"
mkdir -p "$(dirname "$SIGNED_APP")"
ditto "$UPSTREAM_APP" "$SIGNED_APP"
codesign --force --options runtime -s - \
    "$SIGNED_APP/Contents/Frameworks/TestLib.framework/Versions/A" >/dev/null 2>&1
codesign --force --options runtime --entitlements "$ENTITLEMENTS" -s - \
    "$SIGNED_APP" >/dev/null 2>&1

# 1. Upstream .app vs re-signed .app -> exits 0
set +e
OUT=$("$VERIFY" "$UPSTREAM_APP" "$SIGNED_APP" 2>&1)
RC=$?
set -e
if [[ $RC -ne 0 ]]; then
    fail "Test 1: expected exit 0 for matching re-signed .app, got $RC: $OUT"
fi
if [[ "$OUT" != *"OK: verified 8 bundle entries match upstream"* ]]; then
    fail "Test 1: unexpected output: $OUT"
fi
pass "Test 1: upstream .app vs re-signed .app exits 0 ($OUT)"

# 2. Flip 1 byte inside __TEXT,__text of signed universal Mach-O (then re-sign) -> exits 1 mentioning Contents/MacOS/
TAMPER_TEXT_APP="$TMP_DIR/tamper-text/Echolite.app"
mkdir -p "$(dirname "$TAMPER_TEXT_APP")"
ditto "$SIGNED_APP" "$TAMPER_TEXT_APP"

/usr/bin/python3 - "$TAMPER_TEXT_APP/Contents/MacOS/Echolite" <<'PY'
import struct, sys

path = sys.argv[1]
data = bytearray(open(path, "rb").read())

FAT_MAGIC = 0xCAFEBABE
MH_MAGIC_64 = 0xFEEDFACF
LC_SEGMENT_64 = 0x19

magic = struct.unpack_from(">I", data, 0)[0]
assert magic == FAT_MAGIC, f"expected FAT_MAGIC, got {hex(magic)}"
nfat = struct.unpack_from(">I", data, 4)[0]
assert nfat >= 2, f"expected universal binary, got {nfat} slices"

# Mutate __TEXT,__text in the first slice
_, _, slice_offset, slice_size, _ = struct.unpack_from(">IIIII", data, 8)
mh_magic, _, _, _, ncmds, _, _, _ = struct.unpack_from("<IIIIIIII", data, slice_offset)
assert mh_magic == MH_MAGIC_64, f"expected MH_MAGIC_64, got {hex(mh_magic)}"

cmd_off = slice_offset + 32
flipped = False
for _ in range(ncmds):
    cmd, cmdsize = struct.unpack_from("<II", data, cmd_off)
    if cmd == LC_SEGMENT_64:
        segname = data[cmd_off + 8 : cmd_off + 24].split(b"\x00", 1)[0]
        nsects = struct.unpack_from("<I", data, cmd_off + 64)[0]
        if segname == b"__TEXT":
            sect_off = cmd_off + 72
            for _ in range(nsects):
                sectname = data[sect_off : sect_off + 16].split(b"\x00", 1)[0]
                sect_size = struct.unpack_from("<Q", data, sect_off + 40)[0]
                sect_file_off = struct.unpack_from("<I", data, sect_off + 48)[0]
                if sectname == b"__text" and sect_size > 0:
                    target = slice_offset + sect_file_off
                    data[target] ^= 0x01
                    flipped = True
                    break
                sect_off += 80
    if flipped:
        break
    cmd_off += cmdsize

assert flipped, "failed to locate __TEXT,__text section in universal binary"
with open(path, "wb") as fp:
    fp.write(data)
PY

codesign --force --options runtime --entitlements "$ENTITLEMENTS" -s - \
    "$TAMPER_TEXT_APP" >/dev/null 2>&1

set +e
OUT=$("$VERIFY" "$UPSTREAM_APP" "$TAMPER_TEXT_APP" 2>&1)
RC=$?
set -e
if [[ $RC -ne 1 ]]; then
    fail "Test 2: expected exit 1 for __TEXT tamper, got $RC: $OUT"
fi
if [[ "$OUT" != *"Contents/MacOS/"* ]]; then
    fail "Test 2: expected output to mention Contents/MacOS/, got: $OUT"
fi
pass "Test 2: 1-byte __TEXT,__text tamper detected ($OUT)"

# 3. Append 1 byte to Contents/Resources/data.txt -> exits 1 mentioning Contents/Resources/data.txt
TAMPER_DATA_APP="$TMP_DIR/tamper-data/Echolite.app"
mkdir -p "$(dirname "$TAMPER_DATA_APP")"
ditto "$SIGNED_APP" "$TAMPER_DATA_APP"
printf 'X' >> "$TAMPER_DATA_APP/Contents/Resources/data.txt"

set +e
OUT=$("$VERIFY" "$UPSTREAM_APP" "$TAMPER_DATA_APP" 2>&1)
RC=$?
set -e
if [[ $RC -ne 1 ]]; then
    fail "Test 3: expected exit 1 for tampered data.txt, got $RC: $OUT"
fi
if [[ "$OUT" != *"Contents/Resources/data.txt"* ]]; then
    fail "Test 3: expected output to mention Contents/Resources/data.txt, got: $OUT"
fi
pass "Test 3: 1-byte resource tamper detected ($OUT)"

# 4. Inject Contents/Resources/extra.txt -> exits 1 mentioning Contents/Resources/extra.txt
TAMPER_EXTRA_APP="$TMP_DIR/tamper-extra/Echolite.app"
mkdir -p "$(dirname "$TAMPER_EXTRA_APP")"
ditto "$SIGNED_APP" "$TAMPER_EXTRA_APP"
printf 'extra\n' > "$TAMPER_EXTRA_APP/Contents/Resources/extra.txt"

set +e
OUT=$("$VERIFY" "$UPSTREAM_APP" "$TAMPER_EXTRA_APP" 2>&1)
RC=$?
set -e
if [[ $RC -ne 1 ]]; then
    fail "Test 4: expected exit 1 for injected extra.txt, got $RC: $OUT"
fi
if [[ "$OUT" != *"Contents/Resources/extra.txt"* ]]; then
    fail "Test 4: expected output to mention Contents/Resources/extra.txt, got: $OUT"
fi
pass "Test 4: injected extra file detected ($OUT)"

# 4b. Delete Contents/Resources/data.txt -> exits 1 mentioning Contents/Resources/data.txt
TAMPER_MISSING_APP="$TMP_DIR/tamper-missing/Echolite.app"
mkdir -p "$(dirname "$TAMPER_MISSING_APP")"
ditto "$SIGNED_APP" "$TAMPER_MISSING_APP"
rm -f "$TAMPER_MISSING_APP/Contents/Resources/data.txt"

set +e
OUT=$("$VERIFY" "$UPSTREAM_APP" "$TAMPER_MISSING_APP" 2>&1)
RC=$?
set -e
if [[ $RC -ne 1 ]]; then
    fail "Test 4b: expected exit 1 for missing data.txt, got $RC: $OUT"
fi
if [[ "$OUT" != *"Contents/Resources/data.txt"* ]]; then
    fail "Test 4b: expected output to mention Contents/Resources/data.txt, got: $OUT"
fi
pass "Test 4b: missing file detected ($OUT)"

# 4c. Mutate symlink target -> exits 1 mentioning symlink path
TAMPER_SYMLINK_APP="$TMP_DIR/tamper-symlink/Echolite.app"
mkdir -p "$(dirname "$TAMPER_SYMLINK_APP")"
ditto "$SIGNED_APP" "$TAMPER_SYMLINK_APP"
rm "$TAMPER_SYMLINK_APP/Contents/Frameworks/TestLib.framework/Versions/Current"
ln -s B "$TAMPER_SYMLINK_APP/Contents/Frameworks/TestLib.framework/Versions/Current"

set +e
OUT=$("$VERIFY" "$UPSTREAM_APP" "$TAMPER_SYMLINK_APP" 2>&1)
RC=$?
set -e
if [[ $RC -ne 1 ]]; then
    fail "Test 4c: expected exit 1 for mutated symlink, got $RC: $OUT"
fi
if [[ "$OUT" != *"Contents/Frameworks/TestLib.framework/Versions/Current"* ]]; then
    fail "Test 4c: expected output to mention mutated symlink path, got: $OUT"
fi
pass "Test 4c: mutated symlink target detected ($OUT)"

# 5. Wrap both .app bundles into read-only DMGs (with Applications -> /Applications symlink and spaces in paths) -> exits 0,
#    and DMG without Echolite.app -> exits 1, both with zero leftover hdiutil mounts.
DMG_DIR="$TMP_DIR/dmg with spaces"
mkdir -p "$DMG_DIR/stage-upstream" "$DMG_DIR/stage-signed" "$DMG_DIR/stage-empty"

ditto "$UPSTREAM_APP" "$DMG_DIR/stage-upstream/Echolite.app"
ln -s /Applications "$DMG_DIR/stage-upstream/Applications"

ditto "$SIGNED_APP" "$DMG_DIR/stage-signed/Echolite.app"
ln -s /Applications "$DMG_DIR/stage-signed/Applications"

printf 'no app here\n' > "$DMG_DIR/stage-empty/README.txt"
ln -s /Applications "$DMG_DIR/stage-empty/Applications"

UPSTREAM_DMG="$DMG_DIR/Echolite Upstream.dmg"
SIGNED_DMG="$DMG_DIR/Echolite Signed.dmg"
EMPTY_DMG="$DMG_DIR/Echolite Missing.dmg"

hdiutil create -volname "Echolite Upstream" -srcfolder "$DMG_DIR/stage-upstream" -ov -format UDZO "$UPSTREAM_DMG" >/dev/null
hdiutil create -volname "Echolite Signed" -srcfolder "$DMG_DIR/stage-signed" -ov -format UDZO "$SIGNED_DMG" >/dev/null
hdiutil create -volname "Echolite Empty" -srcfolder "$DMG_DIR/stage-empty" -ov -format UDZO "$EMPTY_DMG" >/dev/null

set +e
OUT=$("$VERIFY" "$UPSTREAM_DMG" "$SIGNED_DMG" 2>&1)
RC=$?
set -e
assert_no_leaked_mounts "Test 5a (matching DMGs)"
if [[ $RC -ne 0 ]]; then
    fail "Test 5a: expected exit 0 for matching DMGs, got $RC: $OUT"
fi
if [[ "$OUT" != *"OK: verified 8 bundle entries match upstream"* ]]; then
    fail "Test 5a: unexpected output: $OUT"
fi
pass "Test 5a: read-only DMGs with Applications symlink verified and unmounted cleanly ($OUT)"

set +e
OUT=$("$VERIFY" "$UPSTREAM_DMG" "$EMPTY_DMG" 2>&1)
RC=$?
set -e
assert_no_leaked_mounts "Test 5b (DMG missing Echolite.app)"
if [[ $RC -ne 1 ]]; then
    fail "Test 5b: expected exit 1 for DMG without Echolite.app, got $RC: $OUT"
fi
if [[ "$OUT" != *"Echolite.app"* ]]; then
    fail "Test 5b: expected output to mention Echolite.app, got: $OUT"
fi
pass "Test 5b: DMG without Echolite.app exits 1 with zero leftover mounts ($OUT)"

echo "All $PASS_COUNT test assertions passed."
