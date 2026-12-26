# FieldCopilot — offline-first field service with on-device AI

A Couchbase Mobile demo: an HVAC technician opens a work order, asks an AI
assistant a question in plain language, and gets an answer grounded in that
unit's service manuals — **with the network off**. The model *and* the vector
database both run on the phone.

| | |
|---|---|
| **`FieldCopilot/`** | iPhone/iPad app (SwiftUI). On-device RAG over synced manuals + shared field notes, hybrid vector/FTS search, and an agentic work-order assistant with tool calling, a context-window meter and smart suggested prompts. |
| **`FieldDispatcher/`** | macOS companion. A dispatcher creates work orders; they sync through Capella to the technician's phone. |

### What runs where

**On the device — no network required:**
- **Couchbase Lite** — embedded database *and* retrieval engine: a vector
  index over manual-chunk embeddings, full-text search for exact hits (fault
  codes, part numbers), and both rankings fused with reciprocal rank fusion.
- **Qwen3-Embedding-0.6B** on Apple **Core AI** — every embedding, query and
  document.
- **Apple Foundation model** — message routing, streamed answers with tool
  calls, and small guided calls: detecting when a technician reports a *new*
  fix worth sharing, summarizing long chats, and writing follow-up suggestions.
- **Qwen3.5-4B via MLX** (optional) — a heavier local model (text-only build,
  pinned revision), downloaded on demand with a real progress bar.

**In the cloud — optional:**
- **Capella App Services** — bidirectional sync of work orders and field notes.
- **OpenAI** — a cloud-comparison backend, off unless you supply a key.

### What the agent does

- **Tool calling: refrigerant calculator.** For superheat, subcooling or
  saturation questions the model calls a tool instead of doing the math. The
  tool uses real pressure-temperature tables (R-410A, R-22, R-32, R-134a,
  generated with CoolProp), compares the result with the target range the
  model copied from the manual, and returns the verdict and what it means
  ("3.2°F, 4.8°F below the 8-12°F target: the evaporator is overfed"). Small
  models get this wrong on their own: without the tool, the on-device model
  answered 15°F, and with the number but no verdict it called 3.2°F "within
  8-12°F". Works on all three backends; each call shows as a card in the chat.
- **New knowledge, shared.** When a tech reports a fix the manuals don't
  cover, the app writes a field note, embeds it, and syncs it, so it surfaces
  for the next tech who hits the same fault.
- **Context-window meter.** A ring in the message field shows how full the
  model's window will be for the next question (exact token counts on the
  Foundation model and Qwen). Tap it for a breakdown and **Compact
  conversation**: older turns become a structured summary (readings,
  what the assistant suggested, what the tech did), shown as a card in the
  chat. Auto-compacts at 85%. Windows: Foundation 8,192 tokens, Qwen3.5
  262,144 (its maximum), OpenAI 400,000.
- **Smart suggested prompts.** Chips are built from the work order: the next
  unticked checklist step, the reported fault code, the required part, the
  unit's service history, a teammate's synced field note, and a close-out
  summary once the fix is reported. Model-written follow-ups fill spare
  slots. Every chip that depends on the manuals is search-checked first and
  dropped if nothing in the manuals or notes is close enough to answer it;
  at most one chip per category is shown. Demo work orders still show their
  scripted prompt first.

### Siri, the Lock Screen and Spotlight

A technician with gloves on can run the job by voice. Every action below reads
or writes Couchbase Lite on the phone, with no network call from the app.

| Ask Siri | What happens |
|---|---|
| "What's my next job?" · "Any emergencies?" | The next stop, or the day's list |
| "Brief me on this job" | Reported problem, past fixes, part needed, next step |
| "What's the next step?" · "Check that off" · "Undo that step" | Reads or updates the checklist |
| "Suction is 118 and the line is 43" | The app's calculator works out superheat and compares it with the unit's manual |
| "Do I have a contactor?" · "Order me one" | Van and warehouse stock. A request asks first |
| "What fixed E11 before?" | The team's past fixes, counted |
| "What does E11 mean?" | What the manual says it is, and what fixed it before |
| "What does the manual say about testing motor insulation?" | Passages from the manuals and field notes, with the page. Say "the manual": Siri may answer a general how-to question from the web |
| "Clock me in" · "Close out this job" | Time on site, and sign-off. Sign-off asks first |
| "Ask Field Assist why the line is frosting" | Opens the app's own assistant with the question |

