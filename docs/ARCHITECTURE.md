# TermRelay 工程结构与边界

## 目录结构

```text
termrelay/
├── apps/
│   ├── mac/
│   │   ├── Package.swift            # SwiftPM App 与测试入口，不使用 Xcode 工程
│   │   ├── Sources/
│   │   │   ├── AppShell/            # SwiftUI 生命周期、窗口、设置
│   │   │   ├── Terminal/            # SwiftTerm/PTY、输出批处理
│   │   │   ├── Session/             # 会话状态机与进程编排
│   │   │   ├── Remote/              # WebSocket、重连、消息路由
│   │   │   └── Tools/               # CLI 工具适配器
│   │   ├── Tests/
│   │   └── packaging/AppIcon/        # macOS 发布图标，不属于 SwiftPM 源码
│   ├── linux/                       # CLI / headless Agent（Ubuntu / Xubuntu）
│   │   ├── src/                     # TypeScript CLI、服务、Codex stdio、PTY 与协议
│   │   ├── native/                  # 小型 OS 进程归属 / flock supervisor
│   │   ├── tests/                   # Node 合成 Provider、真实 PTY、WebSocket 闭环
│   │   ├── scripts/                 # 包内原生 supervisor 编译
│   │   └── packaging/               # Debian launcher 与 systemd 用户 unit
│   ├── server/
│   │   └── src/
│   │       ├── database/             # TypeORM 配置与显式 migration
│   │       ├── common/               # 环境配置读取与规范 JSON 序列化
│   │       ├── devices/              # 设备状态持久化与查询
│   │       ├── health/               # 存活检查
│   │       ├── realtime/             # /ws/client 与 /ws/web
│   │       └── sessions/             # 工作区、会话与有序事件
│   └── web/
│       └── src/
│           ├── pages/
│           └── router/
├── packages/
│   └── contracts/
│       ├── envelope.schema.json      # 通用信封
│       ├── commands/                 # Server → Mac payload
│       ├── events/                   # Mac → Server payload
│       ├── scripts/                  # 包内 TypeScript / Swift 协议生成器
│       └── generated/                # 仅生成，不手工维护
├── deploy/server/                     # Docker 和本地依赖
├── docs/                              # 当前设计、使用说明和 ADR；archive/ 保存历史设计
├── scripts/                           # 跨包验证、平台发布构建和发布自检
└── dist/termrelay-{mac,linux,server}/   # 发布产物，忽略入库
```

## 代码与工具放置规则

按职责和依赖范围归属，不因为语言或平台不同另设例外：

| 内容 | 放置位置 | 当前例子 |
| --- | --- | --- |
| 应用业务代码、平台运行时和应用测试 | `apps/<应用>/` | Mac SwiftPM、Linux CLI、Server、Web |
| 多应用共享的协议源和生成产物 | `packages/contracts/` | JSON Schema、TypeScript / Swift DTO |
| 仅服务单个包的编译、生成或诊断脚本 | 所属包的 `scripts/` | Linux `build-native.cjs`、Contracts 生成器、Server 联调探针 |
| 仓库级发布构建、发布自检和跨包联调 | 根目录 `scripts/` | `build-*-release.sh`、Linux / Server 事件与远程创建验证 |
| 随应用打包的静态资源 | `apps/<应用>/packaging/` | Mac 图标、Linux launcher 与 systemd unit |
| 服务端部署配置和目标机部署脚本 | `deploy/server/` | Dockerfile、Compose、随离线包分发的 `deploy-release.sh` |
| 当前文档与历史设计 | `docs/`、`docs/archive/` | 架构、ADR、早期 v1.2 设计归档 |

根目录 `package.json` 提供统一命令入口，具体实现仍留在上述职责目录。
`pnpm release:mac`、`pnpm release:linux`、`pnpm release:server` 均调用根目录发布脚本；
`pnpm linux:deb` 仅是 Linux 发布命令的兼容别名，不保留旧位置的脚本副本。
各包 `dist/` 保存编译产物，根目录 `dist/termrelay-*` 保存发布包，不能混用。
普通应用测试保留在各自包内；跨应用验证留在根目录工具中，不让 Linux 测试目录承担 Server 的依赖。
协议解析、进程与本地路径的所有权不因目录整理而迁移。

## 依赖方向

