# K · The native shell: a WKWebView app, built by Xcode Cloud, distributed by TestFlight

> **Superseded as the client on 2026-12-20** by `12-native-client.md` (README D1, D9): the iPad app is native, not
> a shell around the web page. What this document keeps is the record of the route — the spike (§0, done), the Xcode
> Cloud facts (§3.4), the rented-Mac session (§3.7), the 90-day treadmill (§3.5) — which the native client builds on
> unchanged. The WKWebView shell's features are not built; the native client is module L (`12-native-client.md`).

Superseded as the client by module L (`12-native-client.md`, D1); this document records the WKWebView spike and the
Xcode Cloud route it proved (§0). It was to deliver a thin SwiftUI app on the iPad that holds `form/web` and adds the
native things a web page cannot do well (Files picker, Share sheet, Keychain, no browser chrome), built in Apple's
cloud and installed through TestFlight. The rented Mac was for the one-time setup only. Depends on none; its pipeline
is what the native client builds on.

## 0. Prove it first: the spike (K1)

The Xcode Cloud route has the most unknowns outside the code (the programme, the repository link, the cloud script,
cloud signing, ATS, TestFlight's timing) and depends on none of the engine work, so it is proved before anything
else, with the smallest app that proves it. **What exists now** (in the repository, written December 2026):

| File | What |
|---|---|
| `shell/project.yml` | the XcodeGen spec (current spec: targets `FormShell`, `FormShellTests`, `FormShellUITests`, iOS 17.0, automatic signing): an `Info.plist` generated with the usage strings, `ITSAppUsesNonExemptEncryption: false`, `CFBundleShortVersionString`/`CFBundleVersion` from `Versions.xcconfig`; the shared scheme `FormShell` (Release for archive); `Resources/` (the app icon, flattened from `form/app/assets/icon.png`: App Store Connect refuses an icon with an alpha channel) |
| `shell/Sources/FormShellApp.swift`, `ServerSettings.swift`, `App/ContentView.swift`, `Core/*` | the app: the K1 window with a `WKWebView` on the engine's page and one "Server" sheet to name the engine was replaced by the probe scaffold (module L); links to other hosts open in Safari; a failed load shows "… is not answering" in plain words. The iOS-only lines sat behind `#if os(iOS)`, so the whole of it type-checked on a Mac with only the command-line tools (it did: `swiftc -typecheck -warnings-as-errors` against the macOS SDK, Swift 6.3.3) |
| `shell/Resources/Assets.xcassets/` | `AppIcon.appiconset`, one 1024 px opaque PNG |
| `shell/ci_scripts/ci_post_clone.sh` | what Xcode Cloud runs after cloning (**beside the project**: Xcode Cloud only looks for a `ci_scripts` directory next to the project or workspace, and runs it with that directory as the working directory): installs XcodeGen (Homebrew, or the release's artifact bundle run in place, never copied without its setting presets), writes `Versions.xcconfig` (version from `form/__init__.py`, build number from the commit count), runs `xcodegen generate`. Ran here exactly as Xcode Cloud will (`CI_PRIMARY_REPOSITORY_PATH` set): the project lints clean, carries the presets, archives in Release |
| `tests/test_shell_project.py` | the spec names what exists; the plist keys; no `http://` in the app and no ATS exception; generated files untracked; the cloud script executable (git mode 100755) and `sh -n` clean; the test targets and the smoke file exist; the owner's two values are filled in; six tests |

What the spike proves, in order, each a separate pass/fail on the owner's side:

1. **The cloud build.** A push to the `pi-shell-spike` branch makes Xcode Cloud run `ci_post_clone.sh`, generate the
   project and archive it. First Swift compile for iOS happens here: any error is the one place this Mac could not
   look (the `#if os(iOS)` lines: `UIViewRepresentable`, `allowsInlineMediaPlayback`, `UIApplication.shared.open`,
   `navigationBarTitleDisplayMode`, `textInputAutocapitalization`/`autocorrectionDisabled`).
2. **Signing and upload.** Cloud-managed certificates sign the archive; the build appears in App Store Connect.
3. **TestFlight.** Internal testing, no review: the build is installable from the TestFlight app within minutes.
4. **On the iPad.** The app launches with its icon, shows the page at the URL named in the Server sheet — any
   HTTPS page proves the pipeline; `https://formstudio.local:8443/` proves module C as well — and the Local Network
   prompt appears once with its explanation when the host is `.local`.
5. **ATS.** If the `.local` address with the private CA is refused, that is the answer §3.6 flagged: the shell's
   default becomes the Tailscale name. Either way the pipeline is proved.

The owner's steps, in order (the agent cannot do any of them):

- **Today:** enrol in the paid programme (it can take up to a couple of days to become active); while it does, read
  §3.7 and gather the Team ID and a bundle id prefix.
- Fill the two values in `shell/project.yml` (`DEVELOPMENT_TEAM`, `bundleIdPrefix` and `PRODUCT_BUNDLE_IDENTIFIER`
  with it); `tests.test_shell_project` goes green; commit on `pi-shell-spike`; push.
- App Store Connect: the app record (bundle id `<prefix>.shell`), Xcode Cloud › link the GitHub repository, one
  workflow `shell-spike` starting on a push to `pi-shell-spike`, actions build (archive) and distribute (TestFlight,
  internal). If App Store Connect's Xcode Cloud tab insists on Xcode for the first workflow, that is the rented-Mac
  session (§3.7): install Xcode, sign in, `sh shell/ci_scripts/ci_post_clone.sh`, open the project once.
- Run the workflow; watch the build; on the iPad install TestFlight, accept the invitation, install, launch.
- Record the five pass/fail lines in `RESULTS.md` (module J) with the date and the build number.

What the spike deliberately left for the native client (module L): pairing and the Keychain, the download delegate to Files, the smoke
`XCUITest`, the 90-day refresh, the Tailscale-or-`.local` decision (made by line 5 above).

## 1. Scope

In: a `WKWebView` on the engine, a server/pairing settings screen, external links in Safari, downloads to Files,
uploads through the native picker and camera, the token in the Keychain, an app icon from `brand/`.
Out: any logic that belongs to the client or the engine; analytics or any third-party SDK (the shell makes no
request except to the server the person names); notifications (later, if ever); the desktop app.

## 2. Current state (as of `1a0ae20a`)

`shell/` (with `shell/ci_scripts/`) and `tests/test_shell_project.py` exist (§0): the spike and its replacement by the
probe scaffold. What the native client (module L) builds on: the engine's API and pairing (module B §2.4), the TLS edge
(module C) or Tailscale's HTTPS (module C §3.3), `brand/` for the icon, `form/__init__.py`'s `__version__` for the
marketing version.

## 3. Changes

### 3.1 Repository layout

```
shell/
  project.yml                 # XcodeGen spec: the whole project, in text (no .xcodeproj is committed; exists)
  Sources/
    FormShellApp.swift        # @main, WindowGroup (exists)
    ServerSettings.swift      # the engine URL in the app's defaults (exists)
    Core/                     # Experiment, ExperimentResult, Report, ReportStore, Engine, Registry (exists)
    App/                      # the experiment list, detail, report, server sheet (exists)
  Resources/Assets.xcassets   # AppIcon from brand/ (exists)
  FormShellTests/             # XCTest: report, geometry, registry (exists)
  FormShellUITests/Smoke.swift# XCUITest (exists)
  ci_scripts/ci_post_clone.sh # beside the project (Xcode Cloud's rule), run with this folder as its working directory (exists)
```

### 3.2 The app (about 200 lines of Swift)

- `FormShellApp`: `WindowGroup { ContentView() }`; on first launch, the settings sheet.
- `ServerSettings`: `engineURL` (default: the Tailscale name; the `.local` name as the alternative, see §3.6), a
  "Paste pairing link" field that takes `https://…/pair#token=…` verbatim, stores the token in the Keychain
  (`kSecAttrAccessibleAfterFirstUnlock`), shows `/healthz.version` once reachable ("Form Studio 1.2.1 on …").
- `WebView`: `WKWebView` with `WKWebsiteDataStore.default()` (persistent: the engine's session cookie lives here,
  exactly as in Safari), loading `<engineURL>/pair#token=<token>` after pairing and `<engineURL>/` afterwards.
  Navigation delegate: same-origin links stay; other schemes and hosts open in Safari (`UIApplication.open`).
  Download delegate (`WKDownloadDelegate`, iOS 14.5+): a `Content-Disposition` attachment is saved through the
  Files picker (`UIDocumentPickerViewController(forOpeningContentTypes:in: .exportToService)`), which is also the
  Share sheet's door. `<input type="file">` and `capture="environment"` work in `WKWebView` without code: the
  system picker and the camera are presented by WebKit. `navigator.share` is not available in a `WKWebView`; the
  outputs sheet's download path (module D §2.4) is what the shell relies on.
- `Info.plist`: `NSLocalNetworkUsageDescription` ("Form Studio talks to the engine on your own network."), because
  resolving `formstudio.local` triggers the Local Network prompt once; `ITSAppUsesNonExemptEncryption = NO`;
  `CFBundleDisplayName` "Form Studio"; iPad orientations all four; `WKAppBoundDomains` not needed (none of the
  features it gates are used).

### 3.3 XcodeGen (`shell/project.yml`)

```yaml
name: FormShell
options:
  bundleIdPrefix: com.neurio
  deploymentTarget:
    iOS: "17.0"
  xcodeVersion: "16.0"
  createIntermediateGroups: true
configFiles:
  Debug: Versions.xcconfig
  Release: Versions.xcconfig
settings:
  base:
    DEVELOPMENT_TEAM: "YFBXK6KCL6"
    CODE_SIGN_STYLE: Automatic
    SWIFT_VERSION: "5.10"
targets:
  FormShell:
    type: application
    platform: iOS
    sources:
      - path: Sources
      - path: Resources
    info:
      path: Sources/Info.plist
      properties:
        CFBundleDisplayName: Form Studio
        CFBundleShortVersionString: $(MARKETING_VERSION)
        CFBundleVersion: $(CURRENT_PROJECT_VERSION)
        NSLocalNetworkUsageDescription: Form Studio talks to the engine on your own network.
        NSCameraUsageDescription: Take a photo to attach to a conversation.
        NSPhotoLibraryUsageDescription: Attach a picture from your photo library.
        ITSAppUsesNonExemptEncryption: false
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: com.neurio.formstudio
        TARGETED_DEVICE_FAMILY: "1,2"
        SUPPORTS_MACCATALYST: NO
        GENERATE_INFOPLIST_FILE: NO
  FormShellTests:
    type: bundle.unit-test
    platform: iOS
    sources: [FormShellTests]
    dependencies: [target: FormShell]
  FormShellUITests:
    type: bundle.ui-testing
    platform: iOS
    sources: [FormShellUITests]
    dependencies: [target: FormShell]
schemes:
  FormShell:
    build: { targets: { FormShell: all, FormShellTests: [test], FormShellUITests: [test] } }
    test: { targets: [FormShellTests, FormShellUITests] }
    archive: { config: Release }
```

The full spec is `shell/project.yml`.

XcodeGen runs on Linux (its release is an artifact bundle with a Linux binary; it is also on Homebrew), so the
agent on the Pi writes and validates the spec there, and nothing binary is ever committed.

### 3.4 Xcode Cloud (the builder)

- Requires the paid programme (`developer.apple.com/xcode-cloud`: "requires Apple Developer Program membership";
  25 compute hours a month are included). A shell build is ten to fifteen minutes: well inside the allowance, and
  the workflow runs only on demand.
- One-time, on App Store Connect (a browser, from the Pi): the app record (bundle id `com.neurio.formstudio`), the
  GitHub repository link for Xcode Cloud, one workflow `shell-spike`. **What the first run taught** (`RESULTS.md`):
  - The first workflow is created from Xcode (Product › Xcode Cloud › Create Workflow) — the App Store Connect tab
    says "Get started in Xcode" until then.
  - The default workflow runs *Build + Test* with **Archive off**; a TestFlight step can only distribute an
    `.xcarchive`, so: Build action → Platform **iOS**, Archive on, Test and Analyze off, **Distribution Preparation**
    = "TestFlight (Internal Testing Only)" (the error text names it otherwise).
  - A distribution post-action's artifact dropdown lists archives from **completed** builds: run the archive once,
    then add "TestFlight Internal Testing" (Platform iOS, Artifact "Archive - iOS"). The editor defaults new
    actions to **macOS** — set iOS on each; "Notarize" is a macOS concept and does not apply.
  - Default start conditions are pull requests / pushes to `main`; set *push to `pi-shell-spike`* (manual kept).
  - `ci_post_clone.sh` runs with `shell/ci_scripts` as its working directory and must sit **beside the project**:
    at the repository root it is never found, and the run fails with "Project … does not exist".
  - For the native client's workflow (`12-native-client.md` §3): *Start conditions*: push to `pi-shell-spike` that
    changes `shell/` (only the integrator pushes), and manually.
  - *Actions*: build (archive, Release, the `FormShell` scheme), test (the optional smoke), analyze.
  - *Distribute*: TestFlight, internal testers only (no Beta App Review).
  - *Environment*: the current Xcode and macOS; signing with the team's cloud-managed certificates (if Xcode Cloud
    asks for a distribution certificate, the rented-Mac session creates it once in Xcode › Settings › Accounts and
    it is uploaded to App Store Connect for Xcode Cloud).
- `shell/ci_scripts/ci_post_clone.sh` (Apple's documented hook, written and run here; it must sit beside the project, Apple: *Writing custom build scripts*): finds or installs XcodeGen (Homebrew,
  or the release's artifact bundle run in place — copied alone it loses its setting presets), writes
  `MARKETING_VERSION` (from `form/__init__.py`) and `CURRENT_PROJECT_VERSION` (from `git rev-list --count HEAD`)
  into `shell/Versions.xcconfig`, which `project.yml` includes, then `xcodegen generate`. The generated
  `Info.plist` carries `$(MARKETING_VERSION)`/`$(CURRENT_PROJECT_VERSION)`, not literals. No secrets: Xcode Cloud
  signs with its own credentials.
- Starting a build from the Pi: a push to `pi-shell-spike` by the integrator, or the App Store Connect API (`CiBuildRun`, Apple:
  *Xcode Cloud Workflows and Builds*) with a team API key — only if the owner wants the §3.5 automation.

### 3.5 The 90-day treadmill

A TestFlight build expires after 90 days. Two ways to keep the shell installable:
- a monthly reminder for the owner, who opens App Store Connect and clicks "Start build" (no key anywhere); or
- `.github/workflows/shell-refresh.yml`, scheduled monthly, that calls `CiBuildRun` with an App Store Connect API
  key kept as a GitHub Actions secret. **Stop and ask** before this: it puts a key to the owner's Apple account
  in a third party's secret store. The default is the reminder.

### 3.6 The server URL and TLS

- Default: the Tailscale name (`https://<machine>.<tailnet>.ts.net`), whose certificate is publicly trusted: no
  profile to install on the iPad, and the shell works away from home. Tailscale on the iPad is the price.
- Alternative: `https://formstudio.local:8443` with module C's internal CA installed on the iPad. App Transport
  Security accepts a root the device trusts with full trust, but this is the one combination to verify on the first
  TestFlight build (Safari and the PWA do; a native app's ATS check is stricter about the chain). No
  `NSAppTransportSecurity` exception is ever added: an exception would be the first thing App Review asks about,
  and it is unnecessary.
- Plain HTTP is refused by the shell (ATS does it anyway): the engine is reachable over TLS or not at all.

### 3.7 The rented-Mac session (the owner's, once, about an hour)

1. Install Xcode from the Mac App Store; sign in with the Apple ID that holds the paid membership.
2. `git clone` the repository; `brew install xcodegen && cd shell && xcodegen generate`; open
   `FormShell.xcodeproj` once so Xcode registers the team and the bundle id; close it.
3. App Store Connect (browser): the app record, Xcode Cloud on the repository, the `shell` workflow (§3.4); run it
   once; watch the first build succeed.
4. On the iPad: install TestFlight from the App Store; accept the internal-tester invitation; install the build.
5. Return the Mac. Every later build is a push (or a click), never a Mac.

## 4. Interfaces

- Files: `shell/**` (including `shell/ci_scripts/ci_post_clone.sh`), `shell/Versions.xcconfig` (generated, not committed).
- Apple: bundle id, team id, the app record, the `shell` workflow, the internal tester (the owner).
- Engine: unchanged. The shell is a client of `/healthz`, `/pair`, `/api/*`, `/file/*`, exactly like Safari.

## 5. Rules that bind

- Rule 7: the shell makes no request except to the engine the person named; no analytics, no crash SDK, no
  attribution; the only network peer is the engine's host (and Apple's TestFlight before the first launch).
- Rule 6: no agent approves; a paired client may approve from the app (D11).
- `docs/RELEASING.md`: the shell's version is the engine's version (`MARKETING_VERSION` from `form/__init__.py`),
  shown plain `X.Y.Z`; the build number is the commit count. No channel, no suffix.
- `docs/WORKFLOW.md`: the branch is `pi-shell-spike` (only the integrator pushes); `scripts/premerge.sh` cannot compile Swift on the Pi, so the
  Xcode Cloud build of the merge result is the gate for `shell/` changes; the Python tests below run on the Pi.
- `tests/test_neutral_names.py` does not scan Swift; keep its strings neutral anyway (the test is the rule, not
  the scope).

## 6. Tests

- `tests/test_shell_project.py` (on the Pi, written): the spec's `sources` paths exist; the usage strings and
  `ITSAppUsesNonExemptEncryption: false` are in the spec; no `NSAppTransportSecurity` and no `http://` literal in
  `Sources/`; no `.xcodeproj`, `Versions.xcconfig` or generated `Info.plist` is tracked; `ci_post_clone.sh` has the
  executable bit (and git keeps it as 100755), passes `sh -n`, uses `CI_PRIMARY_REPOSITORY_PATH`; the test targets and
  smoke file exist; the owner's Team ID and bundle id prefix are filled in. Six tests.
- On a Mac with only the command-line tools (as was done here): `swiftc -typecheck -sdk "$(xcrun --sdk macosx
  --show-sdk-path)" -target arm64-apple-macos14.0 -warnings-as-errors shell/Sources/*.swift` — the whole app but
  the `#if os(iOS)` lines; and `sh shell/ci_scripts/ci_post_clone.sh` with an XcodeGen on `PATH`, then
  `plutil -lint shell/FormShell.xcodeproj/project.pbxproj`.
- Xcode Cloud: the optional `Smoke.swift` XCUITest (launch; the settings sheet or the page title appears). It
  costs minutes per build; enable it once the shell is stable, not before.
- On the iPad (the owner): §7, and the spike's five lines in §0 first.

## 7. Acceptance

- A TestFlight build installs on the iPad from the rented-Mac session, with the version and build number from the
  repository.
- The shell pairs from a pasted link; the viewer, chat and panels work as in module D; a photo from the camera and
  a file from the Files app upload; a STEP downloads into Files; the Local Network prompt appears once with the
  explanation string.
- Airplane mode: the shell opens to the "engine not answering" state, no crash.
- The 90-day refresh exists (the reminder, or the workflow after the owner's yes).

## 8. Risks and open questions

- No local compile: a Swift typo is a ten-minute cloud build away. The mitigation is module L's scaffold and
  conservative APIs; `form/web` stays the browser fallback.
- ATS with a private CA on `.local` (§3.6): verify on the first build; the fallback is Tailscale's name.
- The programme fee and, beyond 25 hours, Xcode Cloud's meter: a build per push to `shell/` is the discipline.
- iPadOS version of the owner's iPad vs the workflow's Xcode: Xcode Cloud's Xcode is current; set
  `deploymentTarget` to the iPad's iPadOS major, no higher.
- A `WKWebView` is Safari's engine but not Safari: password AutoFill, extensions and some media intents differ;
  nothing in `form/web` uses them today (module D checked: no secure-context API beyond what the shell gives).
