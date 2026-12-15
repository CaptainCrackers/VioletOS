# Non-Fragile, Zero-LLM-Per-Tap Human-UI Eval Harness — Architecture & Red-Team Spec

**Target branch:** `VioletOS-v2-combined` (integrates Tracks 1–5 + `VioletOS-emulator-control`)  
**Principle:** Zero hardcoded `(x, y)` coordinates, zero `sleep(N)` synchronization, zero external Python/Node packages, zero LLM calls per tap/assertion.

---

## 1. Mac `Violet Agent.app` Side

### 1.1 Exact SwiftUI `.accessibilityIdentifier(...)` Inventory

Currently only 3 identifiers exist in the entire Mac app (`Shield/ShieldView.swift`). Adding the following deterministic identifiers in `VioletOS-v2-combined` gives 100% coordinate-free AX coverage across all E2E flows:

| File | View / Control | `.accessibilityIdentifier(...)` | Notes |
|---|---|---|---|
| `Sidebar.swift` | Sidebar toggle (in sidebar) | `"sidebar.toggle.hide"` | Top-right of `Sidebar` |
| `Sidebar.swift` | Sidebar toggle (in top bar when hidden) | `"sidebar.toggle.show"` | `AgentShell.topKeys` |
| `Sidebar.swift` | Top-bar New Chat button | `"topbar.new_chat"` | Visible when sidebar hidden |
| `Sidebar.swift` | Top-bar Phone panel toggle | `"topbar.phone_panel_toggle"` | Already has `.accessibilityLabel("Phone")` |
| `Sidebar.swift` | New chat | `"sidebar.nav.chat"` | Start a fresh conversation and focus the composer |
| `Sidebar.swift` | Nav row: Missions | `"sidebar.nav.missions"` | `place = .missions` |
| `Sidebar.swift` | Nav row: Your apps | `"sidebar.nav.apps"` | `place = .apps` |
| `Sidebar.swift` | Nav row: active builder | `"sidebar.builder.\(b.id)"` | Dynamic per build |
| `Sidebar.swift` | Pinned build overflow | `"sidebar.all_builds"` | Opens Your apps |
| `Sidebar.swift` | Chat history | `"sidebar.chat_history"` | Scroll this region while the build rows and Chats heading stay in place |
| `AgentView.swift` | Live status | `"chat.activity"` | Alongside the current ring |
| `Missions.swift` | Mission result | `"chat.mission.\(mission.id)"` | Starts the selected app or plan |
| `Sidebar.swift` | Chats heading | `"sidebar.chats_heading"` | Fixed above history, with New chat in the main navigation |
| `Sidebar.swift` | Current chat row | `"sidebar.chat.current"` | `place = .current` |
| `Sidebar.swift` | Device chat group header | `"sidebar.group.\(group.key)"` | `emulator` vs `physical:...` |
| `Sidebar.swift` | Non-default live device chat row | `"sidebar.live_device.\(group.key)"` | Physical phone live turn |
| `Sidebar.swift` | Saved chat row | `"sidebar.chat.\(chat.id.uuidString)"` | Per saved chat |
| `Sidebar.swift` | Nav row: Buy Violet | `"sidebar.nav.buy_violet"` | Conditional |
| `OnboardingView.swift` | Connect your agent | `"sidebar.nav.connect_agent"` | Open Settings → Models |
| `Sidebar.swift` | Nav row: Violet (Phone tab) | `"sidebar.nav.violet_tab"` | `tab = .phone` |
| `Sidebar.swift` | Nav row: Settings | `"sidebar.nav.settings"` | `place = .settings` |
| `Sidebar.swift` | Settings section rows | `"settings.section.\(item.rawValue.lowercased())"` | `look`, `models`, `updates` |
| `Sidebar.swift` | Paired physical phone status | `"violet_tab.physical.status"` | `"Connected"` / `"Offline"` |
| `Sidebar.swift` | Paired physical phone start/stop emu | `"violet_tab.emulator.toggle"` | Start/Turn off emulator |
| `Composer.swift` | Chat input `TextField` | `"composer.input"` | Main MacChat input |
| `Composer.swift` | Attach files menu | `"composer.attach"` | `+` menu |
| `Composer.swift` | Model picker pill | `"composer.model_pill"` | `ModelPill` |
| `Composer.swift` | Thinking picker pill | `"composer.thinking_pill"` | `ThinkingKey` |
| `Composer.swift` | Dictate button | `"composer.dictate"` | `MicKey` |
| `Composer.swift` | Send / Voice Chat action button | `"composer.send"` (when `!empty`) / `"composer.voice_start"` (when `empty`) | Or stable `"composer.action"` + `.accessibilityValue(empty ? "voice" : "send")` |
| `AgentView.swift` | Chat history `ScrollView` | `"chat.history"` | Contains user + agent rows |
| `AgentView.swift` | User message bubble | `"chat.msg.user.\(item.id)"` | `YourMessage` |
| `AgentView.swift` | Agent message bubble | `"chat.msg.agent.\(item.id)"` | `AgentMessage` |
| `AgentView.swift` | Streaming / presence row | `"chat.presence"` | `PresenceRow` (exists while agent busy) |
| `AgentView.swift` | Approval card buttons | `"chat.approval.allow"`, `"chat.approval.always"`, `"chat.approval.deny"` | `ApprovalCard` |
| `AgentView.swift` | Build card container & buttons | `"chat.build.\(b.id)"`, `"chat.build.open"`, `"chat.build.stop"`, `"chat.build.retry"`, `"chat.build.send_to_violet"` | `BuildRow` |
| `Emulator.swift` | `PhonePanel` container | `"phone_panel"` | Right-side emulator drawer |
| `Emulator.swift` | `PhonePanel` status text | `"phone_panel.status"` | `"VioletOS emulator · live"` etc. |
| `Emulator.swift` | `PhonePanel` power off / close | `"phone_panel.power_off"`, `"phone_panel.close"` | Header buttons |
| `Emulator.swift` | `EmulatorScreen` live canvas | `"emulator.screen"` | Attach to the inner `w-12 x h-12` clipped frame! |
| `Emulator.swift` | `EmulatorScreen` idle buttons | `"emulator.idle.start"`, `"emulator.idle.build"`, `"emulator.idle.choose"` | Idle/missing/failed states |
| `EmulatorControlsView.swift` | `EmulatorLayerBadge` | `"emulator.layer_badge"` | `"Stock OS"` / `"Custom OS"` / `"Checkout"` |
| `EmulatorControlsView.swift` | `EmulatorFallbackBanner` + dismiss | `"emulator.fallback_banner"`, `"emulator.fallback_banner.dismiss"` | Safe OS revert notice |
| `EmulatorControlsView.swift` | Quick controls row | `"emulator.quick.start_stop"`, `"emulator.quick.reboot"`, `"emulator.quick.home"`, `"emulator.quick.power"`, `"emulator.quick.screenshot"`, `"emulator.quick.controls"` | `EmulatorQuickControlsRow` |
| `EmulatorControlsView.swift` | Controls sheet container & Done | `"emulator.controls.sheet"`, `"emulator.controls.done"` | Sheet header |
| `EmulatorControlsView.swift` | Action status banner | `"emulator.controls.status_banner"` | Feedback text |
| `EmulatorControlsView.swift` | OS Layer buttons | `"emulator.controls.apply_os"`, `"emulator.controls.reset_stock"`, `"emulator.controls.hard_reset"`, `"emulator.controls.factory_reset"` | OS Layer card |
| `EmulatorControlsView.swift` | Factory Reset Alert buttons | `"emulator.controls.factory_reset.confirm"`, `"emulator.controls.factory_reset.cancel"` | Destructive confirmation |
| `EmulatorControlsView.swift` | Log tabs & text | `"emulator.controls.logs.picker"`, `"emulator.controls.logs.text"`, `"emulator.controls.logs.refresh"` | Live Logs card |
| `EmulatorControlsView.swift` | Track 1 (Hot-Swap) controls | `"emulator.controls.hotswap.target"`, `"emulator.controls.hotswap.apply"`, `"emulator.controls.hotswap.rollback"`, `"emulator.controls.hotswap.autoswap"` | `LIVE RAM HOT-SWAP (VHSP)` |
| `EmulatorControlsView.swift` | Track 2 (Toolchain/Studio) controls | `"emulator.controls.toolchain.verify"`, `"emulator.controls.studio.component"`, `"emulator.controls.studio.rebuild_apply"` | `OS COMPONENT STUDIO` |
| `EmulatorControlsView.swift` | Track 3 (VSHM Ring) controls | `"emulator.controls.shm.text_input"`, `"emulator.controls.shm.send"`, `"emulator.controls.shm.lock"`, `"emulator.controls.shm.wake"` | `UNIFIED SHARED-MEMORY RING (VSHM)` |
| `EmulatorControlsView.swift` | Track 4 (HVF) controls | `"emulator.controls.hvf.policy"`, `"emulator.controls.hvf.retry"` | Accelerator Policy |
| `BuilderView.swift` | `AppsPage` built-in & agent tiles | `"apps.agent.\(b.id)"`, `"apps.builtin.\(app.packageName)"` | `AppsPage` |
| `BuilderView.swift` | `BuilderView` actions | `"builder.open_on_phone"`, `"builder.send_to_violet"`, `"builder.stop"`, `"builder.retry"`, `"builder.share"` | `BuilderView` |
| `PhoneMirrorView.swift` | Live phone mirror viewport & controls | `"phone_mirror.canvas"`, `"phone_mirror.home"`, `"phone_mirror.refresh"`, `"phone_mirror.live_toggle"`, `"phone_mirror.status"` | Physical handset mirror |
| `AgentWindow.swift` | `PhoneDetails` / `PairingGuide` | `"phone_details.pair_another"`, `"phone_details.signin_chatgpt"`, `"pairing.qr_code"`, `"pairing.retry"` | Device pairing |

