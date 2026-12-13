# Form editor save and reload latency

A successful save returns the committed editor snapshot. The client then loads the full editor again to read payment policy and measurement status. After accepting the receipt, the route requests the entire occasion's form catalogue to refresh its breadcrumb. Only the editor reread delays the save confirmation. The catalogue request runs afterward.

## Baseline

Sequential RPCs on an isolated local database, 15 samples per operation after one warm-up. The large fixture contains 12 forms in one occasion, 80 additional fields on the edited form, and 250 products. The save edits the introduction. Timings are server execution only and omit network, browser parsing and layout.

| Fixture | Save p50 / p95 | Editor read p50 / p95 | Catalogue read p50 / p95 |
| --- | --- | --- | --- |
| Small | 20.35 / 24.89 ms | 5.63 / 6.46 ms | 3.74 / 4.30 ms |
| Large | 132.56 / 147.64 ms | 36.07 / 47.03 ms | 28.70 / 39.20 ms |

The redundant large-fixture reads returned up to 116,224 and 11,177 bytes of JSON. A Dart HTTP fixture with 180 ms of added read latency measured 238 ms to acknowledge one save and recorded one editor reread after initial load. Its request-count assertion failed on the original code.

## Plan

1. Apply the server's committed editor snapshot immediately. Consume the measurement status in that receipt and retain the last loaded organization/unit payment policy. A conflict still reads the latest form before deciding whether it can retry, and the server still validates payment settings during the write.
2. Update the active form title in the breadcrumb from the same receipt. Keep the existing catalogue entry and other forms; the catalogue still loads when the route changes or the administrator returns to the list.
3. Verify the one-request save, receipt state and conflict behavior against the HTTP fixture. Verify that a save updates the route title without a catalogue request or replacing its content. Run the exact release gates and verify the live web version.

## Verification

With the same 180 ms injected latency, the fixed HTTP fixture acknowledged the save in 38 ms and recorded zero editor rereads. This is a local simulation of network latency. The large-fixture database work and payload figures above describe the removed reads. The save RPC still performs the same write. The navigation fixture verifies that the content element and URL are retained and the catalogue is only read at entry.

## Payment settings follow-up

With the payment method section open, changing the form title previously triggered a second request for the payment recipient after the form save. The settings editor now retains its loaded or pending recipient lookup when the unit, occasion, provider, connection and cash mode still match. A new context loads its recipient separately. The existing payment settings test reproduces the duplicate lookup before the change and verifies a single lookup across opening the section and saving the title afterward.

## Room capacity check inside the save

Profiling the same large fixture identified repeated room eligibility checks while validating the form. The save now gathers distinct inventory pools from visible products and fields and checks each pool at most once. Room forms still require exactly one visible ticket field for sex when an applicable pool is present.

A paired benchmark alternated the original and updated room checks 36 times each on the same local form with 80 additional fields and 250 products. The check's median dropped from 165.433 ms to 0.190 ms, and p95 from 576.530 ms to 0.851 ms. These timings isolate the room check. Complete save timings varied under workstation load, so they do not establish an end-to-end speedup estimate.
