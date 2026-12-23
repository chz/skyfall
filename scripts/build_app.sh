#!/usr/bin/env bash
# Assemble build/Skyfall.app from the release build.
#
#   scripts/build_app.sh [--release]
#
# The app is an agent app (LSUIElement): no Dock icon, no app menu bar — its
# home is the menu bar extra. Bundle id, version and build number come from
# config/app.env. The runtime dylibs (scripts/fetch_runtime.sh) are embedded
# in Contents/Frameworks/ and preferred at load time over the dev checkout's
# .venv-litert/ copy; their SHA-256 is verified against config/runtime.lock
# before anything is copied.
#
# Without --release the script assembles from an existing
# swift/.build/release/SkyfallApp (fast re-assembly); with --release it runs
# `swift build -c release` first. Codesigned in place with the keychain's
# Developer ID identity when there is one (so privacy grants survive rebuilds
# and match the notarized release), else the persistent local identity, else
# ad-hoc. SIGN_IDENTITY overrides; scripts/sign_app.sh and scripts/notarize.sh
# do the timestamped release pass on top.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
app="$root/build/Skyfall.app"
bin="$root/swift/.build/release/SkyfallApp"

release=0
for arg in "$@"; do
	case "$arg" in
	--release) release=1 ;;
	*) echo "usage: scripts/build_app.sh [--release]" >&2; exit 2 ;;
	esac
done

# The assembly mode recorded in Info.plist: a release assembly gates the
# debug-only --onboarding-autopilot launch flag (SKYFALL_DEBUG=1 re-enables
# it); a debug assembly accepts it unconditionally.
if [[ $release -eq 1 ]]; then build_configuration=release; else build_configuration=debug; fi

# shellcheck source=config/app.env
source "$root/config/app.env"

runtime="$root/build/runtime/lib"
litert_dylib="$runtime/liblitert-lm.dylib"
dispatch_dylib="$runtime/libLiteRtDispatch_AppleCoreAI.dylib"
sherpa_dylib="$runtime/libsherpa-onnx-c-api.dylib"
onnxruntime_dylib="$runtime/libonnxruntime.dylib"
lock="$root/config/runtime.lock"
icon="$root/assets/AppIcon.icns"
entitlements="$root/config/Skyfall.entitlements"

[[ -f "$litert_dylib" && -f "$dispatch_dylib" && -f "$sherpa_dylib" && -f "$onnxruntime_dylib" ]] || {
	echo "runtime dylibs missing: $runtime" >&2
	echo "run scripts/fetch_runtime.sh first" >&2
	exit 1
}
[[ -f "$icon" ]] || {
	echo "icon missing: $icon" >&2
	echo "run scripts/make_icon.sh first" >&2
	exit 1
}

# Verify the fetched dylibs against the lock before embedding them.
verify_lock() {
	[[ -f "$lock" ]] || {
		echo "missing $lock" >&2
		echo "run scripts/fetch_runtime.sh --force first" >&2
		exit 1
	}
	local want got
	want="$(grep '^LIBLITERT_LM_SHA256=' "$lock" | cut -d= -f2)"
	got="$(shasum -a 256 "$litert_dylib" | cut -d' ' -f1)"
	[[ "$want" == "$got" ]] || {
		echo "liblitert-lm.dylib sha mismatch: bundle $got, lock $want" >&2
		exit 1
	}
	want="$(grep '^DISPATCH_LIB_SHA256=' "$lock" | cut -d= -f2)"
	got="$(shasum -a 256 "$dispatch_dylib" | cut -d' ' -f1)"
	[[ "$want" == "$got" ]] || {
		echo "libLiteRtDispatch_AppleCoreAI.dylib sha mismatch: bundle $got, lock $want" >&2
		exit 1
	}
	want="$(grep '^LIBSHERPA_SHA256=' "$lock" | cut -d= -f2)"
	got="$(shasum -a 256 "$sherpa_dylib" | cut -d' ' -f1)"
	[[ "$want" == "$got" ]] || {
		echo "libsherpa-onnx-c-api.dylib sha mismatch: bundle $got, lock $want" >&2
		exit 1
	}
	want="$(grep '^LIBONNXRUNTIME_SHA256=' "$lock" | cut -d= -f2)"
	got="$(shasum -a 256 "$onnxruntime_dylib" | cut -d' ' -f1)"
	[[ "$want" == "$got" ]] || {
		echo "libonnxruntime.dylib sha mismatch: bundle $got, lock $want" >&2
		exit 1
	}
	echo "==> runtime lock verified ($(grep '^LITERT_LM_NIGHTLY_VERSION=' "$lock" | cut -d= -f2) + $(grep '^APPLE_COREAI_NIGHTLY_VERSION=' "$lock" | cut -d= -f2) + sherpa $(grep '^SHERPA_ONNX_VERSION=' "$lock" | cut -d= -f2))"
}
verify_lock

if [[ $release -eq 1 ]]; then
	echo "==> swift build -c release"
	cd "$root/swift"
	swift build -c release
	cd "$root"
fi
[[ -f "$bin" ]] || {
	echo "missing $bin — run scripts/build_app.sh --release first" >&2
	exit 1
}

