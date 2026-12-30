# Festapp Mail

Festapp Mail consists of a static Expo web app and a Cloudflare Worker that receives mail and serves private files. For incoming mail, the Worker uses the narrowly scoped Edge endpoint `webmail-transport`. Festapp's canonical queue and its sole SES worker, `process-email-queue`, handle outgoing mail. The private `mail` schema stores mailboxes and their settings, including the feature toggle and budget. A separate `billing` schema stores reservations, attempts, and monthly usage and has no direct PostgREST access. Client-facing RPCs remain in the `public` schema and check the caller's actual access scope.

## Reading mail

[Česká nápověda](reading-mail.cs.md)

**Conversations** is the default Inbox view. Related messages appear on one row.
The count includes other messages available in the conversation, such as
sent replies. Open the row to read the latest unread message, or the latest
message if everything has been read. The thread runs from oldest to newest.
The other messages show the sender,
date, and a short preview. Select a summary to read the message and select it
again to collapse it. Use **Load older messages** for earlier messages and
**Jump to new message** when another reply arrives while you are reading.


The message header keeps the sender visible when collapsed or expanded. Use
message details to see complete recipient and delivery information. Less
frequent message actions are available from the message's action menu.

Use **Show quoted history** beneath a reply to reveal its recognized quotation.
**Conversation attachments** lists files by source message, including messages
outside the currently loaded conversation page.

Open an attachment and use the preview arrows or the Left and Right Arrow keys
to browse files in the same message. **Download** saves the current file.

To open one message at a time, choose **Individual messages** under
**Inbox view** in your personal mailbox settings. Search results and
direct message links also open the exact message. Choose **Show conversation**
to read its context and **Back to message** to return to the message you
opened. Your Inbox view is saved for your account in this browser.

Use the trash icon to close an empty new message immediately. Mail asks you to confirm if you added recipients, a subject, a message body or an attachment.

Open **Message formatting** and select **HTML** in the toolbar above the
message body to edit the source. Select **HTML** again to return to the visual
editor when it can preserve the formatting.

Drag an image from your device directly into the message body to insert it
where you drop it. You can also open **+ Image** under **Message formatting**,
drop images onto the upload area or click **Choose images** to browse files.

If the mailbox has multiple sending addresses, select **From** to choose
one. In this and other dropdowns, use the arrow keys to navigate, Enter to
confirm, or Escape to close the list.

After you select **Send**, the notification shows **Sending…**. It changes
to **Message sent.** once the sending service accepts the message for all
recipients. Delivery to their inboxes may take longer. **Schedule send**
confirms scheduling separately. Click outside **Send later** to close the
panel and continue editing your draft.

If you reach a sending limit, the message stays in Drafts. Mail explains the
limit and shows when to try again if a retry time is available.

## Newsletters

Open **Newsletters** in Festapp Mail, or follow the newsletter shortcut in the
Festapp event, form or organizer settings. Newsletters have their own workspace
on the same mail subdomain. Open **Account** in the header for your profile,
language, appearance and sign-out. Choose **Open Mail** there to switch back
when Mail is available. Choose an organizer to open its saved campaigns.
A verified organizer's manager can use the newsletter workspace without a
mailbox assignment. The Mail sidebar shows **Newsletters** only to
users who can manage newsletters for an organizer in the current organization.
Form audiences also require access to the orders
in the source event.

Choose **Talk invitation** or **Events digest**, or start blank.
The visual editor and email preview show the template banner and uploaded
images, including after you reopen a saved draft. When you switch templates, confirm replacing the draft content. Format headings, lists, quotes and links and
drop images directly into the message or use the drop area under **+ Image**.
Click **Choose images** in that area to browse files. Select an image to edit its alt text,
move it or remove it. The **HTML** view edits the same message body and keeps
supported email formatting. Use **Email preview** to check desktop, phone-width
and plain-text versions. Add external
subscribers with evidence of consent individually or in a CSV or TSV file.
Campaigns can combine external subscribers and opt-ins from selected forms.
In **Subscribers**, use the subscription source to switch between imported
contacts and an event form. Open an address to review its consent. You can edit
names, unsubscribe and export CSV for imported contacts. Confirm the address in
the unsubscribe dialog before removing it from the mailing list.

