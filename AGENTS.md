# TWOS engineering and closeout

## Routing and ownership

Default to SINGLE_PRIMARY. Emit a routing receipt before substantial engineering.
The primary owns edits, integration, full validation, local Commit preparation,
Push preparation and final reconciliation. Preserve Owner-approved dirty work.
Never reset, clean, amend, force-push or discard it.

Read-only auditors are appropriate only for at least two independent evidence
domains, without timing-sensitive test interference. Use at most two; they must
not edit files or run the complete suite. Multiple writers require separate clean
worktrees and explicit Owner approval before they are started. When uncertain,
remain SINGLE_PRIMARY. Run complete diagnostic and final suites serially.

## User workflow before broad regression

Before starting each regression, inventory every supported user-facing workflow
and its normal, recovery and interrupted scenarios against the current product
guide and open Owner reports. For each, name the user's goal, starting state,
visible steps, expected deliverable and required evidence. Cover installation
and upgrade, paired services, permissions, attachments, team handoffs and
review, files, history, stop/resume, language, and Nyra where applicable.
Mark each scenario as passed, failed, blocked or untested with its evidence.
Record whether the result came from the installed product with real providers
or from a controlled fixture. Before the Owner accepts the business workflows for this iteration, run only automated user-facing business journeys. Stop on a broken journey and fix it. Defer all matching, integrity, binding, authorization, lifecycle and other validation suites until the Owner explicitly accepts those workflows. Engineering observations and previous acceptance do not grant this gate. Keep the existing runtime permission controls in effect.

For a product update, run the ordinary user journey on the actual installer downloaded
from GitHub. Use an isolated installation and a non-sensitive task with a checkable
result. Start a new group, observe provider login or its reuse, send the first task,
observe member handoffs and review, and open the delivered file. Quit and reopen the
app, select the saved conversation, send a second turn and verify that it uses the
earlier result. Check for duplicate requests and unexpected sign-in prompts.
For the paired workspace, cover a reply in each direction and verify the actual destination.
For webpage-to-Codex work, bind the output folder, transfer the instruction,
open the resulting file and return its result to the original conversation.
Exercise applicable login, permissions, review return, stop and reopen paths.
Record each step, the actual artifact digest, manual interventions and any blocked
step. Broad regression counts and prior-version runs cannot establish this result.
Keep engineering demonstrations, provider-reported identity and Owner acceptance
separate. An unresolved failure in this workflow is a release blocker.

After Owner business acceptance, before the broad suite, run the builder's Python with
`scripts/verify_business_workflows.py --checklist <journey/checklist.json> --installer <downloaded.dmg>`.
Keep the goal, criterion, result, state, candidate_sha256 and evidence for each
scenario. Add newly supported workflows and Owner-reported cases to the inventory.
Use `observed_with` to identify installed UI, installed live-provider or controlled
observations (`installed`, `installed-live-provider`, or `controlled`). Preserve
the actual provider and artifact evidence alongside the corresponding result. Each passing scenario must link an observation JSON that identifies its installer SHA-256, covered scenario IDs and observation method (`installer_sha256`, `scenarios`, `observed_with`).

## Completion guard

Maintain the existing work order's checkpoint; do not create another job to
replace unfinished work. Distinguish implementation, actual GUI verification,
Owner business acceptance, Owner product acceptance and public release.

An unresolved Owner report about the product is implementation work, not merely
"Owner acceptance pending". Inspect the actual affected interface when available,
compare the reported behavior with the agreed requirements, and either fix and
verify the gap or record concrete evidence that explains the behavior. A button
existing in code, a matching hash or a green protocol suite is not proof that the
product interaction is discoverable and usable. Verify visible state as well as
correct identity and side effects for a UI regression.

Before a final response, reconcile every open feedback item with its requirement,
actual change or evidence, validation scope, and remaining action. Do not end
with "can fix next" while authorized implementation or executable verification
remains. Continue without another "continue" request. Stop only when the scoped
engineering work is complete with an exact handoff, the Owner explicitly pauses,
or a concrete permission/input/external blocker prevents further meaningful work.
Complete unaffected work before handing off a blocker; do not repeatedly retry it.

Implementation PASS requires the applicable complete green gate. Reuse unchanged
valid evidence when authorized, but never combine partial runs into a complete
PASS or use an accepted business artifact to close unresolved product feedback.
Only the Owner grants Owner Acceptance; Push and Tag need their own explicit
authorization. No routing or test result broadens a Phase Gate or release rights.