### 1.2 macOS `AXUIElement` Driver Choice: Compiled Swift CLI (`violet_ax_driver.swift`)

| Option | Deps on this Mac | Latency | Reliability | Verdict |
|---|---|---|---|---|
| **Compiled Swift CLI (`swiftc -O`) + NDJSON daemon** | **Zero** (`/usr/bin/swiftc` built-in) | **<2 ms** (daemon) / ~15 ms (CLI) | Native `ApplicationServices` (`AXUIElement*`), `CGEvent`, `AppKit`, strongly typed CF bridging | **WINNER** |
| Python + PyObjC (`Quartz`/`ApplicationServices`) | Missing (`ModuleNotFoundError: Quartz` on `/usr/bin/python3` 3.9.6) | ~120 ms | Requires `pip install pyobjc` | Rejected |
| Python + `ctypes` to `ApplicationServices.framework` | Zero | ~30 ms | Fragile manual CFType/AXValue struct layouts on arm64 | Rejected |

Draft implementation: `violet_ax_driver.swift` (single file, compiles in <1.5s, supports both one-shot CLI commands and persistent `daemon` JSON-RPC over stdio).

---

## 2. VioletOS Side (Emulator AND Physical Device)

### 2.1 Existing Live State Already Available
- **Emulator (`EmulatorRAMInspector` + Track 3 `EmulatorShmRing` + `EmulatorControlServer`):**
  - `guest.ram` mmap gives zero-copy 720×1600 BGRA8888 framebuffer (`0x7945_0000`), dirty-rect sequence (`DIRT`), compositor telemetry (`CMPS`: `frames`, `overBudget`, `lastTicks`), power state (`0x4900_2000`), and `OLOG` ring (`0x4922_0000`).
  - Track 3 `VSHM` (`0x4912_0000`) already publishes live `ShmTelemetry`: `locked`, `opened`, `pinSet`, `covers`, `asleep`, `focused`, `agentPaired`, `agentOn`, `homeReady`, `fgPid`, `runningCount`, `presentCount`, `fgApp`, `modeName`, `displayUiMode`, `displayUiFlags`.