Save the draft, choose **Review recipients**, and deselect any addresses to
exclude. Use the browser’s Back and Forward buttons to move between the
list, editor, recipient review and campaign report. If you leave an edited
draft, choose **Cancel** to keep editing or **Discard changes** to leave. A test is queued for your verified address. Confirm the recipient count
to queue the campaign. When immediate capacity is lower than the selection, the queue sends the remaining recipients in later batches. Open **Sending history** to find a campaign by name.
Filter its **Delivery report** by email or status and open an address to see
sending attempts and provider events. The report shows provider acceptance and
confirmed delivery separately. Use **Stop campaign** to stop messages that have yet to start sending. Open a saved draft and choose **Delete draft** to remove it.

### Organizer rollout

Apply the newsletter workspace, audience history and draft deletion migrations
before publishing the newsletter Edge Function and renderer. Deploy Mail and the tenant app shortcuts, then
verify that an organizer manager can open a saved campaign from Mail. Enable
`newsletter_delivery_activation.mail_workspace_only` for the selected
organization after both entry points work. This retires campaign commands
from older clients for that organization. Pending messages, checkout consent,
unsubscribe links and delivery reports use the existing queue and stored
records. Enable the tenant's exact Mail origin in the Image Worker's upload
CORS configuration before checking photo uploads.

For vstupenky.online, set the selected tenant’s `WEBMAIL_ORIGIN` to
`https://mail.festapp.net`. Add organization 3 with
`appOrigin: "https://vstupenky.online"`, the matching `mailOrigin`, and
`newsletterOnly: true` to `LOGIN_ORGANIZATIONS`. Preserve the existing
organization entries. The shared Festapp Mail host offers all configured
platforms. On the sign-in page, **Platform** defaults to the platform from the
launch link or referring app when recognized. Visitors can choose a different
platform from the list. With the newsletter-only flag, authorized organizers
land in the newsletter workspace for their selected platform. The deploy check
requires an organization administrator who can open Newslettery for a
verified organizer. This route uses the existing newsletter queue and sender
settings.

## Shared mailboxes

When someone opens a conversation in a shared mailbox, the messages shown are marked as read for everyone with access to that mailbox. **Mark as unread** also applies to everyone. New replies arrive unread. Stars are personal. In Sent, everyone with read access to the shared mailbox can see the blind-copy recipients. The address list stays private from other recipients when the message is delivered. In incoming mail, an original with a blind-copy header is withheld to protect other recipients. Attachments follow the usual mailbox permissions.

A delivered mobile notification is cleared when its recipient reads the message and the app synchronizes. Other members' notifications stay on their devices until they read the message themselves. The same personal read state suppresses queued notifications.

## Sender profile and Sent

Click **Sender profile** on an incoming message to see the sender's events and roles. The server looks up the address from the stored message in the selected mailbox. It shows a profile only if it finds a unique match within the mailbox's organization, and lists only events where you can read contacts and manage participants. Sharing a mailbox does not grant those permissions. An address match does not verify who wrote the message.

**Sent** contains messages sent manually and imported sent mail. Team invitations (template `TEAM_INVITATION`, type `custom`) and automated order emails (types `order_*`) go through the shared queue without creating mailbox records. Out-of-office replies remain in the thread and in All mail. The server sets the `automatic` flag to exclude them from Sent.

## Returning to a mailbox

After sign-in, Mail opens the organization tied to your account. The mailbox picker lists the mailboxes you can access in that organization. To use Mail with another organization's account, sign out and select that account's platform on the sign-in page.

Po přihlášení otevře Festapp Pošta organizaci Vašeho účtu. V nabídce schránek uvidíte schránky, ke kterým v této organizaci máte přístup. Pro poštu jiného účtu se odhlaste a na přihlašovací stránce vyberte jeho platformu.

