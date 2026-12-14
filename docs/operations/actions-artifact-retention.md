# Shared GitHub Actions storage

The festappnet allowance is shared by repositories. Actions cache is a separate
allowance; clearing dependency caches does not fix artifact storage usage.
The October 2026 incident was caused by historical Android candidates retained
for 30 days plus three large Plesy release archives. Plesy now retains its exact
verified live archive and notification receipts; Cloudflare versions own rollback.

`Actions artifact retention` in this repository runs daily and after Android
candidate/revalidation/production workflows. It deletes only recognized artifacts
with verified completed main-branch producer runs:

- Candidates immediately after their exact producer run and full artifact name match
  a successful main-branch production job. The job must have verified the candidate
  receipt/AAB and successfully read the completed version back from Google Play.
  Provenance is reconstructed from the trusted download-action inputs and readback
  environment in the job log; unrelated output or truncated job names are not proof.
  Missing, failed, skipped or ambiguous evidence preserves the candidate.
- Unpublished candidates after the existing seven-day promotion window, including historical
  uploads whose original expiry was 30 days. Rebuild after expiry.
- Superseded Absolventský Velehrad candidates only via manual dispatch with
  their exact artifact IDs and SHA-256 digests of the verified archived ZIPs.
  The workflow requires matching completed producers and proves that the
  current AV branch is ahead of each candidate. It rechecks the branch and
  active Android operations before deleting anything.
- Raw AABs after their three-day recovery window, or immediately after a successful
  producer run stored the matching verified candidate. Failed verification keeps
  its raw recovery artifact for three days.

Unpublished current candidates and unrelated evidence stay untouched. The original
`festapp` Android application is excluded before producer/publication lookup and cleanup. Active/queued/waiting
Android operations block cleanup, with a second check before deletion. The job
fails if the managed Android candidates and raw builds still exceed 200 MiB after
cleanup. Multiple pending large candidates need an explicit promotion or expiry
decision. The job also reports total retained bytes and warns when the repository
exceeds 200 MiB, including CI evidence in that total.
No tenant branches, builds, Play releases or billing settings are changed.

Inspect: `node automation/release/artifact_retention.mjs`.
Apply through the serialized workflow:
`gh workflow run artifact-retention.yml -R festappnet/festapp -f apply=true`.
Manual dispatch defaults to dry run. Deletion is irreversible and restricted to
this workflow. All artifact inventories are fully paginated. Monthly accrued
GB-hours remain even after deletion; the billing display can lag by 6-12 hours.
To retire superseded AV candidates, archive the encrypted ZIPs privately and
verify each download against the GitHub artifact digest. Pass the JSON object
mapping artifact IDs to those digests through the `retire_av_candidates` input.
