#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"
CHECK_SCRIPT="$REPO_ROOT/scripts/check-upstream.sh"

RAW_TMP="$(mktemp -d)"
TMP_DIR="$(cd "$RAW_TMP" && pwd -P)"
trap 'rm -rf "$TMP_DIR"' EXIT

PASS_COUNT=0
fail() {
    echo "FAIL: $*" >&2
    exit 1
}

pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    echo "PASS: $*"
}

get_field() {
    local output="$1"
    local key="$2"
    python3 - "$output" "$key" <<'PY'
import sys

text, target = sys.argv[1], sys.argv[2]
for line in text.splitlines():
    if "=" in line:
        k, v = line.split("=", 1)
        if k == target:
            print(v)
            sys.exit(0)
sys.exit(1)
PY
}

assert_eq() {
    local actual="$1"
    local expected="$2"
    local label="$3"
    if [[ "$actual" != "$expected" ]]; then
        fail "$label: expected '$expected', got '$actual'"
    fi
}

MOCK_SHA="b4c551229d225a86ff8904d25a08073c33e7ec62"
ARM64_URL="https://github.com/WilliamSchack/Echolite/releases/download/v2.1.1/Echolite-MacOS-arm64.dmg"
X86_64_URL="https://github.com/WilliamSchack/Echolite/releases/download/v2.1.1/Echolite-MacOS-x86_64.dmg"

FULL_RELEASE_JSON="$TMP_DIR/release-full.json"
cat > "$FULL_RELEASE_JSON" <<EOF
{
  "tag_name": "v2.1.1",
  "draft": false,
  "prerelease": false,
  "assets": [
    {
      "name": "Echolite-Linux-x86_64.AppImage",
      "browser_download_url": "https://github.com/WilliamSchack/Echolite/releases/download/v2.1.1/Echolite-Linux-x86_64.AppImage"
    },
    {
      "name": "Echolite-MacOS-arm64.dmg",
      "browser_download_url": "$ARM64_URL"
    },
    {
      "name": "Echolite-MacOS-x86_64.dmg",
      "browser_download_url": "$X86_64_URL"
    }
  ]
}
EOF

MISSING_X86_JSON="$TMP_DIR/release-missing-x86.json"
cat > "$MISSING_X86_JSON" <<EOF
{
  "tag_name": "v2.1.1",
  "draft": false,
  "prerelease": false,
  "assets": [
    {
      "name": "Echolite-MacOS-arm64.dmg",
      "browser_download_url": "$ARM64_URL"
    }
  ]
}
EOF

MISSING_ARM64_JSON="$TMP_DIR/release-missing-arm64.json"
cat > "$MISSING_ARM64_JSON" <<EOF
{
  "tag_name": "v2.1.1",
  "draft": false,
  "prerelease": false,
  "assets": [
    {
      "name": "Echolite-MacOS-x86_64.dmg",
      "browser_download_url": "$X86_64_URL"
    }
  ]
}
EOF

PRERELEASE_JSON="$TMP_DIR/release-prerelease.json"
cat > "$PRERELEASE_JSON" <<EOF
{
  "tag_name": "v2.2.0-rc1",
  "draft": false,
  "prerelease": true,
  "assets": [
    {
      "name": "Echolite-MacOS-arm64.dmg",
      "browser_download_url": "$ARM64_URL"
    },
    {
      "name": "Echolite-MacOS-x86_64.dmg",
      "browser_download_url": "$X86_64_URL"
    }
  ]
}
EOF

DRAFT_JSON="$TMP_DIR/release-draft.json"
cat > "$DRAFT_JSON" <<EOF
{
  "tag_name": "v2.2.0",
  "draft": true,
  "prerelease": false,
  "assets": [
    {
      "name": "Echolite-MacOS-arm64.dmg",
      "browser_download_url": "$ARM64_URL"
    },
    {
      "name": "Echolite-MacOS-x86_64.dmg",
      "browser_download_url": "$X86_64_URL"
    }
  ]
}
EOF

