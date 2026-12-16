#!/usr/bin/env bash
# Build the desktop app and install it locally, replacing any existing copy.
# Picks the install method from the host OS: macOS unpacks the .app into
# /Applications, Linux drops the AppImage in ~/Applications (override with
# T3_APPIMAGE_DIR) and registers a desktop entry under ~/.local/share.
# Skips the build with --skip-build to just reinstall the most recent
# release/ artifact.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

# Set by the build and install paths. The trap outlives the function that fills
# it in, so this cannot be a local.
WORK_DIR=""
cleanup() {
  if [ -n "$WORK_DIR" ]; then
    rm -rf "$WORK_DIR"
  fi
}
trap cleanup EXIT

# FleetFizz passes the same artifact directory contract to both commands. Never
# fall back to a target-side build or the latest ZIP from a previous checkout.
fleet_macos() {
  local mode="$1"
  local artifacts="${FLEETFIZZ_ARTIFACTS:?Missing FleetFizz artifact directory}"
  local team="${T3CODE_APPLE_TEAM_ID:?Set the expected Developer ID team}"
  if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 || ! "$team" =~ ^[A-Z0-9]{10}$ ]]; then
    echo "Fleet builds require an Apple silicon Mac and a 10-character Apple team ID." >&2
    return 1
  fi

  local archive="$artifacts/T3-Code-arm64.zip"
  local zip_path="$archive"
  if [ "$mode" = --fleet-build ]; then
    : "${T3CODE_MAC_SIGNING_IDENTITY:?Set the Developer ID Application identity}"
    WORK_DIR="$(mktemp -d)"
    T3CODE_DESKTOP_SIGNED=false T3CODE_MAC_NOTARY_PROFILE="" \
      pnpm dist:desktop:artifact --platform mac --target zip --arch arm64 --output-dir "$WORK_DIR"
    local archives=("$WORK_DIR"/T3-Code-*-arm64.zip)
    if [ "${#archives[@]}" -ne 1 ] || [ ! -f "${archives[0]}" ]; then
      echo "Expected exactly one arm64 ZIP from the desktop build." >&2
      return 1
    fi
    zip_path="${archives[0]}"
  else
    WORK_DIR="$(mktemp -d /Applications/.t3-install.XXXXXXXX)"
  fi

  ditto -xk "$zip_path" "$WORK_DIR/unpacked"
  local apps=("$WORK_DIR/unpacked/"*.app)
  local app="${apps[0]}"
  local plist="$app/Contents/Info.plist"
  if [[ "${#apps[@]}" -ne 1 || ! -d "$app" || -L "$app" ||
    "$(plutil -extract CFBundleIdentifier raw "$plist")" != com.t3tools.t3code ]]; then
    echo "Expected a single T3 Code app in $zip_path." >&2
    return 1
  fi
  # Nightly builds override the manifest name. Match the archive folder to the signed executable.
  local app_name
  app_name="$(plutil -extract CFBundleExecutable raw "$plist")"
  if [[ "${app##*/}" != "$app_name.app" ||
    ( "$app_name" != "T3 Code (Nightly)" && "$app_name" != "$(node -p 'require("./apps/desktop/package.json").productName')" ) ]]; then
    echo "Unexpected T3 Code bundle name in $zip_path." >&2
    return 1
  fi
  codesign --verify --deep --strict --all-architectures \
    -R="identifier \"com.t3tools.t3code\" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$team\"" "$app"
  lipo -verify_arch arm64 "$app/Contents/MacOS/$app_name"

  if [ "$mode" = --fleet-build ]; then
    cp "$zip_path" "$archive"
    return
  fi

  local dest="/Applications/$app_name.app"
  # Swap on the same volume so an interruption cannot leave the install path empty.
  if [ -e "$dest" ]; then
    swift -e 'import Darwin
      if renamex_np(CommandLine.arguments[1], CommandLine.arguments[2], UInt32(RENAME_SWAP)) != 0 {
        perror("Could not swap app bundles")
        exit(1)
      }' "$app" "$dest"
  else
    mv "$app" "$dest"
  fi
  echo "Installed to $dest"
}

if [ "$#" -eq 1 ] && [[ "$1" = --fleet-build || "$1" = --fleet-install ]]; then
  fleet_macos "$1"
  exit 0
fi

SKIP_BUILD=false
for arg in "$@"; do
  case "$arg" in
    --skip-build) SKIP_BUILD=true ;;
    *)
      echo "Unknown argument: $arg" >&2
      exit 1
      ;;
  esac
