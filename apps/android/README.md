# TermRelay Android

原生 Kotlin + Jetpack Compose 远程工作台。本机不执行智能体或终端。当前提供 **公网 P2P 预览版**：浏览器设备配对、发现开启 P2P 的 Mac、浏览工作区和已有会话、查看近期 ACP 对话、发送新任务、在工具支持时回复当前任务、中断任务、核对原操作回执。

未保存地址时自动填入 `wss://termrelay.wqyhomes.com/ws/client-public`。地址仍可编辑，已有配置不会被覆盖。

远程工作台按 Mac 分组。展开设备会依次读取各目录下的会话，点会话直接进入聊天或终端。只有一台 Mac 时默认展开。顶部可刷新设备和会话，右上角齿轮进入设置。会话可按名称和工具搜索，可筛选运行状态。

点设备名称旁的「＋」新建远程窗口，不要求设备已有会话。多个起始目录时在表单内选择，只有一个时自动进入；再选择子目录、工具和可选的新文件夹。设备的「更多」菜单提供各目录的 Git 和快捷任务。

支持时间线的 Mac 提供最近一页和按游标读取更早记录；旧 Mac 仍显示近期节选。聊天保留最新页与当前历史页，各最多 20 条普通记录，不累积所有历史。草稿在当前工作台内按会话保留。连接工作区后，可以用 Mac 上已启用的工具创建会话，支持浏览子目录或新建文件夹。新版 Mac 通过 P2P 返回真实启动路径；旧版只显示明确标注的工作区相对路径，不把工作区名当成目录。聊天输入可加入待办；在「会话操作」可移除待办、提交当前轮次的问答、对远端允许的审批选择仅允许一次或拒绝。创建和会话操作结果未知时只能核对原回执，不自动重发。

工作区和会话可打开 Git（状态、Fetch、逐文件 Diff、暂存、提交、Pull、Push）与快捷任务（运行、查看输出、回答和停止）。Shell 在 Mac 运行，Android 使用离线打包的 xterm.js 交互并按字节增量读取输出。聊天可通过系统文件选择器上传 PNG、JPEG、WebP、PDF、TXT 和 Markdown，单文件最多 20 MiB、每条消息最多 8 个；附件只能随新任务发送，历史图片可查看缩略图。设置可开启免费的 Android 本地任务通知，仅在 App 与当前会话保持连接时生效，不依赖云推送。

完整范围和验收标准见 [Android 开发与验收规格](../../docs/ANDROID_APP_DESIGN.md)。局域网匿名接入、远端工具配置、远端文件预览和跨网自动恢复尚未交付；此版本不代表 A01–A15 全部通过。浏览器未授权前不会发现设备；不需要再勾选 Android 可见工作区。通过 ADB 安装后可在系统「全部应用」找到 TermRelay；主屏幕快捷方式由系统启动器管理。

## 部署前置

1. Server 需要包含 `AndroidDeviceIdentity1795046400000` 迁移与本版本 Web 构建。维护者备份数据库、停旧服务，按 [Server 发布流程](../../docs/SERVER_RELEASE.md)运行迁移并更新 Server/Web；现有公网入口和 Cloudflare 路径不变。首次验证请用隔离环境。
2. 现有支持 Mac P2P 的 Mac 版本无需改码；在要控制的 Mac 上打开「设置 → 跨网连接」，保持连接同一 Server，并准备已打开的 ACP 会话。已配对的 Android 可发现同一 Server 上开启 P2P 的 Mac，包含局域网与公网连接的 Mac。无 TURN 时，不保证所有手机网络都能连通。
3. 手机点击「打开远程工作台 → 发起设备配对 → 打开浏览器授权」，核对配对码。批准后返回 App，它会自动检查授权，也可点击「已批准，立即检查」。未过期的配对在 App 重开后可继续领取。工作台显示 Mac 后，点已有会话继续或点设备旁的「＋」新建。若 Server 未升级，Android 不会降级申请执行端权限。
4. 回滚时停新版服务，再按发布文档撤回该迁移并恢复旧包。回滚会删除 Android 配对和凭据，以免它们在旧 Server 上被识别为执行端；既有 Mac 和掌机凭据不受影响。

