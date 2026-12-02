#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat >&2 <<EOF
Usage: $0 [--tag <vX.Y.Z>] [--replace-existing true|false]
EOF
    exit 1
}

UPSTREAM_REPO="${UPSTREAM_REPO:-WilliamSchack/Echolite}"
BUILDS_REPO="${BUILDS_REPO:-cwmoriarty/Echolite-builds}"
REQUESTED_TAG=""
REPLACE_EXISTING="false"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --tag)
            [[ $# -ge 2 ]] || usage
            REQUESTED_TAG="$2"
            shift 2
            ;;
        --replace-existing)
            [[ $# -ge 2 ]] || usage
            case "$2" in
                true)
                    REPLACE_EXISTING="true"
                    ;;
                false|"")
                    REPLACE_EXISTING="false"
                    ;;
                *)
                    echo "ERROR: --replace-existing must be 'true' or 'false' (got '$2')" >&2
                    usage
                    ;;
            esac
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

emit_outputs() {
    local should_release="$1"
    local tag="$2"
    local version="$3"
    local commit_sha="$4"
    local arm64_url="$5"
    local x86_64_url="$6"
    local skip_reason="$7"

    local lines
    lines="$(printf 'should_release=%s\ntag=%s\nversion=%s\ncommit_sha=%s\narm64_url=%s\nx86_64_url=%s\nskip_reason=%s\n' \
        "$should_release" "$tag" "$version" "$commit_sha" "$arm64_url" "$x86_64_url" "$skip_reason")"

    printf '%s\n' "$lines"
    if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
        printf '%s\n' "$lines" >> "$GITHUB_OUTPUT"
    fi
}

# 1. Fetch upstream release JSON (or read offline test fixture)
if [[ "${FIXTURE_UPSTREAM_JSON+x}" == "x" ]]; then
    if [[ -f "$FIXTURE_UPSTREAM_JSON" ]]; then
        RELEASE_JSON="$(cat "$FIXTURE_UPSTREAM_JSON")"
    else
        RELEASE_JSON="$FIXTURE_UPSTREAM_JSON"
    fi
else
    if [[ -n "$REQUESTED_TAG" ]]; then
        RELEASE_JSON="$(gh api "repos/${UPSTREAM_REPO}/releases/tags/${REQUESTED_TAG}")"
    else
        ERR_FILE="$(mktemp)"
        if ! RELEASE_JSON="$(gh api "repos/${UPSTREAM_REPO}/releases/latest" 2>"$ERR_FILE")"; then
            ERR_MSG="$(cat "$ERR_FILE")"
            rm -f "$ERR_FILE"
            if grep -q "HTTP 404" <<< "$ERR_MSG"; then
                emit_outputs "false" "" "" "" "" "" "no_upstream_release"
                exit 0
            fi
            echo "$ERR_MSG" >&2
            exit 1
        fi
        rm -f "$ERR_FILE"
    fi
fi

# 2. Parse release metadata and macOS DMG download URLs
PARSED_BIN="$(mktemp)"
trap 'rm -f "$PARSED_BIN"' EXIT

python3 - "$RELEASE_JSON" > "$PARSED_BIN" <<'PY'
import json
import sys

doc = json.loads(sys.argv[1])
tag = str(doc.get("tag_name") or "").strip()
version = tag[1:] if tag.startswith("v") else tag
draft = "true" if bool(doc.get("draft")) else "false"
prerelease = "true" if bool(doc.get("prerelease")) else "false"

arm64_url = ""
x86_64_url = ""
for asset in doc.get("assets") or []:
    name = asset.get("name")
    url = str(asset.get("browser_download_url") or "").strip()
    if name == "Echolite-MacOS-arm64.dmg":
        arm64_url = url
    elif name == "Echolite-MacOS-x86_64.dmg":
        x86_64_url = url

fields = [tag, version, draft, prerelease, arm64_url, x86_64_url]
sys.stdout.buffer.write(b"\0".join(f.encode("utf-8") for f in fields) + b"\0")
PY

{
    IFS= read -r -d '' TAG
    IFS= read -r -d '' VERSION
    IFS= read -r -d '' IS_DRAFT
    IFS= read -r -d '' IS_PRERELEASE
    IFS= read -r -d '' ARM64_URL
    IFS= read -r -d '' X86_64_URL
} < "$PARSED_BIN"

