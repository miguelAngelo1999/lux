#!/bin/bash
# release_all.sh — build and publish macOS + Windows atomically.
#
# Both platforms are built BEFORE either appcast is updated, so users
# always get both at the same time — no window where only one platform
# has the new version available.
#
# Usage:
#   bash scripts/release_all.sh [patch|minor|major] [stable|beta]
#
# Examples:
#   bash scripts/release_all.sh patch beta     ← default
#   bash scripts/release_all.sh patch stable   ← general release

set -euo pipefail

# ── Logging & Unbuffered Output Setup ─────────────────────────────────────
# Tee all stdout and stderr to /tmp/lux_release.log unbuffered and prevent
# SIGPIPE crashes from killing the script or subshells.
RELEASE_LOG="/tmp/lux_release.log"
: > "$RELEASE_LOG"
trap '' PIPE
exec > >(tee -a "$RELEASE_LOG") 2>&1
export PYTHONUNBUFFERED=1

REPO="$(cd "$(dirname "$0")/.." && pwd)"
BUMP="${1:-patch}"
CHANNEL="${2:-beta}"

if [[ "$CHANNEL" != "stable" && "$CHANNEL" != "beta" ]]; then
  echo "FATAL: channel must be 'stable' or 'beta', got '$CHANNEL'"
  exit 1
fi

export PATH="/opt/homebrew/bin:/Users/virgoh/flutter/bin:$PATH"
python3 -c "import os, fcntl; [fcntl.fcntl(fd, fcntl.F_SETFL, fcntl.fcntl(fd, fcntl.F_GETFL) & ~os.O_NONBLOCK) for fd in (0, 1, 2)]" 2>/dev/null || true

# Shared VM path mapping
REPO_REL="${REPO#$HOME/}"
REPO_WIN_SHARE="\\\\Mac\\Home\\${REPO_REL//\//\\}"

if [ -d "$HOME/itun2socks-clean" ]; then
  ITUN_DIR="$HOME/itun2socks-clean"
elif [ -d "$HOME/itun2socks" ]; then
  ITUN_DIR="$HOME/itun2socks"
else
  ITUN_DIR="$HOME/itun2socks"
fi
ITUN_REL="${ITUN_DIR#$HOME/}"
ITUN_WIN_SHARE="\\\\Mac\\Home\\${ITUN_REL//\//\\}"

if curl -s -k -o /dev/null --max-time 4 -x http://127.0.0.1:1090 https://google.com 2>/dev/null; then
  PROXY=http://127.0.0.1:1090
else
  PROXY=http://127.0.0.1:8079
fi
export http_proxy="$PROXY" https_proxy="$PROXY" LUX_RELEASE_PROXY="$PROXY"
export DART_IO_ALLOW_BAD_CERTIFICATES=true GIT_SSL_NO_VERIFY=1 PYTHONHTTPSVERIFY=0 REQUESTS_CA_BUNDLE=""

# Windows builder backend:
#   "auto"      (default) — try local Parallels Windows VM first (fastest when warm),
#                           automatically fall back to GitHub Actions if VM is unavailable/fails
#   "parallels" — force local Windows 11 VM
#   "github"    — force GitHub Actions windows-latest
if [ -z "${LUX_WIN_BUILDER:-}" ]; then
  if command -v prlctl >/dev/null 2>&1 && [ -n "$(prlctl list -a --no-header -o name 2>/dev/null | head -n1)" ]; then
    LUX_WIN_BUILDER="auto"
  elif command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
    LUX_WIN_BUILDER="github"
  else
    LUX_WIN_BUILDER="parallels"
  fi
fi
if [[ "$LUX_WIN_BUILDER" != "auto" && "$LUX_WIN_BUILDER" != "github" && "$LUX_WIN_BUILDER" != "parallels" ]]; then
  echo "FATAL: LUX_WIN_BUILDER must be 'auto', 'parallels', or 'github', got '$LUX_WIN_BUILDER'"
  exit 1
fi

echo "==> Channel: $CHANNEL | Bump: $BUMP | Win builder: $LUX_WIN_BUILDER | Proxy: $PROXY | Repo: $REPO"
cd "$REPO"

# ── Error Cleanup Trap ────────────────────────────────────────────────────
ORIG_PUBSPEC="$REPO/pubspec.yaml"
ORIG_CHECKSUM="$REPO/lib/core/checksum.dart"
PUBSPEC_BACKUP="$(mktemp /tmp/pubspec.yaml.XXXXXX)"
CHECKSUM_BACKUP="$(mktemp /tmp/checksum.dart.XXXXXX)"
cp "$ORIG_PUBSPEC" "$PUBSPEC_BACKUP"
cp "$ORIG_CHECKSUM" "$CHECKSUM_BACKUP"
OAUTH_TEMP_LINK=""
MAC_PID=""
WIN_PID=""

cleanup_on_err() {
  local ec=$?
  local line=$1
  echo "" >&2
  echo "==> [ERROR] Build failed at line $line (exit code $ec)!" >&2
  [ -n "${MAC_PID:-}" ] && kill "$MAC_PID" 2>/dev/null || true
  [ -n "${WIN_PID:-}" ] && kill "$WIN_PID" 2>/dev/null || true
  rm -f "$REPO/dist/win_lux_core.exe" "$REPO/dist/win_lux_win7.exe" "$REPO/dist/win_build_all.ps1" "$REPO/dist/win_sign_cert.pfx" 2>/dev/null || true
  if [ -f "$PUBSPEC_BACKUP" ]; then
    echo "==> Restoring original pubspec.yaml from backup..." >&2
    cp -f "$PUBSPEC_BACKUP" "$ORIG_PUBSPEC"
    rm -f "$PUBSPEC_BACKUP"
  fi
  if [ -f "$CHECKSUM_BACKUP" ]; then
    echo "==> Restoring original checksum.dart from backup..." >&2
    cp -f "$CHECKSUM_BACKUP" "$ORIG_CHECKSUM"
    rm -f "$CHECKSUM_BACKUP"
  fi
  if [ -n "$OAUTH_TEMP_LINK" ] && [ -e "$OAUTH_TEMP_LINK" ]; then
    rm -f "$OAUTH_TEMP_LINK"
  fi
  sync 2>/dev/null || true
  exit "$ec"
}
trap 'cleanup_on_err $LINENO' ERR INT TERM

# ── Helper: CLIXML Stripper ───────────────────────────────────────────────
strip_clixml() {
  python3 -c '
import sys, re
raw = sys.stdin.buffer.read().decode("utf-8", errors="replace")
cleaned = re.sub(r"#< CLIXML[\s\S]*?</Objs>\r?\n?", "", raw)
lines = []
for line in cleaned.splitlines():
    if re.match(r"^\s*</?(Objs|S|Obj|MS|B|I32|I64|Props)\b", line):
        continue
    if line.startswith("#< CLIXML"):
        continue
    lines.append(line)
print("\n".join(lines))
'
}

# ── Helper: Python 3.11 Detection ─────────────────────────────────────────
detect_python311() {
  local candidates=(
    "/Library/Frameworks/Python.framework/Versions/3.11/bin/python3"
    "/opt/homebrew/bin/python3.11"
    "/usr/local/bin/python3.11"
    "$(which python3.11 2>/dev/null || true)"
    "$(which python3 2>/dev/null || true)"
  )
  for py in "${candidates[@]}"; do
    if [ -n "$py" ] && [ -x "$py" ]; then
      if "$py" -c "import googleapiclient" 2>/dev/null; then
        echo "$py"
        return 0
      fi
    fi
  done
  for py in "${candidates[@]}"; do
    if [ -n "$py" ] && [ -x "$py" ]; then
      echo "$py"
      return 0
    fi
  done
  echo "python3"
}
UPLOAD_PY=$(detect_python311)
echo "==> Python for upload: $UPLOAD_PY"

# ── Helper: OAuth Token Verification & Symlinking ─────────────────────────
find_oauth_token() {
  local candidates=(
    "$REPO/scripts/.oauth_token.json"
    "$REPO/../lux/scripts/.oauth_token.json"
    "/Users/virgoh/lux/scripts/.oauth_token.json"
    "$HOME/lux/scripts/.oauth_token.json"
    "$HOME/.config/lux/.oauth_token.json"
    "$HOME/.oauth_token.json"
  )
  for c in "${candidates[@]}"; do
    if [ -f "$c" ] && [ -s "$c" ]; then
      echo "$c"
      return 0
    fi
  done
  return 1
}

