# HarmonyOS 端

HarmonyOS 端是 HM互传 的 DevEco / hvigor 工程，用 ArkTS + ArkUI 实现 HarmonyOS 平板、手机、阔折叠设备和 Mac 的原文件互传。

当前 HarmonyOS 代码候选版本为 `v0.3.4`（`versionCode=8`），应用市场公开版仍为 `v0.3.0`。候选版在原有文件互传与 MatePad 到 Mac 投屏基础上，加入手机/阔折叠适配、新图标、接收目录选择、历史批量管理、传输稳定性修复、文件夹 `tree-v1` 原样直传、TCP 保活连接判定与局域网体检。发布前仍需使用正式 Profile/证书生成 APP 包，完成市场安装与覆盖升级验证；公开状态以应用市场显示为准。


## 系统适配基线

- 目标系统为 HarmonyOS 6.1.0 / API 23 及以上。
- 优先使用 ArkTS / ArkUI / HarmonyOS 原生能力，不再按 HarmonyOS 5.0 的最低能力做设计。
- UI 需要适配平板、手机与阔折叠设备的全屏、分屏、小窗、拖拽、沉浸式界面和新系统视觉特性。

## 当前能力

- 首次同意应用自有隐私政策后，再请求下载目录系统授权并启动服务。
- UDP 自动发现 Mac。
- 记住上次连接的 Mac。
- 调用系统文件选择器选择文件或文件夹；只读取用户主动选择的内容。
- 支持拖拽文件发送。
- 支持接收 Mac 发来的文件。
- 接收前弹窗确认，已信任设备自动接收。
- 文件夹在私有 Staging 中归档，接收端校验后自动还原同名文件夹。
- 接收文件只保存到系统下载目录 `Download/HMTrans`；如果下载目录权限不可用或目录不可写，接收服务不会启动。
- 显示当前传输、历史记录、速度、大小、格式、方向和结果。
- 完成后做 SHA-256 校验。
- 支持暂停、继续、取消、断点恢复、一对多发送和按设备查看历史。
- 底部导航使用 HarmonyOS 6.1 `HdsTabs` 的 `IMMERSIVE + EXQUISITE` 原生材质。
- 支持全屏、分屏、横竖屏与浮窗窗口模式，并提供深色资源。

## 技术要点

- UI：ArkUI。
- 语言：ArkTS。
- 网络：UDP 自动发现 + TCP 文件传输。
- 文件选择：系统 Picker。
- 文件保存：未完成内容放应用私有持久目录，校验成功后发布到 `Download/HMTrans`。
- 校验：SHA-256。

## 当前文件

```text
build-profile.example.json5
hvigorfile.ts
entry/src/main/module.json5
entry/src/main/ets/entryability/EntryAbility.ets
entry/src/main/ets/common/Protocol.ets
entry/src/main/ets/components/       页面组件、原生 HdsTabs Dock 和交互弹层
entry/src/main/ets/controllers/      网络/配对、发送与任务控制器
entry/src/main/ets/persistence/      任务、设备、历史和诊断事件
entry/src/main/ets/services/         发现、传输、目录、归档、后台和诊断服务
entry/src/main/ets/pages/Index.ets
entry/src/main/resources/base/       浅色资源和白屏启动资源
entry/src/main/resources/dark/       深色资源
```

## 构建

首次克隆后，先复制本地构建配置：

```sh
cp build-profile.example.json5 build-profile.json5
```

`build-profile.json5` 可能包含本机签名证书路径和密码，已加入 `.gitignore`，不要提交。

市场发行 APP 包（用于上传 AppGallery Connect，不用于 HDC 侧载）：

```sh
cd apps/harmonyos
JAVA_HOME=/Applications/DevEco-Studio.app/Contents/jbr/Contents/Home \
PATH=/Applications/DevEco-Studio.app/Contents/jbr/Contents/Home/bin:$PATH \
DEVECO_SDK_HOME=/Applications/DevEco-Studio.app/Contents/sdk \
  /Applications/DevEco-Studio.app/Contents/tools/node/bin/node \
  /Applications/DevEco-Studio.app/Contents/tools/hvigor/hvigor/bin/hvigor.js \
  --no-daemon -p product=default -p buildMode=release assembleApp
```

绑定测试设备的调试包（DevEco Studio 运行前选择 `development` Product）：

