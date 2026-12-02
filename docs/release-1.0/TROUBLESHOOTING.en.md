# Troubleshooting

When a member has an unsent document in its original conversation, open the recovery action in the group. TWOS checks the conversation, the draft and the expected attachment. The member window may come to the front to finish uploading. A different conversation or an edited draft requires another check. If ChatGPT restores an exact copy of an instruction from another group, choose **Keep original and continue this chat**. The original group keeps the instruction and its receipt, including completed replies. When the text differs or the editor contains an attachment, open the member window to handle that draft. To recover a finished local check after restarting TWOS, click Reconcile once. TWOS connects to local Codex and retrieves the original result. If the latest group update contained only text, it checks the previously delivered files and identifies any that have changed.

If Claude shows your draft but its attachment and Send buttons are missing, open the original member window. Save any text you wrote before refreshing the page. Once the attachment button appears, return to the group and check the original conversation. If TWOS confirms the operation was unsent and the composer is empty, restore the draft, then retry the attachment. Wait for its receipt before taking another action.

If ChatGPT reports an account switch, open the original member window and use the website’s **Retry** action. Return to TWOS to check the restored draft. Send it once when TWOS identifies the original unsent instruction. If a reply was already sent, use the original conversation to recover its receipt. An older chat with an outstanding operation may need its original website session.

After signing in, use **Back to chat · Check connection** in the member window. TWOS checks the conversation assigned to that group. If a file draft is still being prepared, TWOS keeps the original available for checking. Once it is ready, continue the queued message. Opening another chat to check your login keeps that chat separate from the team task.

If a delivery is uncertain, choose **Check original conversation**. Keep any personal draft. TWOS checks the original handoff and its reply. Large instructions can arrive as a UTF-8 attachment identified by its checksum. Repeated evidence is referenced by its exact text when a long follow-up would otherwise exceed the message limit. A later change to a member’s settings applies to future work. If a reviewer asks for proof after a partial file update, choose **Verify files and send the manifest to the reviewer** when available. TWOS reads the delivered files, records their hashes, and sends the reviewer their relative names and source revisions. User files outside the team delivery stay private.

Ada can continue a conversation after the first round. A member that follows the website uses its current choice. For an explicitly pinned model, the group shows the configured and observed choices. Select the configured model on the website, or adopt the current choice for future turns.

The auto-send checkboxes in both panes control the same exchange. When a Claude project has two composers, TWOS needs to identify the selected discussion. If it cannot, open that discussion separately and resume there. Sign in to ChatGPT before starting an exchange from a guest conversation.

If a first message stalls, choose **Check original conversation** in its group. TWOS checks the assigned member’s conversation for that exact message. A verified unsent draft can be sent once. An acknowledged message stays linked to its reply while the website switches pages.

A confirmed local production timeout offers **Retry production with this plan**, which starts a new model call. If the local turn has already completed, **Recover files and continue to review** uses the original result. A review asking for changes can start another production turn and consume provider allowance.

### Resume the first queued message

If the chat pauses, the notice names the member and service. Choose **Refresh connection** to check that member’s window. If prompted, sign in there, then click **Back to chat · Check connection**. When the notice says **Connection ready**, select **Continue queued message**. The check itself does not send anything. If an earlier version queued consecutive identical messages, **Continue once · skip duplicate copies** retains their history and sends one. Choose **Keep and send all** only if you intended separate assignments. A message with an uncertain delivery receipt is reconciled against its original operation before any further dispatch.


[AI Team group chats, files and acceptance](AI_TEAM_R2.en.md)

After a restart, open the original chat and choose Reconcile. The first click can reconnect the provider. A second click checks the original operation. When the pane reports missing per-turn model evidence, inspect the frozen revision in Activity. The file remains accessible in Files.

> **Current control-enabled version:** [Focus, compact task controls and shared Codex navigation](MINIMAL_STATUS_AND_FOCUS.en.md). The status channel remains read-only; a separate authenticated channel carries only user-selected drafts/actions. Existing standalone status grants do not gain control permission automatically. Historical read-only-only descriptions do not describe this new control channel.


TWOS 1.0.19 / 101.67 · [This update](AI_TEAM_R2.en.md)