OAUTH_TARGET="$REPO/scripts/.oauth_token.json"
FOUND_OAUTH_TOKEN=$(find_oauth_token || true)
if [ -z "$FOUND_OAUTH_TOKEN" ]; then
  echo "FATAL: Google Drive OAuth token (.oauth_token.json) not found in candidate paths!" >&2
  echo "       Checked: \$REPO/scripts/, /Users/virgoh/lux/scripts/, ~/.config/lux/, ~/" >&2
  exit 1
fi

if [ ! -f "$OAUTH_TARGET" ]; then
  echo "==> Symlinking OAuth token: $FOUND_OAUTH_TOKEN → $OAUTH_TARGET"
  ln -sf "$FOUND_OAUTH_TOKEN" "$OAUTH_TARGET"
  OAUTH_TEMP_LINK="$OAUTH_TARGET"
else
  echo "==> OAuth token found at: $OAUTH_TARGET"
fi
export LUX_OAUTH_TOKEN="$OAUTH_TARGET"

# Ensure legacy path expected by publish_appcast.py exists if parent directory exists
if [ -d "/Users/virgoh/lux/scripts" ] && [ ! -f "/Users/virgoh/lux/scripts/.oauth_token.json" ]; then
  ln -sf "$FOUND_OAUTH_TOKEN" "/Users/virgoh/lux/scripts/.oauth_token.json" 2>/dev/null || true
fi

