# Build Capno

This guide is written so either a human or a coding agent can build and verify Capno from a fresh clone.

## Rules (read first)

1. **Never ask for passwords, signing keys, or Apple ID credentials in chat.** Let the user sign in directly inside Xcode.
2. **Ask before anything that costs money.** Building for the iOS Simulator is free. Deploying to a phone with iCloud Drive and Widgets requires a paid Apple Developer account ($99/yr); ask before enabling paid capabilities, or use the free Apple ID path below.
3. **Report a failing step instead of silently editing code.** If a build, signing, or test step fails, stop and show the exact error.

## Prerequisites

- macOS with **Xcode 26 or 27** (`xcodebuild -version`)
- **iOS 26+ SDK** and an iOS 26+ Simulator runtime installed in Xcode
- Optional for hardware capture: an iPhone running **iOS 26+** and a Lumen BLE breath sensor

## Steps

### 1. Create your local signing config

Copy the example config to `Config/Local.xcconfig` (this file is gitignored and never committed):

```bash
cp Config/Local.xcconfig.example Config/Local.xcconfig
```

Edit `Config/Local.xcconfig` with your Apple Developer Team ID and a unique reverse-DNS prefix (for example `com.yourname.capno`).

**Expected result:** `Config/Local.xcconfig` exists and no longer contains `YOUR_TEAM_ID` or `com.example.capno`.

*(Skip this step if you only want to run in the iOS Simulator without signing.)*

### 2. Optional: Free ($0) Apple ID build (no paid developer account)

Personal Apple IDs do not support iCloud Drive containers or App Groups. To sideload on your phone for $0:

1. In `Capno/Capno.entitlements`, remove the `com.apple.developer.icloud-*`, `com.apple.developer.ubiquity-container-identifiers`, and `com.apple.security.application-groups` keys (keep `com.apple.developer.healthkit`).
2. In Xcode, open `Capno.xcodeproj`, select the `Capno` target, and under **Frameworks, Libraries, and Embedded Content** remove `CapnoWidgets.appex`.
3. Select your Personal Team in **Signing & Capabilities**.

Capno automatically falls back to local-only storage when iCloud Drive is unavailable.

### 3. Build for the iOS Simulator

```bash
xcodebuild -scheme Capno \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath DerivedData.noindex \
  build-for-testing
```

**Expected result:** Ends with `** TEST BUILD SUCCEEDED **` and zero Swift compiler errors.

### 4. Run the unit and UI test suite

Pick an available iPhone Simulator from `xcrun simctl list devices available`, then run:

```bash
xcodebuild test -scheme Capno \
  -destination 'platform=iOS Simulator,name=iPhone 16 Pro' \
  -derivedDataPath DerivedData.noindex \
  -parallel-testing-enabled NO
```

Replace `iPhone 16 Pro` with whatever iOS 26+ iPhone Simulator is installed on your Mac.

**Expected result:** All unit tests in `CapnoTests` (BLE parsing, auto-tare, fixed 45k-65k prefix invariance, 6-gate morning repeatability, iCloud merge/restore, meal-window defaults, tag editing, adaptive warmup) and `CapnoUITests` pass (`** TEST SUCCEEDED **`).

### 5. Build and install on an iPhone (optional)

Connect your iPhone (or pair it wirelessly in Xcode Devices), ensure `Config/Local.xcconfig` is filled in, and run:

```bash
xcodebuild -scheme Capno \
  -destination 'generic/platform=iOS' \
  -derivedDataPath DerivedData.noindex \
  -allowProvisioningUpdates \
  build
```

Then install and launch from Xcode (`Cmd + R`).

**Expected result:** Capno launches on your iPhone. Never uninstall an existing copy when upgrading, or you will wipe local readings not synced to iCloud Drive.

### 6. End-to-end verification (prove it works for real)

1. Launch Capno on the Simulator or your iPhone.
2. Tap `...` in the bottom-right dock, open **Lumen Wand**, and tap **Test replay**.
3. Step through Warmup, Inhale, Hold, and Exhale, then tap **Save reading**.
4. Tap **Log** in the bottom-left dock and confirm the new simulated reading (`Sim`) appears with a CO2 percentage and sparkline.
5. Open the reading, tap **Export**, and verify both **Summary CSV** and **Raw 10 Hz JSON** populate with `fixed-flow-45k-65k-v1` columns and zero `est_carb_pct` / `est_rer` columns.

**Expected result:** A real write-and-read cycle completes locally, the reading persists across relaunch, and exports contain full 10 Hz telemetry.