done

# The build signs with a stable identity so macOS keeps the Local Network
# grant across rebuilds (docs/operations/00_development.md#local-macos-signing).
# Without one it falls back to ad-hoc, so the first run on a Mac creates
# "T3 Code Local Signing" in the System keychain, the only keychain a
# Tailscale SSH session searches, so local and remote builds sign alike.
ensure_signing_identity() {
  local name="T3 Code Local Signing"
  local system_keychain="/Library/Keychains/System.keychain"

  if [ -n "${T3CODE_MAC_NOTARY_PROFILE:-}" ] || [ -n "${T3CODE_MAC_SIGNING_IDENTITY:-}" ] ||
    security find-identity -v -p codesigning | grep -qE "\"($name|Developer ID Application:.*)\""; then
    return
  fi

  # A second certificate would reset the grant, so an existing identity this
  # session cannot use (over Tailscale SSH, the login keychain is out of reach)
  # is never replaced.
  if security find-certificate -c "$name" "$HOME/Library/Keychains/login.keychain-db" >/dev/null 2>&1; then
    echo "\"$name\" is in the login keychain but is not a valid code signing identity here." >&2
    echo "Tailscale SSH sessions search only the System keychain. Copy it there once, at this Mac:" >&2
    echo "  1. Keychain Access > My Certificates: export \"$name\" to ~/t3.p12" >&2
    echo "  2. sudo security import ~/t3.p12 -k $system_keychain -P '<password>' -T /usr/bin/codesign && rm ~/t3.p12" >&2
    exit 1
  fi

  # Creating it needs sudo, which needs a terminal.
  if [ ! -t 0 ]; then
    echo "No \"$name\" code signing identity. Run this script once in a terminal on this Mac to create it." >&2
    exit 1
  fi

  echo "Creating self-signed code signing certificate \"$name\" in the System keychain (asks for your password)..."
  WORK_DIR="$(mktemp -d)"
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -keyout "$WORK_DIR/key.pem" -out "$WORK_DIR/cert.pem" \
    -subj "/CN=$name" \
    -addext "basicConstraints=critical,CA:false" \
    -addext "keyUsage=critical,digitalSignature" \
    -addext "extendedKeyUsage=critical,codeSigning" >/dev/null 2>&1
  # Legacy PKCS#12 encryption: the keychain importer rejects OpenSSL 3's default.
  # macOS's bundled LibreSSL already writes it and has no -legacy flag.
  local legacy_flag=""
  if openssl version | grep -q '^OpenSSL [3-9]'; then
    legacy_flag="-legacy"
  fi
  openssl pkcs12 -export $legacy_flag -passout pass:local \
    -inkey "$WORK_DIR/key.pem" -in "$WORK_DIR/cert.pem" -out "$WORK_DIR/identity.p12"
  # -T lets codesign, and only codesign, use the private key without prompting.
  sudo security import "$WORK_DIR/identity.p12" -k "$system_keychain" -P local \
    -T /usr/bin/codesign >/dev/null
  sudo security add-trusted-cert -d -r trustRoot -p codeSign -k "$system_keychain" "$WORK_DIR/cert.pem"

  if ! security find-identity -v -p codesigning | grep -q "\"$name\""; then
    echo "Certificate was imported but is not a valid code signing identity." >&2
    exit 1
  fi
}

install_macos() {
  if [ "$SKIP_BUILD" = false ]; then
    ensure_signing_identity
    pnpm dist:desktop:dmg:arm64
  fi

  local zip_path
  zip_path="$(ls -t release/T3-Code-*-arm64.zip 2>/dev/null | head -n 1 || true)"
  if [ -z "$zip_path" ]; then
    echo "No release/T3-Code-*-arm64.zip found. Run without --skip-build first." >&2
    exit 1
  fi

  set +o pipefail
  local app_name
  app_name="$(unzip -Z1 "$zip_path" | head -n 1 | cut -d/ -f1)"
  set -o pipefail
  # An empty or unexpected name would point rm -rf at /Applications itself.
  case "$app_name" in
    *.app) ;;
    *)
      echo "Could not read an app bundle name from $zip_path." >&2
      exit 1
      ;;
  esac
  local dest="/Applications/$app_name"

  echo "Installing $app_name from $(basename "$zip_path")..."

  if [ -d "$dest" ]; then
    rm -rf "$dest"
  fi

  ditto -xk "$zip_path" /Applications/
  xattr -cr "$dest"

  echo "Installed to $dest"
}