```text
JSON Schema ──generate──> Swift DTO ──> Mac Remote 层
      └──────generate──> TypeScript DTO ──> Server / Web

Web ──HTTP + /ws/web──> Server ──/ws/client──> Mac ──PTY──> AI CLI
                              └─/ws/client──> Linux Agent ──PTY──> Shell
                                                   └─stdio──> Codex App Server
```

约束如下：

1. JSON Schema 是跨语言协议的唯一事实源；`generated` 目录不接受手工业务逻辑。
2. `Session` 不依赖具体 CLI，`Tools` 通过 `CLIToolAdapter` 注入启动策略。
3. 本地终端渲染不依赖网络成功；远端输出走有界批处理和有界 Journal。
4. Web 不直接连接 Mac，不持有工作区真实路径，也不单独部署。
5. Server 只保存工作区不透明 ID；Mac 是本地路径授权的最终裁决者。

Mac 的 `ManagedSession` 只保存会话元数据和历史状态快照；实时状态由
`LocalTerminalSession` / `StructuredSessionCoordinator` 管理，不维护第二套元数据状态机。
Copilot 与 DSH 复用 `Agents/Core/ACPClient.swift` 的 ACP JSON-RPC 通信、请求超时和响应关联；
会话恢复、权限映射、配置和退出流程仍由各自的 Provider runtime 负责。
Codex App Server 使用独立客户端，不与标准 ACP 混用。

普通结构化会话的[分类自动审批](AUTO_APPROVAL_POLICY.md)由设备执行，Server 保存会话策略并向各端同步。
Mac 普通 ACP 会话的纯文本待办由会话所属设备串行派发。Server 持久保存最新队列快照，以版本号拒绝乱序更新，
并将状态同步到 Web 桌面和手机。当前轮次结束后，只要会话可用，设备就按顺序执行下一条待办。空闲时收到的新任务立即执行。
Mac 进程退出导致原会话结束时，旧队列保留在服务端会话记录中，后续会话不会重放旧队列。
`AppSettingsView` 是应用级设置入口，包含连接、工作区、AI 服务和工具凭据；
本地新建会话仍以 ACP 启动智能体，Shell 使用 PTY，远程创建保留 Codex PTY 选项。

Mac 本机与 Web／手机的项目 Git 复用同一个 Git CLI 执行层；
Web 通过 Server 转发 `workspace.git.request` / `workspace.git.result`，只提交设备、Git 访问标识和固定操作。
Mac 从用户选中的工作目录和打开的普通会话发现 Git 工作树。Mac 会话面板固定到会话启动目录发现的工作树，另有可选择目录的独立项目面板。Web 使用会话 ID 匹配当前窗口的 Git 访问记录，包括从远程工作区子目录启动的会话。Mac 按实际启动目录解析工作树根目录，同时保留按仓库根目录发布的工作区记录。
服务端仅在设备连接期间保留打开的项目目录元数据，Diff 按文件请求（上限 128 KiB），不缓存、不进数据库或会话日志。
Mac 对同一工作树串行执行面板操作；同步时重新核对分支和上游，只做快进 Pull 或非强制 Push。
Mac 和 Web 面板打开和手动刷新时先 Fetch，然后读取分支、远端名称和工作区状态；变更操作完成后只刷新本地状态。支持逐文件暂存和取消暂存，以及全部暂存；Commit 前核对分支和已暂存内容。
Git 远端地址、原始错误与凭据留在本机；不支持交互式认证，应先在终端配置凭据助手或 SSH。

工具用量查询沿用现有 Web 访问边界，无需在 Mac 上另行授权。网页手动查询在线 Mac 时，经
`tool.usage.request` / `tool.usage.result` 转发，只返回额度、重置时间及请求计数，不传账户身份或 CLI 凭据，
不写数据库或会话日志。断开设备连接会终止待处理查询。

设备通过现有 WebSocket 登记 Ed25519 公钥，Server 在内存中维护统一的在线 P2P 设备目录。
同一 Server 上的 Mac 和已配对的 Android 可以发现已打开 P2P 的 Mac，局域网和公网连接入口均可参与。
Mac 公布当前工作目录和已打开的本机会话所在目录的工作区 ID 与显示名称。
Mac 私钥保存在 Keychain，掌机私钥保存在权限为 0600 的本地授权文件。
掌机沿用已有的设备配对范围。设备断开连接、被控 Mac 关闭 P2P 或目录移除后，对应路由随之失效。
两端通过本机地址和 STUN 收集 WebRTC ICE 候选地址，直连时使用可达的候选地址。

