# HMTrans

HMTrans（中文名：HM互传）是一个面向 macOS 和华为 MatePad / HarmonyOS 的局域网原文件互传工具。两端在同一 Wi-Fi 下直接发现、连接和传输文件，不经过云端。

## 项目背景

这个工具来自我在做其他项目时遇到的传输困境：Mac 和 MatePad 之间临时传文件、截图、项目素材时，常见方案要么依赖云同步，要么步骤太多，要么不能稳定保留原文件。HMTrans 是一个 vibecoding 产品，目标很明确：把我自己每天常用的 Mac <-> MatePad 统一局域网下互传原始文件链路做顺手。

当前 Mac 发布版为 `v0.3.3`，代码候选版本为 `v0.3.4`（尚未分发）；HarmonyOS 应用市场公开版仍为 `v0.3.0`。`v0.3.4` 把文件夹改为原样直传（不再压缩成 zip），并把连接状态判定从 UDP 发现迁到独立的 TCP 保活通道。项目始终坚持局域网直连，不增加云端和账号系统。

## 功能概览

- 同一 Wi-Fi 下自动发现 macOS 和 HarmonyOS 设备。
- 支持 Mac 拖拽或点击选择文件/文件夹发送，Pad 通过系统选择器选择文件/文件夹发送。
- 支持任意文件类型；双端都支持 `tree-v1` 时文件夹按清单逐条目原样直传，空目录也会保留；对端不支持时回退到应用私有目录临时归档，接收端校验后自动还原，不向用户展示内部 zip 或分片。
- 双端显示当前传输、历史记录、进度、速度、大小、格式和结果。
- 首次连接必须输入对端 180 秒有效的六位配对码；正常覆盖升级会保留应用身份和信任并自动重连，清除应用数据后必须重新配对。
- 支持一对多发送，同一批文件对每台设备维护独立进度、结果和断点。
- 传输使用 TCP 原始文件流，完成后做 SHA-256 校验。
- 支持从 MatePad 发起到 Mac 的加密 H.264 投屏，Mac 使用 VideoToolbox 解码并在独立窗口显示。
- 默认保存到 Mac 的 `~/Downloads/HMTrans` 和 HarmonyOS 的 `Download/HMTrans`。

## 当前界面

双端当前都使用“连接 / 历史 / 设置”三个一级入口；发送区域位于连接页，活动任务与结束记录统一进入历史页。MatePad 从已连接 Mac 设备卡片发起投屏，Mac 自动打开独立观看窗口。

## 开源协议

本项目基于 [MIT License](LICENSE) 开源。

## 版本状态

当前 macOS Release 为 `v0.3.3`，代码候选版本为 `v0.3.4`，HarmonyOS 应用市场版本为 `v0.3.0`。Mac 用户可从 GitHub Release 下载，MatePad 用户可在华为应用市场搜索“HM互传”安装。`v0.3.0` 已加入从 MatePad 发起到 Mac 的单向画面投放；`v0.3.3` 修复切换 Wi-Fi 后已配对设备被要求重新配对的问题，并改用新版 HarmonyOS SDK 构建以覆盖 HarmonyOS 7；`v0.3.4` 汇总其后的累积改动——文件夹原样直传、TCP 保活判定连接、`transfer_ack` 回执收敛终态、弱网存活窗口放宽与局域网体检。

稳定版文件互传包括：

- 引入本地数据库、私有持久临时文件和统一状态机。
- 支持暂停、继续、取消、断点续传、后台传输和进程重启恢复。
- 完成文件才发布到 `Download/HMTrans`，用户默认看不到未完成分片。
- 使用应用自己的隐私弹窗，同意前不启动局域网服务。
- 支持六位配对码、已配对设备、多设备群发和文件夹自动还原。
- 增加任务控制、错误码、诊断信息、记录清理和临时空间管理。
- 重做 Mac 状态栏图标；常驻入口使用系统单色模板，点击直接回到任务中心。
- 治理空闲广播、定时器和 UI 刷新造成的能耗。

对外基础说明与官网目录见 [HMTrans 文档索引](docs/README.md)。个人研发方案、评审、验收和发布过程资料保存在本地 `work/`，不随仓库发布；公开开发基线以源码、测试和 `docs/` 中的基础说明为准。

## v0.3 投屏

`v0.3.0` 在已配对设备之间加入 MatePad 到 Mac 的单向画面投放：Pad 经 HarmonyOS 系统录屏授权后使用原生 H.264 编码，Mac 使用 VideoToolbox 解码并在独立窗口中显示。它用于应用演示和配合 macOS 系统录屏，不把 Pad 作为副屏，也不在 HMTrans 内保存录像。

