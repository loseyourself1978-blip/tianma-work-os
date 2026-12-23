# Install Tianma Work OS 1.0.20 RC8

Public release candidate. Full workflow approval is pending.

[TWOS 1.0.20 RC8 · 101.75](https://github.com/loseyourself1978-blip/tianma-work-os/releases/tag/v1.0.20-rc.8) · [Download](https://github.com/loseyourself1978-blip/tianma-work-os/releases/download/v1.0.20-rc.8/Tianma-Work-OS-1.0.20.dmg) · [Website](https://shangfuhongtai.top/tianma-work-os/) · [Continue an existing chat](AI_TEAM_RECOVERY.en.md)

Open a local Codex chat in either pane. Send a message and let the reply finish, then continue the same conversation in the Codex app. Confirm the folder again if it was replaced. ChatGPT’s gray Tab suggestion can stay in place. TWOS preserves your drafts and attachments.

GitHub asset `915694914` · SHA-256 `efe036b5d518e5764e17d70813f8180fb4f8005bf8f6852996d655fae597a02c` · [`9ef60e707fac43bc5657ebe7cfcbf5e68c62f9aa`](https://github.com/loseyourself1978-blip/tianma-work-os/tree/v1.0.20-rc.8)

Finish active work and quit TWOS before upgrading. Keep your chat profile and output folders. Compare the DMG digest with SHA256SUMS from this release before opening it.

[AI Team group chats, files and acceptance](AI_TEAM_R2.en.md)

> **Current control-enabled version:** [Focus, compact task controls and shared Codex navigation](MINIMAL_STATUS_AND_FOCUS.en.md). The status channel remains read-only; a separate authenticated channel carries only user-selected drafts/actions. Existing standalone status grants do not gain control permission automatically. Historical read-only-only descriptions do not describe this new control channel.

TWOS 1.0.20 RC8 / 101.75 · [This update](AI_TEAM_R2.en.md)


This guide applies to TWOS 1.0.20 RC8 / 101.75. Download availability is determined by its matching GitHub Release. Consult the signed receipt for source, signature and tested platform details.

Currently supports macOS only. A Windows version is in development; no downloadable build is available yet. The current TWOS package is Apple Silicon. Engineering testing uses macOS 27.0.1 / Safari 27.0.1. A binary deployment target does not prove testing on every older system; consult the release support matrix before installing elsewhere.

1. Download the TWOS DMG from the matching GitHub Release. Do not use the work-order ZIP or an automatic source archive as an installer. Keep its manifest and SHA256SUMS.
2. Open the DMG and drag **Tianma Work OS** into **Applications**. For an upgrade, finish active work and quit the old TWOS normally before replacing the app. Your local environments are separate from the app bundle.
3. Eject the DMG, then open TWOS from Applications. Follow the normal macOS first-launch prompt. A security/signature failure is a reason to stop and consult Troubleshooting, not to disable Gatekeeper.
4. The paired workbench opens. If the launcher appears, choose **Window → ChatGPT + Codex**. Use the visible top **Language: English / 语言：简体中文** selector for TWOS controls. This does not change the provider website's account language.
5. Sign into ChatGPT, DeepSeek or Claude directly on the chosen provider's official webpage. TWOS ships no provider accounts or credentials. A provider may require you to complete ordinary login or a human challenge.
6. For local execution select **Codex** on either side to connect automatically. Install and sign into the official local Codex application beforehand; TWOS uses its supported App Server connection. Account/model availability and charges follow your provider plan.
7. Select a saved local Codex chat. Confirm the original project folder when prompted. Enter sends and Shift+Enter adds a line. If the desktop app still holds the chat, confirm to send text to that client.
8. Open a ChatGPT conversation. Choose **Send to Codex** below a reply and confirm the project and message. Choose **Send to ChatGPT** below the Codex response to return it. Set auto-send separately for each direction.
9. Inspect the returned result and file cards. **Open webpage**, **View file**, **Save as…**, and **Show in Finder** have different purposes. Opening a file does not certify its function.
10. Click **Show Nyra** at the top. Nyra and its resources are already inside TWOS; no second installer, Pets plugin, Python, Node or artwork download is required. Audio starts muted. Read [Nyra operations](USER_GUIDE.en.md).

**End point:** your chosen model connection works, one intended task is visible, and you can find its result. Do not repeat an accepted business task for this guide.

## Optional original local project service

**More / Original TWOS projects** opens the retained local project/account service. It is not a prerequisite for the paired workbench. On its first setup, use the local Owner setup shown by the launcher, authorize a separate workspace, and create the local account. When email delivery is configured for that environment, use **Register**, receive the verification message in your own mailbox, complete verification, then **Log in** with that account. Existing Owners can bind their email without replacing projects. If mail is unavailable, stop the email flow and ask the environment maintainer to configure its approved sender; provider website login is separate. No developer SMTP password is included. [Existing local-project instructions](../LEGACY_OWNER_GUIDE.md) apply only to that mode.

To verify just the installer, run `shasum -a 256 Tianma-Work-OS-1.0.20.dmg` in the download folder. Compare the result with the line for that filename in `SHA256SUMS`.

[English / 简体中文](INSTALL.zh-CN.md)


[Website Open repair](MINIMAL_STATUS_AND_FOCUS.en.md)