# ── Step 1: Determine new version ─────────────────────────────────────────
CURRENT=$(grep "^version:" pubspec.yaml | sed 's/version: //' | cut -d'+' -f1)
VERSION=$(python3 -c "
import sys
cur = '$CURRENT'; bump = '$BUMP'
v = cur.split('.')
if bump == 'major': v = [str(int(v[0])+1),'0','0']
elif bump == 'minor': v = [v[0], str(int(v[1])+1), '0']
elif '.' in bump: v = bump.split('.')
else: v = [v[0], v[1], str(int(v[2])+1)]
print('.'.join(v))
")
echo "==> Version: $CURRENT → $VERSION"

# ── Step 2: Bump pubspec & render ISS ──────────────────────────────────────
sed -i '' "s/^version: .*/version: ${VERSION}+1/" pubspec.yaml
echo "==> pubspec bumped to $VERSION+1"
python3 "$REPO/render_iss.py" "$VERSION"
python3 -c "
import re
p = '$REPO/dist-setup.iss'
with open(p, encoding='utf-8-sig') as f:
    c = f.read()
if '$CHANNEL' == 'beta':
    comp, solid = 'lzma2/fast', 'no'
else:
    comp, solid = 'lzma', 'yes'
c = re.sub(r'(?m)^Compression=.*$', f'Compression={comp}', c)
c = re.sub(r'(?m)^SolidCompression=.*$', f'SolidCompression={solid}', c)
with open(p, 'w', encoding='utf-8-sig') as f:
    f.write(c)
"
echo "==> dist-setup.iss configured for $CHANNEL compression"

# Never bundle Windows lux_core.exe inside macOS app assets
rm -f "$REPO/assets/bin/lux_core.exe" 2>/dev/null || true

# ── Step 2.5: Ensure legacy-compat Go 1.26 toolchain & compile cores ──────
# Compiles:
#   1) Universal macOS 11+ assets/bin/lux_core (arm64 + x86_64, minos 11.0)
#   2) Windows 7–11 lux_core.exe (ProcessPrng + RtlGenRandom Win7 fallback)
#   3) Windows 7/8 native Win32 tray shell lux_win7.exe
bash "$REPO/scripts/setup_legacy_go.sh"
LEGACY_GO="${LUX_LEGACY_GOROOT:-$HOME/go-legacy-1.26}/bin/go"
[ -x "$LEGACY_GO" ] || { echo "ERROR: legacy Go toolchain missing at $LEGACY_GO"; exit 1; }

WIN_CORE_CACHE_DIR="/tmp/lux-win-core-cache"
WIN_CORE_CACHED_EXE="$WIN_CORE_CACHE_DIR/lux_core.exe"
WIN7_TRAY_CACHED_EXE="$WIN_CORE_CACHE_DIR/lux_win7.exe"
MAC_CORE_CACHED_BIN="$WIN_CORE_CACHE_DIR/lux_core_darwin_universal"
WIN_CORE_CACHE_KEY_FILE="$WIN_CORE_CACHE_DIR/cache.key"
mkdir -p "$WIN_CORE_CACHE_DIR"

ITUN_HEAD=$(git -C "$ITUN_DIR" rev-parse HEAD 2>/dev/null || echo "no-git")
ITUN_DIFF_HASH=$(git -C "$ITUN_DIR" diff 2>/dev/null | shasum -a 256 | awk '{print $1}')
WIN_CORE_KEY="${ITUN_HEAD}:${ITUN_DIFF_HASH}:with_gvisor:legacy126_v1"

if [ -s "$WIN_CORE_CACHED_EXE" ] && [ -s "$WIN7_TRAY_CACHED_EXE" ] && [ -s "$MAC_CORE_CACHED_BIN" ] && [ -f "$WIN_CORE_CACHE_KEY_FILE" ] && [ "$(cat "$WIN_CORE_CACHE_KEY_FILE")" = "$WIN_CORE_KEY" ]; then
  echo "==> Core binaries cache HIT ($WIN_CORE_KEY)"
else
  echo "==> Core binaries cache MISS — compiling Win7-11 + macOS 11+ binaries with $LEGACY_GO..."
  CORE_T0=$(date +%s)
  WIN_CORE_TMP_OUT="$WIN_CORE_CACHE_DIR/lux_core.exe.tmp.$$"
  WIN7_TRAY_TMP_OUT="$WIN_CORE_CACHE_DIR/lux_win7.exe.tmp.$$"
  MAC_ARM_TMP="$WIN_CORE_CACHE_DIR/lux_core_arm64.tmp.$$"
  MAC_AMD_TMP="$WIN_CORE_CACHE_DIR/lux_core_amd64.tmp.$$"
  MAC_UNI_TMP="$WIN_CORE_CACHE_DIR/lux_core_uni.tmp.$$"
  (
    cd "$ITUN_DIR"
    CGO_ENABLED=0 GOOS=windows GOARCH=amd64 "$LEGACY_GO" build -tags with_gvisor -ldflags="-s -w" -trimpath -o "$WIN_CORE_TMP_OUT" .
    CGO_ENABLED=0 GOOS=windows GOARCH=amd64 "$LEGACY_GO" build -ldflags="-s -w -H=windowsgui" -trimpath -o "$WIN7_TRAY_TMP_OUT" ./cmd/lux_win7
    CGO_ENABLED=0 GOOS=darwin GOARCH=arm64 "$LEGACY_GO" build -tags with_gvisor -ldflags="-s -w" -trimpath -o "$MAC_ARM_TMP" .
    CGO_ENABLED=0 GOOS=darwin GOARCH=amd64 "$LEGACY_GO" build -tags with_gvisor -ldflags="-s -w" -trimpath -o "$MAC_AMD_TMP" .
    lipo -create -output "$MAC_UNI_TMP" "$MAC_ARM_TMP" "$MAC_AMD_TMP"
    rm -f "$MAC_ARM_TMP" "$MAC_AMD_TMP"
  )
  [ -s "$WIN_CORE_TMP_OUT" ] || { echo "ERROR: Go cross-compile of lux_core.exe failed"; exit 1; }
  [ -s "$WIN7_TRAY_TMP_OUT" ] || { echo "ERROR: Go cross-compile of lux_win7.exe failed"; exit 1; }
  [ -s "$MAC_UNI_TMP" ] || { echo "ERROR: Go compile of universal macOS lux_core failed"; exit 1; }
  mv -f "$WIN_CORE_TMP_OUT" "$WIN_CORE_CACHED_EXE"
  mv -f "$WIN7_TRAY_TMP_OUT" "$WIN7_TRAY_CACHED_EXE"
  mv -f "$MAC_UNI_TMP" "$MAC_CORE_CACHED_BIN"
  printf '%s' "$WIN_CORE_KEY" > "$WIN_CORE_CACHE_KEY_FILE"
  CORE_DT=$(( $(date +%s) - CORE_T0 ))
  echo "==> All core binaries compiled in ${CORE_DT}s and cached ($WIN_CORE_KEY)"
fi

cp -f "$MAC_CORE_CACHED_BIN" "$REPO/assets/bin/lux_core"
chmod +x "$REPO/assets/bin/lux_core"
MAC_HASH=$(shasum -a 256 "$REPO/assets/bin/lux_core" | awk '{print $1}')
WIN_HASH=$(shasum -a 256 "$WIN_CORE_CACHED_EXE" | awk '{print $1}')
echo "==> macOS core hash: $MAC_HASH | Windows core hash: $WIN_HASH"
python3 -c "
import re
with open('$REPO/lib/core/checksum.dart') as f: c = f.read()
c = re.sub(r'windowsAmd64Checksum = \"[a-f0-9]*\"', 'windowsAmd64Checksum = \"$WIN_HASH\"', c)
c = re.sub(r'darwinAmd64Checksum = \"[a-f0-9]*\"', 'darwinAmd64Checksum = \"$MAC_HASH\"', c)
c = re.sub(r'darwinArm64Checksum = \"[a-f0-9]*\"', 'darwinArm64Checksum = \"$MAC_HASH\"', c)
with open('$REPO/lib/core/checksum.dart', 'w') as f: f.write(c)
"

# ── Step 3 & 4: Build macOS + Windows concurrently ────────────────────────
DMG_NAME="Lux-${VERSION}-macOS-universal.dmg"
WIN_INSTALLER="$REPO/dist/Lux-${VERSION}-Windows-x64-Setup.exe"
mkdir -p "$REPO/dist"

build_macos() {
  trap - ERR INT TERM
  set -euo pipefail
  local t0
  t0=$(date +%s)
  echo "==> [macOS] Building..."
  rm -f "$REPO/assets/bin/lux_core.exe" 2>/dev/null || true

  local APP="build/macos/Build/Products/Release/Lux.app"
  # Remove any stale app bundle so removed frameworks (e.g. objective_c.framework)
  # can never linger inside Lux.app/Contents/Frameworks.
  rm -rf "$APP"
  flutter build macos --release --no-pub
  # Lower LC_BUILD_VERSION minos from 12.0 -> 11.0 on the Runner executable and
  # CocoaPod plugin frameworks (already linked with -Wl,-no_fixup_chains and zero
  # macOS 12+ symbols) so one single universal DMG runs on macOS 11 Big Sur -> 26 Tahoe.
  echo "==> [macOS] Marking Mach-O binaries for macOS 11.0 Big Sur compatibility..."
  python3 - "$APP" <<'PYEOF'
import os, subprocess, sys
app = sys.argv[1]
for root, _, files in os.walk(app):
    for f in files:
        p = os.path.join(root, f)
        if os.path.islink(p): continue
        if "FlutterMacOS" in p or "App.framework" in p or "lux_core" in p: continue
        out = subprocess.run(["file", "-b", p], capture_output=True, text=True).stdout
        if "Mach-O" not in out: continue
        ot = subprocess.run(["otool", "-l", p], capture_output=True, text=True).stdout
        if "LC_DYLD_CHAINED_FIXUPS" in ot:
            print(f"WARN: {p} still has LC_DYLD_CHAINED_FIXUPS")
        subprocess.run(["vtool", "-set-build-version", "macos", "11.0", "12.0", "-replace", "-output", p, p], check=True)
PYEOF
  /usr/libexec/PlistBuddy -c "Set :LSMinimumSystemVersion 11.0" "$APP/Contents/Info.plist"
  xattr -cr "$APP"
  # Re-sign after vtool + Info.plist update (vtool invalidates Xcode's ad-hoc signature)
  codesign --force --deep --sign - "$APP" 2>/dev/null || true
  bash "$REPO/scripts/sign_and_notarize.sh" app "$APP" 2>/dev/null || true

  # Build DMG
  local DMG_STAGE="/tmp/lux-dmg-stage"
  rm -rf "$DMG_STAGE"; mkdir -p "$DMG_STAGE"
  cp -R "$APP" "$DMG_STAGE/"
  cp "$REPO/macos/install.sh" "$DMG_STAGE/"
  local SIZE_KB
  SIZE_KB=$(du -sk "$DMG_STAGE" | awk '{print $1}')
  SIZE_KB=$((SIZE_KB + 5000))
  hdiutil create -size "${SIZE_KB}k" -fs HFS+ -volname "Lux $VERSION" -ov /tmp/lux_tmp.dmg >/dev/null
  local MOUNT_DIR
  MOUNT_DIR=$(hdiutil attach /tmp/lux_tmp.dmg | grep "/Volumes" | awk -F'\t' '{print $NF}')
  cp -R "$DMG_STAGE/Lux.app" "$MOUNT_DIR/"
  cp "$DMG_STAGE/install.sh" "$MOUNT_DIR/"
  sync
  for i in 1 2 3 4 5; do
    hdiutil detach "$MOUNT_DIR" -force >/dev/null 2>&1 && break || sleep 2
  done
  rm -f "dist/$DMG_NAME"   # -ov below also overwrites, but clear it so a stale same-name DMG never blocks convert
  if [ "$CHANNEL" == "beta" ]; then
    echo "==> [macOS] Compressing beta DMG (zlib-level=1)..."
    hdiutil convert /tmp/lux_tmp.dmg -format UDZO -imagekey zlib-level=1 -ov -o "dist/$DMG_NAME" >/dev/null
  else
    echo "==> [macOS] Compressing stable DMG..."
    hdiutil convert /tmp/lux_tmp.dmg -format UDZO -ov -o "dist/$DMG_NAME" >/dev/null
  fi
  rm -f /tmp/lux_tmp.dmg; rm -rf "$DMG_STAGE"
  hdiutil verify "dist/$DMG_NAME" >/dev/null
  bash "$REPO/scripts/sign_and_notarize.sh" dmg "dist/$DMG_NAME" 2>/dev/null || true
  local dt=$(( $(date +%s) - t0 ))
  echo "==> [macOS] DMG ready in ${dt}s: dist/$DMG_NAME ($(ls -lh "dist/$DMG_NAME" | awk '{print $5}'))"
}

build_windows_github() {
  trap - ERR INT TERM
  set -euo pipefail
  local t0
  t0=$(date +%s)
  echo "==> [Windows/GitHub] Starting cloud build via GitHub Actions (windows-latest)..."

  if [ ! -f "$REPO/.github/workflows/build-windows.yml" ]; then
    echo "ERROR: missing $REPO/.github/workflows/build-windows.yml" >&2
    return 1
  fi

  local TMP_DIR
  TMP_DIR="$(mktemp -d /tmp/lux_gh_win_XXXXXX)"
  trap 'rm -rf "${TMP_DIR:-}"; trap - RETURN' RETURN

  # 0. Resolve GitHub Actions repo & remote (miguelAngelo1999/lux has Actions disabled).
  local gh_repo="miguelAngelo1999/lux-app"
  local gh_remote=""
  if git -C "$REPO" remote get-url lux-app >/dev/null 2>&1; then
    gh_remote="lux-app"
  elif git -C "$REPO" remote get-url origin >/dev/null 2>&1; then
    local origin_url
    origin_url=$(git -C "$REPO" remote get-url origin)
    if [[ "$origin_url" == *"miguelAngelo1999/lux-app"* ]]; then
      gh_remote="origin"
    fi
  fi
  if [ -z "$gh_remote" ]; then
    echo "ERROR: No git remote configured for ${gh_repo} (expected 'lux-app' or 'origin' pointing to ${gh_repo})" >&2
    return 1
  fi
  echo "==> [Windows/GitHub] Target repo: $gh_repo (git remote: $gh_remote)"

  # 1. Bundle Mac-cross-compiled Windows cores (Win7-11 lux_core.exe + lux_win7.exe)
  mkdir -p "$TMP_DIR/cores" "$TMP_DIR/dl"
  cp -f "$WIN_CORE_CACHED_EXE" "$TMP_DIR/cores/lux_core.exe"
  cp -f "$WIN7_TRAY_CACHED_EXE" "$TMP_DIR/cores/lux_win7.exe"
  (cd "$TMP_DIR/cores" && zip -j -1 -q "$TMP_DIR/lux-win-cores.zip" lux_core.exe lux_win7.exe)

  # 2. Ensure prerelease 'win-build-staging' exists, then upload core binaries BEFORE triggering workflow
  if ! gh release view win-build-staging --repo "$gh_repo" >/dev/null 2>&1; then
    local target_ref
    target_ref=$(git -C "$REPO" rev-parse --verify "${gh_remote}/rebuild/clean-base" 2>/dev/null || git -C "$REPO" rev-parse --verify origin/rebuild/clean-base 2>/dev/null || echo "main")
    echo "==> [Windows/GitHub] Creating prerelease win-build-staging (target $target_ref)..."
    gh release create win-build-staging --repo "$gh_repo" --target "$target_ref" \
      --prerelease --title "Windows Build Staging Cores" \
      --notes "Ephemeral Windows core binaries consumed by build-windows.yml" >/dev/null
  fi
  echo "==> [Windows/GitHub] Uploading lux-win-cores.zip ($WIN_HASH)..."
  gh release upload win-build-staging "$TMP_DIR/lux-win-cores.zip" --repo "$gh_repo" --clobber

  # 3. Create ephemeral commit on 'win-build-staging' without touching working tree/index/branch
  local STAGING_INDEX="$TMP_DIR/git.index"
  local META_JSON="$TMP_DIR/.win-build-meta.json"
  cat > "$META_JSON" <<EOF
{"version":"$VERSION","channel":"$CHANNEL","core_tag":"win-build-staging","core_sha256":"$WIN_HASH"}
EOF

  cp "$REPO/.git/index" "$STAGING_INDEX"
  (
    cd "$REPO"
    export GIT_INDEX_FILE="$STAGING_INDEX"
    git add -u
    if [ -f ".github/workflows/build-windows.yml" ]; then
      git add -f .github/workflows/build-windows.yml
    fi
    local meta_blob
    meta_blob=$(git hash-object -w "$META_JSON")
    git update-index --add --cacheinfo 100644 "$meta_blob" ".win-build-meta.json"
  )
  local tree_sha staging_sha
  tree_sha=$(GIT_INDEX_FILE="$STAGING_INDEX" git -C "$REPO" write-tree)
  staging_sha=$(git -C "$REPO" commit-tree "$tree_sha" -p HEAD -m "ci(win-build): build Windows $VERSION ($CHANNEL)")
  echo "==> [Windows/GitHub] Pushing staging commit ${staging_sha:0:8} to ${gh_remote}/win-build-staging..."
  git -C "$REPO" push -f "$gh_remote" "${staging_sha}:refs/heads/win-build-staging"

  # 4. Locate and watch the triggered workflow run
  echo "==> [Windows/GitHub] Waiting for workflow run..."
  local run_id="" poll_i=0
  for poll_i in $(seq 1 30); do
    run_id=$(gh run list --repo "$gh_repo" --workflow build-windows.yml \
      --commit "$staging_sha" --limit 1 --json databaseId -q '.[0].databaseId // empty' 2>/dev/null || true)
    if [ -n "$run_id" ]; then
      break
    fi
    sleep 3
  done
  if [ -z "$run_id" ]; then
    echo "ERROR: Timed out waiting for GitHub Actions run for commit $staging_sha" >&2
    return 1
  fi
  echo "==> [Windows/GitHub] Watching run $run_id (https://github.com/${gh_repo}/actions/runs/$run_id)..."
  if ! gh run watch "$run_id" --repo "$gh_repo" --interval 5 --exit-status; then
    echo "ERROR: GitHub Actions Windows build failed (run $run_id):" >&2
    gh run view "$run_id" --repo "$gh_repo" --log-failed | tail -n 60 >&2 || true
    return 1
  fi

  # 5. Download built installer artifact into dist/ via curl (avoids gh HTTP/2 proxy stalls)
  rm -f "$WIN_INSTALLER"
  mkdir -p "$TMP_DIR/dl"
  local gh_tok art_id
  gh_tok=$(gh auth token 2>/dev/null || true)
  art_id=""
  if [ -n "$gh_tok" ]; then
    art_id=$(curl -sS --max-time 20 --proxy "$PROXY" \
      -H "Authorization: Bearer $gh_tok" \
      "https://api.github.com/repos/${gh_repo}/actions/runs/${run_id}/artifacts" \
      | python3 -c "import sys,json; arts=json.load(sys.stdin).get('artifacts',[]); m=[a['id'] for a in arts if a.get('name')=='lux-windows-installer']; print(m[0] if m else '')" 2>/dev/null || true)
  fi
  if [ -n "$art_id" ]; then
    curl -sS -L --max-time 120 --proxy "$PROXY" \
      -H "Authorization: Bearer $gh_tok" \
      -o "$TMP_DIR/artifact.zip" \
      "https://api.github.com/repos/${gh_repo}/actions/artifacts/${art_id}/zip"
    unzip -oq "$TMP_DIR/artifact.zip" -d "$TMP_DIR/dl"
  else
    gh run download "$run_id" --repo "$gh_repo" -n lux-windows-installer -D "$TMP_DIR/dl"
  fi
  local dl_exe="$TMP_DIR/dl/Lux-${VERSION}-Windows-x64-Setup.exe"
  if [ ! -f "$dl_exe" ]; then
    dl_exe=$(find "$TMP_DIR/dl" -name "*.exe" -type f | head -n 1 || true)
  fi
  if [ -z "$dl_exe" ] || [ ! -f "$dl_exe" ]; then
    echo "ERROR: Downloaded artifact missing Setup .exe in $TMP_DIR/dl" >&2
    return 1
  fi
  mv -f "$dl_exe" "$WIN_INSTALLER"

  local WIN_SIZE
  WIN_SIZE=$(stat -f%z "$WIN_INSTALLER" 2>/dev/null || echo 0)
  [ "$WIN_SIZE" -ge 5000000 ] || { echo "ERROR: Windows installer is only ${WIN_SIZE} bytes — too small, aborting" >&2; return 1; }
  local dt=$(( $(date +%s) - t0 ))
  echo "==> [Windows/GitHub] Installer ready in ${dt}s: $(ls -lh "$WIN_INSTALLER" | awk '{print $5, $9}')"
}

build_windows_parallels() {
  trap - ERR INT TERM
  set -euo pipefail
  local t0
  t0=$(date +%s)
  echo "==> [Windows] Building..."
  local VM="${LUX_PARALLELS_VM:-}"
  if [ -z "$VM" ]; then
    VM=$(prlctl list -a --no-header -o name 2>/dev/null | head -n1 | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
  fi
  if [ -z "$VM" ]; then
    VM="Windows 11 (1)"
  fi

  win() {
    local cmd="$*"
    local out="" attempt=1 ec=0
    for attempt in 1 2 3 4 5; do
      ec=0
      out=$(prlctl exec "$VM" cmd /c "$cmd" 2>&1) || ec=$?
      if echo "$out" | grep -q -E "(PrlJob_|Unable to open new session|PrlVmGuest_RunProgram|Failed to get session|guest OS is not available)"; then
        echo "==> [Windows][retry $attempt] prlctl cmd transient error, waiting 2s..." >&2
        sleep 2
        continue
      fi
      echo "$out"
      return "$ec"
    done
    echo "ERROR: prlctl cmd failed after 5 attempts: $out" >&2
    echo "$out"
    return 1
  }

  win_ps_file() {
    local name="$1"
    local copied=false
    for copy_att in 1 2 3 4 5; do
      win "copy /y \"${REPO_WIN_SHARE}\\dist\\${name}\" \"C:\\lux-build\\${name}\" >nul" >/dev/null 2>&1 || true
      local chk=""
      chk=$(win "if exist \"C:\\lux-build\\${name}\" (echo FILE_EXISTS)" 2>/dev/null || true)
      if echo "$chk" | grep -q "FILE_EXISTS"; then
        copied=true
        break
      fi
      sleep 2
    done
    if [ "$copied" != "true" ]; then
      echo "ERROR: Failed to copy $name to VM after 5 attempts" >&2
      rm -f "$REPO/dist/$name"
      return 1
    fi

    local out="" attempt=1 ec=0
    for attempt in 1 2 3 4 5; do
      ec=0
      out=$(prlctl exec "$VM" powershell -NonInteractive -NoProfile -ExecutionPolicy Bypass \
        -File "C:\\lux-build\\${name}" 2>&1) || ec=$?
      if echo "$out" | grep -q -E "(PrlJob_|Unable to open new session|PrlVmGuest_RunProgram|Failed to get session|guest OS is not available)"; then
        echo "==> [Windows][retry $attempt] prlctl ps transient error, waiting 2s..." >&2
        sleep 2
        continue
      fi
      break
    done
    win "del /f /q \"C:\\lux-build\\${name}\" >nul 2>&1 & exit 0" >/dev/null 2>&1 || true
    rm -f "$REPO/dist/$name"

    # Strip CLIXML cleanly without eating valid output starting with '<'
    out=$(echo "$out" | strip_clixml)
    echo "$out"
    return "$ec"
  }

  local VM_STATUS
  VM_STATUS=$(prlctl status "$VM" 2>/dev/null | awk '{print $NF}' || echo "stopped")
  if [ "$VM_STATUS" != "running" ]; then
    echo "==> [Windows] Starting VM '$VM'..."
    prlctl start "$VM"
  fi

  echo "==> [Windows] Waiting for VM_READY (polling every 2s, up to 60s)..."
  local VM_UP=false poll_i=0
  for poll_i in $(seq 1 30); do
    if prlctl exec "$VM" cmd /c "echo VM_READY" 2>/dev/null | grep -q "VM_READY"; then
      VM_UP=true
      echo "==> [Windows] VM_READY (elapsed $(( (poll_i - 1) * 2 ))s)"
      break
    fi
    sleep 2
  done
  if [ "$VM_UP" != "true" ]; then
    echo "ERROR: Windows VM did not become ready within 60s" >&2
    return 1
  fi

  rm -f "$WIN_INSTALLER" "$REPO/dist/lux-${VERSION}-setup.exe"

  local ps_name="win_build_all.ps1"
  cat > "$REPO/dist/$ps_name" <<PSEOF
\$Version = "${VERSION}"
\$Channel = "${CHANNEL}"
\$RepoShare = "${REPO_WIN_SHARE}"
\$WinSignEnabled = \$false
PSEOF
  # Optional Windows Authenticode signing hook: only inject credentials and
  # invoke scripts/sign_windows.ps1 when LUX_WIN_SIGN_PFX is set in env.
  if [ -n "${LUX_WIN_SIGN_PFX:-}" ]; then
    local win_sign_pfx="$LUX_WIN_SIGN_PFX"
    if [ -f "$LUX_WIN_SIGN_PFX" ]; then
      if [[ "$LUX_WIN_SIGN_PFX" == "$HOME/"* ]]; then
        local pfx_rel="${LUX_WIN_SIGN_PFX#$HOME/}"
        win_sign_pfx="\\\\Mac\\Home\\${pfx_rel//\//\\}"
      else
        cp -f "$LUX_WIN_SIGN_PFX" "$REPO/dist/win_sign_cert.pfx"
        chmod 600 "$REPO/dist/win_sign_cert.pfx"
        win_sign_pfx="${REPO_WIN_SHARE}\\dist\\win_sign_cert.pfx"
      fi
    fi
    local pfx_b64 pw_b64 ts_b64
    pfx_b64=$(printf '%s' "$win_sign_pfx" | base64 | tr -d '\r\n')
    pw_b64=$(printf '%s' "${LUX_WIN_SIGN_PASSWORD:-}" | base64 | tr -d '\r\n')
    ts_b64=$(printf '%s' "${LUX_WIN_SIGN_TIMESTAMP:-}" | base64 | tr -d '\r\n')
    cat >> "$REPO/dist/$ps_name" <<PSEOF
\$WinSignEnabled = \$true
\$env:LUX_WIN_SIGN_PFX = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String("${pfx_b64}"))
\$env:LUX_WIN_SIGN_PASSWORD = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String("${pw_b64}"))
if ("${ts_b64}" -ne "") { \$env:LUX_WIN_SIGN_TIMESTAMP = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String("${ts_b64}")) }
PSEOF
  fi
  cat >> "$REPO/dist/$ps_name" <<'PSEOF'
