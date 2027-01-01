#!/bin/bash
# mkapp.sh — build a vkdt.app bundle using the system LunarG Vulkan SDK.
# Run from the root of your vkdt clone: bash mkapp.sh
# Differs from the CI in that no Vulkan driver is bundled; instead a wrapper
# script sets VK_ICD_FILENAMES to the KosmicKrisp driver of the LunarG system
# installation at launch.

set -euo pipefail

# ---------------------------------------------------------------------------
# Configuration — adjust if your LunarG SDK lives elsewhere
# ---------------------------------------------------------------------------
LUNARG_ICD=/usr/local/share/vulkan/icd.d/libkosmickrisp_icd.json
BREW_PREFIX=$(brew --prefix)

# ---------------------------------------------------------------------------
# Sanity checks
# ---------------------------------------------------------------------------
if [ ! -f "$LUNARG_ICD" ]; then
  echo "ERROR: LunarG ICD not found at $LUNARG_ICD"
  echo "       Set LUNARG_ICD to the correct path and re-run."
  exit 1
fi

if [ ! -f bin/vkdt ]; then
  echo "ERROR: bin/vkdt not found. Run 'make -j$(sysctl -n hw.ncpu)' first."
  exit 1
fi

# ---------------------------------------------------------------------------
# Version from git
# ---------------------------------------------------------------------------
VERSION=$(git describe --tags --always --dirty)
echo "==> Building vkdt.app  version: $VERSION"

# Update version.h to match the actual commit
echo "#define VKDT_VERSION \"$VERSION\"" > src/core/version.h

# Relink the vulkan-linked binaries with spare Mach-O header space: newer
# LunarG SDKs emit no build-time rpath, so without padding there is no room
# for install_name_tool to add the bundle rpaths below. The /usr/local/lib
# rpath lets the binaries left in bin/ find libvulkan when run in place.
echo "==> Relinking with header padding"
rm -f bin/vkdt bin/vkdt-cli bin/vkdt-fit
make -j"$(sysctl -n hw.ncpu)" LDFLAGS="-Wl,-rpath,/usr/local/lib -Wl,-headerpad_max_install_names"

APPDIR="$(pwd)/vkdt.app"
DMG_NAME="vkdt-${VERSION}-macos.dmg"

# ---------------------------------------------------------------------------
# Clean any previous attempt
# ---------------------------------------------------------------------------
rm -rf "$APPDIR" vkdt-image vkdt-image.sparsebundle "$DMG_NAME"

# ---------------------------------------------------------------------------
# Create bundle skeleton
# ---------------------------------------------------------------------------
echo "==> Creating bundle structure"
mkdir -p "$APPDIR"/Contents/MacOS
mkdir -p "$APPDIR"/Contents/Frameworks
mkdir -p "$APPDIR"/Contents/Resources

