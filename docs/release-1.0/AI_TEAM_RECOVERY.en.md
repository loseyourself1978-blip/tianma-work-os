# Resuming work and supplying evidence in AI Team

This guide covers 1.0.20 RC9 (101.76). See the [release guide](AI_TEAM_R2.en.md) for the published version.

## First text review in Claude

The Claude window may appear briefly while you are in the active chat. TWOS waits for the Send button. It can resume a draft only if it confirms the request was never submitted and the original conversation and text still match. If the text changed or delivery is uncertain, check that conversation before taking further action.

Stay in the foreground group while the editor loads. If the receipt is late after a click, TWOS looks for the full request in that same conversation. This check only reads the page and never clicks Send again.

## Continue an existing Codex conversation

Use 1.0.20 RC8 (101.75) or later to continue in place. RC4 opens a separate task for messages from external conversations.

When the desktop client holds the conversation open, you can confirm delivery of plain text to that same chat. Its model, permissions and approval prompts apply.

1. Choose the original chat in the Codex pane. Press Enter or click Send to continue in that chat. Shift+Enter inserts a line break. Opening a conversation never submits a message.
2. When TWOS first requests access to the existing project, check the folder before allowing access. If the folder is unavailable, another window is busy, or new messages have arrived, your text stays in the composer. Read the latest messages before sending. Check any uncertain delivery before trying again.
3. Under the latest reply, choose **Send to ChatGPT**, review the text and target, then send. In the other direction, choose **Send to Codex** and confirm the first instruction and project. Enable automatic sending separately on each side. In a saved ChatGPT chat, replies to new questions you send yourself go to the selected Codex project and can run within its existing permissions. Codex forwards only final replies to new tasks after opt-in. Old messages and responses to automatic returns never start another exchange. Switching chats or reopening clears the selection.
4. **More** contains folder, activity and usage information. The local Codex service must confirm the original thread accepts input, is idle and has the expected workspace permissions.

When TWOS finishes a paired turn, it releases the original conversation using the built-in read-only setting. This lets Codex reopen it without a TWOS configuration. Select a permission level in Codex if you need to edit files there. For an older chat that reports an unavailable saved profile, choose Read only in Codex or complete the next message in TWOS. Previous messages remain unchanged.

The pane reads conversations from the local Codex service. If the original folder is unavailable or the service cannot safely resume an older chat format, the input stays with that chat. TWOS never starts a replacement task. Wait for another window using the conversation to finish. TWOS refreshes saved messages periodically and allows only one writer at a time.

## Earlier AI Team updates

**Resuming after reopening in RC3 (101.70)**  A signed-in ChatGPT page can show the composer before the selected model. TWOS briefly waits for the selector. High and 高 on the same supported model keep the queued task on that setting. A change of model or effort still requires a decision. Use the unfinished member’s controls to continue without asking everyone else to repeat their work.

**RC4 (101.71) long instructions**  The chat title and list flag a paused member while others can continue. If Claude replaces its upload control before receiving a generated instruction file, TWOS checks the original chat and draft. It can try once more only for an exact, unsent draft without user attachments. If a draft remains, check the original conversation and use the action offered there. Avoid resending the group task.

## Give every member the same assignment

In a group of at least two, select exactly **Production** and **Review** for each member. Check that everyone may receive the attachments. An ordinary group message without an @mention sends the same task and attachments to all members at once. Each works independently on the full request. The group shows how many results have arrived. Use @mentions to address specific members instead.

For example, attach a list of 367 items and a table specification. Ask three members to each cover items 001–010 and combine the three results into one table. Each member returns ten entries. For local file creation, include Codex in the group, choose the output folder and respond to any permission requests. A different member reviews the combined result. Open the delivered file in the group to inspect it.

- If you reopen the group with two results already in, select **Resume remaining members**. If one reply is unusable, **Retry only this member (one new call)** requests just that contribution again.
- If an older group sent only a planning request, check the original reply first. Choose **Send to all and merge results** only if you want to share the task and attachments with everyone, including the earlier recipient.

## Return to an existing task

Open the original room and read the message above the composer. After reopening TWOS, check the last reply and the Files tab. Use **Latest messages** to return to the bottom after reading earlier replies.

| What you see | What to do | What happens next |
| --- | --- | --- |
| A service asks you to sign in | Sign in on the official site in the member window, then use its return button. If **Continue queued message** appears, click once. | TWOS uses the login for this profile and locates the conversation for this member and room. |
| You are signed in but another conversation is open | Return to the original member conversation using the prompt in the room. Keep any draft you wrote on the website. | TWOS checks the original request and reply. An unrelated draft or uncertain delivery can pause sending to prevent a duplicate or a message going to the wrong chat. |
| Local Codex needs a decision | Review the scope in the room. Scroll through longer requests. For network access you can choose **Allow internet without asking again this turn**. | This covers subsequent internet-only requests for any host in the same member turn. Commands, file access and future turns have separate permissions. |
| Production was interrupted | If a complete result exists, choose **Recover files and continue to review**. Otherwise check the current state and existing files before continuing. | Recovering a saved result reuses that work. Continuing production can use another member call and part of your plan allowance. |
| The output folder is unavailable | Reconnect the original disk. If necessary, choose the original folder in Files and click **Use current folder**. | TWOS can reconnect a folder whose identity and delivery records agree. It keeps earlier records if it cannot identify the folder safely. |

## When a reviewer needs evidence

Expand the request to see what is missing. For a local check, an eligible Codex member can run commands against a working copy of the delivered files and return the results to the reviewer. If required, grant permission for this check. A repeated request for the same missing evidence on unchanged files waits for new information.

**Standalone report** — Before sending, choose **Allow one automatic Safari check** in Files. If review calls for browser evidence, keep this room in front and allow TWOS to use macOS Accessibility. The permission covers the eligible page for this submission. Check the displayed permission again after changing members, switching tasks or stopping work.

**Site with a local server** — Follow the delivery instructions to start the service. Open its local address in Safari, choose **Observe a running site in Safari…** and specify your own local site. Changes to page controls alone cannot confirm playback, map accuracy or persistence. Use the site, record the steps, results and any gaps in the composer, then click **Submit evidence text only**. Exclude private media, account details and unrelated window contents.

**Content approved · model identity unverified** means that the reviewer approved the content but the web service did not confirm which model answered each request. You can leave the task as it is.

### Replaced folder or a Tab suggestion

If a restored project has a different folder at the same path, send text directly in the original chat and review the new folder before granting access. Confirm website transfers again. Earlier work stays in history. A gray Tab suggestion in ChatGPT can stay in place. An actual draft or attachment still blocks automatic sending.
