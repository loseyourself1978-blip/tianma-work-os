# 安装 Tianma Work OS 1.0.20 RC8

最新公开候选版，业务验收尚未通过。

[TWOS 1.0.20 RC8 · 101.75](https://github.com/loseyourself1978-blip/tianma-work-os/releases/tag/v1.0.20-rc.8) · [下载](https://github.com/loseyourself1978-blip/tianma-work-os/releases/download/v1.0.20-rc.8/Tianma-Work-OS-1.0.20.dmg) · [官网](https://shangfuhongtai.top/tianma-work-os/) · [恢复与续聊](AI_TEAM_RECOVERY.zh-CN.md)

在双栏中打开已有的本机 Codex 会话。发一条新消息，等回复完成后便可回到 Codex 桌面端继续。两边沿用同一条记录。若同一路径下换了目录，请核对并重新授权。ChatGPT 的灰色 Tab 建议可以留着，已有草稿和附件会保留。

GitHub asset `915694914` · SHA-256 `efe036b5d518e5764e17d70813f8180fb4f8005bf8f6852996d655fae597a02c` · [`9ef60e707fac43bc5657ebe7cfcbf5e68c62f9aa`](https://github.com/loseyourself1978-blip/tianma-work-os/tree/v1.0.20-rc.8)

升级前结束活动任务并退出 TWOS。请保留群聊和成果目录。打开 DMG 前，将下载文件的 SHA-256 与本候选版的 SHA256SUMS 对照。

[AI Team 群聊、交付文件与验收](AI_TEAM_R2.zh-CN.md)

> **当前控制版：** [单击返回、紧凑任务控制及左右共用 Codex 导航](MINIMAL_STATUS_AND_FOCUS.zh-CN.md)。状态通道保持只读；独立认证控制通道只传递用户主动选定的草稿或动作。旧独立版只读授权不会自动获得控制权。历史版本中仅只读的描述不适用于这个新增控制通道。

TWOS 1.0.20 RC8 / 101.75 · [本次增量](AI_TEAM_R2.zh-CN.md)


适用 TWOS 1.0.20 RC8 / build 101.75；公开下载以对应 GitHub Release 为准，源码、签名、公证及系统覆盖见配套发行回执。

当前仅支持 macOS。Windows 版本开发中，尚无可下载版本。当前 TWOS 包为 Apple Silicon，工程实测为 macOS 27.0.1 / Safari 27.0.1。编译下限不代表所有旧系统都已测试，其他系统请先核对发行支持表。

1. 从对应 GitHub Release 下载 TWOS DMG，保留 manifest 和 SHA256SUMS。工单 ZIP、自动源码压缩包不是安装包。
2. 双击 DMG，将 **Tianma Work OS** 拖入 **Applications / 应用程序**。升级时先完成活动工作并正常退出旧 TWOS，再替换应用。本机环境数据不存放在 App 包内。
3. 推出 DMG，从应用程序启动。按 macOS 正常首次打开提示操作；若出现签名或安全阻止，先看故障排查，不关闭 Gatekeeper。
4. 配对工作台会打开。如先出现启动器，选择 **Window → ChatGPT + Codex**。在工作台顶部直接使用 **语言：简体中文 / Language: English** 选择器切换 TWOS 控件，不会修改供应商网页账户语言。
5. 在选中的 ChatGPT、DeepSeek 或 Claude 官网页面登录自己的账号。TWOS 不内置账号或凭据，正常登录或真人验证由本人完成。
6. 本机执行时在任一侧选择 **Codex** 即自动连接。需事先安装并登录官方本机 Codex 应用；TWOS 使用其受支持的 App Server 连接。可用模型、额度与费用遵循你的供应商计划。
7. 选择已有的本机 Codex 对话。首次使用原项目时，核对目录后确认。按回车续聊，按 Shift+Enter 换行。若桌面端仍持有该对话，可以确认将文字交给原客户端。
8. 打开一个 ChatGPT 对话。点回复下方的「发送到 Codex」，确认项目和消息。要把结果发回原网页，在 Codex 回复下点「发送到 ChatGPT」。两侧可分别勾选自动发送。
9. 查看结果和真实成果卡片。“打开网页”“查看文件”“另存为…”“在 Finder 显示”分别执行对应操作；能打开不等于功能已验收。
10. 点顶部 **显示夜璃 / Show Nyra**。TWOS 已内置 Nyra 和资源，无需第二个安装包、Pets 插件、Python、Node 或联网下载画稿。声音默认静音。详见[操作指南](USER_GUIDE.zh-CN.md)。

**完成结束点：** 指定模型连接可用、目标任务可见、能找到其结果。不要为本指南重做已经接受的业务任务。

## 可选：原本机项目与邮箱账号

“原 TWOS 项目”保留原本机账号和项目服务，不是配对工作台的前置条件。首次使用该模式，按启动器给出的 Owner 初始化入口，授权独立工作区并创建本机账号。环境已配置发信时，点击注册，用自己的邮箱收取验证邮件，完成验证后登录；旧 Owner 可绑定邮箱而保留项目。如果发信未配置，应由环境维护者配置获准的发送服务，不假称已发邮件。供应商网站登录与该本机邮箱账号不同，安装包不包含开发者的发信密码。[原项目指南](../LEGACY_OWNER_GUIDE.md)仅适用于此模式。

如需单独校验安装包，在下载目录运行 `shasum -a 256 Tianma-Work-OS-1.0.20.dmg`，将结果与 `SHA256SUMS` 中该文件名对应的一行逐字比对。

[English / 简体中文](INSTALL.en.md)


[网页打开修复](MINIMAL_STATUS_AND_FOCUS.zh-CN.md)
