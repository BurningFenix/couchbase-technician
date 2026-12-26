# FieldCopilot: notes for Claude

Read `HANDOFF.md` (state of the work, uncommitted changes, open questions),
then `README.md` and `DEMO.md`, before making changes.

## Standing rules

- Never print or commit `.env`, `FieldCopilot/FieldCopilot/Secrets.xcconfig`
  or `FieldDispatcher/capella-config.json`.
- Commit and push only when JC asks. Commit messages end with
  `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.
- When committing, leave out personal signing/scheme edits:
  `project.pbxproj`, `xcshareddata/xcschemes/FieldCopilot.xcscheme`,
  `FieldCopilot/Info.plist` (team, bundle id, Release run scheme).
- Before coding against an SDK API (Couchbase Lite, Core AI, MLX,
  FoundationModels), check the installed `.swiftinterface` for the real
  signature.
- Use they/them for anyone whose pronouns aren't stated.

## Building on this Mac

- Xcode 27.3 at `/Applications/Xcode.app` (iOS 27.3 SDK, needed for the Siri AI
  tools). If
  `xcode-select -p` still shows CommandLineTools, prefix commands with
  `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`.
- Build to a log file and grep for `error:` and `BUILD SUCCEEDED`.
- Compile check (no signing):
  ```bash
  xcodebuild -project FieldCopilot/FieldCopilot.xcodeproj -scheme FieldCopilot \
    -destination 'generic/platform=iOS' \
    CODE_SIGNING_ALLOWED=NO build > build.log 2>&1
  ```
- The MLX plug-in (`CudaBuild`) and macro are trusted on this Mac. If a new
  package version makes Xcode ask again, JC clicks **Trust & Enable**: don't add
  `-skipPackagePluginValidation` or `-skipMacroValidation` without asking.
- "Unable to resolve … 'SwiftSyntax'" after an Xcode update means stale package
  state in DerivedData. Build with a new `-derivedDataPath`.
- Other Claude sessions use the same iPhone. Before installing or testing, check
  that no other `xcodebuild test` is running on it.
- The app needs a physical iPhone (Core AI isn't in the Simulator SDK).
  Check with `xcrun devicectl list devices`.
- Dispatcher: `cd FieldDispatcher && swift run`. `Package.swift` adds an `@executable_path` rpath, which Swift 6.4's build
  system no longer adds by itself. If launch fails with "Library not loaded:
  CouchbaseLiteSwift … disallowed by system policy", the SDK still carries
  Safari's `com.apple.quarantine` flag from its download: clear it with
  `xattr -dr com.apple.quarantine` on both SDK folders (done on this Mac),
  delete `.build/out/Products/Debug/CouchbaseLiteSwift.framework`, rebuild.
- Non-git pieces (already present here): Couchbase Lite EE + Vector Search
  xcframeworks under `FieldCopilot/`, the 1.1 GB `.aimodel` under
  `FieldCopilot/Qwen3Embedding/`, `.env` and the files `scripts/setup.sh`
  generates from it.
