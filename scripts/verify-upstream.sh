#!/usr/bin/env bash
set -euo pipefail

usage() {
    echo "Usage: $0 <upstream.dmg|upstream.app> <signed.dmg|signed.app>" >&2
    exit 1
}

if [[ $# -ne 2 ]]; then
    usage
fi

WORK_DIR="$(mktemp -d)"
MOUNT_POINTS=()

cleanup() {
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
}
trap cleanup EXIT

RESOLVED_APP=""
resolve_input() {
    local input="$1"
    local label="$2"

    if [[ ! -e "$input" ]]; then
        echo "ERROR: $label path does not exist: $input" >&2
        exit 1
    fi

    if [[ -d "$input" ]]; then
        if [[ ! -d "$input/Contents" ]]; then
            echo "ERROR: $label directory is not a valid macOS .app bundle (missing Contents): $input" >&2
            exit 1
        fi
        RESOLVED_APP="$(cd "$input" && pwd -P)"
        return 0
    fi

    if [[ -f "$input" && "$input" == *.[dD][mM][gG] ]]; then
        local mount_root="$WORK_DIR/mounts"
        mkdir -p "$mount_root"
        local plist_out
        if ! plist_out="$(hdiutil attach -nobrowse -readonly -mountrandom "$mount_root" -plist "$input")"; then
            echo "ERROR: failed to mount $label DMG: $input" >&2
            exit 1
        fi

        local mps_raw
        mps_raw="$(/usr/bin/python3 -c '
import plistlib, sys
doc = plistlib.loads(sys.stdin.buffer.read())
for ent in doc.get("system-entities", []):
    mp = ent.get("mount-point")
    if mp:
        print(mp)
' <<< "$plist_out")"

        local found_app=""
        local mp
        while IFS= read -r mp; do
            [[ -z "$mp" ]] && continue
            MOUNT_POINTS+=("$mp")
            if [[ -z "$found_app" && -d "$mp/Echolite.app" && ! -L "$mp/Echolite.app" ]]; then
                found_app="$mp/Echolite.app"
            fi
        done <<< "$mps_raw"

        if [[ -z "$found_app" ]]; then
            echo "ERROR: Echolite.app not found inside $label DMG: $input" >&2
            exit 1
        fi

        RESOLVED_APP="$found_app"
        return 0
    fi

    echo "ERROR: $label must be an .app bundle or .dmg image: $input" >&2
    exit 1
}

resolve_input "$1" "upstream"
UPSTREAM_APP="$RESOLVED_APP"

resolve_input "$2" "signed"
SIGNED_APP="$RESOLVED_APP"

SLICE_TMP_ROOT="$WORK_DIR/slices"
mkdir -p "$SLICE_TMP_ROOT"

/usr/bin/python3 - "$UPSTREAM_APP" "$SIGNED_APP" "$SLICE_TMP_ROOT" <<'PY'
import concurrent.futures
import hashlib
import os
import shutil
import struct
import subprocess
import sys
import tempfile

FAT_MAGIC = 0xCAFEBABE
FAT_MAGIC_64 = 0xCAFEBABF
MH_MAGIC = 0xFEEDFACE
MH_MAGIC_64 = 0xFEEDFACF
MH_CIGAM = 0xCEFAEDFE
MH_CIGAM_64 = 0xCFFAEDFE
SLICE_MAGICS = {MH_MAGIC, MH_MAGIC_64, MH_CIGAM, MH_CIGAM_64}
LC_SEGMENT_64 = 0x19


def collect_bundle(root: str):
    entries = {}
    dirs = set()
    for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
        rel_dir = os.path.relpath(dirpath, root)
        kept_dirs = []
        for d in sorted(dirnames):
            if d == "_CodeSignature" or d == "CodeResources":
                continue
            full_d = os.path.join(dirpath, d)
            rel_d = d if rel_dir == "." else os.path.join(rel_dir, d)
            if os.path.islink(full_d):
                entries[rel_d] = ("symlink", os.readlink(full_d))
            else:
                dirs.add(rel_d)
                kept_dirs.append(d)
        dirnames[:] = kept_dirs

        for f in sorted(filenames):
            if f == "CodeResources":
                continue
            full_f = os.path.join(dirpath, f)
            rel_f = f if rel_dir == "." else os.path.join(rel_dir, f)
            if os.path.islink(full_f):
                entries[rel_f] = ("symlink", os.readlink(full_f))
            elif os.path.isfile(full_f):
                entries[rel_f] = ("file", full_f)
            else:
                entries[rel_f] = ("special", full_f)
    return entries, dirs


def detect_macho_kind(path: str) -> str:
    try:
        st = os.stat(path)
        if st.st_size < 8:
            return "raw"
        with open(path, "rb") as fp:
            hdr8 = fp.read(8)
            magic_be, nfat = struct.unpack(">II", hdr8)
            magic_le = struct.unpack("<I", hdr8[:4])[0]
            if magic_le in (MH_MAGIC_64, MH_MAGIC):
                return "thin"
            if magic_be in (FAT_MAGIC, FAT_MAGIC_64) and 1 <= nfat <= 32:
                entry_size = 20 if magic_be == FAT_MAGIC else 32
                if st.st_size < 8 + nfat * entry_size:
                    return "raw"
                table = fp.read(nfat * entry_size)
                for i in range(nfat):
                    if magic_be == FAT_MAGIC:
                        _, _, offset, size, _ = struct.unpack_from(">IIIII", table, i * 20)
                    else:
                        _, _, offset, size, _, _ = struct.unpack_from(">IIQQII", table, i * 32)
                    if size < 4 or offset + size > st.st_size:
                        return "raw"
                    fp.seek(offset)
                    smagic = struct.unpack("<I", fp.read(4))[0]
                    if smagic not in SLICE_MAGICS:
                        return "raw"
                return "fat"
    except OSError:
        return "raw"
    return "raw"


def sha256_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as fp:
        while True:
            chunk = fp.read(65536)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def normalize_thin_slice_sha256(slice_path: str) -> str:
    res = subprocess.run(
        ["codesign", "--remove-signature", slice_path],
        capture_output=True,
        text=True,
    )
    if res.returncode != 0:
        raise RuntimeError(f"codesign --remove-signature failed: {res.stderr.strip()}")

    with open(slice_path, "rb") as fp:
        data = bytearray(fp.read())

    if len(data) >= 32:
        magic = struct.unpack_from("<I", data, 0)[0]
        if magic == MH_MAGIC_64:
            ncmds, sizeofcmds = struct.unpack_from("<II", data, 16)
            end_cmds = min(len(data), 32 + sizeofcmds)
            off = 32
            for _ in range(ncmds):
                if off + 8 > end_cmds:
                    break
                cmd, cmdsize = struct.unpack_from("<II", data, off)
                if cmdsize < 8 or off + cmdsize > end_cmds:
                    break
                if cmd == LC_SEGMENT_64 and cmdsize >= 72:
                    segname = bytes(data[off + 8 : off + 24]).split(b"\x00", 1)[0]
                    if segname == b"__LINKEDIT":
                        data[off + 32 : off + 40] = b"\x00" * 8
                off += cmdsize

    return hashlib.sha256(data).hexdigest()


def normalized_macho_digests(path: str, kind: str, tmp_root: str) -> dict:
    with tempfile.TemporaryDirectory(dir=tmp_root) as td:
        if kind == "thin":
            dst = os.path.join(td, "slice")
            shutil.copyfile(path, dst)
            return {"thin": normalize_thin_slice_sha256(dst)}

        archs_out = subprocess.check_output(["lipo", "-archs", path], text=True).split()
        digests = {}
        if len(archs_out) == 1:
            # Single-slice fat container: extract slice directly via fat_arch offset/size
            with open(path, "rb") as fp:
                magic_be = struct.unpack(">I", fp.read(4))[0]
                fp.seek(8)
                if magic_be == FAT_MAGIC:
                    _, _, offset, size, _ = struct.unpack(">IIIII", fp.read(20))
                else:
                    _, _, offset, size, _, _ = struct.unpack(">IIQQII", fp.read(32))
                fp.seek(offset)
                raw_slice = fp.read(size)
            dst = os.path.join(td, f"slice.{archs_out[0]}")
            with open(dst, "wb") as out_fp:
                out_fp.write(raw_slice)
            digests[archs_out[0]] = normalize_thin_slice_sha256(dst)
        else:
            for arch in sorted(archs_out):
                dst = os.path.join(td, f"slice.{arch}")
                subprocess.run(["lipo", path, "-thin", arch, "-output", dst], check=True)
                digests[arch] = normalize_thin_slice_sha256(dst)
        return digests


def main() -> int:
    upstream_app, signed_app, slice_tmp_root = sys.argv[1], sys.argv[2], sys.argv[3]
    up_entries, up_dirs = collect_bundle(upstream_app)
    sig_entries, sig_dirs = collect_bundle(signed_app)

    errors = []

    for d in sorted(up_dirs - sig_dirs):
        errors.append(f"MISSING DIRECTORY: {d}")
    for d in sorted(sig_dirs - up_dirs):
        errors.append(f"EXTRA DIRECTORY: {d}")

    up_keys = set(up_entries.keys())
    sig_keys = set(sig_entries.keys())

    for rel in sorted(up_keys - sig_keys):
        errors.append(f"MISSING: {rel}")
    for rel in sorted(sig_keys - up_keys):
        errors.append(f"EXTRA: {rel}")

    common_keys = sorted(up_keys & sig_keys)

    def compare_one(rel: str):
        up_type, up_val = up_entries[rel]
        sig_type, sig_val = sig_entries[rel]
        if up_type != sig_type:
            return f"TYPE MISMATCH: {rel} ({up_type} != {sig_type})"
        if up_type == "symlink":
            if up_val != sig_val:
                return f"SYMLINK MISMATCH: {rel} ({up_val!r} != {sig_val!r})"
            return None
        if up_type != "file":
            return f"UNSUPPORTED ENTRY TYPE: {rel} ({up_type})"

        up_kind = detect_macho_kind(up_val)
        sig_kind = detect_macho_kind(sig_val)
        if up_kind != sig_kind:
            return f"FORMAT MISMATCH: {rel} ({up_kind} != {sig_kind})"

        if up_kind == "raw":
            if sha256_file(up_val) != sha256_file(sig_val):
                return f"MISMATCH: {rel}"
            return None

        try:
            up_digests = normalized_macho_digests(up_val, up_kind, slice_tmp_root)
            sig_digests = normalized_macho_digests(sig_val, sig_kind, slice_tmp_root)
        except Exception as exc:
            return f"MACHO ERROR: {rel} ({exc})"

        if up_digests != sig_digests:
            return f"MISMATCH: {rel}"
        return None

    workers = min(8, os.cpu_count() or 4)
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        for err in pool.map(compare_one, common_keys):
            if err is not None:
                errors.append(err)

    if errors:
        for err in errors:
            print(err, file=sys.stderr)
        return 1

    print(f"OK: verified {len(up_entries)} bundle entries match upstream")
    return 0


if __name__ == "__main__":
    sys.exit(main())
PY
