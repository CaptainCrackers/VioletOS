# Violet Agent for macOS: audit

Read on 7 December 2026, against `main` at `26424f5d` (Show Bro’s replies and progress in Mac chat, #211). The app was built in Debug and run under a separate profile (`VIOLET_AGENT_PROFILE=design --no-speech`) to see it as a new owner does.

## The idea it should serve

The phone's builder is the agent: you double-tap the side key, say what you want, and it is built. The Mac companion is the hub around that agent:

- where your Violet phone lives: paired once, seen online or not, its apps, its screen, its Shield;
- everything you have built, and what the agent is building now;
- where you connect the agents that do the work: the local model, Codex (ChatGPT), Claude, and others;
- the way into the project: the missions, their points, and the leaderboard, as the website tells it.

It should feel like the same product as the website: dark ground, one warm white in three strengths, fine lines, a mono voice for labels, one red mark for where you are.

## What it has now

The engine is far ahead of the face. Under the window there is a great deal that works:

| Area | What exists | Where |
| --- | --- | --- |
| Pairing | QR either way (Mac shows a code, or reads the phone's with the camera), one-time codes, an encrypted link over a relay, a direct UDP path when it can find one, several phones on one Mac, a primary phone and discreet phones locked behind Touch ID | `HostModel`, `PhoneLink`, `Secure`, `Relay`, `Direct`, `Scanner`, `Store` |
| The agent | A local voice server per phone (VAD, ASR, Inkling 2 Mini, Phonon TTS), or Codex CLI for harder turns, or the Bro backend; typed turns from the Mac; streamed replies (`assistant_partial`); tasks with goal, status, steps, detail and timing (`task` events) | `AgentModel`, `VoiceAgent`, `BroAgent`, `voice/` |
| Building | Builds as the agent's tasks; a local builder or Codex in a sandboxed workspace per phone; installs over the link; GitHub apps (`violetos` topic) fetched before writing new ones; Chariot backends; publishing to GitHub | `LocalInklingBuilder`, `Codex`, `AppModel*`, `Publisher`, `GitHubApps` |
| Missions | The phone's Missions app hands a mission (`VioletOS Mission #N …`) to the Mac, which builds and installs it, with retry | `MissionBuilds`, `AgentModel.retryMission` |
| Apps | A shelf of the phone's apps, run on the Mac natively or mirrored live from the phone, uninstall | `PhoneAppsView`, `MacAppRunner`, `PhoneMirrorView` |
| Shield | Telemetry, a Core ML model, signed warnings to the phone | `Shield/` |
| Accounts | Bundled GitHub CLI and Codex sign-in, Chariot, a model inventory with downloads and imports | `GitHubConnect`, `CodexLogin`, `LocalModelsStatus` |
| Plugins | Locomo Music, set up from the app | `LocomoPlugin`, `LocomoSetup` |
| Testing | `--pair`, `--show-code`, `--say`, `--install`, separate profiles, host tests | README "Testing without a person" |

## What is wrong with the face

- **Three looks at once.** `TileWall` (warm grey tiles, a pixel-dot glyph set), `VioletPalette` ("Swiss editorial light", cobalt, emerald, amber, vermilion) and stock macOS `Form`s and `TabView`. None of them is the website's look. Everything is forced to light mode.
- **The first run is a dead end.** With no phone paired the window says "Connected Phones" over an empty grey field. Pairing hides behind a small `Pair Phone…` key in the corner. When the Keychain refuses (an ad-hoc signed build does, see below) the key is disabled and one sentence says "The Mac couldn’t access its pairing keys." with nothing to do next. An `Advanced Options` sheet showed itself on launch.
- **Pairing says little.** The sheet is a segmented picker and a 420 pt QR. It never says how to find the phone, how long the code lasts, that it expired, that the relay is unreachable, that the camera was refused, or what to do about any of it. After success the sheet just closes.
- **The agent is a chat log.** Bubbles in two greys and a typing indicator. A build, the most important thing the agent does, shows only as the words "Building an app…" under the list. Task steps, the goal, timing and the streamed reply already arrive from the voice server and are thrown away by the view. There is no stop, no way to send a second message while one runs (it is simply sent), no sign of what the phone heard, no approval step before something leaves the phone.
- **Hierarchy by tab bar.** Seven tabs (`Agent`, `Apps`, `Builds`, `Violet Shield`, `Locomo`, `Settings`, `+`) of equal weight, the phone's name above them, and a second level of `Manage`, `Advanced Options…`, `Rename…` and `Details` keys. The agents you can connect (local, Codex, Claude) are spread across three of those places; Claude is not offered at all.
- **Missions stop at the phone.** The website's missions (apps, OS, security, with points) and its leaderboard do not exist in the app, though the app is where you would do the work.

## Findings from running it

- The ad-hoc signed Debug build cannot read its pairing keys from the login Keychain, so pairing is disabled. A build signed with the team identity does not have this problem. The first-run screen has to say what to do when it happens.
- The project does not generate when `build/shield` is missing: xcodegen lists the optional Core ML packages anyway and `coremlc` fails. `make shield-train` or a spec without those three entries works around it.
- `git fetch` fails in this checkout family because of a broken local branch name (`refs/heads/faceplate-ui-integration 2`, with a space). Fetching through a scratch repository that borrows this one's objects works.

## How the two big chat apps handle an agent at work

Read from the shipped bundles of the ChatGPT and Claude Mac apps (`/Applications`, static strings only, nothing run; REA evidence `ev_1a619de7…` and `ev_72b312fa…`), what they show and say:

- **A turn that works out loud.** ChatGPT shows "Working for {time}" while a turn runs and folds it into "Worked for {time}" (or "You stopped after {time}") with the steps under it: "Explored", "Editing {file}", "Ran …", "MCP {tool} on {connector}".
- **Approvals as a row in the flow.** "Permission request: {reason}", with "Allow once", "Always allow", "Allow this conversation" and "Deny"; an auto-review that says "Checking whether this action can proceed" and then why something was or was not approved. Claude's app states the rule plainly: the person approves each action and sees exactly what is about to happen.
- **Talking while it works.** Both let you write during a run. A follow-up is either queued (Claude: "Send now" on each queued message, reorder, remove) or steers the current run (ChatGPT: a setting, and ⌘⇧↩ to do the opposite once).
- **Stopping is a first-class key.** "Stop", and "Stop this attempt and retry?" with "Keep waiting".

What Violet takes from that is the structure, not the look: the run as a visible, timed object that folds away when done; approvals inline, with the exact action named; follow-ups queued with a "send now"; one stop key. What is Violet's own: the run is drawn as the website's stage ruler (you say it, the store, it writes it, it builds it, it is on your phone, you share it), with the red mark on the stage it is at.

## What it needs

- **One look:** the website's. Values in one place (`Violet` in `VioletTheme.swift`), the old palettes mapped onto them so every screen changes at once.
- **A first run that cannot fail silently:** welcome, find the phone, pair (both directions), name it, connect an agent. Every failure named, with the one thing to do about it.
- **A hub, not a tab bar:** a rail at the left with the phone at the top (drawn in lines, online or not), then agent, apps, missions, shield, settings, and the agents you have connected at the foot.
- **An agent view worth staring at:** the reply streaming in, the run as a stage ruler with time, the build as a card, approvals inline, follow-ups queued, stop always within reach, what the phone heard shown as it is heard.
- **Missions in the app:** the same list as the website (kind, status, points, search, sort, copy prompt, start) and the leaderboard, with "build it" for app missions going straight to the agent.
- **Agents as a place:** local model, Codex, Claude Code, others; what each is for, whether it is ready, one action each.

## What to build first

1. **The theme** (`VioletTheme.swift`): fonts, colours, keys, line boxes, the stage ruler. It changes every screen at once, so it comes first.
2. **Onboarding**, because nothing else is seen until a phone is paired, and because the Keychain and relay failures are real today.
3. **The agent view**, because it is the product. It runs on data the app already has (`lines`, the streamed reply, `tasks`, `textTurnStatus`, `heard`), so most of it is real from day one.
4. **Missions**, from the website's own list and GitHub's contributors.
5. **Agents**, then the rest of the screens restyled in place (apps, shield, settings), which the theme does most of.

Still to wire after this round, because the phone or the voice server does not yet send it: approvals (the voice server has no "ask before acting" event; the Mac side is drawn and ready), a stop for a typed turn (only builds can be stopped today), points and missions from a real source rather than the website's proposal, and Claude as a builder (today Claude Code can only be pointed at the repository with a mission prompt).

## Built in this round

Screens are in [screenshots](screenshots), drawn with `--preview` and `--snapshot` (README, "The window").

| Part | State |
| --- | --- |
| Theme (`VioletTheme.swift`), with `TileWall` and `VioletPalette` mapped onto it | Real. Every older screen (apps, shield, settings, local models, Locomo) now draws in the dark look. |
| First run (`Onboarding.swift`) | Real: pairing both ways goes through `HostModel` as before. The relay failure appears after 12 s without the relay; the Keychain and camera failures come from the real checks. The emulator path is instructions only; it pairs by itself. |
| Hub (`Hub.swift`) | Real: phones, online state, direct or relay, building, the agents' states, manage menu, several phones. |
| Agent (`AgentConversation.swift`) | Real: lines, the streamed reply (`assistant_partial`, now published), runs from `text_status`, build cards from the voice server's tasks and from mission builds, retry, stop for mission builds, follow-ups queued while a run is working, what the phone hears. Mocked: approvals (no backend event yet), and stop for a typed turn or a voice-task build (no safe call yet). |
| Missions (`Missions.swift`) | The list and points are the website's proposal, built into the app. The leaderboard is live from GitHub, with the last-seen numbers as a fallback. **build it** puts the mission into the agent's composer; **copy prompt** is the website's prompt. |
| Agents (`AgentsView.swift`) | Real for the local model and Codex (sign-in, state). Claude Code is detected on disk and given a prompt; it does not build for the phone yet. |

Not yet verified with a phone: the hub, the agent view and pairing were drawn with the preview data and the real first run (on an unsigned build, so the Keychain failure). A signed build paired to a handset or the emulator should be walked through before this merges.

Next, in order: an `approval` event from the voice server (publish, remove an app, deploy a backend) answered from the card; a stop for typed turns; missions and points from the repository's issues rather than the website's list; Claude Code as a builder next to Codex (the same `install_app` tool, through its MCP); the apps shelf redrawn as a list of what you built, with where each came from.

## Second round: the agent alone

The owner's verdict on the first round: cluttered, confusing, and the look should not be the website's. The brief now: Apple and Teenage Engineering's child, liquid interaction, content kept very simple, and the agent first, feeling like ChatGPT's latest app on Apple's platforms.

- **Taste, measured properly.** extract-taste ran on each reference and left a canvas with its values, rules and pieces in `taste/`: apple (`#1d1d1f` on white and `#f5f5f7`, 28 px cards, springs with 0.78–1 damping), neo (black at 72 % on `#f7f7f7`, pills everywhere, one orange `#ff5c00`, text resolving out of a 2 px blur on an overdamped spring), truffle (one weight, one dark key at 80 % black, hover fills fading in over 250 ms, press to 0.98), gentle.systems (aluminium `#f6f6f6`, 26 px pills, steps as pills, motion of a few pixels).
- **ChatGPT, read with REA** (`taste/chatgpt-study.md`): critically damped springs at about 300 ms almost everywhere, enter on `cubic-bezier(.19,1,.22,1)`, a composer of radius 28 with round 32–36 px keys, your message a 16 px-radius bubble at 5 % ink, theirs plain text in a 42–48 rem column, a dot pulsing to 1.25 over 1.25 s and a 2 s shimmer while waiting, the composer at 42 % of the height on the empty screen.
- **Built:** the agent alone (AgentWindow, AgentView, Style), home with the composer gliding down on the first message, words lifting and resolving, step pills, approvals, queued follow-ups, the send key turning into stop, Liquid Glass, a status pill and a pairing sheet. The hub, missions, onboarding and agents pages of the first round are removed from the window (in git history at 055f7f1e); apps, Shield, settings and Locomo keep their code but are not shown.

Still mocked: approvals, a stop for typed turns. Not yet seen on a phone: everything above was drawn with preview data or on an unsigned build.
