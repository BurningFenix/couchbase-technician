# FieldCopilot demo guide (about 9 minutes)

**The story:** a rooftop chiller is down. The AI agent works through the diagnosis with the tech. It reads the manual and the unit's history, runs real calculations instead of guessing, and remembers what the team learns, so every job makes the next one faster. All of it runs on the phone, offline.

## Before you start
- **Updated iOS or reinstalled the app?** Open it once ahead of time and leave it open for a minute or two. The embedding model compiles again on the phone. After that it loads in about 2 seconds.
- **Settings → Reset demo to defaults**. This loads the scripted work order and service history, and clears field notes, saved chats and remembered facts.
- **Settings → AI model → Qwen3.5 4B** (download it beforehand) for the richest answers about history and experience. Foundation works too. Signed in as **Kyle**.
- Optional: turn on **Airplane Mode** now and say so. Nothing below needs a network.

## The flow
Work tab → **WO-4821 · E11 low-superheat alarm** → **Ask AI about this issue**. Each time, tap the **first** suggested prompt (the scripted one). The chips beside it are live suggestions built from the job: its checklist, fault code, unit history and teammates' notes.

| # | Tap | What to point out |
|---|---|---|
| 1 | *"…latching E11 and the suction line is frosting…"* | **Manual + unit memory.** It cites §9.2, p.90 (E11 = low superheat), *and* this unit's history: J. Park found a chafed EEV harness in March and only taped it. Point at the **"What has fixed E11 on the AeroCool AC-5000 before?"** chip: the team's past fixes, counted. |
| 2 | *"Suction is reading 118 psig… 43°F…"* | **Tool call.** The model hands the math *and* the comparison to a calculator tool → **Superheat 3.2°F · 4.8°F below the 8–12°F target**: the evaporator is overfed, so liquid can reach the compressor. |
| 3 | *"…head is 365 psig… liquid line 98°F… subcooling?"* | **Second tool call** → **Subcooling 11.9°F · within the 10–14°F target**. The charge is correct, so this isn't a charge problem. |
| 4 | *"Found it — the EEV stepper harness had chafed…"* | **Saves new knowledge.** This fix isn't in the manual. The agent checks it against the team's existing notes (new, a repeat, or a correction?), then writes a **field note**, stores it in Couchbase Lite, and syncs it. |
| 5 | **Complete work** | The job closes, and a few seconds later **📋 Added to A-204's service history** appears: summary, readings, cause, fix, written into the synced record. The next E11 on this model now starts from "EEV harness chafed is the most frequent cause (2 of 3)". |
| 6 | Settings → switch to **BJ** → Ask tab → *"What fix did Kyle find for E11…"* (or *"The AC-5000 is latching E11 again…"*) | **The team's knowledge reaches the next tech.** Kyle's fix shows as a tip card. Tap **Worked for me**: the note now ranks higher for everyone. |
| 7 | Still as BJ: *"I prefer temperatures in Celsius, remember that."* Then tap the superheat reading chip. | **The assistant remembers the tech.** A **Memory** card appears, and the next calculation comes back in °C (converted by the tool, not the model). **Settings** lists what it remembers, and you can delete any line. |

**Punchline for beat 2:** ask a model with no tools the same superheat question and it confidently answers **15°F**. Even when it gets 3.2°F right, it has said "within 8–12°F, no action needed". With the tool, both the number and the verdict come from code. The model decides *when* to calculate; your code does the calculation. (On Qwen, a clear reading like these is calculated by the app before the model even starts, so the answer takes one pass instead of two: about 2 s to the first word instead of 8-9 s on a Mac.)

**Context ring (optional, after beat 3):** tap the small ring in the message field. It shows how full the model's 8,192-token window is and what's using it. Tap **Compact conversation**: earlier turns collapse into a summary card, and the next answer still remembers the readings.

**Smart chips (optional, after beat 4):** the row is now a mix. A **Summarise … for the completion notes** chip appears once the fix is reported, plus a ✨ follow-up written by the model from the last answer. Every chip that depends on the manuals is search-checked first, so none of them leads to a dead end.

**Memory, in one sentence:** chats survive restarts (force-quit and reopen: the job chat is still there), finished jobs become the unit's history, the team's notes get confirmed or replaced, past fixes are counted per fault, and each tech's preferences stick.

**Hands-free with Siri (optional, iOS 27.3, about 1 minute):** do this **before beat 5**, while WO-4821 is still open. Open the job and tap **Clock in**, then lock the phone: the Lock Screen shows the time on site and the next step. Ask Siri *"What's the next step?"*, then *"Suction is 118 psi and the line is 43 degrees, what's my superheat?"* (3.2°F, from the same calculator as beat 2), then *"What fixed E11 before?"*. The point: Siri picks the action, but every fact comes from Couchbase Lite on the phone. **Rehearse it on the phone you'll use**: this is Apple's developer preview, and Siri's own wording varies.

**Extras if there's time:** turn Airplane Mode off and show the field note arriving in Capella. Or create a work order in the Mac **FieldDispatcher** and watch it appear on the phone.

## If something goes off-script
- **No tool card on beat 2 or 3:** the agent only offers the calculator when the message has a pressure in psig. Re-tap the suggested prompt rather than retyping it.
- **Beat 4 doesn't save a note:** that check runs a few seconds after the answer appears, so wait for the "saved your fix" line. If it still misses, run Reset and rerun the flow.
- **Qwen3.5 selected:** the first time it's enabled, it downloads about 2.4 GB with a progress bar. Do that before the meeting, not live.
- **Answers feel slow:** demo from a **Release** build (see README → Troubleshooting); Debug builds MLX unoptimized.
- **Beat 1 doesn't mention March:** the device has old demo data. Run **Reset demo to defaults** (service history only reloads on reset).
- **Siri doesn't use the app:** add "in FieldCopilot" to the request. Check that the job is clocked in or the app is on screen.
- **Rehearsing again:** Reset clears notes, saved chats and remembered facts, so each run starts clean. The **New chat** button (top right of the Ask tab) clears just the chat on screen.
