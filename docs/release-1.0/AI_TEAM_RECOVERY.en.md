# Resuming work and supplying evidence in AI Team

This guide covers the engineering candidate. See the [release guide](AI_TEAM_R2.en.md) for the published version.

## Continue from a draft in a read-only conversation

The next two sections apply from 1.0.20 RC2 (101.69) onward. They are unavailable in RC1 (101.68).

**Resuming after reopening in RC3 (101.70)**  A signed-in ChatGPT page can show the composer before the selected model. TWOS briefly waits for the selector. High and 高 on the same supported model keep the queued task on that setting. A change of model or effort still requires a decision. Use the unfinished member’s controls to continue without asking everyone else to repeat their work.

**RC4 (101.71) long instructions**  The chat title and list flag a paused member while others can continue. If Claude replaces its upload control before receiving a generated instruction file, TWOS checks the original chat and draft. It can try once more only for an exact, unsent draft without user attachments. If a draft remains, check the original conversation and use the action offered there. Avoid resending the group task.

1. In the Codex pane, type your draft and attach any files. If the conversation is read-only, click **Continue** or press Enter to preview the new task. Shift+Enter adds a line break.
2. Review the draft and attachments. The previous reply stays out by default. To add it, preview the reply and select **Include the previous Codex reply as context**. Choose a working folder, model and reasoning level. If the original model is unavailable, select another one.
3. Click **Create task and send** to submit the selected content in a separate task. The original conversation and its draft remain available. Canceling the preview sends nothing.
4. After the new task finishes, click **Send reply to other pane…**. Check the destination conversation and the exact text before sending. Files stay local. If the website has its own draft, handle it first. If TWOS saved the outgoing text while the website could not send, click **Resume handoff…** once the website is ready.
5. To bring feedback back, keep both original conversations open. In the website pane, go to **More → Handoff history**, select the matching record, then click **Send reply to the other pane**. Review the preview in Codex and confirm.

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