$ErrorActionPreference = "Continue"
$ProgressPreference = "SilentlyContinue"

$env:PUB_CACHE = "C:\Users\virgoh\AppData\Local\Pub\Cache"
$env:DOTNET_CLI_TELEMETRY_OPTOUT = "1"
$env:VCPKG_DISABLE_METRICS = "1"
$env:VCToolsTelemetry = "0"
$env:VSCMD_SKIP_SENDTELEMETRY = "1"
$env:MSBUILDDISABLENODEREUSE = "1"

function Stop-LingeringBuildHelpers {
  Get-Process -Name "vctip" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
  & taskkill.exe /F /IM vctip.exe 2>$null | Out-Null
}

Stop-LingeringBuildHelpers
Remove-Item -Force "C:\lux-build\flutter_build_result.txt", "C:\lux-build\win_pipeline_result.txt" -ErrorAction SilentlyContinue

# Best-effort Defender exclusion for build workspace & Pub cache (one-time/idempotent; huge speedup on MSVC/Dart/ISCC)
try {
  $excl = @((Get-MpPreference -ErrorAction Stop).ExclusionPath)
  foreach ($ep in @("C:\lux-build", $env:PUB_CACHE)) {
    if ($ep -and ($excl -notcontains $ep)) {
      Add-MpPreference -ExclusionPath $ep -ErrorAction SilentlyContinue
    }
  }
} catch {}

