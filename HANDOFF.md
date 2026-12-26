# Handoff: continuing FieldCopilot on another Mac

Written 2026-11-29 so work can carry on from a different Mac with no help
from this one. **Claude: read this whole file, then `README.md` and
`DEMO.md`, before doing anything.**

---

## 1. Get the project onto the new Mac

Some of what the app needs is **not in git** (secrets, Couchbase SDKs,
the 1.1 GB embedding model). Pick one route:

### Route A: copy the whole folder (simplest, nothing to re-download)

Copy the entire `Field Co-pilot` folder (AirDrop, external drive, or a
zip) to the new Mac, e.g. `~/Developer/Couchbase/Field Co-pilot`. That
brings everything: code, uncommitted work, `.env`, `Secrets.xcconfig`,
the SDKs and the embedding model. Skip to section 2.

Delete `DerivedData`/`build` folders first if present; they're big and
get rebuilt.

### Route B: git clone, then add the non-git pieces

1. On the **old** Mac, commit and push first (see section 3
   below), otherwise the clone won't have the latest code.
2. On the new Mac:
   ```bash
   git clone https://github.com/BurningFenix/couchbase-technician.git
   # or: gh repo clone BurningFenix/couchbase-technician
   ```
3. Bring over, or re-create, these git-ignored files:

   | What | Path | How to get it |
   |---|---|---|
   | Credentials | `.env` | Copy from the old Mac, or `cp .env.example .env` and fill in. Then run `./scripts/setup.sh`. |
   | Generated configs | `FieldCopilot/FieldCopilot/Secrets.xcconfig`, `FieldDispatcher/capella-config.json` | Made by `./scripts/setup.sh` from `.env`. Don't hand-edit. |
   | Couchbase Lite Swift EE (~300 MB) | `FieldCopilot/couchbase-lite-swift_xc_enterprise_4/CouchbaseLiteSwift.xcframework` | Copy from the old Mac, or download Couchbase Lite Swift **Enterprise** 4.x |
   | Vector Search extension | `FieldCopilot/couchbase-lite-vector-search_xcframework_2/CouchbaseLiteVectorSearch.xcframework` | Same, the Vector Search extension 2.x |
   | Embedding model (1.1 GB) | `FieldCopilot/Qwen3Embedding/qwen3-embedding-0.6b_float16_s512_static.aimodel` | **Copy from the old Mac** (re-exporting with Core AI is slow). The tokenizer folder next to it *is* in git. |

Never commit or print the contents of `.env`, `Secrets.xcconfig` or
`capella-config.json`.

---

## 2. Set up and run on the new Mac

1. **Xcode 27.x** with the iOS 27 SDK. Check with
   `xcodebuild -version` and `xcode-select -p`.
2. **iPhone** with Apple Intelligence, connected. Check with
   `xcrun devicectl list devices`. The Simulator can't run the app
   because Core AI isn't in the Simulator SDK.
3. `./scripts/setup.sh`, then confirm `Secrets.xcconfig` holds
   `wss:/$()/…`, not a truncated `wss:`.
4. Open `FieldCopilot/FieldCopilot.xcodeproj`.
   - **Signing & Capabilities:** set your team. Use a bundle id
     of your own on all three targets: `X`, `X.Widgets` and `X.SiriTests`.
     Signing changes are never committed, so a fresh clone needs them set
     again.
   - The first build asks you to **Trust & Enable** the MLX plugin and
     macro.
   - **Use a Release build** for real speed: Edit Scheme → Run → Build
     Configuration → Release.
   - Turn off Diagnostics → **Metal API Validation** and set Options →
     **GPU Frame Capture** to Disabled.
   - **Product → Clean Build Folder** once.
5. Run on the phone. The first launch seeds the database and compiles
   the embedding model on-device, so it's slow once.
6. Mac dispatcher (optional): `cd FieldDispatcher && swift run`.
7. Before a demo, run **Settings → Reset demo to defaults**. The demo
   script is in `DEMO.md` (WO-4821, the E11 low-superheat story).

### Capella / App Services

- **Bucket and scope:** bucket `fieldcopilot`, scope `field`, with all 6
  collections (`assets`, `manualChunks`, `serviceHistory`, `parts`,
  `workOrders`, `fieldNotes`).