- **Physical Device (`apps/open/agent/src/control.rs` + `runtime/open/device.rs`):**
  - Encrypted PhoneLink `{"t":"phone","id":N,"action":...}` supports `front`, `list_apps`, `open_app`, `home`, `gesture`, `screenshot`, `screenshot_display`, `screen_share_status`.
  - USB diagnostics (`services/usb-diagnostics/host/moto_debug.c`) routes `@sys <cmd>` directly to `runtime/open/device.rs`.

### 2.2 Minimal Semantic UI Tree / Layout Metadata Hook (Shared Across Emulator & Physical Device)

We add **one tiny, unified JSON schema (`violet.ui_tree.v1`)** published by VioletOS apps and served identically over both Emulator Control Server and PhoneLink/USB:

#### A. App-side publication (`apps/lib/violet/src/faceplate/semantics.rs` + `apps/open/home/src/main.rs`)
- New ~70-line helper `violet::faceplate::semantics::publish(app_name, &UiTreeSnapshot)` writes atomically (`tmp` + `rename`) to `/tmp/.ui-tree/<app_name>.json` (capped at 16 KiB, only written when `visual_changed || layout_changed || scroll_settled` — **zero per-frame overhead**).
- In `apps/open/home/src/main.rs` (right after `home.layout` updates or scroll settles):
  - Iterates `s.apps.iter().enumerate()`, calls `home.tile_rect(i)` (exact screen-space device pixels `[x, y, w, h]` from `bento.rs`!), records:
    - `id`: `"tile.\(app.name)"`
    - `role`: `"app_tile"`
    - `package`: `app.name`
    - `label`: `home.layout.title_of(&app)`
    - `rect`: `[r.x0, r.y0, r.width(), r.height()]` (in 720×1600 device pixels)
    - `visible`: `r.y1 > 0 && r.y0 < 1600`
    - `running`: `s.running.contains(&app.path())`
    - `lead`: `i == 0`
    - `color`: optional `#RRGGBB` if tile has custom `Face.color`
  - Also includes `agent_key` (`home.key_layout(&s)`), `update_card` (`home.update_rect()`), `build_card` (`home.build_rect()`), and `scroll_y`.