When you reopen Mail or refresh the page, the browser restores the last mailbox and folder you used in that organization. A direct link to a mailbox takes priority. If you have lost access to the saved mailbox, Mail opens the first available one. If the saved folder no longer exists, Mail opens Inbox.

When you return to a recently opened folder, the message list appears immediately and refreshes in the background. Placeholder rows appear the first time you load a folder or open a message. The open tab temporarily caches message lists in memory.

An information icon appears next to the selected mailbox name in the mailbox switcher and in mailbox administration when both receiving and sending are disabled for all its addresses. You can still read older messages according to your permissions.

## Message appearance

In dark mode, Mail adapts the text and background of messages that use default colors. Messages with custom text or background colors and images retain their original colors.

## Mailbox settings and mail administration

In **Mailbox settings**, check the mailbox address and update your signature or notifications. The email digest covers all your mailboxes in the organization. If you manage the mailbox, use **For everyone** to configure shared folders, labels, and rules. Save each section separately.

Under **Mailbox settings > Out of office**, turn on the absence for the whole mailbox. Leave the start blank to begin immediately or the end blank to keep it on until you turn it off. Dates and times use your device's time zone. To reply to eligible incoming mail during the absence, turn on automatic replies and enter a message. The banner above the messages shows the active or upcoming absence and the reply status. Mailbox managers can edit the absence from the banner. Turning the absence off keeps the message for reuse.

Mailbox managers can add and remove aliases under **Mailbox settings > Aliases**. The **Manage aliases** button in **My settings > Sending** opens the same section. Enter the part before @ and choose a verified receiving domain. Each mailbox can have up to five aliases. An address already registered as a primary address or alias is unavailable. Mail sent to the alias goes to the same mailbox. To change an alias address, add the new address first and then remove the old one. Confirm removal next to the alias. This removes its sending permissions and holds queued messages from it. Mailbox managers can automatically send from the mailbox’s aliases on verified sending domains. Set individual sending rights for other members and for the primary address in **Mail administration**.

Under **Mailbox settings > My settings > Sending**, choose your **Default sender address** from the addresses you can send from. For replies, you can use the verified delivery address, including when you received a blind copy or forwarded mail. Mail falls back to your default when it cannot verify the address or you lack sending permission. In a draft, check **From** and choose another address for that message. If a draft’s address becomes unavailable, choose an available address before sending. In a browser, you can close the editor and reopen unsynced changes from Drafts on the same device. In the Festapp mobile app, those changes are available while Mail is open. When sending permission is removed, waiting messages are held. Return a held message to Drafts to confirm sending again.

Under **Mailbox settings > My settings > Signature**, paste a formatted signature or select **HTML** and paste the source code. Check **Signature preview**, then save. Links to HTTPS images are preserved in HTML signatures and messages. Select **Show images** to load them in the preview. Recipients’ mail apps control when to load linked images. To embed an image, place the cursor in the HTML and use **Image** to upload one PNG, JPEG, or GIF file up to 192 KB. Festapp Mail adds the signature below your message and above forwarded or quoted content.

Pasting tables or custom styles into the visual signature or message editor switches it to HTML mode to preserve the layout. You can edit and send the message in HTML mode.

Forwarding includes the original message content and attachments, with the original sender, date, subject and visible recipients in the quoted text.

An organization administrator can select **Classic** or **Portrait** under **Mail administration > Mail service > Organization signature**. These templates use the name from your Festapp profile, the organization name, and the mailbox address. The Portrait template lets you add a personal photo in mailbox settings. Existing custom signatures take precedence. Choose **Organization signature** in the mailbox to use the current template.

In **Mail administration**, check the organization name.