- **iOS 27.3 with Siri AI** (Apple's developer preview): the actions are
  `ToolIntent`s, so Siri picks them from ordinary wording. The app's name isn't
  needed while the app is on screen or a job is clocked in; otherwise say "in
  FieldCopilot". Two app skills (`Skills.skillsbundle`) tell Siri how to help
  with a diagnosis and a close-out. The preview only works in builds run from
  Xcode or internal TestFlight.
- **iOS 27.0 to 27.2:** the same actions are App Shortcuts with fixed phrases
  that include the app's name. They also appear in Spotlight and Shortcuts.
- **"This job", "the second one":** screens tell Siri what they show. Work
  orders, units and parts are also in Spotlight. Only the signed-in tech's jobs
  are indexed.
- **Live Activity:** clocking in puts the job on the Lock Screen and in the
  Dynamic Island, with time on site and the next step. The clock keeps running
  when you leave the job screen, until you clock out, complete the job or clock
  in to another one.
- **Safety:** completing a job and requesting a part need an unlocked phone and
  a spoken or tapped confirmation. If it isn't clear which job you mean, Siri
  asks before changing anything.
- **Sync:** a change Siri makes while the app is closed is saved on the phone,
  and syncs the next time the app is open.

The code is in `FieldCopilot/FieldCopilot/Intents/`, `JobClock.swift` and
`FieldCopilotWidgets/`.

### Speed

Each message does as little serial work as it can: app-written chips and
small talk skip the routing call; Qwen gets only the tools a message can
use, and a clear gauge reading is calculated by the app before generation
so the answer takes one pass instead of two; Qwen's history is capped to the
latest summary plus 6 turns; answers aim for ~120 words; background work
(fix check, remembered facts, AI follow-ups, auto-compaction) runs after the
answer, is skipped when it can't change anything, and gives way to the next
question; the on-device model is prewarmed while the tech types; and Qwen
runs a warm-up pass at load so the first question doesn't compile kernels.
Measured on an Apple Silicon Mac (Release, WO-4821 prompts): Qwen's time to
first word went from 8-9 s to ~2 s on reading questions, and totals from ~12 s
to ~4.5 s.

### Agent memory

The assistant remembers in five ways, all offline-first:

- **Job memory.** Each work order's chat (and general chat) is saved on the
  device per technician, so reopening a job picks up where it left off, even
  after a restart. **New chat** starts over.
- **Unit memory.** Completing a job turns its chat into a structured service
  record (summary, fault code, readings, cause, fix) in the synced
  `serviceHistory` collection. The next visit, by anyone, starts from it.
- **Team memory.** Before a field note is saved it's compared with the team's
  existing notes: a repeat becomes a confirmation of the original, a
  correction replaces it (the old note drops out of search but stays on
  record). Techs can mark a tip **Worked for me** or **Didn't work**, and that
  trust adjusts ranking for everyone.
- **Experience (what has fixed this before).** Past fixes for a fault code on
  a model are counted from service records and notes ("EEV harness chafed ×2,
  suction sensor strap loose ×1"), added to the job briefing, and offered as a
  suggested prompt. Cause labels are reused across jobs so they can be counted.
- **Tech memory.** Two halves, both given to the model with every answer:
  facts a tech *states* about themselves (preferences, experience, kit), saved
  by a `rememberFact` tool plus a background pass that keeps only facts
  actually stated; and a profile *observed* from their work (jobs completed,
  equipment worked on most, recurring question topics, notes shared and who
  confirmed them), computed from data so it never invents anything. Stated
  facts shape answers (e.g. the calculator answers in °C). **Settings →
  Memory** shows both, and stated facts can be swiped away.

---

## Requirements

- macOS with **Xcode 27.3+** (the app runs on iOS 27.0 and later; the Siri AI
  tools need the iOS 27.3 SDK)
- An iPhone that supports **Apple Intelligence** (the Foundation model backend)
- A **Couchbase Capella** account (free tier is fine) — only needed for sync
- ~4 GB free disk for the SDKs and the embedding model, plus ~2.4 GB on the
  phone if you enable the optional Qwen3.5 model

---

## Setup

### 1. Clone and add your credentials

```bash
git clone https://github.com/BurningFenix/couchbase-technician.git
cd couchbase-technician
cp .env.example .env      # then edit .env with your values
./scripts/setup.sh
```

`.env` is **gitignored**. `scripts/setup.sh` reads it and generates the two
files each app actually consumes — re-run it any time you change `.env`:

- `FieldCopilot/FieldCopilot/Secrets.xcconfig` (iOS, read at build time)
- `FieldDispatcher/capella-config.json` (macOS, read at runtime)

> The script handles one non-obvious detail for you: `.xcconfig` treats `//`
> as a comment, so a raw `wss://…` URL gets truncated to `wss:` and sync fails
> with a confusing "Can't assign requested address". It splits the slashes
> with an empty `$()` substitution.

### 2. Set up Capella App Services

Per-technician isolation (Kyle and BJ each see only their own work orders):
**[`capella-per-user-access.md`](capella-per-user-access.md)**.

Full walkthrough: **[`capella-app-services-setup.md`](capella-app-services-setup.md)**
and **[`FieldDispatcher/README.md`](FieldDispatcher/README.md)**. The short version:

1. Create an Operational cluster and a bucket named **`fieldcopilot`**.
2. In that bucket create a scope named **`field`** with **all six** collections:
   `assets`, `manualChunks`, `serviceHistory`, `parts`, `workOrders`, `fieldNotes`.
   The app replicates all six — if one is missing, sync errors out.
3. Create an App Service + App Endpoint named **`fieldcopilot-endpoint`**,
   mapped to that scope.
4. Give every collection this access control function (single channel, demo-grade):
   ```javascript
   function (doc, oldDoc, meta) {
     channel("demo");
   }
   ```
5. Create an App User (e.g. `tech1`) and set its **admin channels to `*`** for
   every collection.

   > **The #1 gotcha.** Pushing only needs *write* access, so a device can
   > upload documents with no channel grant — and then pull **nothing**. If the
   > app connects but never receives anything, this is why.
6. Enable public connectivity (allow all IPs for a demo), copy the connection
   string into `.env`, and re-run `./scripts/setup.sh`.

Sanity-check your endpoint without launching anything:

```bash
curl -sk -u "$SYNC_USERNAME:$SYNC_PASSWORD" \
  "https://YOUR-ID.apps.cloud.couchbase.com:4984/fieldcopilot-endpoint/"
```

`200` means endpoint, user, password and channels are all good. `401` means bad
credentials or missing channel access.

### 3. Add the Couchbase Lite Enterprise SDKs

Not committed — they're ~300 MB and their dSYMs exceed GitHub's file limits.
Download from [Couchbase downloads](https://www.couchbase.com/downloads/?family=couchbase-lite)
(Couchbase Lite **Swift, Enterprise**, plus the **Vector Search** extension) and
unzip so the folders sit here:

```
FieldCopilot/couchbase-lite-swift_xc_enterprise_4/CouchbaseLiteSwift.xcframework
FieldCopilot/couchbase-lite-vector-search_xcframework_2/CouchbaseLiteVectorSearch.xcframework
```

Both are already referenced by the Xcode project — matching those paths is all
that's needed.

### 4. Add the embedding model

Also not committed (1.1 GB, over GitHub's 100 MB limit). You need a Core AI
export of **Qwen3-Embedding-0.6B** at:

```
FieldCopilot/Qwen3Embedding/qwen3-embedding-0.6b_float16_s512_static.aimodel
FieldCopilot/Qwen3Embedding/Qwen3Tokenizer/          (tokenizer.json, tokenizer_config.json, chat_template.jinja)
```

Export it with Core AI's tooling from
[`Qwen/Qwen3-Embedding-0.6B`](https://huggingface.co/Qwen/Qwen3-Embedding-0.6B),
float16, static sequence length 512.

> **Note on the project's file type for this model.** It's deliberately
> referenced as an opaque `folder` rather than `folder.aimodel`, which skips
> Xcode's `MLAssetCompile` (AOT) step. That step requires the Metal Toolchain,
> which is broken in some Xcode 27 betas. The app falls back to compiling the
> model on-device at first launch and caching it — so **the first launch is
> slower**, then normal. If your toolchain is healthy and you want AOT back,
> flip that one line in `project.pbxproj` to `lastKnownFileType = folder.aimodel`.

### 5. Build and run

**iPhone** — open `FieldCopilot/FieldCopilot.xcodeproj`, set your signing team,
and run on a device. First launch seeds the database and embeds ~234 manual
chunks (progress is shown). On first build, Xcode will ask you to
**"Trust & Enable"** the MLX build plugin and macro. The app needs a real
device: Core AI (the embedding model) isn't available in the Simulator.

**Optional — Qwen3.5 4B:** Settings → AI model → Qwen3.5 4B downloads ~2.4 GB
once (progress shown in Settings and in the Ask header), then runs offline.

**macOS dispatcher:**

```bash
cd FieldDispatcher
swift run
```

### 6. Try the demo

> **Presenting?** Use the scripted story in **[`DEMO.md`](DEMO.md)**: WO-4821, an E11
> call where the agent uses its refrigerant-calculator tool, saves a new fix, and the
> next tech receives it.

Before a demo, run **Settings → Reset demo to defaults** (work orders only
seed into an empty database, so this loads the current demo data).

1. **Work** tab → **WO-4821** → **Ask AI about this issue**. Tap the first
   suggested prompt each time: E11 explained from the manual, then superheat
   and subcooling worked out by the calculator tool (tool cards show the
   numbers and the verdict).
2. Report the fix ("the EEV stepper harness had chafed…") — the app
   recognizes it as new knowledge, embeds it, and saves it to the synced
   field-notes collection. Then **Complete work**.
3. **Settings** → switch technician (Kyle ↔ BJ) → Ask. A chip offers Kyle's
   fix, and his note surfaces as a tip in the answer.
4. Tap the **context ring** to see the token breakdown and compact the chat.
5. Open any answer's **Sources** sheet and toggle **Hybrid / FTS / Vector** to
   see why hybrid retrieval wins.
6. On the Mac, **Generate sample** → **Create & sync** → it appears on the phone.

7. Clock in to a job, lock the phone, and look at the Lock Screen. On iOS 27.3,
   ask Siri "what's the next step?".

Turn on Airplane Mode and repeat steps 1–5. Everything still works.

---

## Getting this running with Claude Code

Open Claude Code in the folder where you want the project (no need to clone
first) and paste this:

```
Get this project running on my machine. It's a Couchbase Mobile demo with two
apps: an iOS app (FieldCopilot/, Xcode project) and a macOS companion
(FieldDispatcher/, Swift package). Help me through setup in this order,
checking each step actually worked before moving on:

0. Clone https://github.com/BurningFenix/couchbase-technician.git into the
   current folder (if HTTPS fails because the repo is private, use
   `gh repo clone BurningFenix/couchbase-technician`), cd into it, and read
   its README.md before doing anything else.

1. Verify prerequisites: Xcode version, that xcode-select points at an Xcode
   with an iOS 27 SDK, and that a physical iPhone is connected
   (xcrun devicectl list devices). Tell me what's missing rather than
   guessing around it.

2. Credentials: copy .env.example to .env, ask me for my Capella endpoint URL,
   username, password, and optional OpenAI key, write them into .env, then run
   ./scripts/setup.sh and confirm the generated Secrets.xcconfig has the
   wss:/$()/ form (not a truncated "wss:").

3. Check whether the two Couchbase Lite xcframeworks and the Qwen3Embedding
   .aimodel exist at the paths the README lists. They are NOT in git. If any
   are missing, stop and tell me exactly what to download and where to put it.

4. Verify my Capella endpoint before building — curl the endpoint with my
   credentials and confirm HTTP 200, and confirm the App User can actually
   READ (a _changes request should return documents, not just _user/...).
   A 200 on the endpoint but no documents means missing channel access.

5. Build the iOS app for my device and install it. Pipe xcodebuild output to a
   file and grep for "error:" and "BUILD SUCCEEDED" rather than streaming the
   whole log.

6. Build and run the macOS dispatcher with swift run, and confirm its sync
   status reaches "Connected".

Standing rules while you work: never print or commit my .env, Secrets.xcconfig,
or capella-config.json contents. Before coding against any SDK API, check the
installed .swiftinterface for the real signature instead of assuming. If a
build fails, read the actual error before changing anything.
```

---

## Troubleshooting

| Symptom | Cause |
|---|---|
| Sync error: *"Can't assign requested address"* (POSIX 49) | The endpoint URL got truncated to `wss:` by xcconfig's `//` comment rule. Re-run `./scripts/setup.sh`. |
| Connects fine but never receives documents | The App User lacks **read** channel access. Set admin channels to `*` on every collection, then stop/start sync. |
| A device's own documents reach Capella, but a new one won't push | A document id reused after a delete conflicts with the remote tombstone. Use fresh ids. |
| *"Core AI requires the Metal Toolchain"* | Xcode-beta toolchain issue. The committed project already routes around it (see step 4). |
| First launch is slow, or stays on "Loading embedding model..." | Expected — the embedding model compiles on-device once, then caches. It compiles again after an iOS update: about a minute on an iPhone 17 Pro with iOS 27.3.1, then under 2 seconds per launch. Keep the app open and the phone unlocked while it does. |
| Xcode stops on the MLX plugin/macro | Click **Trust & Enable**. |
| *"Unable to resolve … 'SwiftSyntax'"* in `MLXHuggingFaceMacros` after updating Xcode | The build folder still points at macro libraries from the old Xcode. Quit Xcode, delete `~/Library/Developer/Xcode/DerivedData/FieldCopilot-*`, and build again (slow once). |
| Siri answers from the web, or says the app can't do that | Open the app once so its work orders load, then say "in FieldCopilot". Siri AI tools need iOS 27.3, Apple Intelligence on, and a build run from Xcode or internal TestFlight. |
| WO-4821 still says "E11 high-pressure fault", or answers don't mention A-204's past E11 jobs | The device seeded before the demo data changed. **Settings → Reset demo to defaults**. |
| *"Qwen unavailable — using Foundation model…"* | Qwen hit an error (still loading, or a failed load) and the Foundation model answered instead. Check the Xcode console for the `[AIService] Qwen failed` line. |
| App killed after a few Qwen turns (`CriticalMemoryPressure` in the log) | Fixed: the app now caps and clears MLX's GPU buffer cache. If it returns, check nothing else raised `Memory.cacheLimit`. |
| Xcode shows `'weak' ownership of capture 'self'…` warnings | Stale issues from an older build. **Product → Clean Build Folder**, then build. |
| Chat answers feel slow, especially on Qwen | Run a **Release** build: in Debug, MLX's C++ core compiles unoptimized (`-O0`). Edit Scheme → Run → Build Configuration → Release, then **Product → Clean Build Folder**. Also in Run → Diagnostics turn off **Metal API Validation**, and in Options set **GPU Frame Capture** to Disabled. For timings, launch from the Home Screen rather than from Xcode. The Xcode console prints a `[Latency]` line per message (route, embed, search, first token, total) and a `[Qwen]` line per generation pass (prefill and decode speed). |