# Test 1: New upstream release with both macOS DMGs not yet in FIXTURE_EXISTING_TAGS
OUT1="$(
    FIXTURE_UPSTREAM_JSON="$FULL_RELEASE_JSON" \
    FIXTURE_EXISTING_TAGS="v2.0.0 v2.1.0" \
    FIXTURE_TAG_SHA="$MOCK_SHA" \
    bash "$CHECK_SCRIPT"
)"
assert_eq "$(get_field "$OUT1" should_release)" "true" "Test 1 should_release"
assert_eq "$(get_field "$OUT1" tag)" "v2.1.1" "Test 1 tag"
assert_eq "$(get_field "$OUT1" version)" "2.1.1" "Test 1 version"
assert_eq "$(get_field "$OUT1" commit_sha)" "$MOCK_SHA" "Test 1 commit_sha"
assert_eq "$(get_field "$OUT1" arm64_url)" "$ARM64_URL" "Test 1 arm64_url"
assert_eq "$(get_field "$OUT1" x86_64_url)" "$X86_64_URL" "Test 1 x86_64_url"
assert_eq "$(get_field "$OUT1" skip_reason)" "" "Test 1 skip_reason"
pass "new upstream release with arm64 and x86_64 DMGs emits should_release=true"

# Test 2: Tag already in FIXTURE_EXISTING_TAGS with --replace-existing false
OUT2="$(
    FIXTURE_UPSTREAM_JSON="$(cat "$FULL_RELEASE_JSON")" \
    FIXTURE_EXISTING_TAGS=$'v2.1.0\nv2.1.1' \
    FIXTURE_TAG_SHA="$MOCK_SHA" \
    bash "$CHECK_SCRIPT" --replace-existing false
)"
assert_eq "$(get_field "$OUT2" should_release)" "false" "Test 2 should_release"
assert_eq "$(get_field "$OUT2" tag)" "v2.1.1" "Test 2 tag"
assert_eq "$(get_field "$OUT2" version)" "2.1.1" "Test 2 version"
assert_eq "$(get_field "$OUT2" skip_reason)" "already_released" "Test 2 skip_reason"
pass "existing release tag with --replace-existing false skips with already_released"

# Test 3: Tag already in FIXTURE_EXISTING_TAGS with --replace-existing true
OUT3="$(
    FIXTURE_UPSTREAM_JSON="$FULL_RELEASE_JSON" \
    FIXTURE_EXISTING_TAGS="v2.1.0 v2.1.1" \
    FIXTURE_TAG_SHA="$MOCK_SHA" \
    bash "$CHECK_SCRIPT" --tag v2.1.1 --replace-existing true
)"
assert_eq "$(get_field "$OUT3" should_release)" "true" "Test 3 should_release"
assert_eq "$(get_field "$OUT3" tag)" "v2.1.1" "Test 3 tag"
assert_eq "$(get_field "$OUT3" version)" "2.1.1" "Test 3 version"
assert_eq "$(get_field "$OUT3" commit_sha)" "$MOCK_SHA" "Test 3 commit_sha"
assert_eq "$(get_field "$OUT3" skip_reason)" "" "Test 3 skip_reason"
pass "existing release tag with --replace-existing true emits should_release=true"

# Test 4a: Upstream release missing Echolite-MacOS-x86_64.dmg
OUT4A="$(
    FIXTURE_UPSTREAM_JSON="$MISSING_X86_JSON" \
    FIXTURE_EXISTING_TAGS="" \
    FIXTURE_TAG_SHA="$MOCK_SHA" \
    bash "$CHECK_SCRIPT"
)"
assert_eq "$(get_field "$OUT4A" should_release)" "false" "Test 4a should_release"
assert_eq "$(get_field "$OUT4A" skip_reason)" "missing_macos_dmg" "Test 4a skip_reason"
pass "release missing Echolite-MacOS-x86_64.dmg skips with missing_macos_dmg"

# Test 4b: Upstream release missing Echolite-MacOS-arm64.dmg
OUT4B="$(
    FIXTURE_UPSTREAM_JSON="$MISSING_ARM64_JSON" \
    FIXTURE_EXISTING_TAGS="" \
    FIXTURE_TAG_SHA="$MOCK_SHA" \
    bash "$CHECK_SCRIPT"
)"
assert_eq "$(get_field "$OUT4B" should_release)" "false" "Test 4b should_release"
assert_eq "$(get_field "$OUT4B" skip_reason)" "missing_macos_dmg" "Test 4b skip_reason"
pass "release missing Echolite-MacOS-arm64.dmg skips with missing_macos_dmg"