# ---------------------------------------------------------------------------
# Install vkdt into the bundle via the make install target
# ---------------------------------------------------------------------------
echo "==> Running make install"
make VKDTBIN=/tmp/dontinstall DESTDIR="$APPDIR" prefix=/Contents/MacOS install
mv "$APPDIR"/Contents/MacOS/lib/vkdt/* "$APPDIR"/Contents/MacOS/
rm -rf "$APPDIR"/Contents/MacOS/lib

# Copy icon
cp vkdt.png "$APPDIR"/Contents/Resources/vkdt.png

# ---------------------------------------------------------------------------
# Launcher wrapper — sets VK_ICD_FILENAMES and extends PATH before exec'ing
# the real binary.
# The real binary is renamed to vkdt-bin; the wrapper takes its place.
# ---------------------------------------------------------------------------
echo "==> Writing launcher wrapper"
mv "$APPDIR"/Contents/MacOS/vkdt "$APPDIR"/Contents/MacOS/vkdt-bin

# Fix the rpaths of vkdt-bin and of the command line tools (vkdt-cli etc),
# which dlopen the same modules and need to find the bundled dylibs too.
has_rpath() {
  otool -l "$1" | grep -A2 LC_RPATH | awk '/ path /{print $2}' | grep -xF "$2" > /dev/null
}

MACHO_EXES=""
for exe in "$APPDIR"/Contents/MacOS/*; do
  [ -f "$exe" ] && [ -x "$exe" ] || continue
  [[ "$(file -b "$exe")" == Mach-O* ]] || continue
  MACHO_EXES="$MACHO_EXES $exe"

  # Only the vulkan-linked binaries (vkdt-bin, vkdt-cli, vkdt-fit) load
  # modules and need rpaths; the small standalone tools need none and have
  # no header space to add one. Newer LunarG SDKs link libvulkan as
  # @rpath/libvulkan.1.dylib without emitting a build-time rpath, so select
  # by linkage rather than by an existing rpath.
  otool -L "$exe" | grep -q 'libvulkan' || continue

  # Remove the stale build-time rpath (if any), so the bundle path comes first
  if has_rpath "$exe" /usr/local/lib; then
    install_name_tool -delete_rpath /usr/local/lib "$exe"
  fi

  # Add the correct bundle-relative rpath
  install_name_tool -add_rpath @executable_path/../Frameworks "$exe"

  # Add LunarG SDK lib path as rpath for libvulkan.1.dylib
  install_name_tool -add_rpath /usr/local/lib "$exe"
done

cat > "$APPDIR"/Contents/MacOS/vkdt << EOF
#!/bin/bash
export VK_ICD_FILENAMES="${LUNARG_ICD}"
DIR="\$(cd "\$(dirname "\$0")" && pwd)"
# apps launched from Finder/Spotlight get a minimal PATH without the Homebrew
# dirs, so the bin/exiftool trampoline would not find exiftool.
export PATH="/opt/homebrew/bin:/usr/local/bin:\$PATH"
exec "\$DIR/vkdt-bin" "\$@"
EOF
chmod +x "$APPDIR"/Contents/MacOS/vkdt

# ---------------------------------------------------------------------------
# Bundle Homebrew dylib dependencies (everything except system libs)
# Same iterative otool loop as the CI, but without a Vulkan driver since we
# rely on the system LunarG installation instead.
# ---------------------------------------------------------------------------
echo "==> Bundling Homebrew dylib dependencies"
# Remembers the directory each bundled dylib was copied from, so that its
# @rpath/@loader_path references to sibling libs can be resolved later
# (e.g. libjxl -> @rpath/libjxl_cms).
ORIGINS=$(mktemp -d)
for i in $(seq 1 20); do
  found=0
  for exe in $MACHO_EXES \
             $(find "$APPDIR" -type f \( -name "*.dylib" -o -name "*.so" \)); do
    [[ "$exe" == *rawloader-c* ]] && continue
    for lib in $(otool -L "$exe" 2>/dev/null | grep '(' | awk '{print $1}'); do
      name=$(basename "$lib")
      [[ "$name" == "" ]] && continue
      src="$lib"
      if [[ "$lib" == @rpath/* ]] || [[ "$lib" == @loader_path/* ]]; then
        # Relative reference: only follow it for dylibs we bundled ourselves
        # and whose target is not in the bundle yet.
        [ -f "$APPDIR/Contents/Frameworks/$name" ] && continue
        [ -f "$ORIGINS/$(basename "$exe")" ]        || continue
        origin=$(cat "$ORIGINS/$(basename "$exe")")
        src="$origin/${lib#@*/}"
        [ -f "$src" ] || src="$origin/$name"
        [ -f "$src" ] || src="$BREW_PREFIX/lib/$name"
        [ -f "$src" ] || continue
      else
        [[ "$lib" == /* ]]           || continue
        [[ "$lib" == /*libSystem* ]] && continue
        # Accept both Homebrew prefix and legacy /usr/local
        { [[ "$lib" == "$BREW_PREFIX"/* ]] || [[ "$lib" == /usr/local/* ]]; } || continue
      fi
      echo "    bundling: $name  (from $exe)"
      if [[ "$lib" != "@rpath/$name" ]]; then
        install_name_tool -change "$lib" "@rpath/$name" "$exe"
      fi
      if [ ! -f "$APPDIR/Contents/Frameworks/$name" ]; then
        cp -L "$src" "$APPDIR/Contents/Frameworks/$name"
        dirname "$src" > "$ORIGINS/$name"
        found=1
      fi
    done
  done
  [ "$found" = "0" ] && echo "    dylib closure complete after iteration $i" && break
done
rm -rf "$ORIGINS"

# ---------------------------------------------------------------------------
# Info.plist
# ---------------------------------------------------------------------------
echo "==> Writing Info.plist"
cat > "$APPDIR"/Contents/Info.plist << EOM
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>English</string>
  <key>CFBundleExecutable</key>
  <string>vkdt</string>
  <key>CFBundleIconFile</key>
  <string>vkdt.png</string>
  <key>CFBundleIdentifier</key>
  <string>org.vkdt</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>vkdt</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleSignature</key>
  <string>vkdt</string>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeRole</key>
      <string>Viewer</string>
      <key>LSItemContentTypes</key>
      <array>
        <string>public.image</string>
        <string>public.directory</string>
      </array>
    </dict>
  </array>
</dict>
</plist>
EOM

# ---------------------------------------------------------------------------
# Ad-hoc codesign (required even for local builds on modern macOS)
# ---------------------------------------------------------------------------
echo "==> Codesigning"
cat > /tmp/vkdt-entitlements.plist << EOM
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>com.apple.security.cs.disable-library-validation</key>
  <true/>
</dict>
</plist>
EOM

find "$APPDIR" -type f -exec codesign -f -s - \
  --entitlements /tmp/vkdt-entitlements.plist -o runtime {} \;
codesign -f -s - --entitlements /tmp/vkdt-entitlements.plist -o runtime "$APPDIR"

# ---------------------------------------------------------------------------
# DMG
# ---------------------------------------------------------------------------
echo "==> Creating DMG: $DMG_NAME"
mkdir vkdt-image
mv "$APPDIR" vkdt-image/vkdt.app
# hdiutil create -srcfolder vkdt-image -format UDSB vkdt-image.sparsebundle
# hdiutil convert vkdt-image.sparsebundle -format ULMO -o "$DMG_NAME"
diskutil image create from -format ULMO vkdt-image "$DMG_NAME"
# rm -rf vkdt-image vkdt-image.sparsebundle

echo ""
echo "==> Done: $DMG_NAME"
echo "    Drag vkdt.app from the DMG into /Applications."
echo "    Requires LunarG Vulkan SDK at: $LUNARG_ICD"