- In **Mailboxes**, search by name, address, or alias. After creating a mailbox, click **Grant access**. Open an existing mailbox to see its primary address, aliases and transport status. Under **Add alias**, enter the part before @ and select a domain with verified incoming mail. Check the full address before adding it. Mail to either address arrives in the same mailbox. Mailbox managers already have access to send from the alias. Grant individual sending permission to other mailbox members under **Access**. Removing an alias removes its sending permissions. Durable inbound routing checks the canonical mailbox registry for new deliveries. During a registry outage it falls back to known routes from a complete snapshot. Refresh the snapshot after removing or reassigning addresses. [Inbound routing procedure](../../docs/plans/festapp-webmail-outage-recovery-RUNBOOK.md).
- Under **Access**, you can see who has an assigned mailbox. To find another person, open **Organization administrators**. Verify their email address and current team membership. Click **Edit**, choose the mailboxes, management permissions, and sending addresses, then save. Use **Preview notice** to check the recipient and contents before sending.
- Under **Mail service**, you can check service availability, digest intervals, limits, the edition start date, and domain status. Switches save immediately.

## Automatic spam classification

For unwanted mail, open **More message actions > Move to spam**. To report a phishing site linked in an incoming message, choose **Report phishing to Cloudflare** from the same menu. Mail opens the Cloudflare form in a new tab without including any message information. In the form, select **Phishing & Malware** and enter the suspicious URL without visiting it.

An administrator can enable classification and set a monthly budget in USD under **Edit organization > Mail**. The default budget is USD 1, and the feature is disabled on installation. The initial rollout covers only Absolventský Velehrad (organization 8). A warning appears when less than 20% of the budget remains. If the budget cannot cover another check, normal mail delivery continues until the limit increases or a new month begins in UTC.

Once a reservation is approved, the Worker sends the subject (up to 200 characters), a snippet (up to 2,000 characters), the sender's domain, up to eight link domains, and up to four pairs of link text and destination domain to [Cloudflare Clef Flash](https://developers.cloudflare.com/workers-ai/models/clef-flash/). It extracts link domains without opening the links. Visible URLs can also appear in the subject, snippet or link label. Attachments and the original message are excluded. After a successful check, the model's category determines the delivery. Mail without warning signs arrives without a label. Suspected spam arrives in Inbox with a **Suspected spam** label, visible in the message list and detail. Clear spam goes to Spam with a **Clear spam** label and can be restored. Mail catches the known fake Meta badge pattern even if the model misses it. An explicit folder rule takes priority. Errors and timeouts allow normal delivery without a spam label. Classification skips imports and silent mail restoration.

With automatic spam classification enabled, a clear spam verdict that files a
message in Spam or a manual move to Spam creates a 30-day rule. Matching
messages from the same DMARC-aligned From address go to Spam across the
organization. Matches use a fingerprint of the subject, bodies,
Reply-To and attachments, ignoring delivery details such as timestamps and
recipients. They skip both the budget reservation and the AI request. Moving
a message from Spam back to Inbox pauses automatic spam checks for that pattern
for 30 days. The existing sender allowlists and explicit folder rules take priority. Feedback starts with new
live deliveries after the database migration and Worker update.

The Worker's global `WEBMAIL_SPAM_ALLOWLIST_DOMAINS` list contains the exact domains `absolventskyvelehrad.cz` and `festapp.net`. If Cloudflare verifies DMARC for the same domain as the From header, the message skips the reservation and the Clef Flash call. Mailbox rules that move messages to Spam are skipped for these messages. Labels, other folders, and manual moves still work. [Cloudflare inbound authentication results](https://developers.cloudflare.com/email-service/api/route-emails/email-handler/#authentication-results).

The `WEBMAIL_SPAM_LINK_EVIDENCE_DOMAINS` setting selects the structured prompt input for exact recipient domains. The initial rollout covers `absolventskyvelehrad.cz`. The Worker reads the links locally, then sends their domains and signals such as a login path, redirection or a mismatch between label and destination. Query values, credentials, fragments and unrecognized path segments are excluded from URL evidence. Verify the prompt on an approved synthetic comparison set before adding another domain.