- Other faceplate apps (e.g. `music`, `settings`, `calculator`, user-built apps) can call the same `semantics::publish(...)` for buttons/labels/tabs; if an app doesn't publish one, `elements` is `[]` and `active_app` + `locked`/`covers`/`frame_seq` are still authoritative!

#### B. Runtime aggregation (`runtime/open/device.rs`)
- Add `/dev/violet/sys` verb `ui-tree` (allowed for boot-image agent + USB diag + VSHM):
  - Reads live runtime state: `active_app` (`self.foreground` name or `"home"`/`"apps"`), `focused`, `locked` (`trusted_ui::locked()`), `covers` (`trusted_ui::covers()`), `asleep` (`self.power.asleep`), `frame_seq` (monotonic present counter), `screen: [720, 1600]`.
  - Reads `/tmp/.ui-tree/<active_app>.json` from `self.fs` (if present and fresh) and embeds `"tree": ...`.
  - Returns one compact JSON line (~1–3 KiB).

#### C. Dual Transport Endpoints (Same JSON Contract!)
1. **Emulator (`EmulatorControlServer.swift` + `EmulatorShmRing.swift`):**
   - `GET /v1/ui/tree` → Queries `ui-tree` via VSHM command ring (sub-ms!), merges `ShmTelemetry` + `EmulatorRAMInspector.readDirtyState().seq` + `readCompositorTelemetry().frames`.
   - `POST /v1/ui/tap` → Accepts `{"element": "tile.music"}` or `{"package": "music"}` or `{"label": "Music"}`; resolves live `rect` from `ui-tree`, verifies `visible == true && !locked && !covers`, taps safe center `(x + w/2, y + h/2)` via VSHM touch ring.
   - `POST /v1/ui/region-color` → Accepts `{"element": "tile.music"}` or `{"rect": [x,y,w,h]}`; samples inset interior pixels directly from mapped `guest.ram` framebuffer (never affected by Mac window position, size, or DPI!) and returns dominant HSV `(h, s, v)`, hex RGB, and named hue bucket (`yellow`, `blue`, `red`, `green`, `neutral`, etc.).
