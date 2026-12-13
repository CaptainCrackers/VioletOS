# Runtime policy proofs

These proofs check that Runtime keeps clients apart when it routes touches, pixels, audio, storage, radio, power, and package requests — including the Open Runtime (`OPEN_APPS`), the AArch64 file bridge (`FILES_BRIDGE`), and lock-screen isolation (`system/compositor/gate.rs`). They use [Kani](https://model-checking.github.io/kani/), a model checker for Rust, directly on the shipped [router.rs](../router.rs) that builds into the Runtime package.

```sh
cd runtime/verify
cargo test --locked                                         # concrete regression scenarios (<1 s)
KANI_JOBS=4 ./run_shard.sh all                              # all 56 Kani proofs
```

## What is proven

For every request any caller can send, and every point at which a service worker can finish, starting from any state Runtime can reach:

| Policy | Checked in [model.rs](model.rs) |
| --- | --- |
| An app receives a touch only if it was read while that app was in front (and never by the Open Runtime, which receives touches only from Display). | `reply` and `check_request` on `TOUCH_LANE`: a touch reply must carry `Origin::Touch(who)` with `is_app(who)`. |
| Only the foreground client, while awake, can ask Display to present, and only its own surface; while locked and awake, only `OPEN_APPS` is in front and can present. | `check_request` on `DISPLAY_LANE`, `state_ok`, and `complete` (which rejects queued presents from an earlier focus, sleep, or lock state via `present_allowed`). |
| A reply holds only the requesting client's service data, never another client's. This covers radio, storage, power, and package replies (including `OPEN_APPS`'s `POLL PROFILE` snapshots). | `reply`: every service result is tagged with `Origin::App(who)`. |
| Storage requests carry the caller's identity, different clients (`is_app` + `OPEN_APPS`) map to 8 distinct regions (`0..8`), `APPSTORE` is confined to `FILES_BRIDGE` and (without `FILES_COMPONENT`) `OPEN_APPS`, and `FILES_BRIDGE` reaches nothing else. | `check_request` on `STORAGE_LANE` and `storage_regions_are_private`. |
| Wi-Fi management (`SCAN`, `PROFILE`, `WIFI_SECRET`, `LOCATION_FIX`), power hardware/suspend/wake-locks/DVFS/haptics, and OTA `INSTALL` (`OTA1`/`OTA2`/`OTA4`) are confined to `OPEN_APPS`; radio switching, relay, sleep/wake, and package management follow launcher / `OPEN_APPS` / lock-screen rules; `NETWORK` and `RADIO_TEST` are never forwarded. | `check_request` on `RADIO_LANE`, `POWER_LANE`, `PACKAGE_LANE`, and `cancel_auto_join`. |
| Only the foreground awake client (and only `OPEN_APPS` while locked) may change `VOLUME`, `PLAYBACK`, or `MICROPHONE` (aside from `MIC_OFF` from Runtime on focus/sleep transitions or from `OPEN_APPS` while asleep). | `Io::audio`. |
| App switching and quitting follow the launcher rules and are refused while locked. | `Io::lifecycle`. |
| Unadmitted callers (including `FILES_BRIDGE` on disallowed ops/keys) are refused without effect, and every request gets exactly one reply without panics or overflows. | `non_apps_are_refused`, `reply`, and Kani's built-in checks. |

The proof is inductive. [proofs.rs](proofs.rs) shows that an invariant linking Runtime's state to the request cells holds after startup (`startup_establishes_invariant`), and is preserved by the startup diagnostics step (`startup_step_keeps_policy`), by every request across all 9 admitted callers × 6 operation groups (`subscribe`, `poll`, `forget`, `get`, `execute`, `other`), and by every worker completion step (`worker_step_keeps_policy`). So the policy holds after any number of steps, not only for bounded traces.

To keep solver memory and runtime bounded, each request harness fixes the calling client and operation (9 callers × 5 active operation groups, with `OPEN_APPS` `GET` split exhaustively into `open_apps_focus_presenting`, `open_apps_focus_fast`, and `open_apps_non_focus`, plus 1 symbolic-caller `other_ops_are_invalid` harness covering all 9 callers, 6 `core` harnesses, and 2 generator equivalence meta-proofs = 56 proofs total) and initializes only the cells reachable by that caller via a compact non-aliasing `World` and constructive invariant generators (proven both valid/non-vacuous and complete/surjective onto `state_ok`/`client_ok`/`cell_ok` by `generator_validity_and_coverage` and `generator_completeness`). The model fails if Runtime touches any unreachable cell (`World::reachable` / compact `World::cell`) or mutates any other client (`others_untouched`), except `OPEN_APPS`'s `GET FOCUS` lock-screen `presenting()` sweep, where all 7 built-in apps' Display job slots and Display lane cells are explicitly included in the symbolic state and re-verified by `job_ok` (paired with `others_untouched`) and `world_cells_ok`.

There is one deliberate cross-app flow: every client's `STATUS` shows whether the stopwatch checkpoint could be read at startup (**DISK READY**), marked by `Out::stopwatch_checkpoint_loaded`.

## Assumptions

The proof is only as good as these. Each one is a separate thing to check or trust:

- **seL4 and the supervisor:** the IPC badge identifies the caller, and only Runtime and the matching worker can write a lane's request page. The supervisor creates these pages fresh (zeroed).
- **The request cells and `presenter_word`:** [lanes.rs](../lanes.rs) transitions each cell through free, requested, completed (and Radio's cooperative auto-join pending/cancelled states) using acquire/release atomics, and publishes the 64-bit `presenter_word` (generation and display state) with release/acquire ordering. The model treats each step as atomic; Kani does not verify relaxed/weak cross-core memory ordering.
- **The services:** each service answers a request using only the data it is meant to, Storage maps distinct region numbers (`0..8`) to disjoint disk areas, and Touch reports the panel's current state rather than a queue of older events.
- **Timing:** a present that the Display worker has already started invoking before `presenter_word` changes can still finish; the next foreground client's present then replaces it (and the lock screen explicitly waits for in-flight built-in presents via `presenting()`).
- **Not covered:** the C transport ([transport.c](../transport.c)), Audio's lock-free `audio_snapshot` shared page, the supervisor's update-record page read for the launcher, timing channels, and components outside Runtime.
