# Violet email redesign: assets and sources

Everything here was taken from the deployed https://tellviolet.com/ site, checked on 17 Dec 2026. https://tellviolet.com/try-violet/ redirects (301) to the same page, so it has no separate design system.

## Visual system (matched to the live site)

| Token | Value | Live source |
|---|---|---|
| Paper | `#333d3f` (site body color once the paper image loads) with the slate paper image | `html,body` in `/violet-site/assets/index-599080890ec7.css` |
| Ink | `#ffffff` headings; `#e4e8e6` body; `#c9d0ce` meta; `#6b7674` hairlines | The site's `--ink #fff` on slate, toned down for long reading |
| Type | Space Grotesk variable (weights 300–700). Headings use weight 400 with −0.045em tracking. Body is 17/1.55. | https://tellviolet.com/violet-site/assets/space-grotesk-latin-wght-normal-BhU9QXUp.woff2 |
| Mono | ui-monospace, SF Mono, Menlo | The site uses this for code and checksums |
| Eyebrow | 13px, uppercase, 0.12em tracking | Eyebrow on the /download/ page |
| Button | White pill, `#202827` text, 600 weight, 16px | The site's light pill ("Copy prompt") |

## Images

| File used in emails | What it is | Original source (pixels) | Notes |
|---|---|---|---|
| `https://tellviolet.com/violet-site/assets/apple-touch-icon-cb7537ec8275.png` | Violet ring mark | Same URL (180×180) | Shown at 40px. Unclipped and not recolored. |
| `assets/violet-phone-wordmark.png` | Handwritten "Violet Phone" wordmark | Inline SVG in the hero bundle https://tellviolet.com/violet-site/three-ph/hero2/violet-hero-8cd19494462b.js | Rendered as a transparent PNG at 699×118 and shown at 142×24. Its alt text is "Violet Phone". |
| `https://tellviolet.com/violet-site/mac/west-dusk.jpg` | Violet for Mac ("What should we build?") next to the emulator | Same URL (1864×1260), the poster for the Mac section on the homepage and /download/ | Hotlinked JPG, shown at 504px (3.7×). Used only in `00-order-confirmation.html`; the daily emails use the screens below. |
| `assets/violet-phone-in-hand.png` | Robot hand holding the phone, showing the agent screen: the Violet ring and "Ask, or say what to build" | Hand: https://tellviolet.com/violet-site/three-ph/hero2/7117ff4fd36efeff.webp (960×1620). Screen: `https://tellviolet.com/violet-site/screens/agent-app-ring.png` (720×1600, the project's own OS screen capture). | The screen sits behind the hand's transparent glass, the same way the site's hero does it. The screen is inset to 86% on its own flat background (#292827) so the top finger doesn't cover the end of "build". Cropped, bottom faded, saved at 540×1055 and shown at 240px. |
| `assets/mac-what-should-we-make.jpg` | Violet for Mac: the ring, "What should we make?", the composer with the model picker set to "Violet with ChatGPT", mission chips | `https://tellviolet.com/violet-site/mac/open.webp` | 1008×667 JPG, shown at 504px. Day 1 (models). |
| `assets/phone-mission.png` | Robot hand holding the phone on a mission: "Take on Focus Timer. +220pt, Apps · Medium", The problem, Goal, "Build with Violet" | Screen: `https://tellviolet.com/violet-site/screens/os/mission.png`; hand as above | 540×1055 PNG, shown at 240px. Day 2 (Missions). Points are illustrative. |
| `assets/mac-building-camera.jpg` | Violet for Mac building the mission "A camera app": nothing in the store does this yet, so it is making Camera; "Watch it on the phone" | `https://tellviolet.com/violet-site/mac/build.webp` | 1008×667 JPG, shown at 504px. Day 3 (ask for an app). |
| `assets/phone-listening.png` | Robot hand holding the phone on Home with the orange "Listening" bar | Screen: `https://tellviolet.com/violet-site/screens/home-agent-talk-listening.png`; hand as above | 540×1055 PNG, shown at 240px. Day 4 (hold the power button). |
| `assets/mac-pair-phone.jpg` | Violet for Mac, dark: "Pair your Violet phone" with a sample QR code | `https://tellviolet.com/violet-site/mac/connect.webp` | 1008×667 JPG, shown at 504px. Day 5 (Violet Shield needs the phone paired). The QR code is an example, captioned as such. |
| `assets/phone-store-github.png` | Robot hand holding the phone on the Store with the sheet "GitHub, github.com/you/app, Add this app" | Screen: `https://tellviolet.com/violet-site/screens/os/store-add.png`; hand as above | 540×1055 PNG, shown at 240px. Day 6 (share on GitHub). |
| `assets/mac-your-apps.jpg` | Violet for Mac, "Your apps": Scorekeeper building, Moon lander done, Habit tracker needs you, plus the On your phone grid | `https://tellviolet.com/violet-site/mac/apps.webp` | 1008×667 JPG, shown at 504px. Day 7 (a week of building). |
| `assets/paper-portrait.jpg` | Slate paper background | https://tellviolet.com/violet-site/three-ph/hero2/paper-portrait.webp (780×1688) | Converted to JPG because email clients don't support WebP. Optional: every cell also sets `bgcolor="#333d3f"`. |
| `assets/space-grotesk.woff2` | Local copy of the site font | The same woff2 URL as above, byte-identical | Fallback for local previews only. Emails load the live URL first. |