2. **Physical Device (`apps/open/agent/src/control.rs` + `AgentModel.swift`):**
   - PhoneLink action `"ui_tree"` calls `violet::sys("ui-tree")` and returns the **identical** JSON object in `{"t":"phone_result","id":N,"result":{...}}`.
   - Client-side `tap_element("music")` queries `ui_tree`, computes centroid in 720×1600 device pixels, and dispatches existing PhoneLink `"gesture"` `[cx, cy]`.
   - Client-side `assert_tile_color("music", target_hue="yellow")` queries `ui_tree` + existing `"screenshot_display"`/`"screenshot"` PNG, maps `rect` by `(png_w / displayWidth, png_h / displayHeight)` (handles automatic 2x downsampling in `encode_png_bounded`!), and runs the exact same HSV dominant-fill classifier!
   - USB diagnostics fallback: `moto-debug` `@sys ui-tree` works even if PhoneLink relay is disconnected.

### 2.3 Mac Preview Canvas & Screenshot Integrity Across Window Resizes/Moves
- **Emulator pixels:** Always captured directly from `guest.ram` (`GET /v1/screenshot?source=ram&format=png`), which is always exact 720×1600 sRGB regardless of `Violet Agent.app` window size, position, occlusion, or display scaling.
- **Mac UI verification:** `violet_ax_driver` checks `emulator.screen` AX element's live `AXFrame` (verifies `width > 0 && height > 0`, aspect ratio ≈ 9:20) and optionally captures the specific window via `CGWindowListCreateImage(bounds, .optionIncludingWindow, windowID, .nominalResolution)` when human-visible canvas rendering needs proof.

---

## 3. Red-Team: Top 10 Failure Modes & Explicit Defenses

