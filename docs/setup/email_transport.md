# Choosing an outbound email transport

Festapp currently supports Amazon SES for outbound application email. Moving to
another SES account or region uses the [SES setup](aws_ses.md) and its production
checks. A different API provider or SMTP relay requires a transport adapter
before it can be selected. The standalone Docker profile can run with email
delivery disabled, as in the deployment rehearsal.

## What a new adapter must do

Keep the existing `public.email_messages` queue as the owner of all outbound
email. The [queue worker](../../supabase/functions/process-email-queue/index.ts)
is the only sender. Registration, sign-in, password reset and ticket issuers
continue to enqueue through their current paths. In particular, keep the signed
GoTrue hook on that path when changing the transport.

| Requirement | Acceptance criterion |
|---|---|
| Message content | Submit the same immutable `PreparedEmail` after the queue grants a send permit. Preserve text and HTML, verified From and Reply-To, PDF attachment names and inline QR Content-IDs. Apply the current tracking policy, including disabled tracking for security messages. |
| Identity and limits | Verify the configured provider account and allowed sender identities. Supply verified provider quotas or an explicitly configured conservative budget for the relay. The same SQL gate enforces rate, daily budget, pause and suppression. Fail closed when required configuration or quota evidence is unavailable. |
| Result mapping | Store the provider message ID when it accepts the submission. Distinguish an explicit retryable rejection from permanent rejection and ambiguous submission. After an ambiguous timeout or an acceptance followed by a database failure, keep the send fenced and reconcile it before any retry. |
| Delivery feedback | Verify incoming provider notifications and correlate them to the stored message and attempt. Deduplicate feedback and apply delivery, hard bounces and complaints to the existing journal and suppression rules. Retain the old provider's feedback path until its pending messages and uncertain attempts are resolved. |
| Credentials and observability | Keep transport credentials with the worker, use separate feedback verification material and redact them from logs. Record acceptance, delivery and unknown outcomes separately in the existing operational reporting. |

An API provider with signed delivery events and stable message IDs is a good
fit for the production contract. Resend is one candidate to evaluate against the
table. Its webhook support alone does not establish feature parity.
[Resend webhook documentation](https://resend.com/docs/webhooks/introduction).

For SMTP, use authenticated TLS and a transport library that returns both the
submission result and a stable correlation identifier. Success after the final
`DATA` response means the relay has accepted responsibility for the message.
Prove a trustworthy feedback and reconciliation path for bounces and delivery
before using a relay for production. A local capture relay can check MIME
rendering using synthetic recipients.
[SMTP completion semantics, RFC 5321 §4.2.5](https://www.rfc-editor.org/rfc/rfc5321.html#section-4.2.5).

## Implementation and rollout

1. Extract the provider-specific serialization check, failure mapping and quota
   preflight from [the sender](../../supabase/functions/_shared/emailSender.ts)
   behind the same worker boundary. The injected send function alone is
   insufficient today because the sender still invokes SES-specific validation,
   configuration-set and quota behavior.
2. Add the new adapter and authenticated feedback endpoint. Keep a distinct
   provider identity in message correlation so an ID or replay from one
   provider cannot reconcile a different provider's attempt. Bind the chosen
   transport to an attempt before dispatch. Preserve the existing queue leases,
   send fence and order post-actions.
3. Build tests for all delivery modes, retryable and permanent rejection,
   ambiguity, provider acceptance followed by database failure, duplicate
   feedback, suppression, pause and limits. Use synthetic mailboxes for sandbox
   checks. Prove Auth mail and ticket mail separately, including QR and PDF.
4. Pause and drain the existing worker. Resolve ambiguous attempts, verify the
   new account, tracking, sender authentication and feedback path, and switch
   the worker configuration. Begin with controlled recipients and establish
   acceptance, delivery and feedback before resuming the normal queue. Follow
   the [operator runbook](../../automation/email-delivery/RUNBOOK.md).

To rehearse the current transport without sending email, use the
[disposable ticket-mode rehearsal](../../automation/email-delivery/RUNBOOK.md#disposable-ticket-mode-rehearsal).
It runs the canonical queue, encrypted preparation and SES serialization
against an in-process stub. It verifies PDF, inline QR and combined delivery
and checks that cancellation prevents a prepared message from being sent.
