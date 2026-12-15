---
name: release-announcement
description: |
  Write the social post (X, LinkedIn, Bluesky) for a new UC AI release and make
  the "What's new in UC AI <version>" image in the united-codes.com style. Use
  when asked for a tweet, a post, an announcement, or a release image for a
  UC AI version.
---

# Release announcement: post text and image

Made for v26.6. The maintainer posted the result, so the choices below are
approved. The steps are in order. Do not skip the fact checks: a post is public
and cannot be corrected after people share it.

## Files

| File | Purpose |
| --- | --- |
| `template.html` | The image. 1200x675 CSS pixels, rendered at 2x. Edit a copy, never the template, for a new release. |
| `render.cjs` | Renders an HTML file to PNG with Playwright: `node .claude/skills/release-announcement/render.cjs <in.html> <out.png>` |
| `../../../docs/src/og/logo-white.svg` | The white United Codes logo (from united-codes.com). The template links it with a relative path. |

`render.cjs` takes Playwright from the `apex-chat` checkout next to this repo
(`../apex-chat/node_modules/@playwright/test`). Set `PLAYWRIGHT_MODULE` to use
another copy. The template loads Mulish from Google Fonts, so rendering needs
network access. The script stops when the font did not load.

## 1. Collect the features

1. Read the **Highlights** block and the **Features** of the version in
   `docs/src/content/docs/other/release-history.mdx`.
2. Pick six features for the image. Put the three that a user of the APEX chat or
   an agent notices first in the first row. v26.6 used: tool approval, ask the
   user, client tools / usage log, transcription, Tesseract OCR.
3. Write one short line for each card: what the user gets, in plain words.
   Stay at about 60 characters so that each card has two lines.

## 2. Check every claim against the code

Each number and name on the image or in the post must be true for this release.

- Provider count: count the chat providers in `src/packages/uc_ai.pks`
  (`c_provider_*`). Do not count `typesafe` (decisions only), `tesseract` (OCR
  only), or `responses_api` (an API variant). v26.6 had 8.
- A provider that was taken out before the release (Z.ai in v26.6) must not appear.
- Limits in a card ("up to four questions") must match the constants in the code.
- Model names: only names that the provider packages have.
- "Off until you enable it" and similar claims: check the guide. If it is true
  only for a part (built-in client tools), say only that part.

## 3. Make the image

1. Copy `template.html` to the scratchpad. Change the version in two places (top
   right and the headline), the six cards, and the stats row. The logo link is
   relative: when the copy is not in this folder, change `src` of the logo to the
   absolute path of `docs/src/og/logo-white.svg`.
2. Render it and open the PNG with the Read tool. Check: no clipped text, every
   card has at most two description lines, nothing overlaps the footer.
3. Give the maintainer the absolute path of the PNG. The scratchpad can be
   cleared, so tell them to save it.

### Style rules (from united-codes.com, measured in the browser)

| Element | Value |
| --- | --- |
| Background | `#2d2e82` with a faint dot pattern on the right |
| Headline | Mulish 800, white, uppercase |
| Body and labels | Mulish 600, `rgba(186, 230, 253, 0.85)` (light blue) |
| Cards | `rgba(255,255,255,.07)` fill, `rgba(255,255,255,.14)` border, radius 18px |
| Button | white with indigo text `#2d2e82`, radius 8px |
| Stats | Mulish 900 value, light-blue label (like the UC AI page) |

The maintainer rejected these in v26.6. Do not bring them back:

- **No orange accents.** The orange of the UC AI icon (`#e46305`) does not go on
  the image: not on the version number, not on icons.
- **No pill label** ("UC AI · free and open source") above the headline.
- **No slogans.** "With a human at every step" sounded unnatural. Write grounded
  text: say what the product is. v26.6 subtitle: "The open-source PL/SQL
  framework for AI in Oracle Database and APEX."

## 4. Write the post

Give two options: a short list with emoji and a short paragraph. Keep both
under 280 characters as X counts them: a URL counts as 23 characters, an emoji
as 2. Count with a script, not by eye:

```python
import re
def x_len(t):
    t2 = re.sub(r'https?://\S+', 'x' * 23, t)
    return len(t2) + sum(1 for ch in t2 if ord(ch) > 0xFFFF) + t2.count('️')
```

Rules for the text:

- Plain and concrete. No slogans, no "game changer", no claims that the code
  does not support.
- Link the UC AI page (`https://www.united-codes.com/ai/uc-ai`). The maintainer
  also posts the changelog link to the version anchor, for example
  `https://www.united-codes.com/products/uc-ai/docs/other/release-history/#v266`
  (the anchor is the version without dots). The docs pages have their own
  social images (`docs/src/pages/og/[...slug].ts`), so the link shows a preview.
- A screenshot of a new UI feature (for example
  `docs/src/assets/apex-chat/chat-tool-approval.png`) fits as a second post in a
  thread.

## 5. Hand over

Show the image, both post options, and the X character count of each. Say which
numbers you checked against the code. Do not post anything yourself.