# 1. Sync repo from Mac share (exclude .git, build, dist, dist2, .dart_tool, Mac-only lux_core, Mac plugin manifests)
# /A-:RHS clears read-only/hidden/system attributes ONLY on copied files (avoids slow recursive attrib over build/)
$tSync = Get-Date
Write-Host "==> [VM] Syncing lux repo via robocopy..."
& robocopy "$RepoShare" "C:\lux-build\lux" /E /A-:RHS /XD .git build dist dist2 .dart_tool /XF *.dmg *.exe pubspec.yaml pubspec.lock lux_core .flutter-plugins .flutter-plugins-dependencies /NP /NFL /NDL 2>$null
if ($LASTEXITCODE -ge 8) {
  Write-Host "ROBOCOPY_LUX_FAILED exit=$LASTEXITCODE"
  exit 1
}

# Never bundle macOS-only binaries or scripts in the Windows app/installer (~64 MB savings!)
foreach ($macAsset in @("lux_core", "com.github.igoogolx.lux.core.plist", "lux_core_launcher.sh", "lux_proxy_apply.sh", "lux_proxy_clear.sh")) {
  Remove-Item -Force "C:\lux-build\lux\assets\bin\$macAsset" -ErrorAction SilentlyContinue
  Remove-Item -Force "C:\lux-build\lux\build\windows\x64\runner\Release\data\flutter_assets\assets\bin\$macAsset" -ErrorAction SilentlyContinue
}

# Explicitly copy version-bumped / generated files to defeat any SMB timestamp skew
Copy-Item -Force "$RepoShare\pubspec.yaml" "C:\lux-build\lux\pubspec.yaml"
Copy-Item -Force "$RepoShare\lib\core\checksum.dart" "C:\lux-build\lux\lib\core\checksum.dart"
Copy-Item -Force "$RepoShare\dist-setup.iss" "C:\lux-build\lux\dist-setup.iss"
foreach ($copiedFile in @("C:\lux-build\lux\pubspec.yaml", "C:\lux-build\lux\lib\core\checksum.dart", "C:\lux-build\lux\dist-setup.iss")) {
  if (Test-Path -LiteralPath $copiedFile) { (Get-Item -LiteralPath $copiedFile -Force).Attributes = 'Normal' }
}
Write-Host ("==> [VM] Sync done in " + [math]::Round(((Get-Date) - $tSync).TotalSeconds, 1) + "s")

# 2. Copy Mac-cross-compiled cached lux_core.exe + Win7 tray lux_win7.exe
$coreShare = "$RepoShare\dist\win_lux_core.exe"
$coreDest = "C:\lux-build\lux\assets\bin\lux_core.exe"
New-Item -ItemType Directory -Force -Path "C:\lux-build\lux\assets\bin" | Out-Null
if (-not (Test-Path $coreShare)) {
  Write-Host "CORE_EXE_MISSING_ON_SHARE: $coreShare"
  exit 1
}
Copy-Item -Force $coreShare $coreDest
(Get-Item -LiteralPath $coreDest -Force).Attributes = 'Normal'
if (-not (Test-Path $coreDest) -or ((Get-Item $coreDest).Length -lt 1000000)) {
  Write-Host "CORE_EXE_COPY_FAILED"
  exit 1
}
Write-Host "==> [VM] lux_core.exe staged ($((Get-Item $coreDest).Length) bytes)"

$win7Share = "$RepoShare\dist\win_lux_win7.exe"
$win7Dir = "C:\lux-build\lux\build\windows\legacy"
$win7Dest = Join-Path $win7Dir "lux_win7.exe"
New-Item -ItemType Directory -Force -Path $win7Dir | Out-Null
if (-not (Test-Path $win7Share)) {
  Write-Host "WIN7_TRAY_MISSING_ON_SHARE: $win7Share"
  exit 1
}
Copy-Item -Force $win7Share $win7Dest
(Get-Item -LiteralPath $win7Dest -Force).Attributes = 'Normal'
Write-Host "==> [VM] lux_win7.exe staged ($((Get-Item $win7Dest).Length) bytes)"

# 3. Incremental Flutter Windows build (only re-run pub get / wipe ephemeral when Mac's pubspec.lock changed or missing)
Set-Location C:\lux-build\lux
$lockHashFile = "C:\lux-build\pubspec.lock.sha256"
$srcLockFile = "$RepoShare\pubspec.lock"
$curLockHash = if (Test-Path $srcLockFile) { (Get-FileHash $srcLockFile -Algorithm SHA256).Hash } else { "none" }
$prevLockHash = if (Test-Path $lockHashFile) { (Get-Content $lockHashFile -Raw).Trim() } else { "" }
$needPubGet = ($curLockHash -ne $prevLockHash) `
  -or (-not (Test-Path "pubspec.lock")) `
  -or (-not (Test-Path ".flutter-plugins-dependencies")) `
  -or (-not (Test-Path ".dart_tool\package_config.json")) `
  -or (-not (Test-Path "windows\flutter\ephemeral\generated_plugins.cmake"))

