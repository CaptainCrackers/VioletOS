# Sending apps and system changes to a phone: the Mac publishes, the phone pulls

Each piece of state has one owner.

- The **Mac** owns what it offers each phone: at most one item per phone, because the phone shows one
  card. It also owns that item's build, for an overlay.
- The **phone** owns what it does with the item: accepted, downloading, installing, installed, failed
  or dismissed. It keeps that across restarts and reports it.

Neither side keeps a copy of the other's state that it has to repair. The Mac shows what the phone last
reported. The phone shows what the Mac last published. Every message can be applied twice without harm.
The Mac sends the whole list each time the phone connects, so a message lost on the way changes nothing.

This replaces, for phones whose hello says `"offers_pull": 1`, the push of `staged_offer`, then
`install` or `overlay_install` with `0x30` pieces. Phones without it keep the old path for now (to be
removed after launch). Whole systems (`os_full`) keep their own pull (`os_install.rs`,
`OwnerOSInstaller`). Only their card comes through the list.

## Messages

### Mac → phone: `offer_list`

Sent after each phone hello, and whenever what the Mac publishes to that phone changes. That covers a
new item, an item removed, an overlay finishing its build, a build failing, or a new signature.

```json
{"t": "offer_list", "mac_name": "…", "items": [ITEM]}     // 0 or 1 items today
```

`ITEM` has every field `staged_offer` has today: `offer_id`, `kind`, `target_name`, `title`, `summary`,
`revision`, `base_version`, `local_seq`, `can_try`. It also has the Mac's part of the state:

- `"gen"`: how many times the Mac has sent this item. It goes up on each Send or Retry on the Mac.
  When the phone sees a higher `gen` for its card, it starts over: the state goes back to `ready`
  and any partial file is deleted. A done-list entry for a lower `gen` does not stop the item from
  coming back.

- `"build": "building" | "ready" | "failed"`, with `"pct"` and `"message"`. An app is `ready` at once.
  An overlay is `building` until it is built and signed.
- When `build == "ready"` and the kind is `app` or `os_overlay`, the item also carries `"blob"`:
  - `sha256`: lowercase hex of the exact bytes the phone pulls.
  - `size`: the length of those bytes.
  - For an app:
    - `encoding`: `"deflate"` or `"none"`, as today's `install`.
    - `bytes` and `raw_sha256`: the inflated length and its sha256, as today's `bytes` and `sha256`.
  - For an overlay: `name`, `arch`, `base`, `seq`, `sig` (as `overlay_install`) and `pubkey`, the
    Mac's overlay key, 130 hex characters, used when the phone has not enrolled it.
- An overlay item may also carry `"pubkey"` itself, from the first list on (while it is `building`).
  The phone then asks the owner about the key when they tap Install, not minutes later when the
  build ends. Without it the phone asks when the blob arrives.

### Phone → Mac

- **`offer_status`** `{offer_id, state, pct, message, gen}`: the phone's part. `gen` is the item's `gen`
  as the phone holds it (its card's, or its done-list entry's), so the Mac can tell a report about an
  earlier send from one about the latest. `state` is one of
  `ready`, `accepted`, `downloading`, `installing`, `installed`, `failed` or `dismissed`.
  - It is sent on every change.
  - At each hello the phone sends it for its card, and for each result in its done list (below).
  - The Mac applies it idempotently.
