# Contributing to wdrop

Thank you for your interest in contributing to **wdrop**!

## Development Setup

1. Clone the repository and open `wdrop.xcodeproj` in Xcode 26 or later (Swift 6.2+). The app itself runs on macOS 14+.
2. Out of the box, the project uses ad-hoc signing (`Config/Base.xcconfig`) so you can build and run immediately.
3. Optional: copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig` and add your `DEVELOPMENT_TEAM` if you want macOS TCC permissions (Accessibility, Pasteboard) to persist across rebuilds.

> **Build Isolation:** Debug (`wdrop-dev`), Beta (`wdrop-beta`), and Release (`wdrop`) builds use separate Bundle IDs, Keychain services, and `Application Support` directories so development never touches your production data.

## Code Guidelines

- **Localization:** User-facing strings live in `wdrop/Localizable.xcstrings` (and `wdrop/ServicesMenu.xcstrings` for Finder Services) with both **English** and **Simplified Chinese** translations.
- **Formatting:** Format Swift files with Apple's `swift format` before submitting a PR:
  ```bash
  swift format -i -r wdrop wdrop-mcp Packages/wdropkit/Package.swift Packages/wdropkit/Sources Packages/wdropkit/Tests
  ```
- **macOS 14 Support:** The deployment target is macOS 14. Wrap macOS 26-only UI (Liquid Glass, `WindowDragGesture`, new toolbar APIs, …) in `if #available(macOS 26, *), !LegacyUI.isForced` and give macOS 14 and 15 a fallback (see `wdrop/Shared/LegacyUI.swift`). To preview the fallback on a newer Mac, run `defaults write com.yepyeel.wdrop.dev debug.forcesLegacyUI -bool YES` and relaunch the Debug build.
- **No Unnecessary Dependencies:** Keep third-party dependencies minimal; open an issue to discuss before adding any new dependency.
- **Safety & Privacy:** Never expose internal library blob paths directly to external apps, never silently discard user files, and never introduce unannounced network requests.

## Running Tests

```bash
# Core package unit tests
swift test --package-path Packages/wdropkit

# Build isolation check
bash Scripts/test-build-isolation.sh

# Full Xcode test suite
xcodebuild -project wdrop.xcodeproj -scheme wdrop \
  -destination "platform=macOS,arch=$(uname -m)" \
  -derivedDataPath .build/xcode test
```

## Submitting a Pull Request

1. Fork the repository and create a feature/fix branch from `main`.
2. Keep changes focused and include tests for logic changes in `Packages/wdropkit/Tests` (or `Scripts/RegressionTests/`).
3. Verify formatting and tests pass locally before opening a PR.
