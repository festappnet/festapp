# Rich mobile mail notifications

Scope is the shared Festapp implementation and the first rollout for Absolventský Velehrad, organization 8, on iOS and Android.

## Product behavior

- A compact banner shows the subject and a short excerpt. The native expanded view offers a longer excerpt when the mailbox member chooses it, plus Open and Reply as appropriate. System notification settings control banner duration, lock-screen previews and clearing. Group related mail in the notification center without replacing distinct messages.
- Open shows the exact authorized message. Reply initially opens the existing editor below that message, with sender identity, recipients and thread populated from authenticated webmail data. Reading the message requires read access. Editing and sending require the corresponding current send permission.
- Inline text entry in the notification is the second reply surface. The shared send path remains the webmail queue. The editor remains available for reviewing recipients, changing the sender, or continuing an unsent reply.

## Implementation order

1. **Shared reply navigation.** Extend the current OneSignal click handler and `WebmailPushDestination` with the allowlisted `webmail_reply` action. Carry only the intent and existing mailbox/message IDs through `MobileWebmailPage`. In the authenticated mobile Webmail desk, use the existing exact-message fetch and the current `replyTo` flow. Evaluate the latest mailbox permission after loading the message, keep read-only navigation, reuse an open draft and let the existing editor own persistence. Cover iOS and Android launch URLs, regular message opening, denied access, and read-only grant. Older web clients can display the message with the extra query field, and existing notifications still open normally.
2. **Rich OneSignal payload and rollout gate.** The member setting defaults to 120 characters and allows an explicit switch to 360 characters, with the lock-screen implication shown in the settings UI. Delivery repeats the read and send authorization checks in `database/functions/webmail/push.sql`. The Edge Function uses the existing per-message provider idempotency key and groups by mailbox. A mixed-version recipient gets one copy per device with the ordinary open action until all eligible devices can handle reply. This avoids separate provider requests with different retry states. Deploy backward-compatible Webmail and backend code, then set the scoped `reply_min_app_version` and Czech `reply_label` for organization 8 after the first canonical iOS and Android releases with reply support are verified. Clearing the minimum version removes the reply button while ordinary message opening continues.
3. **Native inline text entry.** Register an iOS notification category and authenticated `UNTextInputNotificationAction`. Add Android `RemoteInput` in the OneSignal display extension. Both adapters forward only the user-entered body and a typed action to the same reply domain path. Re-fetch the original message and derive Reply-To, thread, and allowed From server-side. Require the active matching account and mailbox send grant, and ensure the notification intent cannot authorize a send. For offline, expired session, ambiguous recipients, or more than one possible sender, preserve entered text for the authenticated editor and surface the outcome. Generate a stable per-submission operation key and enqueue through the existing webmail outbox with duplicate protection. Report sent only after the backend confirms acceptance and distinguish queued from failed.
4. **Device and release verification.** Test compact and expanded rendering, tap and reply, lock/unlock, expired or changed account, read-only and revoked access, offline retry, safe fallback and duplicate callbacks. Cover both OSes with real OneSignal deliveries to a test mailbox before activating inline send. Use the normal exact-main and tenant release gates for the existing listings. Activate per platform for organization 8, with a configuration rollback to the existing basic push path.

## References

- [OneSignal action buttons](https://documentation.onesignal.com/docs/en/action-buttons)
- [iOS notification presentation](https://developer.apple.com/documentation/usernotificationsui/customizing-the-appearance-of-notifications)
- [iOS text-input actions](https://developer.apple.com/documentation/usernotifications/untextinputnotificationaction)
- [Android expanded notifications](https://developer.android.com/develop/ui/compose/notifications/expanded)
- [Android direct reply](https://developer.android.com/develop/ui/compose/notifications/create-notification#reply-action)
