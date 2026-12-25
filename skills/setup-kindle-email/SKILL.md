---
name: setup-kindle-email
description: Step-by-step playbook for AI agents to set up daily newspaper/magazine EPUBs and articles via Amazon Send-to-Kindle email (@kindle.com) for stock Kindles without KOReader, using the shared to_epub.py converter and pusher.
---

# Set Up Send-to-Kindle Email Delivery (No KOReader Required)

Follow these steps to help a user with a **stock Kindle** (no jailbreak, no KOReader) receive single-article EPUBs and bundled **Daily Edition** newspaper/magazine EPUBs via Amazon's **Send-to-Kindle email** (`<name>@kindle.com`), using the exact same `to_epub.py` script shared with `skills/install-githubsync`.

## Step 1: Find the user's Send-to-Kindle email (`<name>@kindle.com`)

Ask the user for their Send-to-Kindle email address. If they do not know it yet, guide them to find it in either place:

- **On Amazon web:**
  1. Open **Manage Your Content and Devices → Preferences → Personal Document Settings → Send-to-Kindle E-Mail Settings**:
     `https://www.amazon.com/hz/mycd/preferences/myx#/home/settings/payment`
     *(Use the user's regional Amazon domain if their account is not on `.com`, such as `amazon.de`, `amazon.co.uk`, `amazon.co.jp`, `amazon.ca`, `amazon.fr`, or `amazon.es`.)*
  2. Locate the Kindle device they want to receive issues on and copy its `<name>@kindle.com` address.
- **On the Kindle device itself:**
  Open **Settings → Your Account → Send-to-Kindle Email**.

## Step 2: Identify the sender email and approve it in Amazon Kindle settings (REQUIRED)

Amazon silently drops Send-to-Kindle emails from unapproved senders. Before sending anything, complete this approval step with the user:

1. **Identify the exact sender (`From:`) email address** that will deliver the EPUBs — for example:
   - The user's AI assistant's outbound email address, or
   - The user's own Gmail, Outlook, iCloud, Fastmail, or custom SMTP email address.
2. **Add that exact sender email to Amazon's Approved Personal Document E-mail List:**
   - Open **Manage Your Content and Devices → Preferences → Personal Document Settings → Approved Personal Document E-mail List**.
   - Click **Add a new approved e-mail address**, enter the **exact `From:` address**, and click **Add Address**.
3. **Explicitly confirm with the user** that they have added that exact `From:` address before attempting the test delivery.

### Important Amazon Send-to-Kindle rules & gotchas

- **Exact `From:` match required:** Plus-addresses or aliases (for example `reader+news@example.com` vs `reader@example.com`) must be added separately as their own entries.
- **48-hour verification email:** On the first send (or for newly added/unverified senders), Amazon may email the account owner a **Verify your Send to Kindle request** message. The user must click **Verify Request** within **48 hours** or Amazon discards the document.
- **Enable Personal Document Archiving (Whispersync):** Under **Personal Document Settings → Personal Document Archiving**, make sure archiving is **Enabled** so delivered issues sync across the user's Kindle e-reader and Kindle phone/tablet apps.
- **Always send `.epub`:** Amazon natively converts `.epub` attachments via Send-to-Kindle and has deprecated legacy `.mobi` attachments.
- **Size & attachment limits:** Amazon enforces a **50 MB total limit** and a **25-attachment limit** per email. `to_epub.py send-kindle` validates both limits locally before connecting to SMTP.

## Step 3: Choose reading sources, format, and delivery schedule

Ask the user how they want their reading pipeline to run:

1. **Reading sources:**
   - Forwarding newsletters, articles, or bookmarks to the assistant, or
   - Passing a list of web URLs, local `.html` / `.md` / `.txt` files, or a JSON manifest (`--manifest`).
2. **Format:**
   - **Daily Edition magazine (`--newspaper`):** bundles multiple stories into a single dated newspaper EPUB with a monochrome front-page cover, clickable Front Page index, per-story headers & reading-time badges, and chapter ticks for every story.
   - **Single-article EPUBs:** one clean e-ink EPUB per article with a monochrome card cover.
3. **Delivery schedule:**
   - Ask for their preferred local delivery time (for example, `20:00` local time every evening) and timezone.
4. **Hands-free assistant delivery rule (optional):**
   - If the user is running an AI assistant with email-drafting guardrails (which normally pause to ask before sending email), note that they can save an explicit allow-rule permitting automated delivery directly to `<user>@kindle.com` so scheduled Daily Editions send hands-free.

## Step 4: Build and push the magazine with the shared `to_epub.py` script

Both this skill and `skills/install-githubsync` use the **exact same `to_epub.py` script** (`skills/install-githubsync/scripts/to_epub.py`, also callable via `scripts/to_epub.py` from inside `skills/setup-kindle-email/`).

Install the Python dependencies once (needed for `convert` / `prepare`; `send-kindle` itself uses Python stdlib only):

```sh
pip install -r skills/install-githubsync/scripts/requirements.txt
```

### Build a single-article EPUB

```sh
python3 skills/install-githubsync/scripts/to_epub.py convert \
  https://example.com/long-article \
  --out ./out
```

### Build a Daily Edition magazine (`--newspaper`)

```sh
python3 skills/install-githubsync/scripts/to_epub.py convert \
  https://example.com/lead-story \
  ./essay.md \
  ./newsletter.html \
  --newspaper \
  --title "The Daily Edition" \
  --date 2026-12-25 \
  --out ./out
```

For recurring deduplicated pipelines, use `state`, `prepare --newspaper`, and `record` with `--state-file ./sent.json` so previously delivered articles are skipped automatically:

```sh
python3 skills/install-githubsync/scripts/to_epub.py prepare \
  --manifest ./manifest.json \
  --state-file ./sent.json \
  --out-dir ./out \
  --newspaper \
  --title "The Daily Edition"
```

### Option A: Push via SMTP using `to_epub.py send-kindle` (or `--send-kindle`)

Set SMTP credentials via environment variables — **never hardcode passwords or App Passwords in scripts, config files, or git**:

```sh
export KINDLE_EMAIL="<name>@kindle.com"
export SMTP_HOST="smtp.gmail.com"      # or your provider's SMTP host
export SMTP_PORT="587"                 # 587 for STARTTLS (default), or 465 with --smtp-ssl
export SMTP_USER="<sender>@example.com"
export SMTP_PASSWORD="<app-password>"  # Gmail/iCloud/Outlook require an App Password with 2FA
# Optional if From: differs from SMTP_USER:
# export SMTP_FROM="<approved-sender>@example.com"
```

Always validate with `--dry-run` first (checks `.epub` validity, 50 MB / 25-file limits, and recipient/sender addresses without connecting to SMTP):

```sh
python3 skills/install-githubsync/scripts/to_epub.py send-kindle \
  ./out/"The Daily Edition - 2026-12-25.epub" \
  --dry-run
```

Then send for real:

```sh
python3 skills/install-githubsync/scripts/to_epub.py send-kindle \
  ./out/"The Daily Edition - 2026-12-25.epub"
```

You can also build and push in a single command by passing `--send-kindle` directly to `convert` or `prepare`:

```sh
python3 skills/install-githubsync/scripts/to_epub.py convert \
  https://example.com/lead-story ./essay.md \
  --newspaper --title "The Daily Edition" \
  --out ./out \
  --send-kindle
```

For implicit TLS (port `465`), add `--smtp-ssl` (or set `SMTP_SSL=1`).

After a successful `prepare` + send, record delivered items so the next run skips duplicates:

```sh
python3 skills/install-githubsync/scripts/to_epub.py record \
  --prepared ./out/prepared.json \
  --state-file ./sent.json \
  --to "$KINDLE_EMAIL" \
  --tz UTC
```

### Option B: Push via an AI assistant's built-in email / Gmail / Outlook connector

If the AI assistant already has a built-in email tool or connected Gmail/Outlook integration:

1. Generate the `.epub` with `to_epub.py convert --newspaper ...` (or `prepare --newspaper ...`).
2. Attach the generated `.epub` file(s) (`application/epub+zip`) to an email sent to `<name>@kindle.com` from the approved sender address.
3. Call `to_epub.py record` if using the stateful `prepare` pipeline.

## Step 5: End-to-end verification & troubleshooting

1. Build a small sample Daily Edition EPUB from 1–2 articles or a short Markdown file.
2. Run `to_epub.py send-kindle <sample.epub> --dry-run` and verify the recipient, `From:` address, filename, and size.
3. Send the test email to `<name>@kindle.com` (via `send-kindle` or the assistant's email connector).
4. Make sure the Kindle has Wi-Fi enabled and wait **2–5 minutes** for the issue to appear in the Kindle library.

### Troubleshooting checklist

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| Issue never arrives on Kindle | Sender `From:` address is not approved | Add the exact `From:` address under **Preferences → Personal Document Settings → Approved Personal Document E-mail List**. |
| Issue still missing after approving sender | Pending Amazon verification email | Check the Amazon account owner's inbox (and spam folder) for **Verify your Send to Kindle request** and click **Verify Request** within 48 hours. |
| SMTP authentication error | Account password used instead of App Password | Generate an **App Password** for Gmail, iCloud, or Outlook (required when 2FA is enabled) and set it in `SMTP_PASSWORD`. |
| Issue appears on one device but not others | Personal Document Archiving is off | Enable **Personal Document Archiving** (Whispersync) in Amazon's **Personal Document Settings**. |
| Attachment rejected by script or Amazon | Unsupported format (e.g. `.mobi`) or exceeds 50 MB / 25 files | Send `.epub` files only and split deliveries that exceed 50 MB total or 25 attachments. |
| Warning about non-`@kindle.com` recipient | Custom forwarding alias or typo | Confirm the address forwards to `<name>@kindle.com` or update `KINDLE_EMAIL` to the exact address from Amazon settings. |

## Step 6: Upgrade path to KOReader (optional)

If the user ever installs KOReader later, they can switch to `skills/install-githubsync/SKILL.md` for wireless GitHub repository sync, automatic highlight & reading-stats backup, and archive-on-read — while keeping the **exact same `to_epub.py` magazine pipeline**.
