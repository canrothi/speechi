#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

VERSION="1.3"
BUNDLE_ID="app.speechi.mac"  # macOS ties the permissions and the saved settings to this name
MACOS_MIN="14.0"

INSTALL=true
DMG=false
case "${1:-}" in
    "") ;;
    --no-install) INSTALL=false ;;
    --dmg) INSTALL=false; DMG=true ;;
    *) echo "Usage: $0 [--no-install | --dmg]" >&2; exit 2 ;;
esac

APP="$ROOT/Speechi.app"
CONTENTS="$APP/Contents"
MACOS="$CONTENTS/MacOS"
RESOURCES="$CONTENTS/Resources"

echo "Building Speechi.app..."

# Clean only this project's build bundle.
[[ "$APP" == "$ROOT/Speechi.app" ]] || { echo "Unsafe build path: $APP" >&2; exit 1; }
rm -rf -- "$APP"

# Native Whisper engine: whisper.cpp v1.9.5 + Metal, linked with the C shim into one dylib.
# Source and build products live outside the repo and are reused until the pin or the shim changes.
WHISPER_TAG="v1.9.5"
WHISPER_COMMIT="d1be6fde11ac6e0407606b4e42fe72d34add8037"
BUILD_CACHE="${SPEECHI_BUILD_CACHE:-$HOME/.speechi/build}"
WHISPER_SRC="$BUILD_CACHE/whisper.cpp"
WHISPER_BUILD="$BUILD_CACHE/whisper.cpp-build"
DYLIB_NAME="libspeechi_whisper.dylib"
DYLIB="$BUILD_CACHE/$DYLIB_NAME"
SHIM="$ROOT/engine/speechi_whisper.c"
STAMP="$BUILD_CACHE/$DYLIB_NAME.stamp"
# GGML_NATIVE=OFF: otherwise ggml uses instructions of this Mac's chip that an older Apple chip does not have.
WHISPER_FLAGS="-DCMAKE_OSX_DEPLOYMENT_TARGET=$MACOS_MIN -DGGML_NATIVE=OFF"
# Otherwise the messages of ggml name the folders of the Mac it was built on, and with them its user.
NO_PATHS="\"-ffile-prefix-map=$BUILD_CACHE/=\""
WANT_STAMP="$WHISPER_COMMIT $(shasum -a 256 "$SHIM" | cut -d' ' -f1) $WHISPER_FLAGS no-paths"

