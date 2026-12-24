# Product-page media: required for every release

Owner requirement recorded November 6, 2026: every TWOS version must include its actual current interface and all five Nyra outfits on the public product page.

Before publishing or closing an iteration:

1. Capture the final candidate's real TWOS window in an isolated, non-sensitive session. Inspect the saved image. Exclude account details, private conversations, tokens, personal paths and unrelated windows. Do not fabricate UI or use an old screenshot with a new version caption.
2. Copy the five exact runtime outfit portraits from the Nyra version pinned into that TWOS candidate. Include Black & purple, Office, Gala, White blouse and Ruby gown; preserve transparency and aspect ratio. Clearly identify portraits as still artwork, not animation or GUI-test evidence. Unchanged artwork may be reused only after a hash comparison with the candidate resources.
3. Update `assets/product/media-manifest.json`: versions, builds, source commits, image hashes, dimensions, capture status and privacy review. Update visible captions together. Keep a candidate preview explicitly separate from the latest public download until a release is actually published and verified.
4. Run `python3 site/verify_media.py --interface-version VERSION --interface-build BUILD`. Run before deployment; a missing outfit, broken reference, hash mismatch or mismatched screenshot version blocks website closeout.
5. Inspect the page in a real browser at desktop and narrow widths. Check full-size image links, captions, light/dark readability, mobile overflow and all five looks. Record actual GUI coverage separately from static checks.
6. Reconcile the existing Pages branch and custom-domain settings. Deploy only approved site files using a fast-forward update; preserve unrelated support/privacy content. Do not deploy private engineering evidence. Verify anonymous HTTPS 200 and byte hashes for the page, CSS and images after deployment.
7. Record deployed commit, public URL and verification time. Retain provenance; remove superseded local capture scratch and compiler/test caches after confirming no active references. Keep the current public imagery and any explicitly labelled candidate preview.

This is a release SOP, not a background automation. Website publication does not authorize a binary release, replace acceptance evidence, or grant Owner Acceptance.

## Current capture

TWOS 1.0.18 / 101.66 was captured from the signed GitHub installation built from dc6b9ad1f7311d80dd28da1c46996d3ee3395cf9. The six provider pairs, new task and reopened sample show the real application in an isolated profile. The sample contains a non-sensitive user request. The public five outfit portraits match the embedded Nyra resources byte for byte. On November 26, 2026, both films and their posters were withdrawn. The case chapters used scripted dialogue attributed to Ada, Kai and Ren, rendered offline in the TWOS interface. The two engineering cases produced files with human assistance. The [product page](https://shangfuhongtai.top/tianma-work-os/#ada-kai-demo) carries the English and Chinese correction.

## Supported-service combinations — required from November 7, 2026

Keep the public product page English-only. Capture actual supported combinations, including ChatGPT/DeepSeek, ChatGPT/Claude, DeepSeek/Codex and Claude/Codex; retain a current ChatGPT/Codex view and the five verified Nyra outfits. Do not manufacture conversations, quotas or successful runs for marketing. A signed-out/disconnected image must be labelled as a starting state. Inspect each saved window image before publication.

Bind every combination to the exact candidate source, version, build, dimensions and image hash in the media manifest. Explain website reply exchange separately from authorized local Codex execution. Do not imply that all arbitrary models/websites support automatic exchange. Provider pages may contain their own untranslated legal labels; do not alter captured UI to conceal them.

Current combination images show real signed-out/disconnected starting states. Original source, date and image hashes remain in the manifest. No model turn, login, task dispatch or authentication-data copy was performed for marketing.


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

TWOS 1.0.19 / 101.67 was captured from the verified GitHub installation built from b302adf80144e00ce3c9b0bfbbbe31925b870049. Eight isolated interface images and five embedded Nyra outfits were verified. The films originally published with that release were recorded on 1.0.18.

On December 3, 2026 the homepage films were replaced with recordings from the verified 1.0.19 installation. The English edition follows the FIR-74 package lookup, local checks, offline continuation, independent review and the ORCHARD-72 round trip. The Mandarin edition follows a new 24-seat coffee workshop case, its three original replies and a separate Chinese two-pane handoff. The operator submitted the original Claude review draft once. Both editions include their own English and Chinese caption tracks, localized narration and original music. The saved-group image shows the second review in FIR-74. File and capture digests are recorded in the media manifest.

December 3 caption and voice revision. Both MP4s have permanent language-matched captions. A visitor may open a second-language transcript below the video or download its SRT file. The Chinese audio was rerecorded with the non-dialect Serena preset, explicitly instructed in standard Mandarin. The original engineering recordings, case outcomes and manual-intervention disclosure still apply.

### December 14, 2026 · six engineering films

The gallery uses independent English and Chinese TWOS recordings for a market report, a local photo site, and a two-way library funding debate. Each file has its own recorded input and outcome. The public 1.0.19 / 101.67 download, verified release screenshots, and five runtime stills are unchanged. These are engineering previews. Their binaries differ from the public installer. The opening slogan, source language open captions, optional translation, synthetic narration, and music are editorial material. See assets/product/field-notes-20261214/evidence.json for original capture digests, local launcher digests and the source-to-edit time ranges.

The operator approved research and performed the Safari demonstrations. Each site demonstration uses a fresh sample library. Both first transfers in the paired workspace left drafts which the operator sent once in Claude. The arguments returned to ChatGPT and produced different proposals. Do not describe the films as fully automatic, uncut or proof of every model identifier. The earlier withdrawal notice remains visible.

#### Strategy title sequence

Each video opens with “TWOS. You own the strategy. AI handles the execution. Build your own AI team.” or “TWOS。你定策略，AI 负责执行。组建你自己的 AI 团队。” The illustrated poster is the title card at the start of each recording. It is separate from the live application footage. The science documentary score uses original synthesized instruments at 108, 98 and 114 BPM across the three topics. English and Mandarin use independent recordings. Private areas use labelled mosaics. The six earlier working cuts remained local.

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
