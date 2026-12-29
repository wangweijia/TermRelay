# TermRelay

**用手机或浏览器，继续操作电脑上的终端和 AI 编程助手。**

比如：你在 Mac 上让 Codex 写代码，离开电脑后，用手机查看进度、回复问题、批准操作，不用一直守在电脑前。

任务仍在你的电脑上运行，TermRelay 负责把操作界面带到浏览器。

## 能做什么

- 远程使用终端，输入命令、查看输出。
- 与 Codex、GitHub Copilot CLI、DeepSeek DSH 对话。
- Mac 和 Web 的 AI 回复可渲染 `flowchart TD` / `graph TB` 流程图。支持裸文本或 `mermaid` 代码块、矩形节点、链式箭头和连线标签；其他 Mermaid 图形保留为源码。
- Mac 和 Web 都将 AI 回复中的围栏代码块与正文分开显示：保留原始换行，长行可横向滚动。
- AI 需要补充信息时，在「Agent 需要你的回答」卡片选择或填写答案，点「提交回答」继续当前任务。「全部审批」不会代答。Mac 本地、Mac P2P 和桌面网页可在 Codex 运行时用「回复当前任务」补充纯文本；「加入待办」和发送快捷键仍用于排队新任务。回复只发给指定轮次，过期不会自动排队。桌面网页需先升级 Server 再升级 Mac，P2P 需升级两端。手机版保留原有操作。
- 在 Mac 的「设置 → 用量」或 Web／手机的「配置 → 工具用量」查看 Codex 和 GitHub Copilot 账号的剩余额度及重置时间（不是累计 token 数）。Web 查询需更新 Mac App 和 Server，并保持 Mac 在线；无需在 Mac 上另行授权。
- 在 Mac 和 Web / 手机的聊天中添加图片、PDF、TXT、Markdown 文件；详见[聊天附件](docs/CHAT_ATTACHMENTS.md)。
- 在 Mac、Web 和手机查看项目 Git 状态及逐文件 Diff，或执行简单的 Pull / Push。
- 在手机上处理 AI 的审批和提问，可选开启 iPhone 推送。

主要支持 Mac；[Linux 版本](apps/linux/README.md)还在完善中，目前支持 Shell 和 Codex。

## 看起来是什么样

![浏览器中的会话、终端和审批界面](docs/images/web-workbench.jpg)

## 怎么用

你需要一个运行中的服务端，以及电脑上的 TermRelay 客户端。浏览器和手机通过服务端访问电脑上的会话。

### 在 Mac 本机试用

准备 macOS 14+、完整 Xcode 16+（含 Metal 工具链）、Node.js 22+、pnpm（版本见 `package.json`）和 Docker Desktop。要使用哪个 AI 助手，就先安装并配置好对应的 CLI。

```bash
git clone https://github.com/wangweijia/TermRelay.git
cd TermRelay
pnpm install

# 启动服务端，保持运行
docker compose -f deploy/server/compose.dev.yaml up --build
```

另开一个终端，启动 Mac 客户端：

```bash
swift run --package-path apps/mac TermRelay
```

在客户端新建会话，然后打开 **http://localhost:3007**，就能在浏览器中操作。

打包 Mac 客户端可运行 `pnpm release:mac`。多台 Mac 只同步源码，不要同步 `apps/mac/.build`。如果发布时发现缓存引用了已失效的 Metal 编译器路径、但当前编译器可用，发布脚本会清理 SwiftPM 构建产物并重试一次，保留已检出的依赖。
Mac 打包还使用 CMake 3.28+、Ninja 和 OpenSSL 3 构建跨网连接辅助程序。可通过 `OPENSSL_ROOT_DIR` 指定 OpenSSL 安装目录。

个人使用时，打包会在首次需要时创建本地签名证书（macOS 可能要求确认钥匙串操作），以后复用同一张证书，不回退到 ad-hoc 签名。退出旧版再覆盖 `/Applications/TermRelay.app`；从 ad-hoc 版升级可能还要重新授权一次。之后请保留登录钥匙串里的证书和私钥，并保持默认 Bundle ID `com.termrelay.mac`。打包会校验新包是否符合 `/Applications` 或 `~/Applications` 中同 Bundle ID 的正式签名版本的签名要求，不匹配就停止。稳定签名可保留已有的 macOS 授权，不会自动授予新的权限或续期服务端设备授权。