- **Endpoint and users:** endpoint `fieldcopilot-endpoint`, and per-tech
  App Users for Kyle and BJ. See `capella-per-user-access.md`.
- **If the cluster was paused:** resume the cluster *and* the App
  Service/App Endpoint. Then in the app, Settings → **Stop Sync →
  Start Sync**. After a long outage the replicator backs off up to
  5 min between retries, which reads as "Offline".
- **Still offline:** read the red error text under Sync in Settings. Also
  check the App Endpoint's allowed IPs, because a phone on cellular or a
  different Wi-Fi has a different IP from the Mac.
- **Quick server check without credentials:** `curl` the endpoint's
  `https://…:4984/fieldcopilot-endpoint/`. A `401` means it's up, and
  `000` means it's unreachable.

---

## 3. Work since `4972d54`

Committed on the `siri-ai-live-activity` branch on 2026-12-26, except for the
personal signing and scheme edits described below:

- **Agent memory**
  - `Memory.swift` and `Views/MemoryView.swift`, both new.
  - Saved chats per job, tech facts (`rememberFact`), the observed
    profile, and experience counts.
  - Field-note voting, superseding and consolidation, plus two extra
    seed service records.
- **Speed**
  - Release-build guidance.
  - The router is skipped for chips and small talk.
  - Qwen: tools are offered only in round 1, readings are worked out
    in code before generation, and history is capped.
  - Prewarming.
  - A `[Latency]` / `[Qwen]` log line on every message.
- **Reset fixes**
  - `resetDemo()` now runs in order: stop work, then wipe, then re-seed,
    then refresh.
  - An epoch counter stops late writers.
- **Bug-scan fixes** (about 40). See section 4.
- `DEMO.md` and `README.md` updates.

When committing, **leave out** the old Mac's personal signing and scheme
edits: `FieldCopilot.xcodeproj/project.pbxproj`,
`xcshareddata/xcschemes/FieldCopilot.xcscheme` and
`FieldCopilot/Info.plist`. They hold a personal team, bundle id and the
Release run scheme. Commit messages end with
`Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`. Commit and
push only when JC asks.

### Added 2026-12-24: Siri AI, Live Activity

- **Siri actions** in `FieldCopilot/FieldCopilot/Intents/`:
  - `FieldIntents.swift`: 14 actions plus 3 open actions. Each is a plain
    `AppIntent`; the `ToolIntent` conformances at the end of the file turn
    them into Siri AI tools on iOS 27.3. The deployment target stays 27.0,
    which is why it doesn't use `@AppIntent(.tool)`.
  - `FieldTools.swift`: what the actions do. No network, no model call.
  - `FieldEntities.swift`: work orders, units and parts, on-screen tags, and
    the Spotlight index (`FieldIndex`).
  - `FieldShortcuts.swift`: phrases for iOS 27.0 to 27.2, at Apple's limit
    of ten.
  - `Skills.skillsbundle`: two app skills.
- **`JobClock.swift`**: one clock shared by the job screen, Siri and the Live
  Activity. The job screen no longer owns it, so it keeps running when you
  leave the screen.
- **`FieldCopilotWidgets/`** and **`Shared/`**: the Live Activity extension.
- **`FieldCopilotSiriTests/`**: asks the real Siri and checks which action it
  picks. Run it with the **FieldCopilot Siri** scheme on an unlocked iPhone
  with Settings → Developer → Enable UI Automation on.
- **Tested with the real Siri** (iPhone 17 Pro, iOS 27.3.1, 2026-12-25): the 7
  main questions, check off and undo pass. "Look up how to test the motor
  insulation" passed once and was answered from the web twice. Not tested by
  voice: clock in and out, confirming a sign-off, requesting a part. The Live
  Activity was checked in the Simulator only.
- **Parts are plain text in the Siri actions.** With a `PartEntity` parameter,
  Siri asked "Which part?" even when the person had named it.
- **Sync is back** (checked 2026-12-26 after Capella was turned on again): both
  technician logins see only their own jobs, a phone change reached Capella, and
  a test job sent with the dispatcher's `Store` code reached Kyle's phone but not
  BJ's login. The dispatcher's Create button itself wasn't clicked. While
  Capella was off, its host name didn't exist in DNS at all, so "unknown
  hostname" on the phone usually means the cluster is off.
