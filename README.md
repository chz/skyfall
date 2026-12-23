<p align="center">
  <img src="docs/images/app-icon.png" alt="Skyfall app icon" width="112">
</p>

<h1 align="center">Skyfall</h1>

<p align="center">
  <strong>A local-first computer-use agent for macOS.</strong><br>
  Tell your Mac what to do. Skyfall reads the screen, plans locally, and shows you the next action.
</p>

<p align="center">
  <a href="https://github.com/PycKamil/skyfall/releases/latest"><strong>Download for macOS</strong></a><br>
  <sub>Alpha · Apple silicon · macOS 27 or later · downloads a 3.2 GB model during setup</sub>
</p>

<p align="center">
  <img src="docs/images/ui-demo.gif" alt="A request typed into the Skyfall bar; a card opens above it, shows each step, and asks before creating the Finance folder" width="900">
</p>

<p align="center">
  <img src="https://img.shields.io/badge/platform-macOS%2027+-111827?style=flat-square" alt="macOS 27 and later">
  <img src="https://img.shields.io/badge/language-Swift%206-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 6">
  <img src="https://img.shields.io/badge/inference-on--device-16875b?style=flat-square" alt="On-device inference">
  <img src="https://img.shields.io/badge/license-MIT%20%2F%20Apache--2.0-52606d?style=flat-square" alt="MIT or Apache 2.0 license">
</p>

<p align="center">
  <a href="#building-and-running">Build it</a> ·
  <a href="#how-it-works">How it works</a> ·
  <a href="#the-app">See the app</a> ·
  <a href="#voice">Voice</a> ·
  <a href="#local-models">Local models</a> ·
  <a href="#benchmarks">Benchmarks</a>
</p>

