#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat >&2 <<EOF
Usage: $0 \\
  --input-dmg <path> \\
  --output-dmg <path> \\
  --identity <codesign-identity> \\
  --entitlements-dir <dir> \\
  [--notary-profile <keychain-profile>]
EOF
    exit 1
}

INPUT_DMG=""
OUTPUT_DMG=""
IDENTITY=""
ENTITLEMENTS_DIR=""
NOTARY_PROFILE=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --input-dmg)
            [[ $# -ge 2 ]] || usage
            INPUT_DMG="$2"
            shift 2
            ;;
        --output-dmg)
            [[ $# -ge 2 ]] || usage
            OUTPUT_DMG="$2"
            shift 2
            ;;
        --identity)
            [[ $# -ge 2 ]] || usage
            IDENTITY="$2"
            shift 2
            ;;
        --entitlements-dir)
            [[ $# -ge 2 ]] || usage
            ENTITLEMENTS_DIR="$2"
            shift 2
            ;;
        --notary-profile)
            [[ $# -ge 2 ]] || usage
            NOTARY_PROFILE="$2"
            shift 2
            ;;
        -h|--help)
            usage
            ;;
        *)
            echo "ERROR: unknown argument: $1" >&2
            usage
            ;;
    esac
done

if [[ -z "$INPUT_DMG" || -z "$OUTPUT_DMG" || -z "$IDENTITY" || -z "$ENTITLEMENTS_DIR" ]]; then
    echo "ERROR: --input-dmg, --output-dmg, --identity, and --entitlements-dir are required" >&2
    usage
fi

if [[ ! -f "$INPUT_DMG" ]]; then
    echo "ERROR: input DMG does not exist: $INPUT_DMG" >&2
    exit 1
fi

if [[ ! -d "$ENTITLEMENTS_DIR" ]]; then
    echo "ERROR: entitlements directory does not exist: $ENTITLEMENTS_DIR" >&2
    exit 1
fi

INPUT_DMG="$(cd "$(dirname "$INPUT_DMG")" && pwd -P)/$(basename "$INPUT_DMG")"
ENTITLEMENTS_DIR="$(cd "$ENTITLEMENTS_DIR" && pwd -P)"

mkdir -p "$(dirname "$OUTPUT_DMG")"
OUTPUT_DMG="$(cd "$(dirname "$OUTPUT_DMG")" && pwd -P)/$(basename "$OUTPUT_DMG")"

APP_ENTITLEMENTS="$ENTITLEMENTS_DIR/Echolite.entitlements"
WEBPROC_ENTITLEMENTS="$ENTITLEMENTS_DIR/QtWebEngineProcess.entitlements"

if [[ ! -f "$APP_ENTITLEMENTS" ]]; then
    echo "ERROR: missing Echolite entitlements plist: $APP_ENTITLEMENTS" >&2
    exit 1
fi
if [[ ! -f "$WEBPROC_ENTITLEMENTS" ]]; then
    echo "ERROR: missing QtWebEngineProcess entitlements plist: $WEBPROC_ENTITLEMENTS" >&2
    exit 1
fi

RAW_WORK_DIR="$(mktemp -d)"
WORK_DIR="$(cd "$RAW_WORK_DIR" && pwd -P)"
MOUNT_POINTS=()

cleanup() {
    local rc=$?
    if [[ ${#MOUNT_POINTS[@]} -gt 0 ]]; then
        local mp
        for mp in "${MOUNT_POINTS[@]}"; do
            if [[ -n "$mp" ]]; then
                hdiutil detach "$mp" -quiet 2>/dev/null \
                    || hdiutil detach "$mp" -force -quiet 2>/dev/null \
                    || true
            fi
        done
    fi
    rm -rf "$WORK_DIR"
    exit "$rc"
}
trap cleanup EXIT

# 1. Mount --input-dmg read-only and copy Echolite.app preserving symlinks (ditto)
MOUNT_ROOT="$WORK_DIR/mounts"
mkdir -p "$MOUNT_ROOT"

PLIST_OUT="$(hdiutil attach -nobrowse -readonly -mountrandom "$MOUNT_ROOT" -plist "$INPUT_DMG")"

MPS_RAW="$(/usr/bin/python3 -c '
import plistlib, sys
doc = plistlib.loads(sys.stdin.buffer.read())
for ent in doc.get("system-entities", []):
    mp = ent.get("mount-point")
    if mp:
        print(mp)
' <<< "$PLIST_OUT")"

MOUNTED_APP=""
while IFS= read -r mp; do
    [[ -z "$mp" ]] && continue
    MOUNT_POINTS+=("$mp")
    if [[ -z "$MOUNTED_APP" && -d "$mp/Echolite.app" && ! -L "$mp/Echolite.app" ]]; then
        MOUNTED_APP="$mp/Echolite.app"
    fi
done <<< "$MPS_RAW"

if [[ -z "$MOUNTED_APP" ]]; then
    echo "ERROR: Echolite.app not found inside input DMG: $INPUT_DMG" >&2
    exit 1
fi

DMG_STAGE_DIR="$WORK_DIR/stage"
mkdir -p "$DMG_STAGE_DIR"
STAGE_APP="$DMG_STAGE_DIR/Echolite.app"
ditto "$MOUNTED_APP" "$STAGE_APP"

# Detach read-only input DMG mounts as soon as staging copy is complete
if [[ ${#MOUNT_POINTS[@]} -gt 0 ]]; then
    for mp in "${MOUNT_POINTS[@]}"; do
        if [[ -n "$mp" ]]; then
            hdiutil detach "$mp" -quiet 2>/dev/null \
                || hdiutil detach "$mp" -force -quiet 2>/dev/null \
                || true
        fi
    done
fi
MOUNT_POINTS=()

# 2. Discover Mach-O files and bundles in strict inside-out signing order:
#    (1) Standalone Mach-O files (*.dylib, plugins, standalone helpers) deepest path first
#    (2) Nested *.app bundles deepest path first
#    (3) *.framework bundles deepest path first
#    (4) Top-level Echolite.app
SIGN_PLAN="$WORK_DIR/sign-plan.bin"
/usr/bin/python3 - "$STAGE_APP" > "$SIGN_PLAN" <<'PY'
import os
import pathlib
import plistlib
import struct
import sys

FAT_MAGIC = 0xCAFEBABE
FAT_MAGIC_64 = 0xCAFEBABF
THIN_MAGICS_BE = {
    0xFEEDFACF,  # MH_MAGIC_64 (big-endian)
    0xCFFAEDFE,  # MH_CIGAM_64 (64-bit little-endian Mach-O read as big-endian uint32)
    0xFEEDFACE,  # MH_MAGIC
    0xCEFAEDFE,  # MH_CIGAM
}


def is_macho_file(path: str) -> bool:
    try:
        st = os.lstat(path)
        if st.st_size < 4:
            return False
        with open(path, "rb") as fp:
            hdr4 = fp.read(4)
            magic_be = struct.unpack(">I", hdr4)[0]
            if magic_be in THIN_MAGICS_BE:
                return True
            if magic_be in (FAT_MAGIC, FAT_MAGIC_64):
                if st.st_size < 8:
                    return False
                nfat = struct.unpack(">I", fp.read(4))[0]
                if not (1 <= nfat <= 32):
                    return False
                entry_size = 20 if magic_be == FAT_MAGIC else 32
                if st.st_size < 8 + nfat * entry_size:
                    return False
                table = fp.read(nfat * entry_size)
                for i in range(nfat):
                    if magic_be == FAT_MAGIC:
                        _, _, offset, size, _ = struct.unpack_from(">IIIII", table, i * 20)
                    else:
                        _, _, offset, size, _, _ = struct.unpack_from(">IIQQII", table, i * 32)
                    if size < 4 or offset + size > st.st_size:
                        return False
                    fp.seek(offset)
                    smagic_be = struct.unpack(">I", fp.read(4))[0]
                    if smagic_be not in THIN_MAGICS_BE:
                        return False
                return True
    except OSError:
        return False
    return False


def bundle_executable_name(plist_paths, fallback: str) -> str:
    for plist_path in plist_paths:
        if os.path.isfile(plist_path):
            try:
                with open(plist_path, "rb") as fp:
                    info = plistlib.load(fp)
                val = info.get("CFBundleExecutable")
                if isinstance(val, str) and val:
                    return val
            except Exception:
                pass
    return fallback


def depth_key(path: str):
    return (-len(pathlib.Path(path).parts), -len(path), path)


def main() -> int:
    top_app = os.path.abspath(sys.argv[1])
    nested_apps = []
    frameworks = []
    regular_files = []

    for dirpath, dirnames, filenames in os.walk(top_app, followlinks=False):
        kept_dirs = []
        for d in sorted(dirnames):
            if d == "_CodeSignature":
                continue
            full_d = os.path.join(dirpath, d)
            if os.path.islink(full_d):
                continue
            kept_dirs.append(d)
            if d.endswith(".app"):
                nested_apps.append(full_d)
            elif d.endswith(".framework"):
                frameworks.append(full_d)
        dirnames[:] = kept_dirs

        for f in sorted(filenames):
            if f == "CodeResources":
                continue
            full_f = os.path.join(dirpath, f)
            if os.path.islink(full_f):
                continue
            if os.path.isfile(full_f):
                regular_files.append(full_f)

    bundle_main_execs = set()

    for app_dir in [top_app, *nested_apps]:
        stem = os.path.basename(app_dir)[:-4]
        exec_name = bundle_executable_name(
            [
                os.path.join(app_dir, "Contents", "Info.plist"),
                os.path.join(app_dir, "Info.plist"),
            ],
            stem,
        )
        for cand in (
            os.path.join(app_dir, "Contents", "MacOS", exec_name),
            os.path.join(app_dir, exec_name),
        ):
            if os.path.exists(cand):
                bundle_main_execs.add(os.path.realpath(cand))

    for fw_dir in frameworks:
        stem = os.path.basename(fw_dir)[:-10]
        exec_name = bundle_executable_name(
            [
                os.path.join(fw_dir, "Resources", "Info.plist"),
                os.path.join(fw_dir, "Versions", "Current", "Resources", "Info.plist"),
                os.path.join(fw_dir, "Info.plist"),
            ],
            stem,
        )
        top_cand = os.path.join(fw_dir, exec_name)
        if os.path.exists(top_cand):
            bundle_main_execs.add(os.path.realpath(top_cand))

        versions_dir = os.path.join(fw_dir, "Versions")
        if os.path.isdir(versions_dir) and not os.path.islink(versions_dir):
            for ver in sorted(os.listdir(versions_dir)):
                ver_dir = os.path.join(versions_dir, ver)
                if os.path.islink(ver_dir) or not os.path.isdir(ver_dir):
                    continue
                ver_exec = bundle_executable_name(
                    [os.path.join(ver_dir, "Resources", "Info.plist")],
                    exec_name,
                )
                ver_cand = os.path.join(ver_dir, ver_exec)
                if os.path.exists(ver_cand):
                    bundle_main_execs.add(os.path.realpath(ver_cand))

    standalone_machos = [
        f
        for f in regular_files
        if os.path.realpath(f) not in bundle_main_execs and is_macho_file(f)
    ]

    out = sys.stdout.buffer
    for path in sorted(standalone_machos, key=depth_key):
        out.write(f"STANDALONE:{path}\0".encode("utf-8"))
    for path in sorted(nested_apps, key=depth_key):
        out.write(f"NESTED_APP:{path}\0".encode("utf-8"))
    for path in sorted(frameworks, key=depth_key):
        out.write(f"FRAMEWORK:{path}\0".encode("utf-8"))
    out.write(f"TOP_APP:{top_app}\0".encode("utf-8"))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
PY

COMMON_SIGN_ARGS=(--force --options runtime)
DMG_SIGN_ARGS=(--force)
if [[ "$IDENTITY" != "-" ]]; then
    COMMON_SIGN_ARGS+=(--timestamp)
    DMG_SIGN_ARGS+=(--timestamp)
fi

sign_item() {
    local target="$1"
    shift
    local restored_mode=""
    if [[ -f "$target" && ! -L "$target" && ! -w "$target" ]]; then
        restored_mode="$(stat -f '%Lp' "$target")"
        chmod u+w "$target"
    fi
    local cmd=(codesign "${COMMON_SIGN_ARGS[@]}")
    if [[ $# -gt 0 ]]; then
        cmd+=("$@")
    fi
    cmd+=(--sign "$IDENTITY" "$target")
    "${cmd[@]}"
    if [[ -n "$restored_mode" ]]; then
        chmod "$restored_mode" "$target"
    fi
}

while IFS= read -r -d '' record; do
    kind="${record%%:*}"
    target="${record#*:}"
    case "$kind" in
        STANDALONE)
            sign_item "$target"
            ;;
        NESTED_APP)
            app_name="$(basename "$target")"
            if [[ "$app_name" == "QtWebEngineProcess.app" ]]; then
                sign_item "$target" --entitlements "$WEBPROC_ENTITLEMENTS"
            elif [[ -f "$ENTITLEMENTS_DIR/${app_name%.app}.entitlements" ]]; then
                sign_item "$target" --entitlements "$ENTITLEMENTS_DIR/${app_name%.app}.entitlements"
            else
                sign_item "$target"
            fi
            ;;
        FRAMEWORK)
            sign_item "$target"
            ;;
        TOP_APP)
            sign_item "$target" --entitlements "$APP_ENTITLEMENTS"
            ;;
        *)
            echo "ERROR: unknown signing plan entry kind: $kind" >&2
            exit 1
            ;;
    esac
done < "$SIGN_PLAN"

# 3. Verify deep strict signature on Echolite.app before packaging DMG
codesign --verify --deep --strict --verbose=2 "$STAGE_APP"

# 4. Package output DMG via create-dmg (with hdiutil create fallback when create-dmg is unavailable)
rm -f "$OUTPUT_DMG"

if command -v create-dmg >/dev/null 2>&1; then
    CREATE_DMG_ARGS=(
        --volname "Echolite"
    )
    if [[ -f "$STAGE_APP/Contents/Resources/Icon.icns" ]]; then
        cp "$STAGE_APP/Contents/Resources/Icon.icns" "$WORK_DIR/VolumeIcon.icns"
        CREATE_DMG_ARGS+=(--volicon "$WORK_DIR/VolumeIcon.icns")
    fi
    CREATE_DMG_ARGS+=(
        --window-pos 200 100
        --window-size 600 300
        --icon-size 100
        --icon "Echolite.app" 150 120
        --hide-extension "Echolite.app"
        --app-drop-link 450 120
    )
    if [[ "${RESIGN_SKIP_APPLESCRIPT:-0}" == "1" ]]; then
        CREATE_DMG_ARGS+=(--skip-jenkins)
    fi
    create-dmg "${CREATE_DMG_ARGS[@]}" "$OUTPUT_DMG" "$DMG_STAGE_DIR"
else
    ln -s /Applications "$DMG_STAGE_DIR/Applications"
    hdiutil create -volname "Echolite" -srcfolder "$DMG_STAGE_DIR" -ov -format UDZO "$OUTPUT_DMG" >/dev/null
fi

# 5. Sign output DMG and optionally submit for notarization + stapling
codesign "${DMG_SIGN_ARGS[@]}" --sign "$IDENTITY" "$OUTPUT_DMG"
codesign --verify --verbose=2 "$OUTPUT_DMG"

if [[ -n "$NOTARY_PROFILE" ]]; then
    NOTARY_OUT="$(xcrun notarytool submit "$OUTPUT_DMG" --keychain-profile "$NOTARY_PROFILE" --wait 2>&1)" || {
        echo "$NOTARY_OUT" >&2
        exit 1
    }
    echo "$NOTARY_OUT"
    if grep -qiE '^[[:space:]]*status:[[:space:]]*Invalid' <<< "$NOTARY_OUT"; then
        SUB_ID="$(awk '/^[[:space:]]*id:[[:space:]]*/ { print $2; exit }' <<< "$NOTARY_OUT")"
        if [[ -n "$SUB_ID" ]]; then
            xcrun notarytool log "$SUB_ID" --keychain-profile "$NOTARY_PROFILE" >&2 || true
        fi
        echo "ERROR: Notarization failed with status Invalid" >&2
        exit 1
    fi
    xcrun stapler staple "$OUTPUT_DMG"
    xcrun stapler validate "$OUTPUT_DMG"
fi