- **`accept_offer`** `{offer_id, kind, target_name, try?}`: kept as is. The Mac only acts on it for
  `os_full` (today's path). For an app or overlay, the phone just pulls.
- **`dismiss_offer`** `{offer_id, …, gen}`: kept as is, plus the `gen` of an item from the list.
- **`blob_need`** `{sha256, offset, len}`, with `len` ≤ 262144: send those bytes.

### Mac → phone, answering `blob_need`

- **Record kind `0x36`**: `sha256[0..8] (8 bytes) | offset u64 LE | bytes`. Pieces are at most
  `AgentModel.bulkPiece - 16` bytes each. They go in order over the bulk queue, like `0x34`.
- **`blob_missing`** `{sha256}`: the Mac does not have it. The phone fails the item with "Your Mac no
  longer has this. Send it again from your Mac."

## Phone (apps/open/agent)

- **Card from the list.** On `offer_list`, the phone reconciles its one card with the list:
  - **Same `offer_id` as the card:** refresh the Mac's part (build, pct, message, blob). Keep the
    phone's part. If the owner accepted it and a blob just arrived, start pulling.
  - **A different item:** it becomes the card, as `receive_staged_offer` does today, including the
    `os_full` guards. If an app or overlay was downloading, that download stops and its partial file is
    deleted.
  - **An empty list:**
    - An app or overlay card from this Mac goes, unless it is `installing`: its bytes are all here and it
      finishes.
    - An `os_full` card follows today's rules: it stays while a system install runs or waits for a
      restart.
  - **An id in the done list:** the card is never put back (see below), unless the list's `gen` is
    higher. This holds for `os_full` cards too.

  - **An `os_full` card and a higher `gen`:** the card starts over as a new offer of it does (`ready`,
    not accepted), unless that system is on its way or waits for its restart. An `os_full` item with
    `build: failed` is shown failed from the first list.

  After reconciling, the phone sends `offer_status` for its card.
- **Done list.** `/data/agent.offer-done.json` holds `[{offer_id, state, message}]` for items that
  ended on the phone: installed, dismissed, or failed and then dismissed.
  - At each hello the phone sends `offer_status` for every entry.
  - An entry is deleted when an `offer_list` arrives without its id, because the Mac has heard.
  - It holds at most 8 entries, oldest dropped first.
  - Each entry also keeps the item's `gen`. An item with a higher `gen` is shown again, because the
    owner sent it again on the Mac.
  - An `os_full` card from the list that the owner puts away on the phone, in any state (including
    `went_back`, `rolled_back`, `unreachable` and `failed`), goes into the done list as `dismissed`
    with its `gen`, and the phone sends `dismiss_offer` with that `gen` when a session is up. The
    system's record keeps the `gen`, so a card made again from the record has it too.
- **A blob the phone cannot take.** This covers a bad sha, a size of 0, or a size over the limit:
  8 MiB for an app's wire bytes and for its inflated `bytes`, 16 MiB for an overlay. The card fails at once with "Too large for this
  phone" or "This came in a form this phone cannot read". It never waits on a blob that will not
  come. The Mac also refuses to publish a blob over those limits.
- **Accepting an app or overlay** (`offer_accept` from Home):
  - The state becomes `accepted` and the card shows "Installing…".
  - If the build is not ready yet, the phone waits for the list that brings the blob.
  - For an overlay, if `overlay status` says this Mac's key is not enrolled, the phone runs
    `overlay enroll <pubkey> <mac_name>` first, through the Trusted UI consent the phone uses today. If
    that is refused (the owner does not approve within 30 s of being asked, or the key is not one),
    the item fails with "Not approved on this phone".
    - A phone that cannot ask now (locked, asleep, or showing another question) has not refused. The
      card stays accepted and says "Unlock to approve your Mac", and the phone asks again
      every few seconds until it can.
- **Pull** (new `pull.rs`, kept small):
  - The partial file is `/data/agent.pull.<sha256[0..16]>`, and the bytes held are its length.
  - The phone asks for the next window, `blob_need` from `have` with `len` = min(256 KiB, rest).
  - It writes only a `0x36` piece whose sha prefix matches and whose offset equals `have`. Anything
    else is ignored.
  - It asks again from `have` after 15 s with no piece.
  - When the link goes, the pull pauses and the card says "Waiting for the connection…" with the same pct
    (the phone cannot tell whose side is away). A card a Mac pushed says the same when the owner asks for it
    while no session is up: the phone sends `accept_offer` once one is (pull.rs `accept_later`, `accept_waiting`).
    It is not a failure. At the next hello, the pull goes on from `have`.
  - When the Agent restarts, `hydrate_offer` keeps an accepted card and its file, and the pull goes on
    at the next session.
  - When `have == size`:
    - The phone checks sha256 over the file. A mismatch deletes the file and fails the item with
      "It arrived damaged".
    - Then it installs, state `installing`:
      - **App:** the same steps as `finish_install`: inflate, check `bytes` and `raw_sha256`, `VZ1`
        storage, `install <name> <title>`, restart rules. Factor that code so both paths use it.
      - **Overlay:** rename the file to `overlay_stage_path`, then run
        `overlay apply name arch base seq sha256 sig`. The `persist_custom_os` and `tell_custom_os`
        steps run as today. Before the apply, the card is kept as `installing` with
        `applying: {name, seq}`, because the apply can end the Agent (an overlay of the Agent
        itself).
    - **An Agent that starts with a card in `installing`:**
      - With `applying`, it asks `overlay status`. If `name:seq` is active, the overlay is installed
        (the success steps, then the done list, reported at the next session). Otherwise it fails
        with "Stopped before it was installed". It is never pulled again.
      - Without it, if the whole file is here, it is checked and installed again from that file.
        Installing the same app twice does no harm. Otherwise the pull goes on from the file.
    - The result is `installed`, which clears the card and goes into the done list, or `failed` with
      the runtime's words. A failed card stays, so the owner can try again (accept again) or dismiss it.
  - pct for downloading is 5 + 85 × have/size, and `installing` is 92.
- **Dismissing** clears the card, adds `dismissed` to the done list, sends `dismiss_offer`, and deletes
  any partial file.
- The hello adds `"offers_pull": 1`.
- The old handlers (`staged_offer`, `install`, `overlay_install`, `0x30`) stay for Macs that don't
  publish lists. For those Macs:
  - A link lost while bytes were coming in fails the card. A pushed overlay the owner accepted whose
    bytes had not begun stays as it is, because the Mac may still be building it. The same holds when
    the Agent restarts.
  - At each hello the phone sends `accept_offer` with `"again": true` for such a card, in case the
    first one was lost with the link. The Mac counts one that already reached it once.

## Mac (companion/mac/VioletAgent)

- **Capability.** `tenant.offersPull` comes from the hello. PromotionService gets
  `phoneOffersPull: (phoneKey) -> Bool`.
- **Published item.** `StagedPromotion` gets `publishedTo: String?`, the phone key. This is an optional
  field, so the installed build still reads the file. At most one item per phone is published.
- **Send to phone** (`offerToPhone`, for a pull phone):
  - The item gets `publishedTo = phone` and state `.offered`.
  - Any other item published to that phone gets `publishedTo = nil` and goes back to `.staged`, with
    `lastError` "Replaced on your phone by \(title). Send it again.". That is a decision the Mac makes
    itself, so nothing is inferred from echoes.
  - The Mac sends `offer_list` if the phone is online. Otherwise there is no queued state: it goes at
    the hello.
  - An app's blob is made at once, from the bytes today's `send(name:)` sends: the deflate choice,
    `bytes` and the raw sha. It is stored as `<support>/blobs/<sha256>`.
  - An overlay starts its prebuild, as today. When the prebuild ends:
    1. sign for the phone's current `overlayBaseHex` and the item's `localSeq`
    2. store the ELF as a blob
    3. publish again with the blob
    A failed build publishes `build: failed` with its message, and the item becomes `.failed`.
- **Remove on the Mac** (`revert` or the Remove key) sets `publishedTo = nil` and sends `offer_list`.
  The phone's card goes when that list arrives, at once or at the next hello.
- **`offer_status` from a pull phone** maps straight onto the item's state:
  - `ready` and `accepted` → `.offered`
  - `downloading` and `installing` → `.promoting`
  - `installed` → `.promoted`, then `publishedTo = nil` and send the list
  - `failed` → `.failed`, which stays published so the owner can retry on the phone
  - `dismissed` → `.dismissed`, then `publishedTo = nil` and send the list

  An item that is not published any more takes only `installed` (it happened). Nothing else changes it.
  There are no timers, no `unanswered`, no `replaced()` and no `phoneLeft` for these phones.

  A published app or overlay is never under way on the Mac, whatever the phone last said (`pulled`): it does
  not hold other sends, and Remove works while the phone downloads it or is away.
- **`offer_status` for an id the Mac no longer lists**, with `installed`, `rolled_back` or `went_back`, is
  answered with `os_ack`, as for a phone that does not pull.
- **`blob_need`** is served from `<support>/blobs/<sha256>` as `0x36` pieces on the bulk queue. If the
  blob is missing, the Mac sends `blob_missing`.
- **At hello.** The Mac sends `offer_list`. If a published overlay's `base` is not the phone's
  `overlay_base`, it signs again and the list carries the new `base` and `sig`.
- **At launch.** Blobs that no published item names are deleted. A published app or overlay keeps its
  state, with no repair, because the phone's next report settles it. A published whole system that was being
  built or sent is the Mac's own state, lost with the app: it goes back to `.offered`. The phone repeats
  `accept_offer` with `again` at its hello, which starts the build anew; a transfer that can go on takes it up
  before that (`OwnerOSInstaller.restore`).
- **Between the two paths.** Capability is per hello, so an item can be out on one path when the phone's next
  hello names the other (the Mac's app or the phone was updated, or the phone went back to an older system).
  - A hello with `offers_pull`: items offered to that phone by `staged_offer` (`.offered`, not published) are
    published like queued ones. The newest becomes the card and the rest go back to Send.
  - A hello without it: what was published to that phone is unpublished and offered by `staged_offer`
    (`flushQueuedOffers`). A system under way goes on as it is.
- **Whole systems.** `accept_offer` for `os_full` runs today's `executeAcceptedOffer`. Its other
  messages (`os_*`) are unchanged.