> [!WARNING]
> **Skyfall is alpha software.** It runs on nightly builds of
> [LiteRT-LM](https://github.com/google-ai-edge/LiteRT-LM) and its Apple Core AI
> support, not on a stable release. Expect bugs, wrong actions and breaking
> changes. Skyfall clicks and types for real in the apps you allow, so choose
> "Just Show Me" for anything you can't afford to lose. The exact versions are pinned in
> [`config/runtime.lock`](config/runtime.lock).

Skyfall lives in the menu bar. Choose a window or page, speak or type a
request, then review the proposed action. Planning and screen understanding
run on the Apple Neural Engine through LiteRT-LM and Gemma 4 E2B; vision
grounding helps with controls the accessibility tree cannot expose. Speech
uses Parakeet TDT with Silero VAD, or Apple's SpeechAnalyzer.

| Private by default | Review before action | Voice or text |
| --- | --- | --- |
| The default voice modes and screen processing run locally. | Asks before it acts in an app; irreversible actions always ask first. | Use the menu bar, with optional on-device speech input. |

## Azərbaycan dilində səsli idarəetmə (experimental fork)

Build this branch using the instructions below. The upstream release does not include this panel.

1. Menyu sətrində Skyfall → **Azərbaycan dili · GPT Realtime…** seç.
2. OpenAI API açarını daxil et. Açar tətbiq bağlanana qədər yaddaşda qalır.
3. **Danış** düyməsini bas, “Safari-ni aç” de, sonra **Bitir** düyməsini bas.
4. İngiliscə əmri yoxla, lazım olsa düzəlt və **İcra et** düyməsini bas.
   Tərcümə yazdırdığın mətni və xüsusi adları da dəyişə bilər.

This optional mode streams microphone audio to OpenAI's paid Realtime Translation API
only between Danış and Bitir (up to 30 seconds). Cancel stops streaming and discards
the result. Audio already sent cannot be recalled. The app can also read OPENAI_API_KEY
from its launch environment. Screen images and local planning stay on the Mac.
Opening the panel mutes the regular recognizer. Unmute it from the menu to resume.
Only reviewed commands enter the normal typed request path. A standalone “Stop”
uses Skyfall's stop action. Use the existing global stop shortcut for immediate stops.

## Design goals

- Run planning and screen understanding through models installed on this Mac;
  keep planning local.
- Keep screen frames, prompts, transcripts and action logs on the Mac.
- Only the optional GPT Realtime panel sends audio to a hosted model.
- Ask before acting: no mouse or keyboard event reaches an app the user has
  not allowed, and only a physical click or a spoken yes allows one.
- Keep a global stop shortcut, and confirm irreversible actions.

Model downloads may use the internet. Once downloaded, inference is local, and
the default voice modes and planner run locally.

## How it works

Everything below runs on your Mac. Each request is turned into one proposed
action at a time; rules answer what they can before the model is asked:

```mermaid
%%{init: {"flowchart": {"wrappingWidth": 320, "nodeSpacing": 30, "rankSpacing": 38}}}%%
flowchart TD
    request(["Request, typed or spoken<br/>Silero VAD + Parakeet"])
    request --> screen["Read the screen: accessibility tree"]
    screen --> rules["Instant rules, no model"]
    rules -->|no match| router["Gemma router: what kind of step?<br/>Neural Engine"]
    router -->|click| pick["Gemma picks the element<br/>Neural Engine"]
    pick -->|not in the tree| vision["Gemma looks at a screenshot<br/>GPU vision encoder"]
    rules -->|match| action(["Proposed action"])
    router -->|press, type, scroll, open| action
    pick -->|found and checked| action
    vision --> action
    router -->|answer, decline, ask| reply(["Reply to you"])
```

The first time it wants to act in an app, Skyfall asks: Allow Once, Always
Allow or Just Show Me. When it may act, it performs the action, looks at the
screen again and plans the next step until the request is finished:

```mermaid
%%{init: {"flowchart": {"wrappingWidth": 220, "nodeSpacing": 30, "rankSpacing": 40}}}%%
flowchart LR
    action(["Proposed action"]) -->|"just show me"| shown(["Shown only"])
    action -->|"app allowed"| check["Check the target again,<br/>confirm if irreversible"]
    check --> act["Click, type<br/>or press"]
    act --> settle["Wait until the<br/>screen settles"]
    settle -->|"something left:<br/>plan the next step"| action
    settle -->|nothing left| done(["Done, or stopped<br/>with the reason"])
```

The details are in [Decision cascade](#decision-cascade) and
[Model backend](#model-backend-in-process-litert-lm).

## The app

`scripts/build_app.sh --release` assembles and signs `build/Skyfall.app`: a
menu-bar extra with two non-activating panels (a status bar above the Dock, an
answer card above it; drag either panel to move the pair, double-click the
wordmark to snap back), a settings window, and an onboarding window that walks
a first-time user through:

1. **Welcome** — what the agent is and what stays on the Mac.
2. **Download** — the required Gemma 4 E2B Core AI model (~3.2 GB), then
   choose the recommended Parakeet voice model (~500 MB) or skip voice for
   now. Only selected files download; Settings › Models
   downloads, resumes or removes each model later. Downloads use the URLs and SHA-256
   hashes pinned in `config/models.lock`, with resume, checksum verification
   and disk-space checks.
3. **Prepare** — first-run device compilation (~25 s cold, cached after).
4. **Permissions** — Accessibility (tree walk; "System & App Protection
   Override" from macOS 27.3), Screen Recording (capture,
   requested through ScreenCaptureKit) and an optional Microphone. A Screen
   Recording grant applies only to a new process, so the step offers a
   relaunch once it has been requested.
5. **Try it** — one request against the live screen.
6. **Start** — the menu bar is live.

Settings holds the confidence presets (Cautious, Balanced, Faster) with an
advanced slider, the confirmation toggles ("also ask before opening or
switching apps", "also ask before routine clicks, typing, and scrolling";
irreversible actions always confirm, except with "never ask"), what to do when Skyfall finds an action
(ask for each app, the default; only show; allow in all apps; never ask, which
turns every confirmation off) with the list of
apps always allowed, the voice-input toggle, a last/recent-median response
readout, model management (download, pause, resume and remove for each model) and the fixed
shortcut list. The Cursor tab picks how Skyfall's cursor looks (Tag, which says what
it is doing, Ring or Glow), its color and size, and whether it glides between
targets. Pointing decides whether "click this" and "what does this do?" mean the
control under the mouse. A red dot on the bar means every app is allowed.
General also has start at login and the state of the three permissions. Actions has
a list of apps Skyfall never opens, clicks or types in, whatever the policy; it can
still read them. Voice picks when Skyfall listens (always, after "Hey Skyfall", or
while ⌥Space is held), the microphone (with its level), the language for Apple
SpeechAnalyzer, and the voice and speed of spoken replies. Privacy turns the action
history off, limits how long it is kept, and clears it.
It also has the update check: at launch and once a day Skyfall asks GitHub for a
newer release, and installs it only after a click on Update and Relaunch. During a request
the card has a Stop button, and Undo when the last action can be undone.

The bar and the card never take focus: showing, updating and clicking keeps
the user's frontmost app frontmost, and Skyfall never appears in its own screen
captures. Muting the microphone, clicking the folded orb or "Type a request…"
turns the bar's status line into a text field, which becomes key only while the
user is typing; Esc folds the bar, and turning the microphone on goes back to
listening. ⌃Space opens the field from any app and at any time: over a running
request, whose plan pauses until you press Resume or is replaced by what is typed.
No other app gets ⌃Space while Skyfall runs; Settings → General has other
shortcuts and Off. The
target chip names the frontmost app and window with the request; its thumbnail
is captured off the request path and arrives as an update. Skyfall is an
accessory app (no Dock icon, absent from ⌘Tab) while it sits in the menu bar,
and becomes a regular app while the setup or Settings window is open, so focus
can return to it from the privacy prompts and System Settings.

### Coding agents

Claude Code and other tools that speak the Model Context Protocol can ask Skyfall to
read a window (`look`), do a task (`act`) or stop. This is off by default; Settings ›
Agents turns it on, can limit it to reading, and shows the setup command. The agent
starts `Skyfall --mcp`, which passes its calls to the running app over a private
socket, so nothing is opened to the network. What an agent reads goes wherever that
agent sends it, which may be a hosted model.

No tool approves anything. The person clicks Allow for each app in every task (a setting
can extend their own "always allowed" apps to agents) and confirms every risky step,
even when Skyfall is set to never ask them. A spoken yes does not count
for an agent's request, and terminals, System Settings and password apps are off
limits. This is a guard against mistakes, not a sandbox: a program running as you can
do much on a Mac without Skyfall.

## Local models

- **Planning and vision:** [Gemma 4 E2B Skyfall](https://huggingface.co/KamilPyc/gemma-4-E2B-skyfall-coreai),
  a Gemma 4 E2B fine-tuned on Skyfall's prompts, Core AI 4k context
  (`gemma-4-E2B-skyfall_coreai_4k.litertlm`), downloaded by onboarding into
  `~/Library/Application Support/Skyfall/models/` and verified against
  `config/models.lock`. For development from the repository, the same file is
  expected at `models/` (gitignored) plus the runtime dylibs in
  `.venv-litert/`.
- **Runtime libraries:** `scripts/fetch_runtime.sh` downloads the pinned PyPI
  wheels (LiteRT-LM + Apple Core AI dispatch) and the sherpa-onnx 2.0.4
  macOS arm64 tarball, extracts the four dylibs the bundle ships into
  `build/runtime/` (`liblitert-lm`, `libLiteRtDispatch_AppleCoreAI`,
  `libsherpa-onnx-c-api`, `libonnxruntime`), and pins their SHA-256 in
  `config/runtime.lock`.
- **Voice (optional):** Parakeet TDT 0.6B v3 int8 + Silero VAD v5, also
  pinned in `config/models.lock`; the bundle ships the sherpa-onnx c-api
  dylib and its `libonnxruntime`.

The first model run compiles the decode graph for the device (~25 s). With a
warm engine the model loads in ~2–3 s from the persistent cache under
`models/litert-cache/`; without it every process recompiles into a ~1 GB
`$TMPDIR` folder.

## Building and running

Requirements: an Apple silicon Mac on macOS 27 or later (the Neural Engine
runtime needs it), a Swift 6.4+ toolchain (Xcode 27+), **Accessibility**
permission for your terminal (live tree walk) and **Screen Recording** for
capture. The package dependencies are `swift-argument-parser` and
[`AppUpdater`](https://github.com/mxcl/AppUpdater) (updates from GitHub releases).

```sh
cd swift
swift build -c release            # -> swift/.build/release/skyfall
swift test                        # unit tests; real-model tests skip
SKYFALL_REAL_MODEL=1 swift test   # + the two real-model tests

../scripts/build_app.sh --release # -> build/Skyfall.app
open build/Skyfall.app
```

`build_app.sh` signs the bundle as it assembles it, so privacy grants survive
rebuilds: `SIGN_IDENTITY`, else the keychain's first Developer ID Application
identity, else the self-signed "Skyfall Local Development" identity from
`scripts/setup_local_codesign.sh`, else ad-hoc (grants reset every rebuild).
The release chain — runtime fetch, icon, bundle, Developer ID signing,
notarization, DMG — is documented step by step in [docs/RELEASING.md](docs/RELEASING.md).

The CLI:

```sh
skyfall ax-dump [--tree-file PATH]        # live accessibility tree
skyfall act "<task>" [--tree-file] [--image] [--threshold] [--no-vision]
                                          # one task, preview mode
skyfall act --tasks-file tasks.txt --json # one warm model for a batch
skyfall bench everyday [--json] [--out PATH]
skyfall bench speed --runs N --seed 1
skyfall bench tasks [--split dev|test|heldout|fresh] [--only ID] [--after-another] [--verbose] [--out PATH]
```

## Decision cascade

`skyfall act "<task>"` resolves one task in preview mode through an instant
layer, a router, and the route's turn:

1. **Instant layer (no model).** The task is normalized (lowercased,
   punctuation stripped, leading verbs and filler words removed; a quoted
   string wins if present) and matched against the phrase grammar
   (`close tab`, `new tab`, `reload`, `go back`, `scroll down`, `press 7`,
   `type "…"`, destructive `delete …` phrasings), then the per-front-app
   keystrokes in `keymap.json`, then the app index for `open …` requests.
   Compound tasks ("open calculator and add 2 and 2") split into segments and
   the first segment answers. A label equal to the remaining phrase still
   picks its element with P = 1.0.
   A request that says the exact name of a command in the app's menus ("export
   as PDF") is answered here too: the items of closed menus are read through
   Accessibility and pressed without opening the menu (`ClosedMenus.swift`).
2. **Router (one short model call).** The cascade builds a screen summary
   (app name plus a capped element list) and the model scores eight routes —
   click, press, type, scroll, open, answer, decline, ask. The best route
   wins at P ≥ `--route-threshold` (default 0.8); below it the task asks the
   user instead of guessing.
3. **The route's turn.** The click route decides an element against the AX
   tree — the prefix is prefilled once per screen, then every element id plus
   `none` is scored in a single call, accepted at P ≥ `--threshold`
   (default 0.9) — with two safety checks (a shuffled-tree consistency
   re-score and target grounding) and vision grounding for targets the tree
   does not contain (`--no-vision` stops there). Press, type, scroll and open
   carry their arguments from the grammar or the route; answer asks the model
   for the text; decline and ask end the cascade.

Vision is grounding for the click route, not a fallback for "the tree has no
element": a miss on the tree routes to ask/decline like any other route
answer. The exception is an explicit "click the …" that the router declines:
it still gets the click route's turn, and a point found on the screenshot that
way always needs a confirmation.

Before the model is asked for a point, the screenshot's text is read on the
device (`ScreenText.swift`). When exactly one line of the front window says what
was asked for and nothing else, that line is the target.

A request is first reduced to what the speaker settled on: "open Safari, actually
open Notes" becomes "open Notes" (`Corrections.swift`).

The decide prompt addresses 51 elements. On larger screens
`screenCandidates` ranks what it shows by label match (stems and common
synonyms) and keeps text fields in reach; when the click route finds nothing
there, the remaining elements are scored in up to three further batches, with
a stricter threshold.

Repeated requests in one conversation reuse work: the live AX walk is cached
per app behind an AX observer (`TreeFreshness`) until one of the front app's
focus, window, value, menu or layout notifications fires, and vision grounding/answers are cached
by screenshot SHA-256 plus target (`VisionCache`).

Electron apps and Chromium browsers build the tree of their pages only when
asked. When a window of one shows no page, `WebAccessibility` sets the flag the
app listens to and waits for the page, about two seconds once per launch of the
app, and sets it back when Skyfall quits. In Chrome this is
`AXEnhancedUserInterface`, which can make window managers move its windows less
smoothly.

Irreversible words in the task or label (`delete`, `submit`, `empty trash`, …)
set `needs_confirmation`; the cascade reports it and never auto-acts,
regardless of confidence. So do a button or Return that agrees to a dialog whose
message has such a word, and Return in a text field of a web page. While macOS
shows a password or permission prompt no step is performed (`SystemPrompts`).

**Live loop.** When Skyfall acts, every step is checked against the current screen
right before it is posted: a target that moved is followed when its match is
unique, and the step stops when it is not. After a step the loop waits for the
app's notifications to pause (and for a web page to load), then plans the next
one (`NextStep.swift`). A mouse click is refused while another app's window
covers the place. The names of the controls the user clicks during a pause join
the history of steps, so that Resume goes on from there; keys are not recorded.
The planner splits the request into parts, settles
by rule what the steps done already cover, and gives the model the open part
with the same decide prompt a click uses; text is only typed if the request
contains it, and into the field the request names (`FieldText.swift`). The
planner also looks for a first step when the cascade would only ask or
decline. When several controls share a name, the row the request mentions
decides; without one Skyfall asks. A request to turn something on or off
reads the switch first and clicks only if it has to (`Switches.swift`), and
what is not in view is looked for with "Load more" or up to six scrolls. A request ends as done, or as stopped with the reason —
a last step that changed nothing is not reported as done.

The model starts only when the instant layer misses, serves a whole batch of
tasks while warm, and shuts its engine down when the run ends.

## Model backend (in-process LiteRT-LM)

No Python, no HTTP, no subprocess on the hot path:

- **`SkyfallLiteRT`** dlopens `liblitert-lm.dylib` at runtime
  (`--litert-lib` / `SKYFALL_LITERT_LIB` override) and declares the
  `litert_lm_*` symbols Skyfall uses. The Apple Core AI dispatch library
  (`libLiteRtDispatch_AppleCoreAI.dylib`, needed for the NPU) is located the
  same way: `--dispatch-dir`, `SKYFALL_DISPATCH_LIB_DIR`, else the copy
  `scripts/fetch_runtime.sh` installed.
- **`SkyfallCore`'s `FfiModel`** owns the engine on a dedicated inference
  thread (the handles are not `Send`), addressed through request/response
  channels. Ids A–Z then a–z without `n`, `none` as the null target; a base
  session cached by the element-list hash, then clone → prefill the task
  suffix → score every candidate in one call → softmax. `--shortlist N`
  scores only the N elements whose labels share the most words with the task.
- **Engine cache.** The runtime is pointed at a stable `litert-cache/` next to
  the model file; without it every process paid the full ~25 s compile. The
  folder is removed again on a clean engine close, including Ctrl-C.

## Voice

<p align="center">
  <img src="docs/images/voice-pipeline.png" alt="Timeline of the spoken request 'Okay, open the calendar': the microphone signal, voice detection closing the sentence after 300 ms of quiet, the screen being read while the person still speaks, the action being planned from the text made at the pause, the final text from Parakeet, and the filler word removed. Below it, the five things a sentence can be: a request, unfinished, an answer, stop, or a filler" width="900">
</p>

In the two local modes, speech is turned into text on your Mac. The
drawing is an example with the app's default timings. What happens on the way:

- **Listening.** Skyfall resamples the microphone to 16 kHz and, on a device with
  several channels, uses the one that hears you. It carries on when headphones
  connect or the input changes. It listens always, after "Hey Skyfall", or while
  you hold ⌥Space.
- **Keeping the first word.** Silero VAD notices speech slightly late, and gets
  less attentive after a few seconds of quiet. Skyfall feeds it 20 ms at a time,
  restarts it every second while nobody speaks, and adds up to 500 ms of earlier
  audio to each sentence, so "Go to Appearance" doesn't become "to Appearance".
- **A head start.** As soon as you start to speak (or have said "Hey Skyfall"),
  Skyfall reads the screen.
  If the model is loaded and the screen isn't too large, it also prepares the
  model's prompts.
- **Text.** Parakeet TDT shows live text about once a second, and again as soon
  as you pause. The sentence ends after 300 ms of quiet. In silence nothing is
  transcribed.
- **Planning at the pause.** The text made at the pause is usually the final one,
  so Skyfall starts to plan from it without waiting for those 300 ms. The plan is
  shown only if the final text matches. Irreversible requests always wait for
  the final text.
- **Request or not?** "Okay" and "um" are dropped, and "Show me…" waits 700 ms
  for the rest. "Yes" or "no" answers an open question, and "stop" ends the
  running request. Your speech corrections are applied last, except to text you
  ask Skyfall to type.

With "Speak replies" on, the Mac's own sound is taken out of the signal when the
system's default microphone is in use, and what still sounds like the reply is
ignored. You can talk over it.

Apple SpeechAnalyzer can replace Parakeet and Silero VAD without another model
download. It gets the names of your apps as hints, and a fresh analyzer for each
phrase, because a used one loses words. The code is in
[`SkyfallVoice`](swift/Sources/SkyfallVoice) and
[`SkyfallSession`](swift/Sources/SkyfallSession);
`scripts/make_voice_diagram.py` draws the timeline.

### Voice benchmarks

`bench/voice/` measures the speech path: 30 spoken commands (the everyday
requests, the 17-task eval set and three barge-in stop words) × 3 macOS voices
× 2 speech rates × 3 noise beds (clean, pink, hum) = 540 fixtures, synthesized
locally with `say`(1) (`scripts/make_voice_wavs.sh` regenerates them).
Four candidates are timed against them — Apple SpeechAnalyzer behind a Silero
VAD gate, and sherpa-onnx running Whisper base, Moonshine tiny and Parakeet
TDT 0.6B v3 int8 — in `bench/voice/RESULTS.md`, with every binary's SHA-256 in
`bench/voice/ASSETS.md`. Parakeet behind the VAD gate is the recommendation:
clean-set WER 0.000 with 100 % exact paced transcripts, and a 398 ms median
endpoint at the 300 ms VAD silence threshold.

`bench/voice/E2E.md` feeds paced WAV files through the real session and times
speech end → preview end to end. With speculation and the window thumbnail
moved off the request path, the decision median falls 2275.7 → 293.2 ms and
speech end → preview 2393.1 → 336.5 ms (round 10b). That run made live text
every 250 ms. The app does so every second and at each pause, which is as fast:
353 ms against 356 ms at 250 ms (medians of 54 clips, 2026-12-23), with half the
transcription work. The bench can also close the segment
on a stable partial that already completes the request, before the 300 ms
silence threshold (`--early-endpoint`); the app does not. When the voice models are missing or the default
input is digitally silent, the bar names the missing part or the input device
and points to Settings › Models or Sound settings.

## Benchmarks

<p align="center">
  <img src="docs/images/speed-comparison.png" alt="Bar chart of median time to first action, Skyfall versus a leading open-source cloud agent: searching under 1 vs 1,194 ms, clicking 1,154 vs 1,660 ms, opening the find bar under 1 vs 1,170 ms, scrolling under 1 vs 6 ms" width="900">
</p>

The cloud agent's numbers come from its own published benchmark, which uses a
simulated app and replayed model delays on a different Mac, so read this as an
indication, not a head-to-head race. It shows the first text of a written
answer after 1.2 s; Skyfall's full answer takes 2.0 s. The clocks and scenarios
are compared in
[bench/results/RESULTS.md](bench/results/RESULTS.md#how-these-differ);
`scripts/make_speed_chart.py` draws the chart.

Measurement only, preview mode, fixture AX trees under `bench/`:

- **`skyfall bench everyday`** runs the ten everyday requests plus the
  still-page case (`bench/everyday/cases.json`) through one warm model and
  classifies the first proposed action: `CORRECT_INSTANT` (rule hit),
  `CORRECT_MODEL`, `WRONG`, `WOULD_USE_VISION`, `DECLINED` or
  `NOT_MEASURABLE_IN_PREVIEW`.
- **`skyfall bench speed`** times the cascade with real clocks across the five
  scenarios: `answer` (model route), `click` (vision grounding), `search`,
  `scroll` and `find` (instant layer), plus five fresh processes for the first
  request after launch.
- **`skyfall bench tasks`** runs 52 whole requests through the live loop with
  the real model against small simulated apps (`SkyfallTaskBench`), so nothing
  is clicked or typed on your Mac. A task passes when its goal is reached, the
  session says so and nothing else was changed; otherwise it counts as
  `gave_up`, `unnoticed`, `false_done`, `wrong_action`, `unconfirmed` or
  `timeout`. `--verbose` prints the steps and model calls of each failure.
  The apps are simplified models of the real ones: use the results to compare
  versions, not as a success rate on a real Mac.
- **`scripts/bench_compare.py`** renders [bench/results/RESULTS.md](bench/results/RESULTS.md)
  from those JSONs plus the baseline's published speed JSONs (a cloud-model
  desktop agent), with the clock and scenario differences spelled out.

Recorded 2026-12-21, Apple M4 Pro, release build, 30 runs per scenario:

| scenario | action p50 / p95 | stage | ok |
|---|---:|---|---:|
| search | 0 / 0 ms | instant layer | 30/30 |
| click | 1154 / 1181 ms | vision grounding | 30/30 |
| scroll | 1 / 1 ms | instant layer | 30/30 |
| find | 1 / 1 ms | instant layer | 30/30 |
| answer | 2037 / 2139 ms | answer route | 30/30 |

Everyday totals (11 cases): CORRECT_INSTANT 10 · NOT_MEASURABLE_IN_PREVIEW 1.

Raw model token speed (Apple M4 Pro), base `gemma-4-E2B-it` vs Skyfall-tuned
`gemma-4-E2B-skyfall`:

| metric | gemma-4-E2B-it | gemma-4-E2B-skyfall |
|---|---:|---:|
| Decode speed | 51–55 tokens/s | 51–56 tokens/s |
| Prefill, 1,024 tokens (about a router prompt with its screen summary) | 4,300–5,500 tokens/s | 4,500–5,400 tokens/s |
| Time to first token after a 1,024-token prompt | 0.21–0.26 s | 0.22–0.25 s |
| Time to first token, short chat prompt | ~0.04 s | ~0.04 s |
| One-time load (compile is cached after the first run) | ~5 s | same |

The speed table is the cascade without the reuse caches. In the round-10 run
with `--vision-cache` against an unchanged screen, the click scenario drops
1129 → 381 ms (runs 2–30 serve the cached point), and an observer-backed live
AX walk drops 37 ms → 0 ms after the first walk
(`skyfall-voice-bench tree-walk --runs 30`); `bench/voice/E2E.md` records both.

A 17-task evaluation (`scripts/eval_cascade.sh`, against
`tests/fixtures/safari_tree.txt`) reproduces the full cascade table: correct
picks, fallthroughs, abstentions, the confirmation check and per-stage
latency.

## Repository layout

```
config/          app.env (bundle identity, pins), models.lock, runtime.lock
scripts/         build, sign, notarize, dmg, icon, runtime fetch, local
                 codesign setup, benches
swift/
  Sources/
    SkyfallCore/       AX walk + observer cache, cascade, grammar, router,
                       safety, vision cache, model backend
    SkyfallLiteRT/     dlopen bindings to liblitert-lm.dylib
    CSherpaOnnx/       C headers for the sherpa-onnx dylibs
    SkyfallVoice/      VAD, voice engine, voice fixtures + manifest
    SherpaLayoutProbe/ C-vs-Swift struct layout checks
    SkyfallSession/    the session layer: events, snapshots, drivers
    SkyfallOnboarding/ download manager, permissions, models.lock parsing,
                       onboarding UI
    SkyfallApp/        the menu-bar app: bar, card, settings, onboarding
    SkyfallTaskBench/  whole-task benchmark: simulated apps, tasks, grading
    SkyfallFixtureApp/ live-control fixture (buttons, field, list, trash, undo)
    skyfall/           the CLI
    skyfall-voice-bench/  voice, E2E and tree-walk benchmarks
  Tests/               core, session, voice, onboarding suites
bench/           everyday/speed fixtures + results, voice fixtures + RESULTS,
                 E2E.md
tests/fixtures/  safari tree + bench image for the eval and the tests
docs/            RELEASING.md, images/
assets/          app icon source + .icns
```

## Tests

`swift test` runs the core, session, voice and onboarding suites (download
manager against a local test server, onboarding state machine, cascade and
grammar, live-control with an injected poster and event tap). Two tests
(`RealModelTests`: element decision and vision grounding) load the real
model and skip unless `SKYFALL_REAL_MODEL=1`. Tests that post real CGEvents
run only when `SKYFALL_LIVE_TESTS=1` and target `SkyfallFixtureApp`.

## Scripts

| Script | Purpose |
|---|---|
| `build_app.sh` | `swift build -c release` + assemble and locally sign `build/Skyfall.app` |
| `setup_local_codesign.sh` | create the self-signed "Skyfall Local Development" identity so privacy grants survive rebuilds |
| `fetch_runtime.sh` | pinned runtime dylibs → `build/runtime/` + `runtime.lock` |
| `sign_app.sh` / `make_dmg.sh` / `notarize.sh` / `make_icon.sh` | the release chain (docs/RELEASING.md) |
| `eval_cascade.sh` | the 17-task evaluation, one warm batch |
| `bench_compare.py` | renders `bench/results/RESULTS.md` |
| `make_speed_chart.py` | draws `docs/images/speed-comparison.png` from the speed JSONs |
| `make_voice_diagram.py` | draws `docs/images/voice-pipeline.png`, the voice timeline |
| `make_ui_demo.sh` | draws `docs/images/ui-demo.gif`, the README animation, from the app's own views |
| `make_social_preview.sh` | draws `docs/images/social-preview.png`, the repository's social card; uploaded by hand |
| `make_voice_wavs.sh` | regenerates the 540 voice fixtures |
| `memguard.sh` | runs a command under a resident-memory limit (tree-aware) |
| `lint_names.sh` | lint committed files for names and personal paths |

## Status

Asking is the default: the cascade proposes an element and a click point, the
overlay shows them, and an app that is not allowed yet gets a question. A task
that moves to another app asks again. Settings and the menu bar can switch to
only showing, or to all apps. Once allowed, Skyfall performs the proposed action, re-reads
the screen, and decides the next step until the request is done, the cascade
asks a question, the same step would repeat, or the 20-action limit is
reached. Complete instant commands such as `scroll down` still stop after
their plan. It pauses on physical mouse or keyboard takeover, and
stops on Esc, the action card's Stop button, or ⇧⌘Esc. Irreversible actions
need a hardware click or key press. Every performed action is logged locally under
`~/Library/Application Support/Skyfall`.