The estimate uses the list price of USD 0.038 per million input tokens before the free allowance and discounts. Each attempt temporarily reserves the cost of the full 24,576-token context (USD 0.000933888). Once the model reports usage, the estimate counts the reported input tokens even if the response is invalid. If the cost is unknown, the reservation continues to count against the monthly limit. Administrators can see numbers of checks, errors, and skips, token usage, average response time, and the time and category of the last error. Exhausting Cloudflare's free allowance or needing a paid plan is separate from reaching the organization's limit. The private attempt record stores the prompt and pricing versions, the attempt ID, and the provider request ID when available. It excludes message content and the raw model response. When the price or model changes, update the rate, reservation, and response validation together in SQL and in the Worker.

If the organization has enabled the paid participant allowlist, Mail skips spam filtering for an exact match to the contact address on a paid registration in that organization, including past events. Paid registrations with the status **Paid** or **Sent** qualify. The incoming message must pass DMARC for its domain. Mail caches a match for up to one minute.

If the organization has automatic spam cleanup enabled, Mail permanently deletes each message after 30 days in Spam. Messages already in Spam when cleanup is enabled get a full 30 days from that point. Moving a message to another folder stops the countdown. Trash has a separate retention period of 30 days by default.

## Delivery details

When you expand the delivery details of an incoming message, the Worker checks the same permission required to download the original. It reads **Delivered to** from the SMTP envelope stored in the original message's private metadata. For older messages, it requires a confirmed delivery in D1 that matches the mailbox, message, checksum, and envelope in R2. The To and Cc fields cannot establish whether the message was blind-copied or forwarded.

