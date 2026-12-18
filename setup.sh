#!/bin/bash
# One-time Mac setup for Lens. Safe to re-run.
set -e
DIR="$(cd "$(dirname "$0")" && pwd)"
say() { printf "\n\033[1;38;5;209m▸ %s\033[0m\n" "$1"; }

say "Checking tools"
command -v brew >/dev/null || { echo "Homebrew is needed: https://brew.sh"; exit 1; }
command -v bun >/dev/null || brew install oven-sh/bun/bun
command -v xcodegen >/dev/null || brew install xcodegen
command -v claude >/dev/null || npm install -g @anthropic-ai/claude-code
xcodebuild -version >/dev/null 2>&1 || { echo "Install Xcode from the App Store, open it once, then re-run."; exit 1; }

say "Installing the bridge"
(cd "$DIR/bridge" && bun install --frozen-lockfile && bun test security.test.ts)

say "Generating the iPhone app project"
(cd "$DIR/ios" && xcodegen generate)

say "Done"
cat <<MSG

Next:
  1. open "$DIR/ios/ClaudeVision.xcodeproj"
     Signing & Capabilities → Team → your Apple ID. Plug in your iPhone, pick it, press Run.
  2. On the iPhone: Settings → General → VPN & Device Management → trust your Apple ID.
  3. Meta AI app → Settings → App Info → tap the version 5 times → turn on Developer Mode.
  4. Start Lens on the Mac:   $DIR/lens
     The dashboard opens. Tap "Show pairing code" and scan it with the iPhone camera.

MSG