if [[ ! -f "$DYLIB" || ! -f "$STAMP" || "$(cat "$STAMP")" != "$WANT_STAMP" ]]; then
    command -v cmake >/dev/null || { echo "cmake is required (brew install cmake)" >&2; exit 1; }
    mkdir -p "$BUILD_CACHE"
    if [[ "$(git -C "$WHISPER_SRC" rev-parse HEAD 2>/dev/null || true)" != "$WHISPER_COMMIT" ]]; then
        echo "Fetching whisper.cpp $WHISPER_TAG..."
        rm -rf -- "$WHISPER_SRC" "$WHISPER_BUILD"
        mkdir -p "$WHISPER_SRC"
        git -C "$WHISPER_SRC" init -q
        git -C "$WHISPER_SRC" fetch -q --depth 1 https://github.com/ggml-org/whisper.cpp "$WHISPER_COMMIT"
        git -C "$WHISPER_SRC" checkout -q FETCH_HEAD
        [[ "$(git -C "$WHISPER_SRC" rev-parse HEAD)" == "$WHISPER_COMMIT" ]] || { echo "whisper.cpp commit mismatch" >&2; exit 1; }
    fi
    echo "Building whisper.cpp (Metal)..."
    cmake -S "$WHISPER_SRC" -B "$WHISPER_BUILD" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
        -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON \
        -DWHISPER_BUILD_EXAMPLES=OFF -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_SERVER=OFF \
        "-DCMAKE_C_FLAGS=$NO_PATHS" "-DCMAKE_CXX_FLAGS=$NO_PATHS" $WHISPER_FLAGS >/dev/null
    cmake --build "$WHISPER_BUILD" -j "$(sysctl -n hw.ncpu)" --config Release >/dev/null
    STATIC_LIBS=()
    while IFS= read -r lib; do STATIC_LIBS+=("$lib"); done < <(find "$WHISPER_BUILD" -name '*.a' | sort)
    [[ ${#STATIC_LIBS[@]} -gt 0 ]] || { echo "whisper.cpp build produced no static libraries" >&2; exit 1; }
    echo "Linking $DYLIB_NAME..."
    clang -O2 -dynamiclib -arch arm64 "-mmacosx-version-min=$MACOS_MIN" -I "$WHISPER_SRC/include" -I "$WHISPER_SRC/ggml/include" \
        "$SHIM" "${STATIC_LIBS[@]}" -install_name "@rpath/$DYLIB_NAME" \
        -framework Accelerate -framework Metal -framework Foundation -framework MetalKit -lc++ -o "$DYLIB"
    echo "$WANT_STAMP" > "$STAMP"
fi

# TinyASR (GPL-3.0-or-later) with its Turkish model. An app with it inside is under the GPL as a whole when it is given to others
# (THIRD_PARTY_NOTICES.md). Without cargo the app is built without it.
TINYASR_COMMIT="39021c5372df3d311c9968583c60331e03ab097b"
TINYASR_SRC="$BUILD_CACHE/tinyasr"
TINYASR_OUT="$BUILD_CACHE/tinyasr-out"
WANT_TINYASR="3 $TINYASR_COMMIT $MACOS_MIN"
WITH_TINYASR=false
if command -v cargo >/dev/null; then WITH_TINYASR=true; else echo "Without TinyASR: cargo (Rust) is not installed."; fi

if $WITH_TINYASR && [[ "$(cat "$TINYASR_OUT/stamp" 2>/dev/null || true)" != "$WANT_TINYASR" ]]; then
    echo "Building TinyASR..."
    rm -rf -- "$TINYASR_SRC" "$TINYASR_OUT"
    mkdir -p "$TINYASR_OUT"
    git clone -q --filter=blob:none --no-checkout https://github.com/dkaraush/tinyasr.git "$TINYASR_SRC"
    # The models of the other languages are more than 1 GB.
    git -C "$TINYASR_SRC" sparse-checkout set --no-cone '/*' '!/models/' '/models/tr-az.tzf.gz' '/models/silero_vad.onnx.gz'
    git -C "$TINYASR_SRC" checkout -q "$TINYASR_COMMIT"
    MACOSX_DEPLOYMENT_TARGET="$MACOS_MIN" cargo build -q --release --features c-api \
        --manifest-path "$TINYASR_SRC/Cargo.toml" --target-dir "$TINYASR_SRC/target"
    # -S: without the list of object files, which names the folders of the Mac it was built on, and with them its user.
    # Linked by clang: macOS does not load the library that cargo links itself, after install_name_tool ("mis-aligned LINKEDIT").
    clang -dynamiclib -arch arm64 "-mmacosx-version-min=$MACOS_MIN" "-Wl,-force_load,$TINYASR_SRC/target/release/libtinyasr.a" -Wl,-S \
        -install_name "@rpath/libspeechi_tinyasr.dylib" -o "$TINYASR_OUT/libspeechi_tinyasr.dylib"
    for file in tr-az.tzf silero_vad.onnx; do gunzip -c "$TINYASR_SRC/models/$file.gz" > "$TINYASR_OUT/$file"; done
    cp "$TINYASR_SRC/LICENSE" "$TINYASR_OUT/TinyASR-LICENSE.txt"
    echo "$WANT_TINYASR" > "$TINYASR_OUT/stamp"
fi

# The app's own Python: python-build-standalone with engine/requirements-app.txt, reused until a pin or this section changes.
PYTHON_URL="https://github.com/astral-sh/python-build-standalone/releases/download/20261215/cpython-3.12.16%2B20261215-aarch64-apple-darwin-install_only_stripped.tar.gz"
PYTHON_SHA="608715a9847420a9928bdf8d2fb8138b85fdd688880a5f957c25513160597255"
PYTHON_TAR="$BUILD_CACHE/python-$PYTHON_SHA.tar.gz"
PYTHON_DIR="$BUILD_CACHE/python"
PYTHON_STAMP="$BUILD_CACHE/python.stamp"
WANT_PYTHON="3 $PYTHON_SHA $(shasum -a 256 engine/requirements-app.txt | cut -d' ' -f1) $MACOS_MIN"

if [[ ! -d "$PYTHON_DIR" || ! -f "$PYTHON_STAMP" || "$(cat "$PYTHON_STAMP")" != "$WANT_PYTHON" ]]; then
    echo "Preparing the app's Python..."
    mkdir -p "$BUILD_CACHE"
    [[ -f "$PYTHON_TAR" ]] || { curl -fsSL -o "$PYTHON_TAR.part" "$PYTHON_URL"; mv "$PYTHON_TAR.part" "$PYTHON_TAR"; }
    [[ "$(shasum -a 256 "$PYTHON_TAR" | cut -d' ' -f1)" == "$PYTHON_SHA" ]] || { rm -f -- "$PYTHON_TAR"; echo "Python checksum mismatch" >&2; exit 1; }
    rm -rf -- "$PYTHON_DIR" "$PYTHON_STAMP"
    tar -xzf "$PYTHON_TAR" -C "$BUILD_CACHE"
    LIB="$PYTHON_DIR/lib/python3.12"
    # --platform: packages for the oldest macOS we support, not for the one of this Mac.
    "$PYTHON_DIR/bin/python3.12" -I -B -m pip install -q --isolated --disable-pip-version-check --no-deps --only-binary :all: \
        --platform "macosx_${MACOS_MIN/./_}_arm64" --target "$LIB/site-packages" -r engine/requirements-app.txt
    # Never used by the engine.
    (cd "$PYTHON_DIR" && rm -rf -- include share bin/2to3* bin/idle* bin/pip* bin/pydoc* bin/*-config \
        lib/itcl* lib/libtcl* lib/tcl* lib/tk* lib/thread* lib/pkgconfig lib/libpython*)
    (cd "$LIB" && rm -rf -- idlelib tkinter turtledemo turtle.py lib2to3 pydoc_data ensurepip test config-3.12-darwin site-packages/pip site-packages/pip-*.dist-info \
        lib-dynload/_tkinter* lib-dynload/_xxtestfuzz* lib-dynload/xxsubtype* site-packages/bin \
        site-packages/_sounddevice_data/portaudio-binaries/*.dll)  # PortAudio for Windows
    find "$LIB" -type d -name tests -prune -exec rm -rf -- {} +
    # Compiled now, and never checked against the source's date: running the app must not write into its bundle.
    "$PYTHON_DIR/bin/python3.12" -I -m compileall -qf --invalidation-mode unchecked-hash -s "$LIB" -p python3.12 "$LIB"
    echo "$WANT_PYTHON" > "$PYTHON_STAMP"
fi

# Compile
swiftc -O -target "arm64-apple-macosx$MACOS_MIN" -o speechi_bin app/*.swift \
    -framework AppKit -framework ApplicationServices -framework ScreenCaptureKit -framework Vision

# Create bundle
mkdir -p "$MACOS" "$RESOURCES"
mv speechi_bin "$MACOS/Speechi"
cp engine/speechi_engine.py "$RESOURCES/"
cp "$DYLIB" "$RESOURCES/$DYLIB_NAME"
cp -R "$PYTHON_DIR" "$RESOURCES/python"
cp assets/AppIcon.icns assets/menubar_icon_dark.png "$RESOURCES/"
# The licences of what is inside ask for their text; the Python packages bring theirs along.
cp -R packaging/licenses "$RESOURCES/licenses"
cp LICENSE THIRD_PARTY_NOTICES.md "$RESOURCES/licenses/"
if $WITH_TINYASR; then
    cp "$TINYASR_OUT/libspeechi_tinyasr.dylib" "$TINYASR_OUT/tr-az.tzf" "$TINYASR_OUT/silero_vad.onnx" "$RESOURCES/"
    cp "$TINYASR_OUT/TinyASR-LICENSE.txt" "$RESOURCES/licenses/"
fi

# Info.plist
cat > "$CONTENTS/Info.plist" << PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>Speechi</string>
    <key>CFBundleDisplayName</key>
    <string>Speechi</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleVersion</key>
    <string>$VERSION</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleExecutable</key>
    <string>Speechi</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSMinimumSystemVersion</key>
    <string>$MACOS_MIN</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>Speechi needs microphone access to record speech for transcription.</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>Speechi needs accessibility to detect hotkeys and paste text.</string>
</dict>
</plist>
PLIST

# Every program and library in the bundle: each is signed on its own, and each must run on the oldest macOS we support.
MACHO=()
while IFS= read -r file; do MACHO+=("$file"); done < <(find "$APP" -type f -exec file --separator '|' {} + | grep -E '\| *Mach-O' | sed -E 's/( \(for architecture [a-z0-9_]+\))?\|.*//' | sort -u)
[[ ${#MACHO[@]} -gt 0 ]] || { echo "No Mach-O files found in $APP" >&2; exit 1; }
for file in "${MACHO[@]}"; do
    for version in $(otool -l "$file" | awk '/ minos /{print $2} /LC_VERSION_MIN_MACOSX/{old=1} old && $1 == "version"{print $2; old=0}'); do
        [[ "${version%%.*}" -le "${MACOS_MIN%%.*}" ]] || { echo "$file needs macOS $version" >&2; exit 1; }
    done
done

# Sign, so that the macOS permissions survive a new build: with $SPEECHI_SIGN_IDENTITY (a name or hash that `security find-identity`
# lists), or with a certificate of your own in ~/.speechi/signing (cert.pem, its keychain and the password of that), otherwise ad hoc.
SIGN_DIR="$HOME/.speechi/signing"
SIGN_KEYCHAIN="$SIGN_DIR/speechi-signing.keychain-db"
SIGN_ID="${SPEECHI_SIGN_IDENTITY:-}"
if [[ -z "$SIGN_ID" && -f "$SIGN_KEYCHAIN" ]]; then
    SIGN_ID="$(openssl x509 -in "$SIGN_DIR/cert.pem" -outform DER | shasum -a 1 | cut -d' ' -f1 | tr a-f A-F)"
    security unlock-keychain -p "$(cat "$SIGN_DIR/keychain-password")" "$SIGN_KEYCHAIN"
    # codesign finds an identity only in the keychain search list: ours is in it while this script signs, no longer.
    KEYCHAINS=()
    while IFS= read -r line; do KEYCHAINS+=("$line"); done < <(security list-keychains -d user | sed -E 's/^ *"(.*)"$/\1/')
    [[ ${#KEYCHAINS[@]} -gt 0 ]] || { echo "The keychain search list could not be read" >&2; exit 1; }
    if [[ " ${KEYCHAINS[*]} " != *"/speechi-signing.keychain-db "* ]]; then
        trap 'security list-keychains -d user -s "${KEYCHAINS[@]}"' EXIT
        security list-keychains -d user -s "${KEYCHAINS[@]}" "$SIGN_KEYCHAIN"
    fi
fi
if [[ -z "$SIGN_ID" ]]; then
    SIGN_ID="-"
    echo "Signing ad hoc (no certificate): the app works, but macOS asks for its permissions again after every new build." >&2
fi
codesign --force --sign "$SIGN_ID" "${MACHO[@]}" 2>/dev/null || { echo "Signing the programs in the bundle failed" >&2; exit 1; }
codesign --force --deep --sign "$SIGN_ID" "$APP"
codesign --verify --deep --strict "$APP"

if $DMG; then
    STAGE="$(mktemp -d)"
    OUT="$ROOT/dist/Speechi-$VERSION.dmg"
    mkdir -p "$ROOT/dist"
    # Moved, not copied: a single launchable copy, so Launch Services/TCC see one Speechi.
    mv "$APP" "$STAGE/Speechi.app"
    ln -s /Applications "$STAGE/Applications"
    cp "packaging/Read me first.txt" "$STAGE/"
    # In two steps: made compressed at once, the image holds many MB of empty space.
    hdiutil create -quiet -volname "Speechi $VERSION" -srcfolder "$STAGE" -format UDRO -ov "$STAGE.dmg"
    hdiutil convert -quiet "$STAGE.dmg" -format ULMO -ov -o "$OUT"
    rm -rf -- "$STAGE" "$STAGE.dmg"
    echo "Done: $OUT ($(du -h "$OUT" | cut -f1))"
    if $WITH_TINYASR; then
        # The GPL asks for the source next to the app. git archive: tar would write the name of the user into it.
        SOURCE="$ROOT/dist/tinyasr-${TINYASR_COMMIT:0:7}-source.tar.gz"
        git -C "$TINYASR_SRC" ls-files -t | sed -n 's/^H //p' | tr '\n' '\0' \
            | xargs -0 git -C "$TINYASR_SRC" archive --prefix="tinyasr-${TINYASR_COMMIT:0:7}/" -o "$SOURCE" "$TINYASR_COMMIT" --
        echo "Publish it with: $SOURCE"
    fi
elif $INSTALL; then
    INSTALLED="/Applications/Speechi.app"
    # Without admin rights the app lives in the user's own Applications folder; never two copies.
    if [[ -d "$HOME/Applications/Speechi.app" || ! -w /Applications ]]; then INSTALLED="$HOME/Applications/Speechi.app"; fi
    [[ "$INSTALLED" == */Applications/Speechi.app ]] || { echo "Unsafe install path: $INSTALLED" >&2; exit 1; }
    mkdir -p "$(dirname "$INSTALLED")"
    # Replacing the app ends a running dictation or task: wait, at most 10 minutes, until there is none.
    LOG="$HOME/.speechi/engine.log"
    last() { grep -E "$1" "$LOG" | tail -1; }
    for ((i = 0; i < 600; i++)); do
        pgrep -f "Speechi.app/Contents/MacOS/Speechi" >/dev/null || break
        last '^\{"event":"(result|error)"|^\{"event":"status","status":"(recording|ready)"' | grep -q '"status":"recording"' \
            || last '^\{"event":"command_state"|^\{"event":"status","status":"ready"' | grep -q '"state":"on"' || break
        sleep 1
    done
    ((i < 600)) || { echo "Speechi is in use; not installed" >&2; exit 1; }
    pkill -f "Speechi.app/Contents/MacOS/Speechi" 2>/dev/null || true
    rm -rf -- "$INSTALLED"
    cp -R "$APP" "$INSTALLED"
    # Keep a single launchable copy so Launch Services/TCC see one Speechi.
    rm -rf -- "$APP"
    echo "Done: installed to $INSTALLED"
    echo "Run:  open $INSTALLED"
else
    echo "Done: built $APP (not installed)"
fi
