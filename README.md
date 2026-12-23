# Capno

Capno is a quiet, native SwiftUI iOS client for the Lumen Bluetooth breath sensor. It records raw 10 Hz airflow and exhaled CO2 telemetry, gates readings with Apple Health rest context, and helps you measure personal repeatability without scores, subscriptions, or accounts.

> **Disclaimer:** Capno is an independent, unofficial open-source project. It is not affiliated with, endorsed by, or supported by Lumen / MetaFlow. Capno is not a medical device and must not be used for diagnosis or treatment.

## How to build it

Hand [BUILD.md](BUILD.md) to your coding agent, or follow its steps directly in Xcode on macOS. You need Xcode 26+ and an iPhone running iOS 26+ (or the iOS Simulator for replay mode).

## What it does

- **Direct BLE capture:** Connects directly to `LUMEN_*` hardware over CoreBluetooth, auto-tares resting flow drift during warmup, and saves every 10 Hz frame locally.
- **Endpoint-invariant CO2 slice (`fixed-flow-45k-65k-v1`):** Measures mean exhaled CO2 across a fixed cumulative flow-count window (45,000 to 65,000 counts) so stopping an exhale 1 second early does not shift the result. Keeps the legacy 70% to 90% relative slice and plateau slope in exports for comparison.
- **Repeatability tracking:** Guides a 2-minute seated repeat breath with a Live Activity countdown and tracks median absolute repeat difference (`pp`) and signed bias across eligible fasted mornings.
- **Read-only Apple Health context:** Reads recent heart rate, resting HR, steps, workouts, sleep, and meal timestamps to verify rest state and suggest a default tag. Never writes fabricated data back to Apple Health.
- **Full data ownership:** Exports summary CSV and full 10 Hz JSON on demand, with optional automatic sync to your own `iCloud Drive / Capno/` folder.

## Trust model

- **What my servers see:** Nothing. Capno has no backend, no analytics, no crash reporter, and no third-party SDKs.
- **What Apple sees:** Only what you opt into. If you keep iCloud Drive enabled, Apple stores your `store.json` and `readings.csv` in your private iCloud container. If you enable Apple Health, all queries stay read-only and on-device. On-device summaries use Apple's local Foundation Models framework when available, with a deterministic local fallback.
- **What a dishonest third party could do:** The app makes zero network calls outside Apple's own iCloud Drive sync. Review the entitlements in `Capno/Capno.entitlements` and search the source for `URLSession` (there are none).

## Left out on purpose

- **Estimated carb % and RER:** Lumen measures CO2 and airflow, not oxygen consumption. Converting single-breath CO2 into a fuel split or RER is not independently validated, so Capno does not display or export them.
- **Scores, streaks, and dietary goals:** Low morning CO2 is not a fat-loss goal. Numbers stay neutral so you can run your own experiments without coaching noise.
- **Audio cues:** Warmup, flow band guidance, and hold countdowns use quiet visuals and haptics only.
- **Accounts and subscriptions:** Everything runs locally on your phone.

## What could cost money, and how to remove it

- **Apple Developer Program ($99/yr):** Needed if you want iCloud Drive sync, App Group widgets, or signed installs that last longer than 7 days.
- **Free ($0) Apple ID build:** You can sideload Capno for free with a personal Apple ID. Follow the "Free Apple ID" section in [BUILD.md](BUILD.md) to remove the iCloud and App Group keys from the entitlements and disable the widget extension. Core BLE breathing, local storage, Apple Health rest checks, and CSV/JSON export all keep working at $0.

## What's untested

- **Hardware revisions:** Tested only on one Lumen wand and one firmware revision. Other hardware revisions may use different BLE commands, scaling factors, or flow baselines.
- **First-breath vs. second-breath bias:** Early n=1 testing shows the first cold breath often reads higher with a steeper late-exhale slope than the second breath 2 minutes later. The 20-second adaptive cold warmup and 2-minute repeat workflow are still being evaluated.
- **Older iOS versions:** Targets iOS 26+ for native Liquid Glass controls and is untested on iOS 18 or earlier.
- **CI coverage:** GitHub Actions runs hygiene, secret, and plist checks on Ubuntu (`$0`). Xcode builds and Swift tests run locally on macOS; see [BUILD.md](BUILD.md) for the exact local test commands.