`peer.signal` 经 Server 转发签名后的 WebRTC offer / answer。Server 按当前发现路由核对角色、公钥、协商 ID 和时效。
每台 Mac 可独立发起对另一台 Mac 的连接并接收入站连接。受控 Mac 在启动随 App 打包的传输进程前检查签名和工作区，
在信令断开、授权撤销或本机移除工作区时关闭对应通道。协商完成后，控制端核对 Data Channel 上的连接应答。
Mac 控制端经 Data Channel 列出工作区的 ACP 和 PTY 会话并创建新会话。各主窗口有自己的控制端连接和会话选择。
ACP 通道分发近期聊天、待办、附件、问答和审批，PTY 通道按字节偏移读取有界输出并发送输入和尺寸。
Git 和快捷任务在被控 Mac 执行。控制端依次拉取大响应的分块，Server 只转发协商信令。
Mac 的会话同步错误在连接状态栏单独显示；只有 Server 连接实际中断时才清空远端设备列表。

Mac 工作台的「本机项目」是独立的 Copilot 模式，不创建普通远端 ACP/PTY 会话。控制端选择目录后，
`MacPeerConnection` 在当前直连内按轮次和调用 ID 路由 `copilot.*` 帧，工具执行器只在控制端启动。
提供 Copilot 的 Mac 在临时空目录运行 CLI，使用本机生成的会话 ID 续聊，通过 stdio MCP 和私有 Unix Socket
将工具请求发回控制端。每条连接同时只绑定一个本机项目，工具串行执行。项目路径不作为路由字段发送。
停止或断线时释放两端辅助进程，操作不自动重放；CLI 历史由 Copilot 管理。

掌机通过 Data Channel 提交 ACP 纯文本或停止指定轮次，继续通过 WSS 同步会话列表、历史、实时输出、审批和问答。
每次读取和新命令都核对工作区授权和本机会话。
被控 Mac 按命令 ID 保留回执。掌机持久化待确认的命令记录，双方都按原 ID 查询未知结果。

Mac 普通 ACP 会话提供实验性的“共享预览与对话”原生面板。
`PreviewSharingController` 负责启动与停止所属 Node helper、校验固定会话 / 设备 / 工作区绑定，
并通过仅 loopback 的管理 API 展示反馈、自动派发排队任务及同步执行状态；会话结束与 App 退出时联动关闭。
`apps/chrome-extension` 中的 helper 提供受限 CONNECT 代理与验收者反馈 API，
App 配置完整项目 URL 与 `direct` / `proxy` 访问方式，配对配置携带 `previewURL` / `accessMode`。
直接访问不修改浏览器代理、不开放预览代理，只授权项目 origin 的反馈；代理访问严格匹配配置中的项目主机，
HTTP / WS 转发、HTTPS / WSS CONNECT 均连接本机原端口，不使用端口允许列表。
插件按需申请项目站点权限并动态注册反馈脚本，后台和 helper 分别验证页面范围；旧配对配置保留原域名兼容。
代理模式凭据意味着对本地全部 TCP 端口的访问，
仅供受信局域网中的可信验收者使用。
反馈执行意图持久化后交给 App，由 App 在绑定 Chat 空闲时自动启动本地 ACP 文字轮次，
不再要求逐条反馈确认，但不改变 Chat 的 AI 工具审批和用户问题策略。
App 将命令关联到 Provider 的真实轮次，通过事件同步运行、等待审批 / 问答及最终完成 / 失败状态；
只有关联轮次成功结束才标记已回复，不强制交验收；未知结果阻止后续派发，重启不重放执行中任务。
插件以网页上下文 AI 对话为入口，不预先划分问答 / 修改模式。提示词按当前消息意图回答，只有明确要求修改才引导改动；历史请求仅作为上下文，不重新授权修改。
App 按轮次与消息 ID 聚合公开答复，经 loopback result 接口保存并由配对接口返回；不回传思考过程或工具输出，回复限制 16000 个 UTF-16 单元，超长到 App 查看。
追问使用可校验的 parentId 关联已完成消息，派发时携带最多 8 条祖先消息的有限文字上下文；不新建会话，不改变 Server 协议。旧的修改验收状态继续兼容，新的已回复状态允许继续对话及可选结果确认。
反馈可附一张用户框选、预览并明确确认的局部 PNG。扩展通过 activeTab 临时权限捕获并裁切，只提交选区，单图 1 MB / 最长边 1600px，编码后图片总存储上限 32 MB。
helper 保存图片，状态轮询只返回尺寸摘要，按需读取受现有配对和租约保护；派发时 App 解码并验证图片，Codex 走原生 image 输入，ACP Provider 仅在宣告 image 能力时发送图片内容块。
同页选择元素或页面上下文不清除已附截图。插件在发送时携带图片数量并验证接收回执；App 派发时再次核对数量，缺图不得降级文字。原生对话面板通过受保护管理端点实际读取、解码并预览图片，明确区别无附件与已接收；这些状态不表示模型视觉理解已通过验收。
不支持图片时明确拒绝，不静默降级，也不新增 Server 图片存储或远程协议；图片发送给绑定 AI Provider 的数据边界与其现有会话一致。
helper 不连接 Server、不直接控制 CLI、不创建外部 AI API 会话。
整个 App 的共享控制器只运行一个绑定，helper 使用可续约的 90 秒独占租约接入一个插件实例；
同一 Chrome Profile 的多页面共用实例 ID。反馈接口和动态代理凭据都校验该连接，
断开 / 过期关闭既有隧道，第二个实例不能抢占；插件约 30 秒续约、页面约 3 秒更新状态。
反馈及凭据留在 Mac 的 Application Support，Server 不增加本地路径或反馈存储。
网页访问、反馈提交和验收均在本机 / 受信局域网内闭环，无需 Server 连接；
App 的公网配对、Server 断线和地址变更不影响共享。浏览器扩展并非现有 Web 应用的新部署方式。
流程与限制见 [Chrome 预览反馈](../apps/chrome-extension/README.md)。