- **macOS blocks installation:** verify the exact release and hash/signature receipt. Do not disable Gatekeeper or remove quarantine. An unnotarized engineering candidate is not the default public installation path.
- **Login/challenge:** finish it yourself on the actual provider page. TWOS does not solve CAPTCHA, copy cookies, or replace web access with a billed API. Safari fallback is not proof of embedded success.
- **Codex not connected:** confirm the official local runtime is installed and signed in; reconnect using the product control. Shared history does not grant two clients control of one active turn. Do not start a second copy of uncertain work.
- **Folder/attachment rejected:** check the displayed canonical scope and error. Do not widen access to unrelated directories. Unsupported file content is not silently treated as read.
- **Nyra status unknown:** the character can remain interactive while its read-only endpoint is unavailable. Open the parent TWOS; inspect connection details. Directory permission waits must not freeze animation. Grant only the specific normal macOS folder prompt if appropriate; never grant full disk access for this feature.
- **Nyra hidden/offscreen:** use Show Nyra or its menu-bar Show/Reset position. Version conflicts are explained; do not kill unrelated apps. Manual preview ends and resumes the real state.
- **No estimate:** insufficient steps/history, waiting or stale connection is a valid reason. Refresh status observes only; it does not restart the task.

For a report include app version, non-sensitive error text and action taken. Exclude cookies, credentials, private chats and business artifacts.

[English / 简体中文](TROUBLESHOOTING.zh-CN.md)


If delivery is unknown, retain the receipt and reopen both exact bound conversations; inspect before continuing. Login, validation, quota, draft and upload failures pause automatic exchange. Do not clear website storage or retry an unknown send. If Nyra is visible but disconnected, open Nyra status; use the compatible version and explicit Connect action, preserving peer checks. Existing standalone versions without the v2 connection remain visibility-only.


### App moved or macOS translocated it

The read-only link is bound to the exact signed producer, including its application path. Moving/replacing TWOS, or macOS running a quarantined copy from a different temporary path, can leave standalone Nyra at NOT_CONNECTED while Show/Hide still works. Install the verified app in Applications, open that version, then use **Nyra status → Connect** to explicitly renew the read-only association if needed. Do not delete preferences or disable Gatekeeper. In the earlier R3 isolated installer check, a changed macOS translocation path correctly invalidated the old link; that case is not claimed as automatic reconnection.

### Older receipt identity

“Matching older receipt found; message identity needs verification” means an old receipt used a rendered position that can change when history reloads. A matching body alone does not identify a new turn. TWOS preserves the receipt and blocks a duplicate instead of offering another Send or claiming the new turn was delivered. **More → Handoff history** inspects without resending. Continue with a genuinely new reply when needed; do not replay an old task to clear the notice. New fallback identities bind the selected reply and its preceding user message, so loading older history does not renumber them.


[DeepSeek relay, five outfits and bilingual action voice](AUTOSEND_AND_WARDROBE.en.md)


[Current update](MINIMAL_STATUS_AND_FOCUS.en.md)

- **Long-history connection error:** `invalid_or_oversized_jsonl` in 1.0.7 can indicate an oversized full-history response, not a login problem. See the [long-history follow-up](CODEX_HISTORY_REPAIR.en.md). Preserve drafts and authentication.


### Website Open silently closes in 1.0.8

The private-network HTTP input rejection is repaired in 1.0.9; see the [supported boundaries and exact steps](WEBSITE_NAVIGATION_FOLLOWUP.en.md). This is separate from Codex connection and does not require changing login data.


## English voice update

English uses 13 bundled tiny-voca F2 offline cues; Chinese Tian and explicit imports are preserved. See [voice details](ENGLISH_VOICE.en.md). No task text, synthesis service or model runtime is added.

## Current status / return troubleshooting

The bubble shows observed replying, execution, queueing or waiting-for-action work, then closes on confirmed idle or terminal state. An observation gap is briefly unconfirmed, never an indefinitely running old task. If an old engineering Nyra occupies the singleton, quit it through its own menu and use Show Nyra in the intended TWOS. Do not delete profiles or force-stop other apps. Character return needs no edit grant; unavailable edit/Stop actions require checking the exact task and current permission. Choose tiny-voca F2 for English; Chinese Tian is unchanged and sound still starts muted.