if ($needPubGet) {
  $tPub = Get-Date
  Write-Host "==> [VM] Dependencies changed or uninitialized - refreshing plugins and running flutter pub get --offline..."
  if (Test-Path $srcLockFile) {
    Copy-Item -Force $srcLockFile "C:\lux-build\lux\pubspec.lock"
    (Get-Item -LiteralPath "C:\lux-build\lux\pubspec.lock" -Force).Attributes = 'Normal'
  }
  foreach ($f in @(".flutter-plugins", ".flutter-plugins-dependencies")) {
    if (Test-Path $f) { (Get-Item -LiteralPath $f -Force).Attributes = 'Normal'; Remove-Item -Force $f -ErrorAction SilentlyContinue }
  }
  if (Test-Path "windows\flutter\ephemeral") { Remove-Item -Recurse -Force "windows\flutter\ephemeral" -ErrorAction SilentlyContinue }
  if (Test-Path ".dart_tool\hooks_runner") { Remove-Item -Recurse -Force ".dart_tool\hooks_runner" -ErrorAction SilentlyContinue }
  & "C:\lux-build\flutter\bin\flutter.bat" pub get --offline
  if (-not (Test-Path ".flutter-plugins-dependencies")) {
    Write-Host "FLUTTER_FAILED: pub get did not write .flutter-plugins-dependencies"
    exit 1
  }
  Set-Content -Path $lockHashFile -Value $curLockHash -NoNewline
  Write-Host ("==> [VM] pub get done in " + [math]::Round(((Get-Date) - $tPub).TotalSeconds, 1) + "s")
} else {
  Write-Host "==> [VM] pubspec.lock unchanged - keeping CMake/plugin cache for incremental build"
}

if (Test-Path "build\flutter_assets") { Remove-Item -Recurse -Force "build\flutter_assets" -ErrorAction SilentlyContinue }

$exe = "build\windows\x64\runner\Release\lux.exe"
$outLog = "C:\lux-build\flutter_stdout.log"
$errLog = "C:\lux-build\flutter_stderr.log"

function Invoke-FlutterWinBuild {
  Remove-Item -Force $outLog, $errLog -ErrorAction SilentlyContinue
  $proc = Start-Process -FilePath "cmd.exe" `
       -ArgumentList "/c","C:\lux-build\flutter\bin\flutter.bat build windows --release --no-pub > `"$outLog`" 2> `"$errLog`"" `
       -PassThru -WindowStyle Hidden
  while (-not $proc.HasExited) { Start-Sleep -Seconds 2 }
  Stop-LingeringBuildHelpers
  return $proc.ExitCode
}

$tBuild = Get-Date
Write-Host "==> [VM] Running flutter build windows --release --no-pub..."
$buildExit = Invoke-FlutterWinBuild
if ($buildExit -ne 0) {
  Write-Host "==> [VM] First build attempt exited with $buildExit - cleaning ephemeral/plugins and retrying once..."
  foreach ($f in @(".flutter-plugins", ".flutter-plugins-dependencies")) {
    if (Test-Path $f) { Remove-Item -Force $f -ErrorAction SilentlyContinue }
  }
  if (Test-Path "windows\flutter\ephemeral") { Remove-Item -Recurse -Force "windows\flutter\ephemeral" -ErrorAction SilentlyContinue }
  if (Test-Path ".dart_tool\hooks_runner") { Remove-Item -Recurse -Force ".dart_tool\hooks_runner" -ErrorAction SilentlyContinue }
  if (Test-Path "build\flutter_assets") { Remove-Item -Recurse -Force "build\flutter_assets" -ErrorAction SilentlyContinue }
  & "C:\lux-build\flutter\bin\flutter.bat" pub get --offline
  Set-Content -Path $lockHashFile -Value $curLockHash -NoNewline
  $buildExit = Invoke-FlutterWinBuild
}
if ($buildExit -ne 0) {
  if (Test-Path $outLog) { Get-Content $outLog }
  if (Test-Path $errLog) { Get-Content $errLog }
  Write-Host "FLUTTER_FAILED: build exit $buildExit"
  exit 1
}
if (-not (Test-Path $exe)) {
  Set-Content -Path "C:\lux-build\flutter_build_result.txt" -Value "FLUTTER_FAILED: no lux.exe produced" -NoNewline
  Write-Host "FLUTTER_FAILED: no lux.exe produced"
  exit 1
}
Set-Content -Path "C:\lux-build\flutter_build_result.txt" -Value "FLUTTER_OK" -NoNewline
if (Test-Path $outLog) { Get-Content $outLog | Select-Object -Last 10 }
if (Test-Path $errLog) { Get-Content $errLog | Select-Object -Last 10 }
Write-Host ("FLUTTER_OK (" + [math]::Round(((Get-Date) - $tBuild).TotalSeconds, 1) + "s)")

# 4. Bundle Visual C++ runtime next to lux.exe (app-local deployment - targeted glob avoids 15s full VS scan)
$tVcrt = Get-Date
$rel = "C:\lux-build\lux\build\windows\x64\runner\Release"
$required = @("msvcp140.dll", "vcruntime140.dll", "vcruntime140_1.dll")
$optional = @("msvcp140_1.dll", "msvcp140_2.dll", "concrt140.dll")
$src = $null
$fastDirs = Get-Item "C:\Program Files*\Microsoft Visual Studio\*\*\VC\Redist\MSVC\*\x64\Microsoft.VC*.CRT" -ErrorAction SilentlyContinue |
            Sort-Object FullName -Descending
foreach ($d in $fastDirs) {
  $ok = $true
  foreach ($n in $required) { if (-not (Test-Path (Join-Path $d.FullName $n))) { $ok = $false } }
  if ($ok) { $src = $d.FullName; break }
}
if (-not $src) {
  foreach ($root in @("C:\Program Files\Microsoft Visual Studio", "C:\Program Files (x86)\Microsoft Visual Studio")) {
    if (-not (Test-Path $root)) { continue }
    $dirs = Get-ChildItem -Path $root -Recurse -Directory -Filter "Microsoft.VC*.CRT" -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -match "\\x64\\" -and $_.FullName -notmatch "\\onecore\\" -and $_.FullName -notmatch "\\debug_nonredist\\" } |
            Sort-Object FullName -Descending
    foreach ($d in $dirs) {
      $ok = $true
      foreach ($n in $required) { if (-not (Test-Path (Join-Path $d.FullName $n))) { $ok = $false } }
      if ($ok) { $src = $d.FullName; break }
    }
    if ($src) { break }
  }
}
if (-not $src) { $src = "C:\Windows\System32" }
Write-Host ("VCRT_SRC $src (" + [math]::Round(((Get-Date) - $tVcrt).TotalSeconds, 2) + "s)")
$missing = @()
foreach ($n in $required) {
  $p = Join-Path $src $n
  if (Test-Path $p) { Copy-Item -Force $p (Join-Path $rel $n) } else { $missing += $n }
}
foreach ($n in $optional) {
  $p = Join-Path $src $n
  if (Test-Path $p) { Copy-Item -Force $p (Join-Path $rel $n) }
}
if ($missing.Count -gt 0) { Write-Host ("VCRT_MISSING " + ($missing -join ",")); exit 1 }
foreach ($n in $required) {
  if (-not (Test-Path (Join-Path $rel $n))) { Write-Host "VCRT_MISSING $n (not in Release folder)"; exit 1 }
}
Write-Host "VCRT_OK"

function Invoke-SignWindowsBinary {
  param([string]$FilePath)
  if (-not $WinSignEnabled) { return }
  $signScript = "C:\lux-build\lux\scripts\sign_windows.ps1"
  if (-not (Test-Path -LiteralPath $signScript)) {
    Write-Host "SIGN_SCRIPT_MISSING: $signScript"
    exit 1
  }
  Write-Host "==> [VM] Authenticode signing $FilePath..."
  & powershell.exe -NonInteractive -NoProfile -ExecutionPolicy Bypass -File $signScript -Target $FilePath
  if ($LASTEXITCODE -ne 0) {
    Write-Host "SIGN_FAILED ($FilePath) exit=$LASTEXITCODE"
    exit 1
  }
}

# Optional Authenticode signing of embedded binaries before packaging into installer
if ($WinSignEnabled) {
  Invoke-SignWindowsBinary (Join-Path $rel "lux.exe")
  Invoke-SignWindowsBinary (Join-Path $rel "data\flutter_assets\assets\bin\lux_core.exe")
  Invoke-SignWindowsBinary $win7Dest
}

# 5. Verify & patch dist-setup.iss, then run ISCC.exe
$issPath = "C:\lux-build\lux\dist-setup.iss"
$c = Get-Content $issPath -Raw
if ($c -match "(?i)runner\\Release") {
  Write-Host "ISS_SRC_OK"
} else {
  Write-Host "ISS_SRC_MISSING: dist-setup.iss does not reference runner\Release"
  exit 1
}

$comp = if ($Channel -eq "beta") { "lzma2/fast" } else { "lzma" }
$solid = if ($Channel -eq "beta") { "no" } else { "yes" }
$c = $c -replace 'AppVersion=[^\r\n]*', "AppVersion=$Version"
$c = $c -replace '#define MyAppVersion "[^"]*"', "#define MyAppVersion `"$Version`""
$c = $c -replace 'OutputBaseFilename=[^\r\n]*', "OutputBaseFilename=lux-$Version-setup"
$c = $c -replace 'OutputDir=[^\r\n]*', 'OutputDir=C:\lux-build\dist2'
$c = [regex]::Replace($c, '(?m)^Compression=[^\r\n]*', "Compression=$comp")
$c = [regex]::Replace($c, '(?m)^SolidCompression=[^\r\n]*', "SolidCompression=$solid")
# Strip AppMutex so Inno never blocks before InitializeSetup runs
$c = [regex]::Replace($c, '(?m)^[ \t]*AppMutex[ \t]*=[^\r\n]*\r?\n', '')
# Ensure CloseApplications=no and RestartApplications=no are active
if ($c -notmatch '(?m)^[ \t]*CloseApplications=no') {
  $c = [regex]::Replace($c, '(?m)^\[Setup\]\r?\n', "[Setup]`r`nCloseApplications=no`r`nRestartApplications=no`r`n")
}
if (Test-Path -LiteralPath $issPath) { (Get-Item -LiteralPath $issPath -Force).Attributes = 'Normal' }
$utf8Bom = New-Object System.Text.UTF8Encoding($true)
[System.IO.File]::WriteAllText($issPath, $c, $utf8Bom)

$cCheck = Get-Content $issPath -Raw
if ($cCheck -notmatch [regex]::Escape("OutputBaseFilename=lux-$Version-setup")) {
  Write-Host "ISS_PATCH_FAILED: OutputBaseFilename mismatch"
  exit 1
}
if (($cCheck -match "procedure KillLux") -and ($cCheck -match "function InitializeSetup")) {
  Write-Host "ISS_KILL_OK"
} else {
  Write-Host "ISS_KILL_MISSING"
  exit 1
}

New-Item -ItemType Directory -Force -Path "C:\lux-build\dist2" | Out-Null
Get-ChildItem "C:\lux-build\dist2\*.exe" -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue

$iscc = "C:\Program Files (x86)\Inno Setup 6.2\ISCC.exe"
if (-not (Test-Path $iscc)) {
  $iscc = "C:\Program Files (x86)\Inno Setup 6\ISCC.exe"
}
Write-Host "==> [VM] Running $iscc dist-setup.iss ($comp, SolidCompression=$solid)..."
& $iscc "C:\lux-build\lux\dist-setup.iss"
if ($LASTEXITCODE -ne 0) {
  Write-Host "ISCC_FAILED exit=$LASTEXITCODE"
  exit 1
}
$builtInstaller = "C:\lux-build\dist2\lux-$Version-setup.exe"
if (-not (Test-Path $builtInstaller)) {
  Write-Host "ISCC_FAILED: missing $builtInstaller"
  exit 1
}
Write-Host "ISCC_OK"

# Optional Authenticode signing of the built Inno Setup installer
if ($WinSignEnabled) {
  Invoke-SignWindowsBinary $builtInstaller
}

# 6. Copy built installer back to Mac share
New-Item -ItemType Directory -Force -Path "$RepoShare\dist" | Out-Null
& robocopy "C:\lux-build\dist2" "$RepoShare\dist" "lux-$Version-setup.exe" /NP /R:3 /W:5 2>$null
if ($LASTEXITCODE -ge 8) {
  Write-Host "ROBOCOPY_INSTALLER_BACK_FAILED exit=$LASTEXITCODE"
  exit 1
}

Set-Content -Path "C:\lux-build\win_pipeline_result.txt" -Value "WIN_PIPELINE_OK" -NoNewline
Write-Host "WIN_PIPELINE_OK"
PSEOF

  local WIN_OUT="" PS_EC=0
  WIN_OUT=$(win_ps_file "$ps_name") || PS_EC=$?
  rm -f "$REPO/dist/win_sign_cert.pfx" 2>/dev/null || true
  echo "$WIN_OUT"

  # Ensure no lingering vctip survives on VM
  win "taskkill /F /IM vctip.exe >nul 2>&1 & exit 0" >/dev/null 2>&1 || true

  if [ "$PS_EC" -ne 0 ] || ! echo "$WIN_OUT" | grep -q "WIN_PIPELINE_OK"; then
    local WIN_SENTINEL
    WIN_SENTINEL=$(win "type C:\\lux-build\\win_pipeline_result.txt" 2>/dev/null | tr -d '\r\n' || true)
    if [ "$WIN_SENTINEL" = "WIN_PIPELINE_OK" ]; then
      echo "WARN: prlctl stdout missed WIN_PIPELINE_OK (PS_EC=$PS_EC) but sentinel shows WIN_PIPELINE_OK — trusting sentinel"
    else
      echo "ERROR: Windows build pipeline failed (PS_EC=$PS_EC, sentinel='$WIN_SENTINEL')" >&2
      return 1
    fi
  fi

  [ -f "$REPO/dist/lux-${VERSION}-setup.exe" ] && mv -f "$REPO/dist/lux-${VERSION}-setup.exe" "$WIN_INSTALLER"
  [ -f "$WIN_INSTALLER" ] || { echo "ERROR: Windows installer not found — ISCC output missing or copy failed" >&2; return 1; }
  local WIN_SIZE
  WIN_SIZE=$(stat -f%z "$WIN_INSTALLER" 2>/dev/null || echo 0)
  [ "$WIN_SIZE" -ge 5000000 ] || { echo "ERROR: Windows installer is only ${WIN_SIZE} bytes — too small, aborting" >&2; return 1; }
  local dt=$(( $(date +%s) - t0 ))
  echo "==> [Windows] Installer ready in ${dt}s: $(ls -lh "$WIN_INSTALLER" | awk '{print $5, $9}')"
}