**排查 Mac 启动慢**：打开包含启动计时的新版后，可以从本机统一日志查看最近一次启动：

```bash
/usr/bin/log show --last 10m --style compact --predicate 'subsystem == "com.termrelay.mac" AND category == "Startup"'
```

也可以在启动前运行同一过滤条件的 `/usr/bin/log stream --style compact --predicate 'subsystem == "com.termrelay.mac" AND category == "Startup"'` 实时观察。`total_ms` 从 App 代码开始执行计时，不含系统加载或 `swift run` 编译；`duration_ms` 是该阶段耗时（父子阶段不要相加）。`mainWindow.onAppear` 是 SwiftUI 主窗口出现的回调，不是首帧上屏时刻。日志仅记录阶段名、耗时和队列计数，不记录凭据、文件路径或会话内容。

### Mac 和 Cardputer Zero 跨网直连

在被控 Mac 的「设置 → 跨网连接」打开 P2P。连接同一个 TermRelay Server 的 Mac 可通过任一连接入口发现这台 Mac。例如，家里的 Mac 可使用局域网地址，公司里的 Mac 可使用同一 Server 的公网地址。主窗口左侧展开远端 Mac 后，会话直接显示在设备下。选中远端设备可新建 ACP 或 Shell 会话，选中会话可打开 Git 面板，也可以右键将会话打开到独立窗口。掌机从已配对的设备列表选择 Mac，再打开已有的 ACP 会话。关闭 P2P 后，传入直连会断开，该 Mac 会从 P2P 发现结果中移除。

Mac 的 P2P ACP 聊天窗每次读取最多 20 条普通记录，可在远端 Mac 保留的时间线中翻页。直连每次响应最多 64 KiB，长内容显示摘要。快照优先保留待回答问题及最近一轮的最新思考片段，点击「思考过程」展开查看。分页需升级两端 Mac。

