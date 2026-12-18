# RESULTS — the iPad plan, as measured (nothing invented; a missing number is written as missing)

Started 2026-12-18 on the spike (module K1, `11-native-shell.md` §0). Owner's hardware: Raspberry Pi 5 **8 GB**;
an iPad; Xcode 27.3 on a temporary Mac (macOS 26.6.1, Apple M3 Max) for the one-time setup.

## K1 · the spike: Xcode Cloud → TestFlight

| Line | Result | Evidence |
|---|---|---|
| 0 · Local proof on the Mac | **pass** | `swiftc -typecheck -warnings-as-errors` against the macOS SDK; `xcodebuild build` and `archive` for `generic/platform=iOS` unsigned against the iOS 27.3 SDK: `BUILD SUCCEEDED`, `ARCHIVE SUCCEEDED`; the bundle: arm64, `com.neurio.formstudio`, "Form Studio", both usage strings, `ITSAppUsesNonExemptEncryption` false, the icon in `Assets.car`. Two bugs found this way: the project's own version defaults outranked the script's xcconfig (`0.0.0 (1)` → fixed, `1.2.1 (457)`); see line 1 for the second |
| 1 · The cloud build | **pass** | Xcode Cloud run 1 failed in 36 s: "Project FormShell.xcodeproj does not exist at shell/FormShell.xcodeproj" — the script sat at the repository root; Apple's rule is a `ci_scripts` directory **beside the project**. Moved to `shell/ci_scripts/` (`f68d38c7`). Run 2 succeeded (plain build, no archive: the default workflow has Archive off). Run 3 succeeded with **Archive - iOS** enabled, Platform iOS, Distribution Preparation "TestFlight (Internal Testing Only)"; the artifacts list `FormShell.xcarchive`. Build number: from the run's artifacts page (not copied here yet) |
| 2 · Signing and upload | **signing pass**; upload: see line 3 | The archive action signed with the team's cloud-managed certificate (YFBXK6KCL6); the upload happens in the TestFlight post-action |
| 3 · TestFlight internal | pending | The post-action "TestFlight Internal Testing - iOS" with Artifact "Archive - iOS": after the next run, the build appears in App Store Connect › TestFlight once processed (10–30 min) |
| 4 · On the iPad | pending | Install from the TestFlight app; launch; Server sheet → the engine's URL; the Local Network prompt once for a `.local` host |
| 5 · ATS | pending | `https://formstudio.local:8443` with the private CA (module C not yet set up), or any HTTPS page for the pipeline alone |

Workflow facts learned (now in `11-native-shell.md` §3.4): the artifact dropdown of a distribution post-action lists
archives from **completed** builds, so the first archive run must precede adding the post-action; "Notarize" is a
macOS concept and does not apply; the editor defaults new actions to macOS — set Platform iOS on each.

## Later modules

Not started. E's bench (`bench.json`), the machine factor, the coupon's slice time, the iPad checklist for the web
client: all missing until the Pi work begins.