```sh
JAVA_HOME=/Applications/DevEco-Studio.app/Contents/jbr/Contents/Home \
PATH=/Applications/DevEco-Studio.app/Contents/jbr/Contents/Home/bin:$PATH \
DEVECO_SDK_HOME=/Applications/DevEco-Studio.app/Contents/sdk \
  /Applications/DevEco-Studio.app/Contents/tools/node/bin/node \
  /Applications/DevEco-Studio.app/Contents/tools/hvigor/hvigor/bin/hvigor.js \
  --no-daemon --mode module -p module=entry@default -p product=development assembleHap
```

产物：

```text
build/outputs/default/harmonyos-default-signed.app
entry/build/default/outputs/default/entry-default-unsigned.hap
entry/build/default/outputs/default/entry-default-signed.hap
entry/build/development/outputs/default/entry-default-signed.hap
```

上传前运行 `python3 scripts/check-release-acl.py`，核对市场 APP 包与 `marketRelease` 发布 Profile 的 ACL 一致性。新增受限权限后，应先在 AGC 申请并重新生成发布 Profile，再重新打包。
更新已上架应用时，新 Profile 应继续绑定原发布证书；重新生成 `.p12` 或选择新发布证书可能导致旧版无法覆盖升级。更换签名文件后，在 DevEco Studio 的 `Project Structure > Signing Configs` 中重新选择文件、填写原密钥别名和密码，并点击 `Sync Now`，不要手动复制已加密的密码字段。

真机安装建议选择 `development` Product，并在 DevEco Studio 中为目标设备生成包含其 UDID 的调试签名 Profile，再 Run 到设备。Pura X View 在系统中属于 `phone`；仅有 `tablet` 的 HAP 不能安装。`default` 的应用市场签名包不能通过 HDC 侧载。

## 安装失败处理

如果 DevEco 安装时报：

```text
Install Failed: error: failed to install bundle.
error: install sign info inconsistent.
```

说明设备上已经安装过同 bundleName `com.HMTrans.app` 但签名证书不同的版本。应用市场版不能由调试证书直接覆盖，发行证书生成的 `app_gallery` 包也不能通过 HDC 侧载。

- 保留应用市场版：通过 AppGallery Connect 邀请测试、公开测试或正式发布更新。
- 切换到本地调试版：先选择 `development` Product；首次切换需要卸载市场版。`-k` 会请求系统保留用户数据，但切换签名之前仍应备份重要文件。

```sh
hdc shell bm uninstall -n com.HMTrans.app -k
```

然后安装 `entry/build/development/outputs/default/entry-default-signed.hap`。以后只要继续使用 `development` Product，即可直接覆盖调试版。

如果设备上还安装过更名前的旧包，也需要一并卸载；旧包可能继续占用传输端口并把文件保存到旧目录：

```sh
hdc shell bm uninstall -n com.linksc.puresend
```

如果 DevEco 仍然复用旧状态，可在设备上长按 HM互传 图标卸载一次，然后再用 DevEco Studio Run；卸载前先备份应用内的配对关系和未完成传输数据。

## 稳定版实现

- 使用应用自己的隐私弹窗，同意前不启动局域网服务，不再依赖托管隐私确认流程。
- 把 UDP 发现、TCP 接收和下载目录拆成独立状态，局部失败可见、可重试。
- 使用 relationalStore 按记录增量保存设备、任务/历史和诊断事件，未完成文件及恢复元数据保存在私有持久目录。
- 活动传输使用 `dataTransfer` 后台能力和通知；空闲时不持续长时保活。
- 支持暂停、继续、取消、断点续传、进程重启恢复、文件夹还原和多设备任务。
- 移除每秒轮询和向大量硬编码网段持续广播的空闲高耗电行为。
- 正式签名包和应用市场包仍需持续回归首次启动、后台、锁屏、浮窗/竖屏、深色模式、三设备和超大文件。

## v0.3 HarmonyOS 实现

- 用户从已连接 Mac 设备卡片发起投屏，并逐次完成系统屏幕采集授权。
- 设置页可测试 Pad 到 Mac 的实际投屏吞吐、延迟与抖动；测试只发送内存数据。
- 一台 Mac 最多同时接收两台 Pad，双路必须使用不高于 1080P 级 / 30P。
- 使用 HarmonyOS 原生屏幕采集与硬件 H.264 编码，通过独立 HMCS 协议发送到 Mac。
- 支持方向变化、画质策略、会话状态、停止、有限重连和脱敏诊断。
- 投屏不进入文件历史、不生成视频文件，也不改变下载目录授权逻辑。

实现与后续维护以本目录源码、测试、根 README 和 `docs/` 中的公开基础说明为准；个人工作资料不随仓库发布。
