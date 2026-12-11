# Payment deadline and reminder settings

## Outcome

Organizers can see the effective settings of each form next to the occasion defaults, open that form's settings, and return to the occasion defaults. Both editors explain when the configured reminder for a new bank-transfer order becomes due immediately.

On Farní ples, the default deadline is three days. Its form overrides that deadline to one day and inherits the one-day reminder lead. Production delivery events confirmed a reminder was delivered beside the original confirmation for every order with a deadline.

## Implementation

1. Keep the existing occasion and form editors and their saves. Resolve presentation from their current draft and the same defaults and independent overrides used by the existing SQL payment policy and reminder queue. Handle zero seconds, no deadline, cash and online-only forms, disabled reminders, fractional lead values and invalid draft fields. Keep the warning advisory.
2. In the occasion Form feature, show one concise row per accessible form with its effective values and their sources. Load through existing authorized readers when opening the dialog and refresh on return. The catalog omits the deadline duration, so obtain it through the checked editor reader for forms where the value is needed. Avoid a migration and scope each response to the selected occasion.
3. Link the row to the form Settings tab using the existing retained route. Link back to the occasion Form feature. Keep each draft local to its owning editor. After an occasion save, refresh inherited values in an already-open form without replacing its local edits. Leave permissions, saved RPC payloads, and delivery scheduling with their current owners.
4. Cover saved and draft combinations, disabled reminders, zero and no deadline, and retained navigation with the existing form and occasion test suites. Run affected local CI mirror lanes before publication. Publish shared code through the protected main workflow and require the canonical exact-main-SHA release gate.
5. Roll forward only prod/festapptickets using the current tenant overlay and version. Keep its old production tip as an ancestor, verify generated drift, and run the canonical local direct deployment. Completion requires the live version and build probes to pass. Use the existing release procedure for rollback.