Do not hot-patch the running Owner App, replay accepted business tasks, mutate
their browser storage, or overwrite original failure/PARTIAL evidence for a UI fix.

## Test temporary storage

Cleanup and resource monitoring are mandatory development SOP, not an optional
Owner reminder. Before builds and long tests, record actual free bytes, CPU/load,
memory pressure and swap activity; repeat during long runs and at completion.
Distinguish immediately free disk space from macOS purgeable capacity. Reuse the
current gate's real storage requirement rather than treating Finder's combined
available figure as already free. Keep this routine quiet unless action is needed.

If sustained contention, memory pressure, rapid swapping or space exhaustion
would invalidate testing or destabilize the host, promptly tell the Owner and
defer new heavy work; continue independent lightweight work. Do not terminate
unrelated processes. Before a necessary reboot, save the exact checkpoint,
results and pending actions, safely stop only this job's owned processes, and
explicitly confirm restart readiness. Resume by reconciliation, never task replay.

Check available disk space before long validation runs. Use a dedicated,
uniquely owned test temporary directory and pytest's `tmp_path_retention_policy=failed`
so passed test fixtures do not accumulate. After each run, preserve its results
and the minimal evidence needed to investigate failures, then remove that run's
disposable temporary files. Record cleanup and remaining space. Never treat
Owner data, source changes, candidate packages, or unidentified directories as
test cache, and do not discard original failure records to free space.

Owner has also authorized timely cleanup of obsolete local installers. After
verifying a replacement and checking that no process uses the old files, retain
the latest verified installer per product (older local installers require
verified source-based recovery before removal); remove only identified superseded local installation copies. Preserve
source, hashes, provenance, notarization receipts and original validation/failure
records. Never apply this local retention policy to historical GitHub assets,
installed Owner apps, browser profiles or unidentified directories. Record the
exact removed paths and available space; no broad wildcard or Git clean.

## Product-page media for every version

Every release/iteration closeout must synchronize the public product page with
the actual latest TWOS interface and all five Nyra outfits. Capture the real
candidate in an isolated, non-sensitive window; never publish private accounts,
history or paths. Use the exact pinned runtime outfit assets, label still images
honestly, and record version/build/source/hash provenance. Reuse unchanged media
only after comparison. Keep candidate previews distinct from published downloads.
Follow `site/RELEASE_MEDIA.md` and run `site/verify_media.py` in the actual release
source repository, then verify the deployed page and images over anonymous HTTPS.
Do not close website work with missing/stale images or broaden binary-release
authorization because a website update was requested.


## Release, website and local artifact consistency — mandatory closeout

Owner policy updated November 7, 2026. For each authorized release, reconcile
the published GitHub Release, product-page download button text and destination,
visible version/build, current bilingual documentation, media manifest and the
retained local installer. They must identify the same version, build, source and
exact artifact SHA-256. Never rename an old binary or point a new button at an old
or nonexistent download. Keep a pending candidate visibly separate until its
release assets have been uploaded, downloaded and hash-verified, then published.
Verify the deployed page and its links anonymously over HTTPS. Record the result
before declaring closeout complete. Owner installation/acceptance is separate;
do not replace the running Owner app automatically.

Final handoffs use the public product page and GitHub download/release links,
not local DMG paths. Keep only one latest verified local installer per product.
Before removing an older local installer, verify its exact source commit, complete
resources, dependency locks, build scripts/configuration and usable restoration
materials; retain an uncertain item and record the reason. Source-based rollback
does not promise byte-identical signatures or notarization on a rebuilt DMG.
Preserve Git history/tags, historical GitHub assets, unique receipts and acceptance
evidence. Check active process and mount references before exact-path removal.
After each iteration remove confirmed disposable staging, download verification
copies and test/compiler caches, recording exact paths and actual free bytes.
Do not treat browser profiles, credentials, business data, the standard builder,
or unidentified directories as cache. This supersedes the previous requirement
to keep one older local rollback DMG when its rebuild materials are verified.

## Task estimates and progress — mandatory SOP

At the beginning of every task, give an evidence-based completion-time range,
its main assumptions, and the current stage. During work, report completed
requirements, current activity, remaining stages and a revised estimate when
evidence changes. Distinguish active engineering time from Owner-input and
external-service waits. Use measured or countable progress where available;
never invent a percentage or a precise completion time. Explain blockers
promptly and continue independent authorized work. At closeout reconcile the
actual outcome and any remaining action against the original scope.

