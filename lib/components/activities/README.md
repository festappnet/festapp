# Activities Component (Volunteer Management)

The editor schedules volunteer tasks. Initial load uses
`get_activity_editor_session_v1`, one snapshot containing master lists, the live
aggregate version, latest publish parent and the signed-in actor's draft.

- `save_activity_draft_client_sync_v1` saves history only. An empty draft is valid.
- `publish_activities_client_sync_v1` checks the captured live version and parent,
  then atomically replaces the graph, stores publish history, clears the matching
  actor draft, advances versions and completes the existing mutation receipt.
- `discard_activity_draft_client_sync_v1` checks the captured draft ID. A newer
  draft cannot be deleted by an older dialog.

`VolunteerEditorSession` owns editor loading, history, autosave, conflict
resolution and publication for one account and occasion. Its working plan,
selection of a saved draft and confirmed server version live in the session.
`EditDataBundle` is used at the read and write adapters. A plan generation changes
when content is replaced, while an edit revision changes on each accepted edit.
Plan operations use activity or assignment IDs and record independent snapshots.
An autosave receipt acknowledges the revision sent with that command. Undo and
redo replace only the plan and retain version, publication and draft IDs.

Publication freezes editing before preparation and waits for any draft write in
flight. The same snapshot produces both RPC representations. The selected draft
ID travels with the command. An equivalent saved draft from another tab does
not become the selected ID. The server slot remains shared by tabs on the same
account and occasion.

Use the stored command and original payload when explicitly resuming an
ambiguous write. Refresh after a confirmed write if reloading the editor fails.
If the server reports an expired command, read the current state and ask the
organizer how to continue before releasing the stored intent.

The timeline uses one zoom and pan position and one geometry for shift
previews, committed intervals, the ruler and grid. The plan projection owns
search results, rows and totals. Drag previews and viewport positions are
held by the Flutter view.

New history carries `schemaVersion: 1` and `timeBasis: UTC`. It serializes each
shift once in the flat assignment list and carries place and event links by ID.
The offline JSON format and the original bytes of stored pending commands retain
their existing shapes. Legacy unmarked wall times use the occasion timezone. Assignment UUID ownership is checked
again in the upsert to protect concurrent writes from different occasions.

`canonical_activity_graph.sql`, `canonical_activity_history.sql` and
`canonical_activity_lifecycle.sql` are the domain owners. Released
`update_activities(bigint,jsonb)`, `save_activity_history` and
`delete_autosave_history` remain named G3 compatibility boundaries. Their
presence does not permit mixed-client production writes. Read overload
`update_activities(bigint)` is retained separately. Local contracted tests and
prepared SQL are not evidence of production ACL closure. See the canonical
mutation plan and runbook for pending G2-G4.

## Personal signup links

An organizer can issue one active link per approved volunteer in an occasion.
The fragment is captured before other page scripts and the signup page uses the
guest client. A link identifies only its membership and is never a Festapp
session. The server stores its digest and checks the membership again inside
the booking transaction. Removing approval or the volunteer flag revokes the
link. Replacing and revoking a link check the previously displayed link ID,
and existing reservations remain attached to the same membership.

The account and personal-link entry points share the signup projection,
booking write, occasion lock, receipts and private-schedule invalidation.
The link uses its own anonymous receipt scope. In personal-link mode the
generic URL shows offers only to a signed-in approved volunteer. The organizer
preview uses the existing editor permission.
