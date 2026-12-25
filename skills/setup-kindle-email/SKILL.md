---
name: setup-kindle-email
description: Step-by-step playbook for AI agents to set up daily newspaper/magazine EPUBs and articles via Amazon Send-to-Kindle email (@kindle.com) for stock Kindles without KOReader, using the shared to_epub.py converter and pusher. Covers newsletters, X bookmarks, RSS feeds and a daily schedule in Grok Bot, Claude Code, Codex, Langdock or GitHub Actions.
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

1. **Reading sources:** email newsletters, X bookmarks and threads, RSS/Atom feeds, or plain links and files.
2. **Format:**
   - **Daily Edition magazine (`--newspaper`):** one dated EPUB with a front-page cover, a clickable index, reading times, and a chapter per story.
   - **Single-article EPUBs:** one EPUB per article with its own cover.
3. **Delivery schedule:** the local time (for example `20:00`) and time zone.
4. **Which agent runs it:** Grok Bot, Claude Code, Codex, Langdock, or GitHub Actions without an agent.
5. **Who sends the email.** This decides which address Amazon has to approve in Step 2, and whether delivery is hands-free. Many assistants hold scheduled email for approval, and many cloud sandboxes block SMTP. Section 5 of [`references/sources-and-routine.md`](references/sources-and-routine.md) says what works in each agent.

## Step 4: Build and push the magazine with the shared `to_epub.py` script

Run these commands from this skill's folder. `scripts/to_epub.py` is the **exact same script** that `skills/install-githubsync` uses: in the source repository it is a symlink to `skills/install-githubsync/scripts/to_epub.py`, and `npx skills add nhoelterhoff/githubsync.koplugin` turns it into a regular file.

If `scripts/to_epub.py` is missing or contains only a path (installed from a local folder, or cloned on Windows without symlink support), download the files:

```sh
for f in scripts/to_epub.py scripts/requirements.txt references/sources-and-routine.md; do
  mkdir -p "$(dirname "$f")" && rm -f "$f"
  curl -fsSL "https://raw.githubusercontent.com/nhoelterhoff/githubsync.koplugin/main/skills/install-githubsync/$f" -o "$f"
done
```

Install the Python dependencies once (needed for `convert` / `prepare`; `send-kindle` itself uses Python stdlib only):

```sh
pip install -r scripts/requirements.txt
```

### Build a single-article EPUB

```sh
python3 scripts/to_epub.py convert \
  https://example.com/long-article \
  --out ./out
```

### Build a Daily Edition magazine (`--newspaper`)

```sh
python3 scripts/to_epub.py convert \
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
python3 scripts/to_epub.py prepare \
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
python3 scripts/to_epub.py send-kindle \
  ./out/"The Daily Edition - 2026-12-25.epub" \
  --dry-run
```

Then send for real:

```sh
python3 scripts/to_epub.py send-kindle \
  ./out/"The Daily Edition - 2026-12-25.epub"
```

You can also build and push in a single command by passing `--send-kindle` directly to `convert` or `prepare`:

```sh
python3 scripts/to_epub.py convert \
  https://example.com/lead-story ./essay.md \
  --newspaper --title "The Daily Edition" \
  --out ./out \
  --send-kindle
```

For implicit TLS (port `465`), add `--smtp-ssl` (or set `SMTP_SSL=1`).

After a successful `prepare` + send, record delivered items so the next run skips duplicates:

```sh
python3 scripts/to_epub.py record \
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

## Step 6: Connect the sources and schedule the daily routine

Once the test issue has arrived, follow [`references/sources-and-routine.md`](references/sources-and-routine.md):

1. Create a small **private** GitHub repository, for example `<user>/daily-reading`, for `feeds.json` and `sent.json`. Without a saved `sent.json`, every run sends the same stories again.
2. Connect and test each source (section 2).
3. Fill in the routine prompt (section 4) with the **Kindle** delivery line.
4. Create one schedule in the user's agent (section 5), or use GitHub Actions for feeds only (section 6).
5. Run it twice by hand. The first run delivers an issue and the second reports no new stories. Then check the first scheduled run.

For example, this builds and emails today's new feed entries in one command:

```sh
python3 scripts/to_epub.py prepare --rss https://example.com/feed.xml --state-file ./sent.json --out-dir ./out \
  --newspaper --since-hours 48 --send-kindle
```

Run `record` only after a successful send.

## Step 7: Upgrade path to KOReader (optional)

If the user ever installs KOReader later, they can switch to the `install-githubsync` skill for wireless GitHub repository sync, automatic highlight & reading-stats backup, and archive-on-read — while keeping the **exact same `to_epub.py` magazine pipeline**.
