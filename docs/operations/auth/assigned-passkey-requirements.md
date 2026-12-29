# Required passkeys for selected accounts

Use the application's canonical Auth identity and profile UUID. For each organization, verify the live app origin, passkey provider and RP configuration independently before selecting any accounts. On enrollment-capable web clients, verify browser registration and a subsequent sign-in. On sign-in-only clients, verify sign-in with a key enrolled on the organization's main web origin. Include any existing credentials in that check before assigning the requirement. The assignment operation checks the channel registry and pilot membership. Provider routing and an existing authenticator's compatibility require a ceremony.

Call the operation with the authenticated organization administrator's fresh account-security proof. Use a bound UUID array and the target organization's ID. Pass a ticket or other note when relevant. The same operation provides preview, assignment and removal.

```sql
SELECT * FROM public.manage_account_passkey_assignment_v1(
  p_organization => $1,
  p_users => $2::uuid[],
  p_assign => $3,
  p_reason => $4,
  p_preview => $5
);
```

1. Preview with `p_assign = true` and `p_preview = true`. Review the outcome for each UUID. An unavailable enrollment channel requires resolving the existing channel or pilot configuration before assignment.
2. Apply the reviewed UUIDs with `p_preview = false`. Read back with the preview call and verify `already_assigned` and the activation time. Repeating the assignment preserves that time. The private audit records the actor, reason, account, organization and timestamp of each change.
3. To remove an assignment, preview and apply with `p_assign = false`. Verify `not_assigned` on readback. The account's keys and personal passkey setting retain their own lifecycle.

An Auth session created before activation keeps its existing access rules. To invalidate access to a compromised device, use the existing session revocation or account recovery workflow. A new session without a key requires a fresh password and any enrolled MFA before the user can create a key. On supported clients, creating a key is followed by a separate passkey sign-in. Escalate accounts that have lost all keys through the verified recovery workflow.

## MCP and REST API consent

The tenant consent page uses the same account assurance and operation authorization for both transports. Approving a new connection for a passkey-required account creates a separate Auth session. The Edge exchange binds the passkey challenge to the original live browser session, tenant and one-time consent lease. The application receives the public challenge and submits the broker's one-time code. The resulting access and refresh credentials go from the Edge exchange to the issuer. Verified TOTP is still required when the account had an enrolled second factor for delegation. Privileged REST operations retain their existing strong-authentication and OAuth proof requirements.

The Functions runtime obtains the Auth ingress origin for this exchange from its protected `FESTAPP_MCP_PASSKEY_AUTH_ORIGIN` setting. The self-hosted overlay sets it from `SUPABASE_PUBLIC_URL`. Check that it resolves to the same canonical backend as the tenant activation and that the registered web or Flutter web channel accepts passkeys before enabling assignments. The setting is used only while completing an explicitly approved connection.

## Unit user management and recovery

Set the organization setting `UNIT_PASSKEYS_ENABLED` to JSON boolean `true` only after verifying the main website's passkey enrollment channel and the organization's recovery operators. The setting is off when absent. In **Unit → Users**, the filled key icon shows an account requirement. The tooltip shows the current unit setting and summarizes any requirement from the account, organization or another unit in the same organization. The effective account requirement starts at the earliest active assignment. Removing one membership does not clear other assignments. Disabling the feature hides the controls, suspends the new recovery procedure and keeps existing requirements in force. Complete any active recovery before disabling the feature.

Grant recovery authority only through an authorized organization administrator in the unit users table. Local reviewers must share a readable unit with the account holder. The designated Festapp operator uses the separately provisioned organization-specific operator grant only when no other eligible local reviewer is available. Verify the last-administrator case with a test account. The requester confirms the email address, one reviewer approves the request and the account holder registers a new key from the emailed link. Normal access resumes after a separate sign-in with the new key.

Apply the database migration and update the Auth ingress together before promoting the clients. The ingress binds each newly verified sign-in to its actual credential. During replacement, only the previous keys are eligible until the database activates the verified replacement and deletes the previous credentials in the same transaction. Keep the updated ingress in service while replacement or recovery is active.

## Organization-wide management

Set `ORGANIZATION_PASSKEYS_ENABLED` to JSON boolean `true` for the selected organization after verifying its canonical enrollment and recovery channels and designated fallback recovery operator. This setting enables **Organization settings → Required passkeys** for organization administrators who also manage a non-demo unit in that organization. These administrators also see the unit passkey column in the non-demo units they manage. They can set a unit requirement there; opening the column does not assign a passkey. Unit recovery permissions still require the separate unit setting.

Organization-wide recovery grants are separate from unit reviewer grants. Grant them explicitly to eligible organization administrators who also manage a unit. The designated Festapp operator remains available only when no eligible local reviewer can act. Before activating the setting, check that the canonical public ingress recognizes the recovery registration route and validate the last-administrator scenario in an isolated tenant.

## Administrator policies

In **Unit → Users**, an eligible organization administrator can require passkeys for all current and future managers of the unit they manage. In **Organization settings → Required passkeys**, they can require passkeys for managers across the organization and organization administrators. The canonical account assurance check applies both settings across the tenant, even when signing in through another unit. The controls start off. Removing a manager role or turning off a policy removes its inherited requirement. Personal requirements and other policies continue to apply.

Activation requires a canonical browser enrollment channel available beyond a pilot. The preview checks the current administrators’ ability to enroll. Saving repeats those checks and records the actor, scope, decision and time. Sessions already open when a policy is enabled retain their existing assurance.