build_windows() {
  if [ "$LUX_WIN_BUILDER" = "github" ]; then
    build_windows_github
  elif [ "$LUX_WIN_BUILDER" = "parallels" ]; then
    build_windows_parallels
  else
    # "auto": always try local Parallels VM first, fall back to GitHub Actions if VM fails.
    if build_windows_parallels; then
      return 0
    fi
    if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
      echo "==> [Windows] Parallels VM build failed — falling back to GitHub Actions..." >&2
      build_windows_github
      return $?
    fi
    return 1
  fi
}

MACOS_LOG="/tmp/lux_build_macos.log"
WIN_LOG="/tmp/lux_build_windows.log"
: > "$MACOS_LOG"
: > "$WIN_LOG"

# Stage cached lux_core.exe & lux_win7.exe in dist/ (gitignored, excluded from robocopy & macOS bundle)
cp -f "$WIN_CORE_CACHED_EXE" "$REPO/dist/win_lux_core.exe"
cp -f "$WIN7_TRAY_CACHED_EXE" "$REPO/dist/win_lux_win7.exe"

echo "==> Starting parallel builds: macOS ($MACOS_LOG) + Windows ($WIN_LOG)..."
BUILD_T0=$(date +%s)

( build_macos ) > "$MACOS_LOG" 2>&1 &
MAC_PID=$!

( build_windows ) > "$WIN_LOG" 2>&1 &
WIN_PID=$!

MAC_EC=0
WIN_EC=0
wait "$MAC_PID" || MAC_EC=$?
wait "$WIN_PID" || WIN_EC=$?
MAC_PID=""
WIN_PID=""

rm -f "$REPO/dist/win_lux_core.exe" "$REPO/dist/win_lux_win7.exe"
BUILD_DT=$(( $(date +%s) - BUILD_T0 ))
echo "==> Parallel builds finished in ${BUILD_DT}s (macOS=$MAC_EC, Windows=$WIN_EC)"

echo "── macOS build summary ──"
tail -n 15 "$MACOS_LOG" || true
echo "── Windows build summary ──"
tail -n 25 "$WIN_LOG" || true

if [ "$MAC_EC" -ne 0 ] || [ "$WIN_EC" -ne 0 ]; then
  echo "" >&2
  [ "$MAC_EC" -ne 0 ] && echo "ERROR: macOS build failed (exit $MAC_EC). Full log: $MACOS_LOG" >&2
  [ "$WIN_EC" -ne 0 ] && echo "ERROR: Windows build failed (exit $WIN_EC). Full log: $WIN_LOG" >&2
  false
