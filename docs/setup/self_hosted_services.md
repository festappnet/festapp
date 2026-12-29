# Festapp on your own infrastructure

Start with the [Docker installation and pilot guide](self_hosted_preview.md).
Use this page to choose and configure services beyond the core installation.

Choose the services you need before creating cloud resources. The independent
Docker profile installs PostgreSQL, Supabase Auth, PostgREST and the public
JavaScript web client. A separate [Docker image](self_hosted_preview.md#include-flutter-organizer-administration)
adds Flutter organizer administration. The [ticket Edge image](self_hosted_preview.md#include-ticket-pdf-functions)
adds download and preview. Other Edge Functions, scheduled jobs and provider
integrations use the hosted production tooling described below.
The table identifies which steps work with the independent profile and which
currently require the existing hosted deployment tooling.

## 1. Start the Docker instance

Provide a fresh checkout, local Docker Engine with Compose and BuildKit,
Python 3, `psql`, Supabase CLI 2.111.0 and registry access. Building the web
image also needs network access to the locked pnpm packages. For the first
organizer, provide the organization name, a working email address and a
mode-0600 file containing the initial password. Use a private state directory
and a persistent Docker data volume. Test the instance over loopback before
adding a domain. Use [the installation command](self_hosted_preview.md#independent-web-instance).

The standalone profile configures Auth, REST and web routes. It starts without
external jobs or credentials. For a test on your own hostname, prepare the
TLS reverse proxy and keep database and administrative ports private. For public
organizer or ticket sales, complete the corresponding hosted runtime, legal
pages and service checks below.

## 2. Configure DNS, TLS and application runtime

| Service | Inputs and installation | Verify |
|---|---|---|
| Domain and HTTPS | Register or control a domain. Point its A/AAAA records at the TLS reverse proxy. Restrict inbound traffic to the proxy and named administrator access. Use Caddy/ACME or another managed TLS proxy. If you use Cloudflare DNS and proxying, use Full (strict) and validate the origin certificate. | Correct HTTPS hostname and redirect, working frontend deep links, auth callback on the intended domain, private database port. |
| Full Edge Functions and provider runtime | The existing runtime guide installs the Supabase stack and a verified Functions bundle. Set public site/API origins, exact redirect origins, auth hook config and internal-only service credentials. Configure the function router and allowed origins. Follow the [server guide](server_deployment.md) and [Functions bundle procedure](../backend/edge_functions.md#deployment). | Organizer login, create an event, save and publish a form, place a free order and generate a ticket. Test browser routes as well as API calls. |
| Public site via Cloudflare Pages | Optional hosting for the combined web release. Provide account ID, Pages project, bound domain, Pages Edit and the appropriate zone DNS permissions for initial provisioning. Set public API URL, anon key and organization ID. Use the [Pages deploy workflow](../../automation/cloudflare/README.md) and [Cloudflare setup](cloudflare.md). | Domain is attached to the right Pages project. Verify the event/form deep link, expected backend activation and exact software version. |
| Protected Studio | Optional operator dashboard. Create a separate Cloudflare Tunnel and Access application, allow named operators with MFA and route only the Studio hostname to the loopback dashboard. Follow the [Studio setup](../operations/supabase-self-hosted/admin-dashboard-security.md). | Unauthorized request is denied. Authorized operator reaches Studio. Origin and database ports are private. |

## 3. Add object storage and Cloudflare services

| Service | Inputs and installation | Verify |
|---|---|---|
| Image and font storage | Create separate public and private R2 buckets. Enable Cloudflare Images for the Worker's image binding. Configure Worker project registry, scoped R2 credentials, allowed site origins, private signing, cache purge and domain routes. Use the [Image Worker guide](../backend/image_worker.md). | Upload and retrieve through the Worker. Check resizing, browser CORS, private object access for allowed and denied accounts, and cache purge. |
| Client Sync | Create a public artifact bucket and asset origin. Deploy the delivery Worker and scoped publisher. Configure the service-role key and separate wake token, exact occasion scope and recovery schedule. Follow [Client Sync](../runbooks/client-sync-v1.md). | Change event data, observe the published generation and check cold load followed by offline use. |
| Backups | Use a separate private bucket or other off-host storage, scoped S3 credentials, an `age` recipient and a separately retained recovery identity. Back up PostgreSQL, runtime configuration, keys and object data required by enabled features. Follow [backup and retention](../../automation/hetzner-supabase/backup/README.md). | Restore to a new host and read real data with the restored credentials. Check an object restore separately from database restore. |
| Measurement and related origins | Configure the form-measurement Worker and its exact allowed storefront origins only for opted-in tenants. For passkeys shared across approved origins, configure the separate related-origins Worker and verify the relying-party policy. | Verify consent and denial cases from the browser. Confirm each approved origin and reject a foreign origin. |
| Monitoring and schedules | Configure the API monitor, private evidence binding, heartbeat sink and the required schedules for enabled features. Follow [Cloudflare monitoring setup](cloudflare.md#workers-and-schedules). | See fresh canary results, evidence and heartbeat. Test alert delivery and schedule execution. |

Pages, Workers, Images, R2 S3 access, DNS and Access are separate resources
and permission scopes. Use the [Cloudflare permissions table](cloudflare.md#access-and-credentials)
for provisioning. Review every account ID, route, bucket and tenant mapping
before using tracked configuration against a new account.

## 4. Add AWS email

1. Choose the SES account and region. Verify the sender domain and DKIM in DNS.
   Confirm sandbox restrictions, sending quota and the volume allocated to
   Festapp before enabling real delivery. Verify the sender identity in the
   selected region and use a verified recipient or the mailbox simulator for
   sandbox testing. [SES identities](https://docs.aws.amazon.com/ses/latest/dg/creating-identities.html)
   and [SES sandbox and production access](https://docs.aws.amazon.com/ses/latest/dg/request-production-access.html).
2. Create the required transactional and security configuration sets. Configure
   SNS feedback and the exact HTTPS endpoint for bounce and complaint events.
   Confirm the subscription, signature version and topic binding. Configure the
   queue's SES runtime identity separately from any provisioning permissions.
3. Supply the queue payload key, Auth hook secret, public callback origin,
   provider account/region and exact resource identifiers through protected
   runtime inputs. The repository's [CloudFormation template](../../automation/email-delivery/feedback-infrastructure.json)
   creates the SNS feedback path, dead-letter queue, event destinations and
   monitoring. Before creating that stack, supply the public HTTPS Functions
   feedback endpoint, transactional, security and engagement configuration-set
   names, an existing alarm topic ARN and the accountable owner email. Record
   the feedback topic output for `EMAIL_SNS_TOPIC_ARN`. Use the separate
   [runtime IAM policy](../../automation/email-delivery/ses-sender-iam-policy.json)
   and [organizer provisioning policy](../../automation/email-delivery/ses-organizer-provisioner-iam-policy.json)
   as scoped policy inputs for the target account. Use the [private-input schema](../../automation/private-inputs.schema.json)
   and the [production email overlay](../../automation/hetzner-supabase/runtime/docker-compose.email.yml).
   Keep provider credentials on the queue worker. Preserve the signed GoTrue
   hook and the single queue for application email.
4. Trigger a test sign-in message and an order message. Check the queue
   transitions, mailbox delivery and feedback handling. Validate the recovery
   schedule before unpausing production capacity.

[SES setup and delivery boundary](aws_ses.md) covers the queue and feedback.
If you want to use another provider or an SMTP relay, follow the
[outbound transport requirements](email_transport.md).
Incoming bank email is configured through [BankSync](bank_import.md); it does
not share the outgoing mail setup.

## 5. Enable only the integrations offered to this instance

| Feature | Setup and readiness |
|---|---|
| Bank sync and bank email | Provision a BankSync instance, account links, control credential, webhook authentication and explicit per-account rollout. Verify statement intake or authenticated email, pairing and duplicate handling. [BankSync runbook](bank_import.md) |
| Card payments | Provision a distinct provider account in sandbox first. Configure callback URL, signed webhook, API secret, tenant/unit/form policy and reconciliation schedule. Verify checkout, return, webhook, expiry and refund. [Payment provider contract](../architecture/payment-providers.md) |
| Google sign-in | Configure an OAuth client with exact callback, broker encryption and mailbox HMAC keys. Verify sign-in and denied or expired callbacks. [Google sign-in](../operations/auth/google-sign-in.md) |
| Push notifications | Configure OneSignal per selected tenant, including web origin and the correct app identity. Verify delivery to a test subscriber and organization scope before launch. [Tenant setup](howto.md) |
| Apple/Google Wallet | Provision the issuer and signing inputs, configure the ticket wallet functions and callbacks, and verify issuance and updates on test devices. [Edge Functions](../backend/edge_functions.md), [private inputs](../../automation/private-inputs.schema.json) |
| Measurement and accounting integrations | Provision explicit organizer consent and relevant credentials separately. Verify authorization, data minimization and retry behavior on the intended account. [Tenant external inputs](../../automation/tenant-external-services.schema.json) |

Keep a per-installation record of enabled services, exact domains, accounts,
resource IDs, version pins, responsible operators and test results. Store
secret values separately. Check the public site, background work and restore
independently before declaring the assembled system ready.