The Worker uses only the complete header within the first 64 KiB of the original. For messages verified as received through Cloudflare, it checks the first Received header and the first Authentication-Results header from mx.cloudflare.net. SPF applies to the MAIL FROM address. Domains appear only when authentication succeeds. For imported messages or messages without supporting records, authentication cannot be confirmed. [Cloudflare Authentication-Results](https://developers.cloudflare.com/workers/runtime-apis/handlers/email/#authentication-results).

## Build and verification

```sh
pnpm install --frozen-lockfile
pnpm run typecheck
pnpm run test
pnpm run build
pnpm run worker:check
```

The Cloudflare Worker serves the entire export through the `ASSETS` binding. The public JavaScript environment receives only the canonical API URL, its public anon/publishable key, and the map of sign-in organizations. Accessing an attachment requires a user session and explicit permission for the associated mailbox and message.

## Translations

Edit Mail's text in `messages/cs.json` and `messages/en.json`. Both catalogs use the same ICU1 keys and parameters. Paraglide compiles them into the ignored `src/paraglide` directory before startup, tests, type checking, and export. Run `pnpm run build:catalog` to compile the catalogs on their own. Czech is the default language. The browser remembers language changes made on the sign-in page or in the mailbox header.

## Operational configuration

| Value | Where it is used |
| --- | --- |
| `SUPABASE_URL`, `SUPABASE_ANON_KEY` | Cloudflare Worker, for the canonical public Auth/API endpoint and its public key |
| `LOGIN_ORGANIZATIONS` | Shared list of organizations and their verified `mailOrigin` and `appOrigin` addresses. For Velehrad, use `[{"id":8,"name":"Absolventský Velehrad","mailOrigin":"https://mail.absolventskyvelehrad.cz","appOrigin":"https://app.absolventskyvelehrad.cz"}]`. Deployment adds the selected organization's colors and preserves the other entries |
| `WEBMAIL_TRANSPORT_TOKEN` | Worker and the corresponding Supabase Edge endpoint. A dedicated token of at least 32 characters |
| `WEBMAIL_STORAGE_TOKEN` | Worker and `process-email-queue`. A dedicated token for outgoing attachments |
| `WEBMAIL_STORAGE_URL` | The exact HTTPS address of the Worker, used by `process-email-queue` |
| `WORKSPACE_IMPORT_TOKEN`, `WORKSPACE_IMPORT_ORGANIZATION` | Worker, used temporarily for a verified import into a single organization on the canonical backend |
| `WEBMAIL_WORKSPACE_ORGANIZATION` | Supabase Edge endpoint, using the same organization as the Worker |
| `MAIL`, `ASSETS` | Private R2 storage under the `mail/` namespace and static files from `dist` |

Before activation, use the approved backend procedure to apply the canonical database migrations, install the Edge endpoint, and set the variables for the shared email worker. Then connect the web app to the production subdomain and verify delivery on a test mail domain. Supabase environment changes require a reviewed migration of the complete installed Compose configuration with the queue paused and drained. Before enabling routing on the live domain, inventory the current MX records, mailboxes, aliases, and groups.

Verify the SES identity in the same region as the current queue. IAM must explicitly allow the identity, sender addresses, and security configuration set with delivery events. Check the actual SES status before enabling outbound mail for the domain through the service operation `webmail_verify_domain`. Enable inbound mail after verifying the Cloudflare route. To register passkeys for the subdomain, use the existing registry of verified authentication channels and verify the exact origin. Check the live DNS and IAM configuration before making changes. [Restricted SES IAM policy for Velehrad](../../automation/email-delivery/ses-webmail-velehrad-iam-policy.json).

## Enabling Mail for a tenant

In the selected tenant branch, set `WEBMAIL_ENABLED=true` and `WEBMAIL_ORIGIN` in `automation/project.conf`. The origin must match a custom domain in Wrangler. For a dedicated host, its `LOGIN_ORGANIZATIONS` entry owns that origin. The shared host `https://mail.festapp.net` selects the exact organization and application origin from `LOGIN_ORGANIZATIONS`, including entries without a dedicated mail origin. Mail settings appear in the organization administration area with access to the list of users and their mailboxes. After enabling Mail for the organization, run `bash automation/deploy_webmail.sh --build` or `--deploy` from the same branch. The command requires a current, verified organization session in the protected `FESTAPP_WEBMAIL_ADMIN_JWT` variable. The `--deploy` option reads the protected Worker JSON from the file referenced by `FESTAPP_WEBMAIL_SECRETS_FILE` and uses the administration colors generated from the same tenant configuration. The Expo build requires Mail to be enabled for the branch and organization, or a verified newsletter-only organization configuration.

Signed-in users with mailbox access can open **Mail** from the menu under their avatar or initial in the upper-right corner. Mail opens at `WEBMAIL_ORIGIN` in a new tab and uses the existing session from the original Festapp window. Administrators can also open Mail administration from the organization settings. Both windows verify the exact origin, session, and permissions. If you visit the mail subdomain directly, the sign-in dialog opens in Mail. Use your Festapp account email and password. If your account requires a code from an authenticator app, enter it in Mail. Once enabled for the mail domain, you can also sign in with Google or with a passkey registered in the app. Sign-in uses your existing account, and an administrator grants mailbox access.

Check a verified domain with `node automation/email-delivery/webmail-domain.mjs --check DOMAIN CLOUDFLARE_ZONE_ID`. For an active mail domain with only Cloudflare MX records, an administrator can use `--configure-routing` to set up shared routing to the Worker. The command preserves live Google MX records and any active catch-all route. You can then create more mailboxes on the verified domain from Mail administration without changing DNS. A dedicated test subdomain can use Cloudflare mail rules for individual addresses with the same DNS configuration.

The optional `WEBMAIL_BRAND_NAME` sets the Mail name shown on the organization's mail domain, including the tab title while the page loads. The browser tab uses the square web icon from the configured app origin. The unread count is drawn over that same icon. The shared mail host and unavailable tenant icons use the Mail envelope.

Enable durable inbound delivery by listing exact domains in `WEBMAIL_DURABLE_INBOUND_DOMAINS`. Each domain uses its own approved routing version in D1. [Inbound delivery deployment, operations, and recovery](../../docs/plans/festapp-webmail-outage-recovery-RUNBOOK.md).

### Mail in the mobile app

In the iOS or Android app, open your account menu and choose **Mail**. The option appears once your platform is enabled in the organization's Mail settings and you have access to at least one mailbox. The mailbox opens under the same Festapp account. Use the back arrow to return to the app.

If you enable app notifications on your phone, new message notifications show the subject and a short snippet when the message has a text version. Tap the notification to open the message, then use **Back to messages** to return to the mailbox list. To turn off notifications for an individual mailbox, switch off **New message notifications** in its settings.

When you open Mail while connected, the app starts keeping a local copy of the latest messages from mailboxes you can access. The phone keeps up to 1,000 recent messages per mailbox. Saved messages do not expire on a timer. The app syncs when you return to Mail and when the connection is restored.

You can open **Mail** from the same account menu without an internet connection, even after restarting the app, if Festapp can still use a previously verified account and Mail has saved data. The **Offline** banner shows the connection status. You can read saved messages, search by sender, recipient, subject, or content, and filter results to a specific mailbox or folder. Sending mail and making mailbox changes require a connection.

The **Keep embedded images for offline reading** option in the account menu and the offline Mail menu controls whether the app downloads images embedded in messages. Embedded images can use up to 128 MiB per account. Turning the option off removes local images while keeping saved message text available. Mail keeps data in private app storage for the account and removes it when you sign out.

## Inbox conversations

In **Inbox**, related messages appear in one row. The newest incoming message determines the conversation's date and position. Open the row to read messages from oldest to newest. The selection checkbox, star, and folder actions apply to the message shown in the row.

The reply arrow and **Replied** label appear when Festapp Mail confirms a manual reply to that message, including a reply sent by another member of the shared mailbox. When a new message arrives in the conversation, its own reply status appears in the row.

### Konverzace v doručené poště

V **Doručené poště** se související zprávy zobrazují v jednom řádku. Datum a pořadí konverzace určuje nejnovější příchozí zpráva. Po otevření řádku uvidíte zprávy od nejstarší po nejnovější. Zaškrtávací políčko, hvězdička a přesun do složky se vztahují ke zprávě zobrazené v řádku.

Šipka s textem **Odpovězeno** se objeví po potvrzení ruční odpovědi na danou zprávu. Platí také pro odpověď od jiného člena sdílené schránky. Jakmile v konverzaci dorazí nová zpráva, řádek zobrazí stav odpovědi na tuto novou zprávu.

## Importing from Google Workspace

Messages imported from Gmail Trash remain in Trash past the usual retention period. The retention clock starts if you move the message to Trash again in Festapp Mail. Emptying Trash also deletes messages imported from Gmail Trash.

Prepare a private manifest with the source Workspace domain and an unambiguous mapping of mailboxes. For each source, list the paths to its MBOX parts relative to the manifest. Use a full mailbox export as the source. Add verified group archives from another source domain individually through `relatedSources` and a specific mapping in `mailboxes`. You can also include the expected message count from an independent inventory. To import a subset of originals, list the files under `eml`. If an original lacks the `X-Gmail-Labels` header, you can specify verified Gmail labels for that message in `emlLabelsBySha256`, keyed by the file's SHA-256 hash. The import preserves the original EML bytes.

```json
{
  "workspaceDomain": "example.org",
  "mailboxes": [{
    "source": "office@example.org",
    "recipient": "office@example.org",
    "mbox": ["office/Takeout/Mail/All mail.mbox"],
    "expectedCount": 314
  }]
}
```

```sh
pnpm run import:workspace manifest.json --inventory
pnpm run import:workspace manifest.json --apply
pnpm run import:workspace manifest.json --check
```

The `--apply` and `--check` modes read `WEBMAIL_IMPORT_URL` and `WEBMAIL_IMPORT_TOKEN` from the protected environment. The summary shows the counts and whether they match the receipts. A nonzero exit code leaves the run open so you can fix the issue and retry. After the import, disable access to the import interface on both the Worker and the Edge endpoint. Keep the original Workspace export in protected storage for the applicable retention period.

## Importing Lark Mail history

Use the same archive importer with `larkMessagesBySha256` for each mapped
source. This private sidecar describes every original by the SHA-256 of the
unchanged EML bytes read from MBOX or EML. Record the verified folder, set
`spam: false` only for messages verified outside spam and quarantine, and mark
`sentCopy` only when the export proves the message came from Sent. Gmail
headers carried inside Lark originals cannot supply these values.

Optional source message and conversation IDs preserve known identity. When a
source date is missing or invalid, provide a verified date in the sidecar.
Use `Lark/` labels for source folders or labels that do not map to a standard
folder. Record read and starred flags when export evidence supports them.
Undocumented flags default to read and unstarred and remain an explicit
coverage limitation. Check the batch with `--inventory` before applying and
keep the manifest and original checksums in protected storage.

After an interrupted Lark import, check receipts with `--check` and resume
with the same importer revision, manifest and originals. The original and
attachment keys are stable across retries. The Worker verifies the stored
bytes before accepting the receipt.

The existing production Edge archive scope can be moved temporarily from
organization 8 to 1 with the reviewed `configure-webmail.py --archive-scope 1`
migration. Provide a private mode-0600 file containing `{"from":8,"to":1}`
through `--credentials`. Run its preflight first. Apply only after the email
queue is paused and drained, then verify the matching Worker scope and resume
email using the backend release workflow. Restore Edge with
`--archive-scope 8` and a private file containing `{"from":1,"to":8}`. The
Edge migration preserves the configured transport and storage credentials.

## Reply threading

For newly received and imported messages, the internal record stores up to the last 100 IDs from `References`. If that header is missing, the parser accepts exactly one standalone ID in `In-Reply-To` as a fallback. When sending a reply, the queue validates ID syntax, preserves the order of ancestor IDs, and adds the parent's known `Message-ID` to the end of `References` and to `In-Reply-To`. Bcc recipients remain only in the SMTP envelope.

Migration `20261214123900` does not reprocess stored EML files. Previously received and imported messages therefore provide only their own stored ID. Copies of messages sent through SES may have different IDs. Without a verified full `Message-ID` for the specific copy, the queue leaves the provider ID as supplied. The recipient's mail client may place the reply in a separate thread in these cases.

## Mailbox exports

Mailbox managers can open **Mailbox settings → Export messages**. The user guides cover the
[English workflow](public/mail-export-en.html) and the [Czech workflow](public/mail-export-cs.html).
The authenticator-code option uses the direct Mail browser session. A session
opened through the Festapp bridge uses a passkey when its browser supports it.
Organization administrators assign mailbox managers under **Mail administration
→ Access**. Removing mailbox management invalidates outstanding exports. Restoring
the role allows new exports.

The ZIP uses mboxrd. Each record starts with an envelope separator. Extraction
removes one leading `>` from lines matching `^>+From ` and retains exactly
`sourceBytes` octets from the manifest to remove archive-only newlines. The
manifest's `position` is one-based within its MBOX. Received and imported messages
carry the original MIME. Sent reconstructions have MIME generated from the saved
message, so they omit unavailable transport headers. If permanent deletion races
with a build, the worker can retry with the affected messages omitted. If a
ready archive contains a message that is later deleted, the archive is invalidated.

Install the additive export migration before updating `webmail-transport`. A
future Worker rollout requires the private `festapp-webmail-exports` R2 bucket
and the `festapp-webmail-export` queue. Keep public access off and install a
lifecycle rule to abort unfinished multipart uploads and expire orphan
`mail-exports/v1/` objects after two days. The Worker sweeps the PostgreSQL
expiry and cleanup ledger every minute. That ledger removes completed files
on expiry and handles known interrupted uploads. The lifecycle handles an
interruption before a multipart identifier can be recorded. Roll out the UI
last and retain the Worker cleanup route during client rollback.