| # | Failure Mode | How Naive Harnesses Break | Explicit Defense in This Harness |
|---|---|---|---|
| 1 | **Window move / resize / multi-monitor** | Hardcoded Mac screen `(x,y)` clicks miss controls | 100% `AXUIElement` lookup by `accessibilityIdentifier` + `AXPress` (coordinate-free). Perturbation test moves/resizes window to 3 geometries and re-verifies every control. |
| 2 | **Retina DPI scaling (1x / 2x / 3x)** | Mixing AX points with CGImage pixels shifts clicks/crops by 2x | AX actions use `AXPress` (point-free); device screenshots come from 720×1600 `guest.ram` or PhoneLink PNG scaled by `png_w / displayWidth`, never macOS screen pixels. |
| 3 | **Tile reordering / extra user apps / scroll** | Hardcoded `(x,y)` taps wrong app when user installs an app or scrolls Home | `tap_element(package="music")` queries live `ui-tree` (`home.tile_rect(i)` includes `-fp::px(scroll)`). If `visible == false`, harness performs bounded scroll gestures and re-queries `ui-tree` until `visible == true`. |
| 4 | **Modal sheets / alerts / `NSOpenPanel` / fallback banner** | Background controls become unresponsive or hidden behind a sheet | `violet_ax_driver` inspects `AXSheets` and frontmost `AXWindow` first; `wait_until` detects unexpected `AXSheet` / `emulator.fallback_banner` and fails fast with full AX snapshot instead of timing out silently. |
| 5 | **Async build / boot / hot-swap timing** | `sleep(10)` flakes on slow machines and wastes time on fast ones | Zero `sleep(N)`. Every transition uses `wait_until(predicate, timeout_s, poll_ms)` against live state (`emulator.state == "running"`, `ui_tree.active_app == "music"`, `frame_seq > prev`, `chat.presence` gone). |
| 6 | **Lock screen / screen asleep / trusted UI overlay** | Tap is silently swallowed by lock screen or permission prompt | Pre-action guard checks `ui_tree.locked`, `ui_tree.asleep`, `ui_tree.covers` (and `power.screenOff`). Auto-wakes/unlocks only when explicitly requested by test fixture; otherwise fails with actionable state error. |
| 7 | **`kill -9` orphan processes & stale sockets** | Orphan `qemu-system-aarch64` or `violet-glass` holds `guest.ram` / `control.sock` | `verify_no_orphans_after_kill9(pid, support_dir)` records child PIDs (`pidRecord.qemuPid`, `glass.pid`), sends `SIGKILL` to target app, waits via `wait_until` for `EmulatorProcessGuard` watchdog / OS reaping, and asserts zero surviving QEMU/glass processes and clean socket recovery on relaunch. |
| 8 | **PhoneLink disconnect / relay blip / UDP fallback** | Transient disconnect aborts long E2E run | `PhoneLinkDeviceClient` retries idempotent reads (`ui_tree`, `screenshot`) on transient `offline`/`relay_lost` with bounded deadline via `wait_until`, while never blindly re-sending non-idempotent taps without checking `frame_seq`/`active_app`. |
| 9 | **SwiftUI `.id(stamp)` rebuild / AX element staleness** | Cached `AXUIElementRef` returns `kAXErrorInvalidUIElement` after theme/view rebuild | `violet_ax_driver` never caches `AXUIElementRef` across calls; every operation re-resolves from the live `AXUIElementCreateApplication(pid)` root (takes <2ms in daemon mode) and retries once on `kAXErrorInvalidUIElement`. |
| 10 | **Tile color assertion noise (text/icon/lamp/corner)** | Averaging whole tile rect blends dark label text, icon artwork, rounded corner background, and running lamp | `ColorAssert` insets the tile rect by 15% horizontally / 18% vertically, excludes the top-left label band & bottom-left icon quadrant (or uses a 2D HSV histogram over the interior grid), and asserts the **dominant fill cluster's** median HSV hue/saturation/value! |

---

## 4. Exact Hook Checklist for `VioletOS-v2-combined`

1. **Mac (`companion/mac/VioletAgent/`):**
   - Add `.accessibilityIdentifier(...)` tags listed in Section 1.1 across `Sidebar.swift`, `Composer.swift`, `AgentView.swift`, `Emulator.swift`, `EmulatorControlsView.swift`, `BuilderView.swift`, `PhoneMirrorView.swift`, `AgentWindow.swift`.
   - Add `GET /v1/ui/tree`, `POST /v1/ui/tap`, `POST /v1/ui/region-color` to `EmulatorControlServer.swift` (and `CapabilityCatalog.swift` from Track 5!).
2. **VioletOS (`apps/lib/violet/src/faceplate/`, `apps/open/home/`, `runtime/open/`, `apps/open/agent/`):**
   - Add `apps/lib/violet/src/faceplate/semantics.rs` (`UiElement`, `UiTreeSnapshot`, atomic `/tmp/.ui-tree/<app>.json` writer).
   - Call `semantics::publish("home", ...)` from `apps/open/home/src/main.rs` on layout/scroll settle.
   - Add `Some("ui-tree")` in `runtime/open/device.rs` `/dev/violet/sys` handler (and expose via Track 3 `VSHM` command ring opcode or existing `SYS_CMD`).
   - Add `"ui_tree"` action in `apps/open/agent/src/control.rs` for Physical Device PhoneLink parity.
3. **Eval Harness (`tools/ui_eval/`):**
   - Move `violet_ax_driver.swift`, `ui_eval_harness.py`, and `test_harness_selfcheck.py` from `scratch/ui_eval_draft/` into `tools/ui_eval/`.