The compiler expands relative asset paths to the public Violet email asset directory.

## Sample data and placeholders

- Receipt #SAMPLE-ORDER, dated Dec 16, 2026:
  - Violet Phone $99.00
  - Shipping $6.33
  - Sales tax $10.15
  - Total paid $115.48
- Tracking number SAMPLE-TRACKING. The tracking link `https://example.invalid/tracking` is a placeholder for the real per-order URL. The old `track.easypost.com/preview` returns 404.
- `https://example.invalid/unsubscribe` is the placeholder that the sending code fills in, same as before.

## What's new emails

| File | What | Source |
|---|---|---|
| `assets/marks/<mark>.png` | A feature's Studio mark, black ink unchanged, on a 128px white tile, shown at 56px | `Violet Agent.app/Contents/Resources/whats-new-<mark>.png` (96×96) |
| `assets/whats-new-os-<version>.png` | Robot hand holding the phone, open on What's new for that release | Screen drawn from the release's whats-new.json to the layout in `apps/open/home/src/whats_new.rs`, in Inter from the app; hand: https://tellviolet.com/violet-site/three-ph/hero2/7117ff4fd36efeff.webp |

## Gmail dark mode

| File | What | Source |
|---|---|---|
| (no file) | The 2px step bars on Shipped and Delivered (#ffffff, #c9d0ce, #6b7674) | Drawn as CSS gradients, not borders or images: the Gmail app inverts written colours in dark mode but not gradients, and gradients still show with images off. |

Light text is wrapped by `../gmail_dark.py` (blend-mode method) so it stays light in the Gmail app's dark mode. Run it after editing any email; running it again is safe. The slate behind the paper is a gradient for the same reason, so images-off Gmail dark stays slate.


## Purchase email artwork

The ink series uses the Tell Violet home page's hand-drawn letters and frame paths from /violet-site/assets/home-133…js. The paper uses lower contrast from paper-portrait.jpg. The Mac preview uses mac-west-dusk.jpg in the site's drawn frame. See ../artwork for the source and generator.

## Series artwork

The transit and delivery illustrations are original parcel, truck and house drawings. Their three centers align with the dates in the live table. The other headings and outlines use the purchase email’s letter paths, with additional paths for the uppercase J, question mark and right arrow. The framed Mac previews use the original four Mac screenshots. Shipped and Welcome use ink-mac.png from the order confirmation. Their image descriptions match the new artwork. The parcel, truck and house use slightly irregular pen strokes. An open white ring and bold label mark the active step. The tracking frame is a transparent background so the tracking number remains selectable when images are blocked.

Delivered uses phone-order-build.png, a transparent still from the [Tell Violet order hero](https://tellviolet.com/violet-site/three-ph/hero2/violet-hero-64ba2ba9f2d4.js). The reduced-motion view combines 7117ff4fd36efeff.webp with the dotted ring and “What do you want to build?” prompt. The seasonal overlay is omitted. The image displays at 236px on desktop and 224px on mobile.