Linux 是独立的本地进程 / 路径所有者，不经过 Mac；也可使用现有
`/ws/client-public` + 设备配对凭据接入。设备注册平台允许 `macOS` 和 `linux`，
存储沿用设备 JSON capabilities，不改变表结构。Linux CLI / 服务使用 TypeScript，
直接依赖生成的 `@termrelay/contracts` 类型 / Schema，不再维护 Python 实现。
按本地启动配置创建 Shell PTY / Codex 结构化会话，握手成功后才公布对应工具。
Codex 原始协议解析在 Linux，不进入 Server / Web；尚不公布快捷任务或 AI API 能力。
node-pty 提供真实 PTY，小型原生 supervisor 通过 Linux subreaper 跟踪并清理后代进程，
同时提供 OS flock 配置锁；Provider 协议解析仍全部在 TypeScript。
发布包按架构携带私有 Node、生产依赖与原生模块，目标机器不需要 Node / Python；
旧 GTK 入口已移除，version 1 headless 配置保持兼容。
边界、内存上限、安装与验收说明见 [`apps/linux/README.md`](../apps/linux/README.md)。

### 已确认的演进方向：无界面 Linux 与通用远程创建

Linux 主线已提供 CLI 管理 + 后台 Agent，不再要求本地 GTK / VTE UI。
沿用现有设备主动出站连接 Server 的拓扑和鉴权、路由、持久化、审批及问答语义，
用户继续通过同一个 Web / 手机入口交互；不新增 Provider 原始 ACP / JSON-RPC 公网入口。
当前 Codex 结构化会话包含轮次、配置、审批和问答映射，部署入口为 systemd 用户服务；
Linux 实机 / 真实 Provider 兼容性验收与完整功能对齐仍待完成。
启动配置不等于远程创建，也不跨重启恢复会话或内存 journal。

远程创建会话应是 macOS / Linux 共用能力：Web 提交目标设备、授权工作区、
工具和模式，Server 校验并路由，设备按自身 Runtime 创建，再统一上报会话及事件。
Mac 新会话同时进入本地 UI；Linux 无本地 UI 也应完成同样的交互闭环。
不改变普通会话与外部 AI API 会话各自的归属、审批和生命周期规则。