- **Embedding model now runs on the GPU** (`EmbeddingService.swift`), not the
  Neural Engine. On iOS 27.3.1 the Neural Engine compiler fails on this model
  (`ANECCompile() FAILED`) after about 7 minutes, and Core AI's own fallback
  hadn't finished after 15. On the GPU the first load took 62 s and the next
  1.7 s, with Qwen loaded too.
- `DatabaseManager`, `ChatEngine` and `AppRouter` are now shared instances,
  because Siri can start the app without its screens.
- **`project.pbxproj`** is committed with the two new targets and the Live
  Activity setting, but with the original team and bundle id. The personal
  values stay as a local change. Stage only other edits to that file.

---

## 4. What happened in the last sessions (context for Claude)

**The app.** It's an iOS 27 SwiftUI demo. HVAC technicians (Kyle, BJ)
chat with an offline AI assistant that does RAG over equipment manuals.
- **Data and sync:** Couchbase Lite EE, using vector, full-text and
  hybrid search. It syncs through Capella App Services, with a
  per-tech channel for each tech's work orders.
- **Models:**
  - Apple Foundation model (the default).
  - Optional Qwen3.5-4B through MLX, a 2.4 GB download.
  - Optional OpenAI.
- **Embeddings:** Qwen3-Embedding-0.6B on Core AI. It's 1.1 GB on disk
  and about 1.2 GB in RAM, and it is bundled with the app.
- **Agent tools:** a deterministic refrigerant calculator that returns
  verdicts, and `rememberFact`.
- **Other features:** a context-window ring with compaction, smart
  suggestion chips, and agent memory.

**Most recent bug scan.** It used the agent-recall MCP; there were no
registry hits, and 7 solutions were published.
- **Crashes fixed:**
  - The `1...0` range crash on citations.
  - `Int(Double)` overflow in the calculator.
  - String-index misuse after lowercasing.
  - A downloader force unwrap, plus path traversal.
- **Logic fixed:**
  - Job-chat citations were off by one because of the briefing slot.
  - A mode switch dropped the parts and close-out lines.
  - "118 lbs" readings weren't recognised.
  - A line temperature of 0 was treated as a real reading.
  - The service-history line was sometimes added to the wrong chat.
  - Records were dated in UTC.
  - Superseded notes were filtered after the LIMIT.
  - The completion message showed even when the save failed.
- **State fixed:**
  - Switching chats mid-answer was possible; it's now blocked.
  - The job screen overwrote newer data. It now merges, reloads, and
    uses a date-based clock in a `TimelineView`.
  - The asset chat kept the old job's context; `startAssetChat` fixes it.
  - Stale sync callbacks are now fenced.
  - App init could run twice, and the embedding model could load twice.
  - Undecodable chat or memory JSON is now set aside as `.corrupt`
    instead of being wiped.
  - `activeUser` is now stored, so the UI observes it.
- **New file:** `Deadline.swift` adds `withDeadline`, replacing 6 copied
  task-group timeouts that could hang forever.
- **Not done yet** (bigger changes, only if asked):
  - Streaming re-renders and re-parses markdown in every bubble.
  - Heavy main-actor DB scans run on every answer.
  - Field-note vectors aren't re-embedded when the embedding model
    changes.
  - The Qwen download can't be cancelled, and only one caller gets
    progress.
  - The chat yanks back to the bottom while you scroll during streaming.

**Last open questions.**
- Sync showed "Offline" after resuming Capella. The endpoint answered
  `401` from the Mac, so it was up. The next steps given were:
  Stop/Start Sync, read the error text, and check the endpoint's allowed
  IPs.
- Offered but not built: auto-restart sync when the app returns to the
  foreground while offline.

**Standing rules.**
- Never print or commit `.env`, `Secrets.xcconfig` or
  `capella-config.json`.
- Use they/them for anyone whose pronouns aren't stated.
- Before using an SDK API, check its `.swiftinterface` for the real
  signature.
- Build to a log file and grep for `error:` and `BUILD SUCCEEDED`.
- On mac, the device build destination is `generic/platform=iOS` with
  `CODE_SIGNING_ALLOWED=NO` for compile checks.
- Use the agent-recall MCP on non-trivial tasks: search before solving,
  publish reusable fixes. It's configured in `~/.claude/CLAUDE.md` on the
  old Mac, so copy that file and the MCP setup over if you want the same
  behaviour.