- 继续使用“连接 / 历史 / 设置”三个一级入口，不新增投屏主 Tab。
- 首版支持画面、横竖屏、全屏、停止、有限重连和诊断。
- 首版不包含声音、触控、键盘、鼠标、内置录制、云端或公网中继。
- 文件传输与投屏使用独立协议和端口；投屏不生成文件历史或临时视频。

已完成版本见 [版本历史](docs/版本历史.md)。

## 系统适配基线

- HarmonyOS 端以 HarmonyOS 6.1.0 / API 23 及以上为目标，不再按 HarmonyOS 5.0 的最低能力设计交互和能力边界。
- HarmonyOS 端优先使用 ArkTS / ArkUI / HarmonyOS 原生能力，包括窗口化/分屏适配、拖拽、沉浸式界面、系统文件能力、后台任务和新系统视觉特性。
- macOS 端以 macOS 26 及以上为目标，优先使用 SwiftUI、AppKit、菜单栏、Dock 拖拽、系统材质、深浅色模式和新系统原生能力。
- 兼容旧系统不是当前优先级；如果某个新系统 API 会明显改善体验，优先按新系统实现，再在文档中说明最低系统要求。

## 当前接收文件位置

- Mac：默认保存到 `~/Downloads/HMTrans`，后续可配置。
- HarmonyOS：支持公共下载目录的设备默认保存到 `Download/HMTrans`；手机等不提供公共下载目录能力的设备在公共目录不可用时回退到应用内接收目录，并在设置中如实标明实际位置。

## 仍需持续回归

- `v0.3.0` 核心投屏流程已通过当前目标 MatePad 与 Mac 真机测试；不同设备、网络和长时间运行仍需持续回归。
- 持续回归应用市场正式包的干净安装与覆盖升级：自有隐私同意完成后再申请下载目录系统授权；拒绝后可从设置重新申请，且发现/发送不被目录授权阻断。
- 使用多 GB 文件验证切后台、短时锁屏、断网重连、应用重启和断点一致性。
- 使用三台真实设备验证 A-B、B-C 已连接而 A-C 未连接时不会错误中继或错误标记连接。
- 使用大量小文件、嵌套文件夹和多个并发接收端记录 CPU、内存、能耗和磁盘峰值。
- HAP 安装依赖匹配的调试或正式签名；设备已有不同签名同包名应用时，系统不会允许直接覆盖。

## 目录结构

```text
HMTrans/
  README.md
  docs/
    README.md
    项目说明.md
    版本历史.md
    ACL权限说明.md
    index.html
    connection-help.html
    privacy.html
    CNAME
    site-assets/
  apps/
    macos/
      Package.swift
      Sources/
        HMTransCore/
        HMTransMacCLI/
        HMTransMacApp/
    harmonyos/
      build-profile.example.json5
      entry/src/main/ets/
        common/
        components/
        controllers/
        models/
        pages/
        persistence/
        services/
```

## Mac 端构建

调试运行：

```sh
swift run --package-path apps/macos HMTransMac
```

打包 `.app`：

```sh
bash apps/macos/scripts/build-app.sh
```

产物位置：

```text
apps/macos/build/HMTrans.app
```

打包 `.dmg`：

```sh
bash apps/macos/scripts/build-dmg.sh
```

产物位置：

```text
apps/macos/build/HMTrans.dmg
```

当前脚本只做 ad-hoc 本地签名：可以生成 `.app` 和 `.dmg`，但因为没有 `Developer ID` 和 Apple notarization，其他 Mac 首次打开时可能出现“无法验证开发者”或安全提醒，用户需要右键 `Open` 或在系统“隐私与安全性”中手动允许。项目不会把 ad-hoc 签名描述成正式开发者签名。

GitHub Release 附件文件名需要固定为 `HMTrans.dmg`，官网直接下载链接依赖这个文件名。

## HarmonyOS 端构建

推荐用 DevEco Studio 打开：

```text
apps/harmonyos
```

命令行构建：

```sh
cd apps/harmonyos
JAVA_HOME=/Applications/DevEco-Studio.app/Contents/jbr/Contents/Home \
PATH=/Applications/DevEco-Studio.app/Contents/jbr/Contents/Home/bin:$PATH \
DEVECO_SDK_HOME=/Applications/DevEco-Studio.app/Contents/sdk \
      /Applications/DevEco-Studio.app/Contents/tools/node/bin/node \
      /Applications/DevEco-Studio.app/Contents/tools/hvigor/hvigor/bin/hvigor.js \
      --no-daemon --mode module -p module=entry@default -p product=default assembleHap
```

产物位置：

```text
apps/harmonyos/entry/build/default/outputs/default/entry-default-signed.hap
apps/harmonyos/entry/build/default/outputs/default/entry-default-unsigned.hap
```

HAP 不能像 APK 一样无条件安装到任意设备。真机安装通常需要 DevEco Studio 调试签名，或使用匹配证书重新签名。