if [[ -z "$TAG" ]]; then
    emit_outputs "false" "" "" "" "" "" "no_upstream_release"
    exit 0
fi

if [[ "$IS_DRAFT" == "true" ]]; then
    emit_outputs "false" "$TAG" "$VERSION" "${FIXTURE_TAG_SHA:-}" "$ARM64_URL" "$X86_64_URL" "draft"
    exit 0
fi

if [[ -z "$REQUESTED_TAG" && "$IS_PRERELEASE" == "true" ]]; then
    emit_outputs "false" "$TAG" "$VERSION" "${FIXTURE_TAG_SHA:-}" "$ARM64_URL" "$X86_64_URL" "prerelease"
    exit 0
fi

if [[ -z "$ARM64_URL" || -z "$X86_64_URL" ]]; then
    emit_outputs "false" "$TAG" "$VERSION" "${FIXTURE_TAG_SHA:-}" "$ARM64_URL" "$X86_64_URL" "missing_macos_dmg"
    exit 0
fi

# 3. Resolve upstream tag commit SHA (dereferencing annotated tags if object.type == "tag")
COMMIT_SHA=""
if [[ "${FIXTURE_TAG_SHA+x}" == "x" ]]; then
    COMMIT_SHA="$FIXTURE_TAG_SHA"
elif [[ "${FIXTURE_UPSTREAM_JSON+x}" != "x" ]]; then
    REF_JSON="$(gh api "repos/${UPSTREAM_REPO}/git/ref/tags/${TAG}")"
    read -r OBJ_TYPE OBJ_SHA < <(python3 - "$REF_JSON" <<'PY'
import json
import sys

doc = json.loads(sys.argv[1])
obj = doc.get("object") or {}
print(f"{obj.get('type', '')} {obj.get('sha', '')}")
PY
    )

    hops=0
    while [[ "$OBJ_TYPE" == "tag" ]]; do
        hops=$((hops + 1))
        if [[ "$hops" -gt 5 ]]; then
            echo "ERROR: exceeded maximum annotated tag dereference depth for $TAG" >&2
            exit 1
        fi
        TAG_OBJ_JSON="$(gh api "repos/${UPSTREAM_REPO}/git/tags/${OBJ_SHA}")"
        read -r OBJ_TYPE OBJ_SHA < <(python3 - "$TAG_OBJ_JSON" <<'PY'
import json
import sys

doc = json.loads(sys.argv[1])
obj = doc.get("object") or {}
print(f"{obj.get('type', '')} {obj.get('sha', '')}")
PY
        )
    done

    if [[ "$OBJ_TYPE" != "commit" || ! "$OBJ_SHA" =~ ^[0-9a-f]{40}$ ]]; then
        echo "ERROR: failed to resolve commit SHA for tag $TAG (type='$OBJ_TYPE', sha='$OBJ_SHA')" >&2
        exit 1
    fi
    COMMIT_SHA="$OBJ_SHA"
fi

# 4. Check if BUILDS_REPO already has a release for TAG (unless --replace-existing true)
if [[ "$REPLACE_EXISTING" != "true" ]]; then
    if [[ "${FIXTURE_EXISTING_TAGS+x}" == "x" ]]; then
        EXISTING_TAGS_RAW="$FIXTURE_EXISTING_TAGS"
    else
        EXISTING_TAGS_RAW="$(gh api --paginate "repos/${BUILDS_REPO}/releases" --jq '.[].tag_name')"
    fi

    if python3 - "$TAG" "$EXISTING_TAGS_RAW" <<'PY'
import re
import sys

target = sys.argv[1]
tokens = [t for t in re.split(r"[\s,]+", sys.argv[2].strip()) if t]
sys.exit(0 if target in tokens else 1)
PY
    then
        emit_outputs "false" "$TAG" "$VERSION" "$COMMIT_SHA" "$ARM64_URL" "$X86_64_URL" "already_released"
        exit 0
    fi
fi

if [[ -z "$COMMIT_SHA" ]]; then
    echo "ERROR: commit_sha is empty for release candidate $TAG" >&2
    exit 1
fi

emit_outputs "true" "$TAG" "$VERSION" "$COMMIT_SHA" "$ARM64_URL" "$X86_64_URL" ""
