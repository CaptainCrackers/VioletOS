# Builder look: before and after (18 December 2026)

The same eight requests ([requests.json](requests.json)) went to Violet Agent's builders before the change
(`claude/mac-1.4.0` at fcea1256) and after it (branch `claude/better-built-apps`). Two builders took them:
the local Inkling builder (`companion/mac/violet_builder`) and ChatGPT (`codex exec`, gpt-6.2-sol, low effort,
the builder's own instructions, Python). Builds ran on a test profile. The first screens come from violet's
fake screen, which uses the same violet.py and font as Preview.

Each sheet in [sheets/](sheets) shows the first screens in this order: **Inkling before | Inkling after |
ChatGPT before | ChatGPT after**.

## Scores

Eight judges scored the apps blind, one judge per request with the four versions shuffled as A–D. They
had the screenshots (first screen and after taps) and the source, and scored against DESIGN.md with
[rubric.md](rubric.md): 10 criteria × 0–2, out of 20. A failed build scores 0.

| App | Inkling before | Inkling after | ChatGPT before | ChatGPT after |
|---|---|---|---|---|
| counter | 3 | 18 | 20 | 20 |
| to-do | 4 | 17 | 19 | 19 |
| tic-tac-toe | 5 | 16 | 19 | 19 |
| timer | 5 | 18 | 19 | 19 |
| weather | 0 (failed) | 15 | 18 | 18 |
| notes | 4 | 14 | 17 | 18 |
| tip | 6 | 12 | 19 | 20 |
| habits | 4 | 15 | 17 | 20 |
| **average** | **3.9** | **15.6** | **18.5** | **19.1** |

## Build times and failures (seconds, whole build)

| App | Inkling before | Inkling after | ChatGPT before | ChatGPT after |
|---|---|---|---|---|
| counter | 10.5 | 9.4 | 30 | 21 |
| to-do | 24.1 | 15.5 | 51 | 28 |
| tic-tac-toe | 28.0 | 22.5 | 40 | 38 |
| timer | 22.6 | 20.0 | 40 | 39 |
| weather | failed (SyntaxError, 121.8) | 104.1 (1 repair) | 54 | 55 (one earlier attempt stopped unfinished after 9 s) |
| notes | 24.8 | 18.3 | 56 | 32 |
| tip | 29.6 | 18.2 | 36 | 26 |
| habits | 25.8 | 34.3 | 52 | 41 |

Inkling before: 7 of 8 built. Inkling after: 8 of 8. ChatGPT: 8 of 8 both times. After the change
ChatGPT had one attempt that ended early with no error ("still unfinished"); the retry built.

## What was not checked

These are fake-screen captures, not QEMU Preview captures, and no phone ran the apps. A built app,
studio loader included, ran on the oldest phone violet.py (25 November) with nothing else beside it.
The Mac app was not built. The one Swift change (the excerpt of the guide the ChatGPT writer gets) was
compiled on its own.