Every progress update must give the estimated time remaining to the requested
deliverable, including verification and release when in scope. Give the current
stage, measured progress, the time of the estimate and a local completion window.
Separate active work from external waits. Update at each major milestone, on a
failed check, a blocker or a material change of pace. During longer active runs,
report at least every 15 minutes. If an external wait has no dependable ETA, give
the next check time and the estimated work remaining after that wait. Record the
latest estimate, its assumptions and the next check in the existing checkpoint.

When a specific Owner action or approval is required, bring the current Codex
chat to the foreground before sending the actionable request. Use the desktop
chat navigation tool with the active thread ID when available. On macOS use the
running application with bundle ID `com.openai.codex` and verify it actually
became frontmost. State the exact target window, action and expected result in
the request. If the desktop is locked or the focus change fails, say so in that
request and use the available Codex notification. While awaiting that reply,
keep independent work in the background. Defer any automated window activation
that would immediately cover the request; the Owner can switch windows freely.
Routine progress stays in the background. Never read other conversations or change notification permissions
for this purpose.


## Nyra interaction baseline

Owner policy updated November 12, 2026: comparable Nyra task-bubble and input interactions default to the official Codex pet pattern, using observed public behavior as the reference. Keep direct actions discoverable and avoid extra expand/append/configuration steps unless the Owner explicitly requests them or a verified interface/permission boundary requires them. Preserve exact task binding, IME/drafts, send/stop integrity and disclose actual capability differences; matching appearance never implies embedded official UI or control authority.

## GitHub installation for product acceptance

Use the versioned GitHub Release as the distribution point for Owner product acceptance. Upload the exact signed and notarized DMG and checksums, read back the uploaded bytes, then verify the public asset anonymously. Reconcile version, build, source and SHA-256 with the product page, bilingual guides and retained local installer. Provide the public download link to the Owner and retain the test outcome separately from Owner acceptance. Preserve the release-specific push and tag authorization gates.

Run authenticated provider journeys on the unchanged Developer ID-signed GitHub installation. Keep locally re-signed builds on isolated loopback fixtures. If a temporary build requests a production WebCrypto keychain item, stop that build and retain the failure receipt. Keep the user's keychain and its access permissions intact.

## Mandatory release SOP for the product and GitHub homepages

Owner instruction, updated 2026-12-24. Apply to each public release and
change to the recommended download. Treat both homepages as one publication.

1. Record the product version, any candidate number, build, source commit, tag,
   versioned GitHub Release and its DMG URL, asset ID, SHA-256 and actual
   business acceptance status. Use the verified public installer. Keep the
   existing installation, permission, testing and Owner approval gates.
2. Offer only the latest published installer. Show the signed app's X.Y.Z
   version and its separate build number on both homepages and in the release
   title and notes. Omit RC suffixes and internal acceptance messages in both
   languages. Keep the download button version-neutral. For future public
   updates, increment the ordinary version and include it in the DMG name.
   Keep historical tags and asset URLs intact. Provide a visible GitHub repository
   link and links to the versioned release and matching source. Keep older
   screenshots and recordings labelled with their original provenance.
3. On GitHub, set About → Website to https://shangfuhongtai.top/tianma-work-os/.
   Update the **default branch** README.md and README.zh-CN.md. At the top of
   both, link the same installer, release, official homepage and tagged source.
   Include the homepage and download in the current release notes. Use pinned
   URLs because GitHub's Latest can resolve to an older non-prerelease.
   Preserve actual release channel and track acceptance in the engineering
   record. Never promote a build to change a badge or imply Owner approval.
4. Confirm which branch actually publishes Pages and which branch GitHub renders
   for repository visitors. Changes to a candidate branch alone do not update
   either view. Preserve existing push and tag authorization requirements.
5. After deployment, visit both sites signed out. Follow the product homepage
   to the repository, versioned release, source and installer. Follow About and
   the rendered English and Chinese READMEs back to the product page. From
   each README and the release, open the advertised download. Check desktop
   and mobile navigation, the file against the verified public artifact, and
   the version, build and source across the two sites. Compare the normal
   product URL with a fresh request after deployment. Check the linked asset
   ID and hash even when older downloads have the same filename.
6. Record the time, deployed commits, public URLs, observed results and any
   delays or mismatches in the existing release checkpoint. Revisit stale
   responses after propagation. Leave publication open while a route is
   missing, stale, or points at the wrong build. This publication check
   cannot grant Owner acceptance.