Mac 侧栏「设备与会话」旁的 **+** 在选中「本机」时在当前窗口打开本地新建会话界面，选中远端设备或会话时则打开远端新建会话界面。远端会话、终端输入和 Git 操作在所选远端设备上执行。远端 ACP 使用同一套聊天界面，支持待办、附件、问答、配置及审批。发现设备后，能否建立 WebRTC 直连取决于两端网络的 NAT 和防火墙，目前未配置 TURN 中继。详见 [Cardputer Zero 验收步骤](apps/cardputerzero/README.md#跨网直连)。

点击远端 ACP 回复中的文件链接，可在 App 内只读预览工作区里的 UTF-8 源码、Markdown 和其他常见文本文件，单个文件最多 256 KiB。相对路径按会话的工作目录解析，带行号的链接会跳到对应行。

### 用远端 Copilot 开发本机项目（Mac）

两台 Mac 使用新版 TermRelay（macOS 15+），都安装 Node.js 22+。只在提供 AI 的 Mac 安装并登录 Copilot CLI、打开 P2P。项目所在 Mac 从侧栏连接这台设备的工作区，点击顶部 **本机项目**，选择本机项目文件夹，在弹窗中输入任务，按 ⌘↩ 发送。远端工作区只用于建立连接，不需要放入项目。旧版本或未检测到 Copilot 时不显示入口。

Copilot 可以按需搜索、读取、创建和修改本机项目内的 UTF-8 文本（单文件最多 1 MiB，不跟随符号链接，跳过隐藏文件及部分依赖、构建目录）。修改直接写入本机；文件版本冲突会要求重新读取。`run_tests` 仅运行受限的 Node 内置测试，不提供任意 Shell、包管理器或其他语言的构建命令。可在本机编辑器查看 Git 差异。关闭弹窗、停止会话或断开连接不会撤销修改，也不会自动重试未知结果。

**数据边界**：不会自动克隆或同步仓库。请只在可信设备间使用，选择具体项目而非主目录。提示词、工具读取的内容、补丁和测试输出会经过远端 Copilot 和模型服务，可能进入历史；临时目录不等于零留存。现有远端 ACP 会话、Git 面板和终端仍操作远端项目。

开发验证：在 Mac 上执行 `node apps/mac/scripts/probe-workspace-mcp.mjs`，默认使用临时项目和合成客户端，不调用模型。增加 `--copilot` 会使用真实 CLI。要使用真实 Copilot 和本机两端 WebRTC 进程做联调，执行 `TERMRELAY_PEER_HELPER=/绝对路径/termrelay-peer TERMRELAY_PROBE_PEER_COPILOT=1 pnpm mac:test --filter PeerWorkbenchTransportTests.testDirectChannel`。真实调用可能消耗额度。

### 会话操作

Mac 的「新建会话」窗口可在当前工作目录下「新建文件夹」，创建后会自动选中。网页和手机可选已授权工作区和已有的相对子目录，再填写「新建文件夹」，由新版 Mac 或 Linux 客户端创建并在其中启动会话。只创建一层，不覆盖已有文件或目录，也不沿符号链接创建。如果目录建好后会话启动失败，目录会保留。

手机页面是 `/mobile`。在外网使用前，请按下面的部署文档配置访问保护，**不要把本地开发服务直接暴露到公网**。

桌面网页的左侧会话列表显示所属设备和运行状态；右侧可在「待审批」和当前会话的「待办」之间切换。自动审批配置可点击面板外部或按 Esc 关闭。

Mac 的聊天和终端使用相同的会话工具栏。普通 AI 会话可点「待办」查看正在执行和等待的任务，或删除等待项。任务运行时，可在聊天输入框通过「加入待办」追加纯文本任务。

Mac 本地和远端 ACP 聊天打开时定位最新消息。聊天已在底部时跟随新消息；向上阅读时保留滚动位置，滚回底部或点击「跳到末尾」「有新消息」恢复跟随。命令输出区仍独立手动滚动。

桌面网页的 ACP 聊天默认跟随最新输出。向上滚动可暂停跟随，重连时保留阅读位置；滚回底部或点击「跳到末尾」「有新消息」恢复跟随。

Mac 本地和桌面网页的 ACP 聊天默认显示最近 20 条普通记录，待处理请求单独保留。使用「显示更早消息」或「加载更早记录」向前翻页，「显示较新消息」向后翻页，或点「跳到末尾」返回最新记录。Mac 本地最多显示两页普通记录；桌面网页每个阅读窗口最多保留 40 条时间线记录，同时挂载最多 32 个消息行（含屏幕外预渲染）。长回复或命令输出可展开查看。

Mac 查看 Copilot 历史时每次读取最多 20 条消息，项目调用历史每次读取最多 20 个事件。只有点击「以历史创建新 Copilot 会话」时才会读取最多 1000 条保留事件来构建上下文。请先升级 Server，再升级 Mac 和桌面网页。手机网页与 PTY 终端仍使用原有加载方式。

**项目 Git**：Mac、Web 和手机都可从当前会话的工具栏打开「Git」，操作该会话启动目录所属的仓库。Mac 本机无需连接服务端，也可从窗口的「项目 Git」选择目录；Web／手机需要会话所属的新版 Mac 客户端在线。打开面板和手动刷新会自动 Fetch，并显示本地分支、远端分支和领先／落后数量。可以查看文件状态和逐文件 Diff，逐个暂存或取消暂存、全部暂存，以及提交暂存区中的变更。新文件暂存后即可查看 Diff。Pull 只允许快进，Push 只推送当前分支到已配置的上游。交互式认证和冲突处理可在本机终端完成。

## 详细说明

- [服务端部署](docs/SERVER_RELEASE.md) · [公网访问配置](docs/CLOUDFLARE_ACCESS.md) · [Mac 公网配对](docs/CLOUDFLARE_MAC_CLIENT_AUTH.md)
- [Linux 安装与使用](apps/linux/README.md)
- [Android 开发与真机调试](apps/android/README.md) · [Android 开发与验收规格](docs/ANDROID_APP_DESIGN.md)（公网 P2P 工作台预览）
- [Cardputer Zero 开发与调试](apps/cardputerzero/README.md)：本机执行 `pnpm cardputerzero:build`，掌机运行验证。
- [让其他程序调用电脑上的 AI 助手](docs/AI_SERVICE_SETUP.md)
- [开发环境](docs/ENVIRONMENTS.md) · [项目架构](docs/ARCHITECTURE.md)

目前是适合个人试用的早期项目，尚未指定开源许可证。