现已实现独立的 `/api/session-starts` 创建链路，不能复用“目标会话必须已存在”的命令路由：
工作区发布 `remoteStartAllowed` 和可启动工具 / 模式的 `launchOptions`，旧客户端不公布该列表则不开放。
Mac 在“设置 → 工作区”中逐目录添加或取消授权并保存在本地偏好，与本地新建会话独立；Linux 通过 CLI 配置，缺省均不授权。
Server 新增显式迁移，工作区只持久化能力元数据，`session_starts` 保存创建参数及结果，
不保存工作目录真实路径。Web 提交 UUID 请求 ID，Server 先持久化，再以相同 session ID / command ID
定向发送 `session.start`；PTY 必填尺寸，ACP 不接受尺寸，创建不提交首轮，不允许指定本地路径 / 脚本。
设备检查本地授权、路径、能力和容量后启动，Runtime 就绪才上报 `session.started` 与最终 ACK。
可选的 `subdirectory` 是已有的相对目录；`newFolder` 是要在该目录（或授权根目录）下创建的单个文件夹名。
只有设备会写入磁盘，创建设备端目录时不跟随符号链接、不覆盖已有项；创建请求的幂等参数包含该名称。
Mac PTY 不依赖本地视图出现才启动，ACP / PTY 复用本地会话工厂，并进入原有侧栏；
Linux 支持零启动配置等待远程请求。默认手动审批，不改变外部 AI API 会话语义。
Server / 设备双重去重，相同请求不重投。Server 重启、断线或 60 秒后未知结果只允许查询对账，
不把 ACK 接收当成 Provider 就绪，不自动恢复原进程；迟到的会话注册可将未知状态对账为已创建。
创建结果持久保留以维持幂等，设备内最多保存 4096 个创建去重记录，达到上限明确拒绝，
不会通过淘汰记录来重新执行。使用与目标验收见 [Linux Agent](../apps/linux/README.md#通过-web--手机远程创建)
和 [U-023 / U-024](UBUNTU_APP_TODO.md)。

ACP Web 的工作区 Markdown 文件预览使用独立的 HTTP → Server → Mac WebSocket 请求/响应链路，
不经过 PTY 命令或持久化的会话事件。Server 用会话 ID 路由到设备，只临时转发文件内容；
Mac 同时验证会话、工作区 ID、真实路径边界和文件大小，拒绝工作区外的文件。

Server 的设备端与浏览器端校验器共用 `ProtocolSchemaValidator` 校验信封、版本、格式与 payload schema，
各自保留允许的消息类型、上下文和语义约束，不合并 PTY / ACP 路由。
公网设备网关显式声明自身身份，不依赖类名识别；仍要求设备凭据，且不接收 AI 能力发布。
会话事件去重和 AI 请求指纹共用递归排序的 JSON 序列化，数组顺序保持不变。

## 聊天附件

Mac 拥有附件文件与工作区绑定，Web 仅使用不透明附件 ID。设备注册通过可选的 `chatAttachments`
声明附件能力；未声明的设备不开放上传。HTTP 附件请求经 Server 的受限中转发送到原设备，
每次最多 192 KiB，通过独立 `attachment.request` / `attachment.result` 确认；不写入有序消息 journal。
Mac 校验会话 / 工作区、文件格式与限额后保存副本；轮次只引用已完成附件，消息历史只保存附件元数据。
Codex 图片映射为 `localImage`，ACP 图片按握手能力映射为图片内容块；文档内容由 Mac 提取。
PDFKit、沙箱可读性、缓存与离线删除限制见[聊天附件](CHAT_ATTACHMENTS.md)。

## Codex 集成决策

Codex 的结构化增强直接使用官方 App Server Protocol，不通过 `codex-acp`。Mac App 在本机
通过 stdio JSONL 管理 `codex app-server` 子进程，将原生事件转换成 TermRelay Contract；
Server 和 Web 不解析或透传 Codex 原始 JSON-RPC。所有 CLI（包括 Codex）继续保留 PTY 基础
模式，App Server 不可用或版本不兼容时在 turn 启动前回退到 PTY。

完整组件边界、通信流程、版本策略、实施清单和验收标准见
[`ADR-001-CODEX-APP-SERVER.md`](ADR-001-CODEX-APP-SERVER.md)；通用接口、能力模型、事件、
生命周期和新智能体接入规范见
[`STRUCTURED_AGENT_ADAPTER_DESIGN.md`](STRUCTURED_AGENT_ADAPTER_DESIGN.md)。

## 运行时端口与信任边界

| 入口 | 调用方 | 身份要求 | 能力 |
| --- | --- | --- | --- |
| `/health` | 容器平台 | 局域网限制 | 存活检查 |
| `/api/*` | 浏览器 | 已验证的 Access JWT | 查询和命令 |
| `/ws/web` | 浏览器 | 已验证的 Access JWT | 事件订阅与终端交互 |
| `/ws/client` | Mac App | M0 为受信 LAN；公开试用前增加设备凭据 | 注册、事件与命令 |

“局域网无认证”只能作为单用户、隔离网络下的开发模式。Server 端口若能被访客 Wi-Fi、普通办公网或其他容器访问，攻击者就可能伪造设备或控制终端。

## 状态与持久化原则

- MySQL 保存设备、会话状态、命令幂等键、审批、审计和有限事件元数据；本地使用 `termrelay_dev`，最终部署使用独立的 `termrelay_prod`。
- 高频终端字节流只允许短期保留。S3 使用带 TTL 的 Base64 事件实现首个闭环；进入生产前仍需压缩分块、物理清理和每会话配额。
- `command_id` 在 Server 和 Mac 两侧去重；`session_id + seq` 在 Server 唯一。
- Server 持久记录 ACP 会话是否收到过用户消息；无用户消息的 ACP 会话在结束、设备断联或 Server 启动清理残留会话时，连同事件、命令和审批记录一并永久删除。PTY 和已有用户消息的 ACP 会话保留原有删除流程。
- 重连顺序为：注册 → 汇报每会话最后 ACK → 补传缺口 → 获取状态快照 → 恢复实时流。
- `session.state_version` 使用乐观锁，避免断线补传覆盖新状态。
- Browser 只订阅目标 Session：先通过 HTTP 加载历史，再携带最后 seq 建立 `/ws/web` 订阅；Server 在快照期间缓冲实时事件，浏览器按 seq 去重。
- Web 的 input、resize、interrupt 和 stop 必须携带 `command_id`；Server 验证 Session/Device 归属与在线连接后定向转发，Mac 执行 PTY 操作并以 `command.ack` 返回结果。
- Mac 网络层使用系统 `URLSessionWebSocketTask`，注册成功后才同步工作区/Session；尚未发送的终端批次最多在内存保留 16 MiB，重连并重新声明 Session 后按 seq 发送。

## Mac-owned shortcuts (server slice)

- A registered Mac publishes a full `shortcut.catalog` snapshot (up to 100 entries). The server persists only names, descriptions, opaque workspace IDs, revision and display/confirmation metadata; it never stores shortcut commands, local paths or proxy endpoints.
- Web polls `GET /api/shortcuts` and `GET /api/shortcuts/runs/:runId`. Starting a run uses `POST /api/shortcuts/:id/runs` with a caller-generated UUID `runId`; cancelling uses `POST /api/shortcuts/runs/:runId/cancel`. The server sends `shortcut.run.start` (`runId`, `shortcutId`, `revision`) or `shortcut.run.cancel` (`runId`) only to the registered device.
- A cancel request does not mark a run cancelled: only the Mac's `shortcut.run.update` does. Only server-requested runs have IDs in this API; Mac-local trial runs are not reported to the server. Output is a replacement snapshot bounded to 32768 characters; burst running snapshots coalesce to at most one write per 250 ms per run, while terminal updates flush the latest snapshot immediately. A short run may go directly from `queued` to `succeeded` or `failed`. Terminal runs remain immutable: later updates from the owning device, including delayed `running` messages and duplicate completion reports, are ignored without an App protocol error. Updates for unknown runs or another device still return a conflict. One queued/running run per shortcut is permitted. On disconnect or server restart, active runs transition to `failed` with `连接中断，执行结果未知；请核实后再运行`: this is **not** evidence that the Mac subprocess stopped. They are never automatically retried. Completed runs remain pollable for 30 days after their last update, then are pruned at startup and daily; active runs are not pruned.

## M0 与阶段 0 的分界

阶段 0 已于 2026-09-10 完成核心实机探针，结果见 `docs/MAC_STAGE0_PROBE.md`。以下能力仍需在阶段 1 持续回归：

- SwiftTerm 对中文、组合字符、全屏 TUI、鼠标和 resize 的表现。
- PTY 子进程组的 Ctrl-C、退出和 App 崩溃清理。
- 输出双路分发的延迟、背压和内存上限。
- Codex App Server 协议的版本兼容性；按 ADR-001 实施，任何启动前失败都回退到已验证的纯 PTY。