echo "==> assembling $app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Frameworks"
cp "$bin" "$app/Contents/MacOS/Skyfall"
cp "$litert_dylib" "$app/Contents/Frameworks/liblitert-lm.dylib"
cp "$dispatch_dylib" "$app/Contents/Frameworks/libLiteRtDispatch_AppleCoreAI.dylib"
cp "$sherpa_dylib" "$app/Contents/Frameworks/libsherpa-onnx-c-api.dylib"
cp "$onnxruntime_dylib" "$app/Contents/Frameworks/libonnxruntime.dylib"
cp "$icon" "$app/Contents/Resources/AppIcon.icns"
cp "$root/config/models.lock" "$app/Contents/Resources/models.lock"
cp "$root/keymap.json" "$app/Contents/Resources/keymap.json"

# SwiftPM resource bundles (e.g. skyfall_SkyfallOnboarding.bundle, which
# holds the onboarding welcome-screen icon mark). Bundle.module resolves
# them from Contents/Resources in the packaged app.
for bundle in "$root/swift/.build/release/"*.bundle; do
	[[ -e "$bundle" ]] || continue
	cp -R "$bundle" "$app/Contents/Resources/"
done

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleName</key>
	<string>Skyfall</string>
	<key>CFBundleDisplayName</key>
	<string>Skyfall</string>
	<key>CFBundleIdentifier</key>
	<string>$BUNDLE_ID</string>
	<key>CFBundleExecutable</key>
	<string>Skyfall</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>$APP_VERSION</string>
	<key>CFBundleVersion</key>
	<string>$APP_BUILD</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleIconFile</key>
	<string>AppIcon</string>
	<key>LSMinimumSystemVersion</key>
	<string>${MIN_MACOS}</string>
	<key>LSUIElement</key>
	<true/>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSHumanReadableCopyright</key>
	<string>Copyright © 2026 Skyfall contributors</string>
	<!-- Assembly mode: "release" gates the debug-only --onboarding-autopilot
	     launch flag (SKYFALL_DEBUG=1 re-enables it in release builds). -->
	<key>SkyfallBuildConfiguration</key>
	<string>$build_configuration</string>
	<!-- Microphone: local sherpa-onnx transcription of spoken requests. -->
	<key>NSMicrophoneUsageDescription</key>
	<string>Skyfall processes voice locally by default. The optional GPT Realtime panel sends your microphone audio to OpenAI when you start recording.</string>
	<!-- Screen capture: window thumbnails and the vision fallback. -->
	<key>NSScreenCaptureUsageDescription</key>
	<string>Skyfall captures a small thumbnail of the target window for the target chip. Captures stay on this Mac.</string>
	<!-- Speech: SkyfallVoice links the Speech framework (the Apple SpeechAnalyzer
	     voice benchmark candidate compiles into the binary). -->
	<key>NSSpeechRecognitionUsageDescription</key>
	<string>Apple speech recognition runs locally. The separate GPT Realtime mode sends audio to OpenAI.</string>
</dict>
</plist>
PLIST

printf 'APPL????' > "$app/Contents/PkgInfo"

echo "==> codesign"
# Identity order: SIGN_IDENTITY (env) > the first Developer ID Application
# identity in the keychain > the self-signed "Skyfall Local Development"
# identity (scripts/setup_local_codesign.sh) > ad-hoc.
#
# Developer ID first: privacy grants (Accessibility, Screen Recording,
# Microphone) are stored against the designated requirement, which for a
# Developer ID signature is bundle id + team. Local builds then share their
# grants with the notarized release, and every rebuild keeps them.
# Local builds skip the secure timestamp so they work offline; the release
# pass (scripts/sign_app.sh) re-signs with one.
sign_identity="${SIGN_IDENTITY:-}"
local_identity="Skyfall Local Development"
identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"
if [[ -z "$sign_identity" ]]; then
	sign_identity="$(printf '%s\n' "$identities" |
		sed -n 's/.*"\(Developer ID Application:[^"]*\)".*/\1/p' | head -1)"
	[[ -n "$sign_identity" ]] && echo "    using the keychain's Developer ID identity"
fi
if [[ -z "$sign_identity" ]] && printf '%s\n' "$identities" | grep -Fq "\"$local_identity\""; then
	sign_identity="$local_identity"
	echo "    using persistent local signing identity"
fi
[[ -n "$sign_identity" ]] || echo "    no signing identity found: ad-hoc (privacy grants reset on every rebuild)"

sign_args=(--force --sign "${sign_identity:--}")
if [[ -n "$sign_identity" ]]; then
	sign_args+=(--options runtime --timestamp=none)
	for dylib in "$app"/Contents/Frameworks/*.dylib; do
		[[ -f "$dylib" ]] || continue
		codesign --force --sign "$sign_identity" --options runtime --timestamp=none "$dylib"
	done
	[[ -f "$entitlements" ]] && sign_args+=(--entitlements "$entitlements")
fi
codesign "${sign_args[@]}" "$app"
codesign --verify --verbose=1 "$app"

echo "==> done: $app"
echo "    executable sha256: $(shasum -a 256 "$app/Contents/MacOS/Skyfall" | cut -d' ' -f1)"