## 开发环境

- JDK 17（设置 `JAVA_HOME`）、Android SDK Platform 35、Build Tools 35.0.0 和 Android Platform Tools。
- 设置 `ANDROID_HOME` 指向 SDK，或在本目录的 `local.properties` 设置 `sdk.dir`。macOS 上使用 Android Studio 默认 SDK 时，可设 `export ANDROID_HOME="$HOME/Library/Android/sdk"`。
- Gradle 8.11.1 由本目录的 Wrapper 固定，不需要全局 Gradle。应用最低支持 Android 10（API 29）。
- 根命令使用项目要求的 Node.js 和 pnpm。先在仓库根执行 `pnpm install`，Gradle 从 Web 已锁定的 xterm.js 依赖提取离线终端资源。Android Studio 也可直接打开本目录。

通过 Homebrew 安装 `openjdk@17` 时，可用 `export JAVA_HOME="$(brew --prefix openjdk@17)/libexec/openjdk.jdk/Contents/Home"` 指定 JDK，无需替换系统 Java。

从仓库根执行：

```sh
pnpm android:build
pnpm android:test
pnpm android:lint
```

应用 ID 为 `com.termrelay.android`。调试 APK 位于 `apps/android/app/build/outputs/apk/debug/app-debug.apk`，不用于正式发布；正式签名和发布脚本留待发布阶段。

## 真机验证

```sh
adb devices
SERIAL=your-device-serial
adb -s "$SERIAL" install -r apps/android/app/build/outputs/apk/debug/app-debug.apk
adb -s "$SERIAL" shell am start -W -n com.termrelay.android/.MainActivity
```

将 `SERIAL` 设为目标设备序列号。验证空地址显示错误；填入 `wss://relay.example.com/ws/client-public` 保存，然后强制停止并重新启动，地址应保持不变。此地址仅用于验证配置保存，不是可用服务。验证结束后恢复原有配置（若有），不要在共享设备执行 `pm clear`。

也可在专用测试机上运行 `ANDROID_SERIAL="$SERIAL" apps/android/gradlew -p apps/android :app:connectedDebugAndroidTest`。测试通过 Compose 验证错误反馈、保存和重新打开页面。测试本身恢复原有配置，但 Gradle 的装卸包流程可能清除旧数据，结束后如需继续手测请重新安装调试包。

## 原生通道互操作测试

用已经构建好的 Mac `termrelay-peer` helper（可见 [Mac 发布脚本](../../scripts/build-mac-release.sh)），在两个终端分别运行：

```sh
node scripts/probe-android-peer.mjs apps/mac/.build/peer-transport-arm64/termrelay-peer 37881
```

```sh
adb -s "$SERIAL" reverse tcp:37881 tcp:37881
ANDROID_SERIAL="$SERIAL" apps/android/gradlew -p apps/android :app:connectedDebugAndroidTest \
  -Pandroid.testInstrumentationRunnerArguments.peerFixturePort=37881
adb -s "$SERIAL" reverse --remove tcp:37881
```

这个用例用回环端口交换签名信令；ADB 转发不承载 WebRTC 数据。运行前让手机和 Mac 接入可互通、未开启客户端隔离的网络。业务请求经真实 Android WebRTC ↔ Mac helper DataChannel，覆盖 ACP 回执、Git 大分片、快捷任务、终端偏移和附件引用；Mac 回应为确定性测试数据，不启动 Agent 或执行真实 Git、Shell 和快捷任务。它不替代正式 Server 公网配对或真实 Mac 工作台验收。

调试版连接失败时，可用 `adb -s "$SERIAL" logcat -d -s TermRelayPeer:D` 区分信令握手、远端应答及 ICE 检查。日志只记录阶段、候选类型和连接计数，不打印 SDP、网络地址或凭据。