fi

[ -f "dist/$DMG_NAME" ] || { echo "ERROR: macOS DMG missing: dist/$DMG_NAME" >&2; exit 1; }
[ -f "$WIN_INSTALLER" ] || { echo "ERROR: Windows installer missing: $WIN_INSTALLER" >&2; exit 1; }

# ── Step 5: Upload BOTH platforms, then update appcast atomically ──────────
# Sequential by design: both publish_appcast.py and publish_appcast_windows.py
# read-modify-write the same appcast file (appcast.json / appcast-beta.json).
# Parallelizing them would race and clobber one platform's entry.
echo "==> Uploading both platforms (sequentially for atomic appcast updates)..."

# Upload macOS DMG
$UPLOAD_PY "$REPO/scripts/publish_appcast.py" "$VERSION" "dist/$DMG_NAME" --channel "$CHANNEL"

# Upload Windows installer
$UPLOAD_PY "$REPO/scripts/publish_appcast_windows.py" "$VERSION" "$WIN_INSTALLER" --channel "$CHANNEL"

# When publishing stable, also advance the beta channel so older beta clients
# (that only poll appcast-beta.json) receive the newer stable release too.
if [ "$CHANNEL" == "stable" ]; then
  echo "==> Advancing beta appcast to match stable $VERSION..."
  $UPLOAD_PY "$REPO/scripts/publish_appcast.py" "$VERSION" "dist/$DMG_NAME" --channel beta
  $UPLOAD_PY "$REPO/scripts/publish_appcast_windows.py" "$VERSION" "$WIN_INSTALLER" --channel beta
fi

# ── Step 5.5: Sync download page versions & SHA-256s from appcasts ────────
PAGE="$REPO/scripts/release-page/index.html"
python3 - "$PAGE" "$REPO/appcast.json" "$REPO/appcast-beta.json" <<'PYEOF'
import json, re, sys

page_path, stable_path, beta_path = sys.argv[1], sys.argv[2], sys.argv[3]
with open(stable_path, encoding="utf-8") as f:
    stable = json.load(f)
with open(beta_path, encoding="utf-8") as f:
    beta = json.load(f)
with open(page_path, encoding="utf-8") as f:
    html = f.read()

stable_ver = stable["version"]
beta_ver = beta["version"]

# Top card MUST always reflect appcast.json (stable /mac and /win downloads).
html, n_stable = re.subn(
    r'(<div class="version">)v[0-9]+\.[0-9]+\.[0-9]+(</div>)',
    rf'\g<1>v{stable_ver}\2',
    html,
    count=1,
)
assert n_stable == 1, f"Expected <div class=\"version\"> in {page_path}"

# Yellow LATEST card MUST always reflect appcast-beta.json (/mac/beta and /win/beta).
html, n_beta = re.subn(
    r'(<span class="beta-ver">)v[0-9]+\.[0-9]+\.[0-9]+(</span>)',
    rf'\g<1>v{beta_ver}\2',
    html,
    count=1,
)
assert n_beta == 1, f"Expected <span class=\"beta-ver\"> in {page_path}"

# Keep SHA-256 block synced with appcast.json & appcast-beta.json with clear labels.
checksum_block = (
    '<div class="checksums">\n'
    '      <h3>SHA-256</h3>\n'
    f'      <div class="hash"><div class="hash-label">macOS (stable v{stable_ver})</div><div class="hash-value">{stable["macOS"]["sha256"]}</div></div>\n'
    f'      <div class="hash"><div class="hash-label">Windows (stable v{stable_ver})</div><div class="hash-value">{stable["windows"]["sha256"]}</div></div>\n'
    f'      <div class="hash"><div class="hash-label">macOS (latest v{beta_ver})</div><div class="hash-value">{beta["macOS"]["sha256"]}</div></div>\n'
    f'      <div class="hash"><div class="hash-label">Windows (latest v{beta_ver})</div><div class="hash-value">{beta["windows"]["sha256"]}</div></div>\n'
    '    </div>'
)
html, n_chk = re.subn(
    r'<div class="checksums">.*?</div>\s*(?=<div class="history">)',
    checksum_block + '\n    ',
    html,
    count=1,
    flags=re.DOTALL,
)
assert n_chk == 1, f"Expected <div class=\"checksums\"> before <div class=\"history\"> in {page_path}"

with open(page_path, "w", encoding="utf-8") as f:
    f.write(html)
print(f"==> Updated index.html: stable=v{stable_ver}, latest=v{beta_ver}")
PYEOF

# ── Step 6: Commit and push ────────────────────────────────────────────────
# Remove temporary OAuth token symlink before staging git files
if [ -n "$OAUTH_TEMP_LINK" ] && [ -e "$OAUTH_TEMP_LINK" ]; then
  rm -f "$OAUTH_TEMP_LINK"
  OAUTH_TEMP_LINK=""
fi

git add pubspec.yaml lib/core/checksum.dart lib/core/core_config.dart lib/core/core_manager.dart lib/home.dart lib/const/const.dart lib/pages/proxies_page.dart lib/pages/settings_page.dart lib/widget/proxy_list_item.dart lib/widget/proxy_item_action_menu.dart lib/widget/proxy_edit_dialog.dart lib/widget/pac_rules_dialog.dart lib/util/cert_trust.dart test/cert_trust_test.dart test/pac_rules_gui_test.dart test/updater_ui_test.dart test/settings_page_reconnect_test.dart assets/translations.json scripts/release-page/index.html scripts/release_all.sh dist-setup.iss windows/packaging/exe/setup.iss lib/util/updater.dart lib/util/utils.dart render_iss.py
if [ "$CHANNEL" == "beta" ]; then
  git add appcast-beta.json 2>/dev/null || true
  git commit -m "release (beta): $VERSION"
else
  git add appcast.json appcast-beta.json 2>/dev/null || true
  git commit -m "release: $VERSION"
fi

# Release commit succeeded — remove backups and disarm error trap
rm -f "$PUBSPEC_BACKUP" "$CHECKSUM_BACKUP"
trap - ERR INT TERM

echo ""
echo "==> $VERSION released on $CHANNEL (macOS + Windows)"
echo "    push when ready: git push origin rebuild/clean-base"

# ── Step 7: Publish download page ─────────────────────────────────────────
echo "==> Publishing download page..."

# Publish to here.now if credentials exist
if [ -f "$HOME/.herenow/credentials" ]; then
  python3 - << PYEOF
import json, subprocess, os
proxy = '$PROXY'
api_key = open(os.path.expanduser('~/.herenow/credentials')).read().strip()
slug = 'bright-mustard-qghz'
index_size = os.path.getsize('$PAGE')
icon_path = '$REPO/scripts/release-page/lux-icon.png'
icon_size = os.path.getsize(icon_path)
body = json.dumps({'files': [
    {'path': 'index.html', 'size': index_size, 'contentType': 'text/html; charset=utf-8'},
    {'path': 'lux-icon.png', 'size': icon_size, 'contentType': 'image/png'}
]})
r = subprocess.run(['curl', '-sS', '-X', 'PUT', '-H', f'Authorization: Bearer {api_key}',
    '-H', 'Content-Type: application/json', '-H', 'X-HereNow-Account: lux',
    '-H', 'X-HereNow-Client: kiro/direct-api', '--proxy', proxy,
    f'https://here.now/api/v1/publish/{slug}', '-d', body], capture_output=True, text=True)
data = json.loads(r.stdout)
upload = data['upload']
for u in upload['uploads']:
    src = '$PAGE' if u['path'] == 'index.html' else icon_path
    subprocess.run(['curl', '-sS', '-X', 'PUT', '-H', f"Content-Type: {u['headers']['Content-Type']}",
        '--data-binary', f'@{src}', '--proxy', proxy, '-o', '/dev/null', u['url']], capture_output=True)
r = subprocess.run(['curl', '-sS', '-X', 'POST', '-H', f'Authorization: Bearer {api_key}',
    '-H', 'Content-Type: application/json', '-H', 'X-HereNow-Account: lux',
    '--proxy', proxy, upload['finalizeUrl'],
    '-d', json.dumps({'versionId': upload['versionId']})], capture_output=True, text=True)
result = json.loads(r.stdout)
dest = result.get('primaryUrl') or result.get('accountUrl') or 'https://download.lux.here.now'
print(f"Download page updated: {result.get('publishStatus',{}).get('state')} -> {dest}")
PYEOF
else
  echo "WARN: ~/.herenow/credentials not found, skipping download page update"
fi
