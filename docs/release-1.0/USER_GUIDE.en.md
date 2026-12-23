# Use TWOS 1.0.20 RC8

Public release candidate. Full workflow approval is pending.

[TWOS 1.0.20 RC8 · 101.75](https://github.com/loseyourself1978-blip/tianma-work-os/releases/tag/v1.0.20-rc.8) · [Download](https://github.com/loseyourself1978-blip/tianma-work-os/releases/download/v1.0.20-rc.8/Tianma-Work-OS-1.0.20.dmg) · [Website](https://shangfuhongtai.top/tianma-work-os/) · [Continue an existing chat](AI_TEAM_RECOVERY.en.md)

Open a local Codex chat in either pane. Send a message and let the reply finish, then continue the same conversation in the Codex app. Confirm the folder again if it was replaced. ChatGPT’s gray Tab suggestion can stay in place. TWOS preserves your drafts and attachments.

GitHub asset `915694914` · SHA-256 `efe036b5d518e5764e17d70813f8180fb4f8005bf8f6852996d655fae597a02c` · [`9ef60e707fac43bc5657ebe7cfcbf5e68c62f9aa`](https://github.com/loseyourself1978-blip/tianma-work-os/tree/v1.0.20-rc.8)

New team chats reuse the website sign-in from the paired workspace in the same TWOS profile. Each member keeps an independent conversation for that chat. On first use, sign in on the official page, choose **Back to chat · Check connection**, then **Continue queued message** when offered.

After stopping a task, send “continue” in the team chat to resume work. If the coordinator has already proposed a plan, choose **Read the plan** and **Resume with this plan** to dispatch the saved plan to the builder. Any required internet permission is requested separately for that turn.

In **Files**, use **Change output folder…** to bind an existing project. Select the folder, or enter it and click **Use current folder**. TWOS checks for conflicting files before changing the destination. **Show folder in Finder** opens the bound directory.

Select **Allow local build and verification** to let this chat’s Codex builder run checks on a working copy of the delivered files. Network access starts off. When a dependency needs a download, the builder can request internet access for its current turn. Open the Codex action to review the reason and choose **Allow internet for this turn** or **Reject**. The reviewer receives the command, exit status and available output. If an older review left checks outstanding, choose **Check delivered files locally and request a new review** when offered.

After signing in, use **Back to chat · Check connection** in the member window. TWOS checks the conversation assigned to that group. If a file draft is still being prepared, TWOS keeps the original available for checking. Once it is ready, continue the queued message. Opening another chat to check your login keeps that chat separate from the team task.

If a delivery is uncertain, choose **Check original conversation**. Keep any personal draft. TWOS checks the original handoff and its reply. Large instructions can arrive as a UTF-8 attachment identified by its checksum. Repeated evidence is referenced by its exact text when a long follow-up would otherwise exceed the message limit. A later change to a member’s settings applies to future work. If a reviewer asks for proof after a partial file update, choose **Verify files and send the manifest to the reviewer** when available. TWOS reads the delivered files, records their hashes, and sends the reviewer their relative names and source revisions. User files outside the team delivery stay private.

Ada can continue a conversation after the first round. A member that follows the website uses its current choice. For an explicitly pinned model, the group shows the configured and observed choices. Select the configured model on the website, or adopt the current choice for future turns.

The auto-send checkboxes in both panes control the same exchange. When a Claude project has two composers, TWOS needs to identify the selected discussion. If it cannot, open that discussion separately and resume there. Sign in to ChatGPT before starting an exchange from a guest conversation.

If a first message stalls, choose **Check original conversation** in its group. TWOS checks the assigned member’s conversation for that exact message. A verified unsent draft can be sent once. An acknowledged message stays linked to its reply while the website switches pages.

A confirmed local production timeout offers **Retry production with this plan**, which starts a new model call. If the local turn has already completed, **Recover files and continue to review** uses the original result. A review asking for changes can start another production turn and consume provider allowance.

If the first message pauses, the chat identifies the member who needs attention. Sign in in that member’s window, choose **Back to chat · Check connection**, then continue the queued message when ready. Repeated pending copies can be sent once.

[AI Team group chats, files and acceptance](AI_TEAM_R2.en.md)

> **Current control-enabled version:** [Focus, compact task controls and shared Codex navigation](MINIMAL_STATUS_AND_FOCUS.en.md). The status channel remains read-only; a separate authenticated channel carries only user-selected drafts/actions. Existing standalone status grants do not gain control permission automatically. Historical read-only-only descriptions do not describe this new control channel.


TWOS 1.0.20 RC8 / 101.75 · [This update](AI_TEAM_R2.en.md)


Choose the path matching your situation; they are not one mandatory sequence.

**After upgrading**, check for build 101.75 and open an existing local Codex conversation. Read the latest messages and confirm the project before continuing.

**First task:** follow [Install](INSTALL.en.md), select a folder and explicitly send the intended instruction once.

**Continue the original chat** with Enter. Shift+Enter inserts a line. If the desktop app still holds the chat, confirm the text handoff and handle permissions there. Wait for the current turn to finish before switching clients.

## Discussion, handoff and outcomes

The service selectors bind the actual destination. Select only the intended text/attachments. A ready supported web target can submit with one click. Draft-only, login, challenge and uncertain delivery are explicit states; uncertain delivery must be reconciled rather than blindly resent. Web providers can return code but do not thereby create local files. A later Codex file-writing request is a separate handoff. TWOS uses native WKWebView and an App Server client, not an embedded official Codex macOS GUI.

Expand a command to inspect its output. Handle approvals in the client running that turn. Review the resulting file before sharing it.

A file card may offer **Open webpage** (trusted host opens the exact authorized file), **View file** (read), **Save as…** (choose a copy destination), or **Show in Finder** (locate the original). A one-file task correctly has one artifact. Untrusted HTML runs outside the authenticated product page/native bridge.

## Nyra

Click **Show Nyra / Hide Nyra**. Enter the character to jump once; drag left/right for matching running frames and release to settle. The control ring and stage use the same bounded manual preview actions. Previewing Celebrate is not business success.

Black & purple, Office, Gala, White blouse and Ruby gown support standing and reclining. **Stage** opens a transparent screen-sized stage; **Pose** changes stance. Runs/jumps from reclining use same-outfit rise/action/lower frames. Blank areas pass pointer input through. **Desktop** or Esc while stage-focused restores saved position, scale and outfit. Hiding/quitting also restores desktop configuration. No global keyboard interception is used.

Nyra consumes minimal read-only state. Idle, running, queued/waiting, partial/failure/cancellation and disconnected remain distinguishable. Unverified completion does not celebrate. An explicitly checked, exactly bound result may trigger one celebration, without changing an earlier executor PARTIAL report or granting overall product acceptance. Reconnection does not replay celebrations.

Nyra plays 13 short bundled Chinese Tian recordings or 13 corresponding bundled tiny-voca F2 American English recordings. Eligible action transitions include idle, reading, work, rest and verified success; cooldown prevents repetitive speech. Sound starts muted. Unmute and enable Action voice in Sound; close the panel with Close, Escape or Sound again.

[English / 简体中文](USER_GUIDE.zh-CN.md)

[Current verification / 本版验证](MINIMAL_STATUS_VERIFICATION.en.md)

## Workbench language and Nyra visibility

The top **Language: English / 语言：简体中文** selector changes TWOS controls immediately and saves the choice. It does not change the language of the provider account, task text, messages or files. No task is submitted.

**Show Nyra / Hide Nyra** follows the observed bundled companion window. A helper from another installation is identified as a conflict instead of pretending to be hidden; quit that Nyra normally from its own menu, then show the current bundled component. No running task is stopped.


[DeepSeek relay, five outfits and bilingual action voice](AUTOSEND_AND_WARDROBE.en.md)


[Current update](MINIMAL_STATUS_AND_FOCUS.en.md)

## Direct task controls

Click the character once to restore the bound TWOS workbench. The bubble defaults to current task/status only; its right-hand on-demand entry exposes the existing pencil and Stop actions. The pencil opens a focused IME-capable editor; Enter sends, Shift+Enter inserts a line, Escape closes. Normal drafts are autosaved; a queued revision is saved only explicitly. A running owned Codex turn supports Steer; web tasks use send-after-completion. Target changes retain the input rather than redirecting it. Stop first fences future dispatch and then interrupts only the bound task. An active stop request shows Stopping; a confirmed terminal closes the default activity bubble. Inspect the actual final result or an unconfirmed stop in TWOS. See the [incremental guide](MINIMAL_STATUS_AND_FOCUS.en.md) for exact authority and recovery boundaries.

[English action voice: tiny-voca F2](ENGLISH_VOICE.en.md)

[AI Team guide for 1.0.20 RC8](AI_TEAM_R2.en.md)
