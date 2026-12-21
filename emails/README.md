# Violet emails

Open any HTML file in [designs](designs) for a sample. The 13 designs cover order confirmation, shipping, delivery, signup, seven first-week emails and two release announcements. The [order confirmation](designs/00-order-confirmation.html) includes the two-step first mission. Receipt and tracking details are placeholders.

## Build and test

From this directory, run the following with Python 3 and Node.js 22.12 or newer. No dependencies or account access are required.

```sh
npm test
```

The compiler generates an ignored local module, `compiled.js`. Recompile after editing the HTML. Some sample values and table structures are used as substitution markers in [compile.py](compile.py). Keep those in sync and check both the rendered HTML and plain text.

To render a sample locally after compiling, run

```sh
node --input-type=module <<'JS'
import { renderEmail } from './render-email.js'
const email = renderEmail('order-confirmation', {
  test: true,
  order: { receipt: 'DEMO', paid_at: 1797617000, total: 9900 }
})
console.log(email.text)
JS
```

Order amounts are in cents. See [the test fixtures](render-email.test.mjs) for shipment, unsubscribe and release inputs. See [asset sources](designs/ASSETS.md) for image credits and the Gmail dark-mode treatment. Run `python3 gmail_dark.py designs/*.html` to wrap new light text before compiling.

The renderer produces a subject, HTML and plain text. Sending, customer data and deployment are separate. Editing these files does not change live mail.

## Design updates

This branch starts at VioletOS PR #345, revision b0528420. Keep the HTML files in designs as the editable source. Retain their names, sample field values, links, Outlook fallbacks and the paired violet comments around the receipt rows. The renderer preserves the supplied subject and text alternatives. The original fixed-data outputs are in approved-copy.json. Treat that file as a content review record. A visual change should never need to update it.

1. Edit a design and preview it locally. Keep the assets folder alongside the HTML.
2. Run npm test. It compiles first and checks 13 template kinds, fixed copy, destinations, image alternatives, preheaders, and the dynamic cases in render-email.test.mjs.
3. Push changes under emails to a branch containing .github/workflows/violet-email.yml. The Violet email package workflow runs on the push and on pull requests. Successful runs make a versioned artifact. Check the artifact before release.
4. In the separate sending service, import renderEmail from render-email.js with the matching compiled.js next to it. Preserve the service's existing order data, event IDs, recipient selection and unsubscribe handling. Publish any new images at the configured asset origin before activating a version. Verify a staging receipt with a test order. Retain the previous matching pair for rollback.

This repository contains no sender or release destination. Uploading an artifact does not change customer mail. Never paste the HTML sample directly into a sending service, since its prices, dates, tracking URLs and opt-out links are examples.

## Hand lettering in the purchase email

The centered headings and download button use the pen strokes from Tell Violet. The receipt amounts, body, address and second download link stay live. The mission has a responsive hand-lettered heading up to 390px wide and 20px steps that scale down to 18px on small screens. The lettering images carry the original words in their alt attributes. Keep data-lettering="true" and the alt text together so the plain-text email and tests include every phrase. Outlook for Windows has a separate live-text button. Space Grotesk falls back to Helvetica or Arial.

The PNGs and JPEG are ready to use. To redraw the artwork, edit artwork/ink.cjs and run node artwork/build.cjs with sharp available. Keep the pen paths in glyphs.json and the frame in frame.json alongside the script. Only the drawing step needs sharp. Re-run npm test after any change and visually check that the images match their alt text.

Run python3 preview.py sample.eml to build a local multipart sample with inline assets, using fictional order details. The renderer still produces ordinary hosted URLs for production. Publish the files in designs/assets under https://tellviolet.com/email-assets/v2/ before switching the sender to this version. Confirm that images, links and the plain-text alternative work in your target inboxes.

## Shipping, welcome, first week and releases

The 12 later templates build on the order confirmation in PR #346 at e7882042. Shipped and Welcome use the Mac app preview from the purchase email. Delivered shows the Tell Violet robot hand holding the phone with the “What do you want to build?” prompt above the setup steps. The highlighted tracker icon and bold live label identify the current step, including when images are blocked. The labels, carrier, tracking number, optional tracking URL and dates come from the original renderer. Tracking destinations must still be valid EasyPost links. The first-week prompts remain selectable and the two buttons retain their prefilled URLs.

The examples in designs show the original sample releases. For rendered updates the handwritten prefix appears only when the release title starts with “What’s new in ”. Custom titles remain live text. Keep the prefix, product, summary, features and sample comment pairs intact. The OS 9 screenshot stays in its example and is left out of generated releases as before.

The tracking field in Shipped and Delivered uses a decorative background and live text. Keep the full number in a single selectable span, even when it wraps. Recipients can select the number and use their mail app’s Copy action. Standard HTML email cannot run clipboard JavaScript. Keep browser preview controls out of outgoing email.

Run node artwork/build.cjs to redraw the current series after editing artwork/series.cjs. Commit the generated artwork along with the HTML. Run npm test to check all 13 designs. Run python3 preview.py shipped.eml shipped or replace shipped with the template name after its numeric prefix. The generated examples contain fictional links and must stay out of customer sends.