install_linux() {
  local arch
  case "$(uname -m)" in
    x86_64) arch=x64 ;;
    aarch64 | arm64) arch=arm64 ;;
    *)
      echo "Unsupported architecture: $(uname -m)" >&2
      exit 1
      ;;
  esac

  if [ "$SKIP_BUILD" = false ]; then
    # dist:desktop:linux pins x64, so drive the builder directly to cover arm64.
    node scripts/build-desktop-artifact.ts --platform linux --target AppImage --arch "$arch"
  fi

  # electron-builder renders ${arch} as the AppImage spelling (x86_64), which
  # does not match the --arch flag, so match on extension and take the newest.
  local appimage
  appimage="$(ls -t release/T3-Code-*.AppImage 2>/dev/null | head -n 1 || true)"
  if [ -z "$appimage" ]; then
    echo "No release/T3-Code-*.AppImage found. Run without --skip-build first." >&2
    exit 1
  fi

  # ~/Applications is the AppImage convention on atomic Fedora desktops like
  # Bluefin. Everything here lands under $HOME, which is /var/home, so it
  # survives image updates and rebases -- unlike anything layered into /usr.
  local app_dir="${T3_APPIMAGE_DIR:-$HOME/Applications}"
  local data_dir="${XDG_DATA_HOME:-$HOME/.local/share}"
  local desktop_dir="$data_dir/applications"
  local icon_dir="$data_dir/icons"
  # A version-free filename keeps the desktop entry and the t3code:// handler
  # the app registers at startup pointing at a path that survives a rebuild.
  local dest="$app_dir/T3-Code.AppImage"

  mkdir -p "$app_dir" "$desktop_dir" "$icon_dir"

  echo "Installing $(basename "$appimage") to $dest..."

  # Stage then rename so a running instance keeps its current inode rather
  # than having the mounted image truncated underneath it.
  cp "$appimage" "$dest.new"
  chmod 755 "$dest.new"
  mv -f "$dest.new" "$dest"

  WORK_DIR="$(mktemp -d)"

  # The AppImage already carries the entry electron-builder generated, with the
  # channel-correct Name, StartupWMClass and the x-scheme-handler MimeTypes.
  # Reuse it instead of restating that metadata here, where it would drift.
  (cd "$WORK_DIR" && "$dest" --appimage-extract '*.desktop' >/dev/null && "$dest" --appimage-extract '*.png' >/dev/null)

  local src_desktop
  src_desktop="$(ls "$WORK_DIR"/squashfs-root/*.desktop 2>/dev/null | head -n 1 || true)"
  if [ -z "$src_desktop" ]; then
    echo "Could not extract a desktop entry from $dest." >&2
    exit 1
  fi

  local icon_name
  icon_name="$(sed -n 's/^Icon=//p' "$src_desktop" | head -n 1)"

  # The icon at the image root is a symlink into usr/share/icons and the
  # extract patterns do not match across directories, so the first pass only
  # produced a dangling link. Resolve it and pull the target out separately.
  local src_icon="$WORK_DIR/squashfs-root/$icon_name.png"
  if [ -L "$src_icon" ] && [ ! -f "$src_icon" ]; then
    local icon_rel
    icon_rel="$(readlink "$src_icon")"
    (cd "$WORK_DIR" && "$dest" --appimage-extract "$icon_rel" >/dev/null)
  fi
  if [ ! -f "$src_icon" ]; then
    echo "Could not extract an icon from $dest." >&2
    exit 1
  fi

  local icon_path="$icon_dir/$icon_name.png"
  install -m 644 "$src_icon" "$icon_path"

  # Exec runs AppRun, which only exists inside the mounted image, and Icon
  # names a theme entry we never install, so both become absolute paths here.
  # Only the program token is replaced: the arguments carry --no-sandbox,
  # which Electron needs because its SUID helper cannot work from squashfs.
  local desktop_path="$desktop_dir/$icon_name.desktop"
  sed -e "s|^Exec=[^ ]*|Exec=\"$dest\"|" \
    -e "s|^Icon=.*|Icon=$icon_path|" \
    "$src_desktop" >"$desktop_path"

  if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database "$desktop_dir" || true
  fi

  echo "Installed to $dest"
  echo "Desktop entry: $desktop_path"
}

case "$(uname -s)" in
  Darwin) install_macos ;;
  Linux) install_linux ;;
  *)
    echo "Unsupported platform: $(uname -s)" >&2
    exit 1
    ;;
esac
