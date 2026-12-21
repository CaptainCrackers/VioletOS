# Violet emails

Open any HTML file in [designs](designs) for a sample. The 13 designs cover order confirmation, shipping, delivery, signup, seven first-week emails and two release announcements. The [order confirmation](designs/00-order-confirmation.html) includes the two-step first mission. Receipt and tracking details are placeholders.

## Build and test

From this directory, run the following with Python 3 and Node.js 22.12 or newer. No dependencies or account access are required.

```sh
python3 compile.py
node --test render-email.test.mjs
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