# Test 4c: Upstream release marked prerelease=true on auto-check
OUT4C="$(
    FIXTURE_UPSTREAM_JSON="$PRERELEASE_JSON" \
    FIXTURE_EXISTING_TAGS="" \
    FIXTURE_TAG_SHA="$MOCK_SHA" \
    bash "$CHECK_SCRIPT"
)"
assert_eq "$(get_field "$OUT4C" should_release)" "false" "Test 4c should_release"
assert_eq "$(get_field "$OUT4C" skip_reason)" "prerelease" "Test 4c skip_reason"
pass "prerelease on auto-check skips with prerelease"

# Test 4d: Upstream release marked draft=true on auto-check
OUT4D="$(
    FIXTURE_UPSTREAM_JSON="$DRAFT_JSON" \
    FIXTURE_EXISTING_TAGS="" \
    FIXTURE_TAG_SHA="$MOCK_SHA" \
    bash "$CHECK_SCRIPT"
)"
assert_eq "$(get_field "$OUT4D" should_release)" "false" "Test 4d should_release"
assert_eq "$(get_field "$OUT4D" skip_reason)" "draft" "Test 4d skip_reason"
pass "draft release skips with draft"

# Test 5: Annotated tag dereferencing via gh api + GITHUB_OUTPUT support
MOCK_BIN="$TMP_DIR/mock-bin"
mkdir -p "$MOCK_BIN"
ANNOTATED_TAG_OBJ_SHA="1111111111111111111111111111111111111111"
cat > "$MOCK_BIN/gh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
# Strip flags like --paginate / --jq to inspect endpoint
endpoint=""
jq_expr=""
while [[ \$# -gt 0 ]]; do
    case "\$1" in
        api|--paginate)
            shift
            ;;
        --jq)
            jq_expr="\$2"
            shift 2
            ;;
        *)
            endpoint="\$1"
            shift
            ;;
    esac
done

case "\$endpoint" in
    repos/WilliamSchack/Echolite/releases/latest)
        cat "$FULL_RELEASE_JSON"
        ;;
    repos/WilliamSchack/Echolite/git/ref/tags/v2.1.1)
        printf '{"object":{"type":"tag","sha":"%s"}}\n' "$ANNOTATED_TAG_OBJ_SHA"
        ;;
    repos/WilliamSchack/Echolite/git/tags/$ANNOTATED_TAG_OBJ_SHA)
        printf '{"object":{"type":"commit","sha":"%s"}}\n' "$MOCK_SHA"
        ;;
    repos/cwmoriarty/Echolite-builds/releases)
        if [[ -n "\$jq_expr" ]]; then
            printf 'v2.0.0\n'
        else
            printf '[{"tag_name":"v2.0.0"}]\n'
        fi
        ;;
    *)
        echo "Unexpected gh api endpoint: \$endpoint" >&2
        exit 1
        ;;
esac
EOF
chmod +x "$MOCK_BIN/gh"

GH_OUT_FILE="$TMP_DIR/github_output.txt"
PATH="$MOCK_BIN:$PATH" GITHUB_OUTPUT="$GH_OUT_FILE" bash "$CHECK_SCRIPT" >/dev/null
GH_OUT_CONTENT="$(cat "$GH_OUT_FILE")"
assert_eq "$(get_field "$GH_OUT_CONTENT" should_release)" "true" "Test 5 should_release"
assert_eq "$(get_field "$GH_OUT_CONTENT" commit_sha)" "$MOCK_SHA" "Test 5 dereferenced commit_sha"
assert_eq "$(get_field "$GH_OUT_CONTENT" tag)" "v2.1.1" "Test 5 tag"
pass "annotated tag dereferencing and GITHUB_OUTPUT writing succeed"

WORKFLOW_RUNS_ON="$(ruby -ryaml -e 'doc = YAML.load_file(ARGV[0]); puts doc.dig("jobs", "sign-and-release", "runs-on")' "$REPO_ROOT/.github/workflows/release.yml")"
assert_eq "$WORKFLOW_RUNS_ON" "macos-15-intel" "Workflow sign-and-release runs-on avoids congested arm64 pool"
pass "release.yml targets macos-15-intel runner pool"

echo "ALL $PASS_COUNT TESTS PASSED"
