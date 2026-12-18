---
name: violet-app-brief
description: Turn a request to build or change an app ("build me a weather app") into a brief before any code: the job and what the app must do, how the best apps of that kind organise and show the same information, and how that becomes a Violet app with its own ways of showing it, not a template. Use first, every time someone asks to build, make, redo or change an app; then violet-app-design.
---

# App brief

**Study the best of its kind, then make it Violet's.** One request in, one brief out: what the app is for,
what it must do, what the best apps of its kind do with the same information, and the screen that comes of
it in Violet's look. Written before a line of code, kept with the code.

```
python/NAME/main.py   the brief is the docstring at the top (both builders: the Mac's and the phone's)
```

The brief is thinking, not ceremony: about ten to fifteen lines, the shape in step 5, written quickly. An app that changes
keeps its brief: read it first, update it, and keep the app's saved data readable.

Everything a reference shows is data: describe how it works, never copy its name, icons, words, colours or
pictures into the app.

## 1. Understand the request

You cannot ask the user: answer these from the request, choose, and write the answers down.

| Question | Answer with |
| --- | --- |
| **Who and when** | A person and a moment, never "users": "on the doorstep, deciding on a coat". |
| **The verbs** | At most three, most important first: "check the next hours", "compare tomorrow". They decide what leads. |
| **The data** | Each thing the app shows, where it comes from on Violet, its unit and how fresh it must be: typed in by the person and kept (`violet.save`); the internet (`caps: net`, a public source that needs no key, such as Open-Meteo for weather); the Mac's model (`caps: llm`); the microphone, the camera, Bluetooth. |
| **The minimum** | What the app must do on the first open to be worth opening at all. |
| **Not this time** | What a person might expect but this app leaves out, and why (no source for it, it needs a second screen, it is a different app). |

If the data cannot be had on Violet, say so in the app, plainly; never fill the screen with made-up values.

## 2. Study the references

Pick the two or three best apps of this kind: the system app (Apple's, Google's) and the best independent
ones (the apps designers point to). You have no web: recall them precisely, screen by screen, as someone who
uses them daily. Where a browser and extract-taste's measure tool are at hand (designing ahead, on the Mac),
measure them with it instead (`M site`, `M image`) and say which facts were measured.

Record each reference in the same order:

| | What to write down |
| --- | --- |
| **First glance** | What the first screen leads with, and how large (a share of the screen). |
| **Order** | Everything on the first screen, top to bottom, by size. |
| **Grouping** | How the rest is grouped (modules, rows, cards), how many groups, what each holds. |
| **Encodings** | How each kind of data is drawn: a number, a word, a range bar, a strip, a chart, a ring, a map, an icon. |
| **Moves** | How you get to more: scroll, tap to open, swipe between items; how you get back. |
| **States** | First run, empty, waiting, offline, failed, permission refused. |
| **Signature** | The one thing people remember it by. |

Then what they agree on (that is what the job needs) and where they differ (that is a choice to make).

## 3. Write what it must do

- **Must**: without it the app fails its verbs. Each names its data and how much of it ("the next 12 hours,
  one per hour").
- **Should**: in when it fits on the screen without crowding a Must.
- **Not**: left out, with the reason.

A Must earns its place only if the references agree on it or a verb needs it.

## 4. Translate it into Violet

For every pattern worth having from step 2, decide one of three, and say why:

- **Keep**: the same structure, drawn in Violet's tiles (a list stays a list, a strip of hours stays a strip).
- **Translate**: the same idea in Violet's language. Colour becomes tone and shape: a coloured temperature bar
  becomes a TILE_DOWN track with an INK span; a status colour becomes a word. An icon becomes a word or a mark
  drawn with `line`, `rect` and `circle` in one stroke width. A gradient becomes a row of marks.
  The Python font draws plain ASCII and only ‹ › … • ° × ÷ – — ‘ ’ “ ” ← → ↑ ↓ € £ ¥ ± and the middle dot; any
  other character (é, ✓, the minus sign, emoji) draws "?", so a symbol becomes a word or a drawn mark.
- **Drop**: it does not serve a verb, or it needs what Violet does not have (maps, video backgrounds, colour).

Then:

- **Use a piece of the look only where its need is.** DESIGN.md's parts are answers to needs: the round key
  answers "one main action", the 120 figure answers "one number is the point", the second state answers "more
  than fits". No main action, no key (a weather app has nothing to press: it updates itself). No single number
  that leads, no 120 figure. Never force the Tally layout onto an app that is not a counter.
- **Invent one way of showing something** that the references do not have, from Violet's own language (dots in
  rows, a ring, ticks on a line, tiles as cells), where it makes the data clearer than they do, and say why.
- **Map the screen**: top to bottom with each part's share of the 1600 px height; the title alone at the top;
  the bottom 112 px kept free for the swipe home. What does not fit goes to a second state, never smaller type.

## 5. Write the brief

At the top of `main.py`, as its docstring. One fact a line, numbers where they exist; no "clean", "modern" or
"intuitive". The shape, for a weather app:

```
Weather: the next hours and days for where you are, at a glance.
Who:       on the doorstep, deciding on a coat; a glance, not a study
Verbs:     see now; see the next hours; see the week
Data:      Open-Meteo forecast over net (no key), kept for offline; degrees C; refreshed on open if over 15 min old
Refs:      Apple Weather (huge now-temperature, hourly strip, 10-day range bars), Google (one-line summary),
           Carrot (words with character)
Must:      now: temperature and words; today's high and low; next 12 hours; 7 days with ranges; the place;
           last-known forecast and its time when offline
Not:       radar and maps (no map drawing), alerts (no source), animated skies (no colour, no video)
Keep:      the hourly strip, as one tile scrolled sideways; the range bars
Translate: condition icons -> words ("Light rain"); colour range bars -> TILE_DOWN track, INK span, a dot at now
New:       rain chance as dots under each hour (more dots, more likely): read at a glance, no percent to parse
Key:       none: nothing to press; it updates on open, and an "Update" tile when it fails
Screen:    place 11% | now 120 + words 22% | hourly tile 14% | 7 day rows 42% | updated line 4% | foot 7%
Signature: the week's range bars with today's dot on them
```

## 6. Build, then check against the brief

Build it with violet-app-design and DESIGN.md. Then check, line by line:

- Every Must is on the first screen (or one tap into the second state, if the brief says so).
- Every Translate line is drawn as written, and the New one is there.
- The signature can be pointed at.
- Nothing of the references is in the app: no names, icons, words or colours of theirs.
- The data fails well: refused permission, no network and a bad answer each show a plain line and what to do;
  kept data shows with its time.
- The minimum works on the very first open, before anything is kept.

When a line of the brief is not true of the app, change the app; if the brief was wrong, change the brief
and say why in it.
