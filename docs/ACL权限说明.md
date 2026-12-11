# HM互传 ACL 权限说明

> 适用于从 HarmonyOS v0.3.8（build 23）开始使用的接收目录权限方案。实际发布包版本以 AppScope 配置为准。
> 源码基线：`f36744c`；核对日期：2026-12-10
> 结论：build 23 的权限清单和签名 HAP 都没有声明 `ohos.permission.READ_WRITE_DOWNLOAD_DIRECTORY`；接收目录改用系统保存/目录选择器返回的授权 URI。发布 Profile 与 AGC 审核状态必须在 AGC 控制台核对，本文不把本地检查结果当作 AGC 通过依据。

## 1. 当前权限清单

`apps/harmonyos/entry/src/main/module.json5:14-43` 的 `requestPermissions` 共 7 项，build 23 签名 HAP（`entry/build/default/outputs/default/entry-default-signed.hap`）内的 `module.json` 与源码一致：

| 权限 | SDK 级别 / 授权方式 | 当前用途 | 需要 ACL |
| --- | --- | --- | --- |
| `ohos.permission.INTERNET` | `normal` / `system_grant` | 局域网发现、配对与文件传输 | 否 |
| `ohos.permission.GET_NETWORK_INFO` | `normal` / `system_grant` | 监听网络变化 | 否 |
| `ohos.permission.GET_WIFI_INFO` | `normal` / `system_grant` | 读取 Wi-Fi 信息以显示本机地址 | 否 |
| `ohos.permission.DISTRIBUTED_DATASYNC` | `normal` / `user_grant` | 调用设备管理接口读取设备信息 | 否；首次运行由系统弹窗授权 |
| `ohos.permission.READ_LOCAL_DEVICE_NAME` | `system_basic` / `system_grant` | 读取“设置 > 关于本机”中的用户设备名称 | **是**（`system_basic`，见第 2 节） |
| `ohos.permission.KEEP_BACKGROUND_RUNNING` | `normal` / `system_grant` | 活动传输期间启动数据传输长时任务 | 否 |
| `ohos.permission.FILE_ACCESS_PERSIST` | `normal` / `system_grant` | 持久化用户通过系统选择器授予的接收目录访问权 | **发布 Profile 需包含**（见第 2 节，待 AGC 确认） |

SDK 级别取自 DevEco Studio 自带 HarmonyOS SDK 的 `PermissionDefinitions.json`。`provisionEnable` 对普通权限也为 `true`，不能只凭该字段判断是否需要 ACL。

**已移除**：`ohos.permission.READ_WRITE_DOWNLOAD_DIRECTORY`（`normal` / `user_grant`）。build 23 没有声明该权限，也不应重新加回；原因和处理规则见第 3 节。

## 2. 需要 ACL 的权限

### 2.1 本机设备显示名称

- 权限名：`ohos.permission.READ_LOCAL_DEVICE_NAME`
- SDK 授权方式：`system_basic`、`system_grant`（SDK `since` 20）。
- 用途：读取 HarmonyOS“设置 > 关于本机”中由用户设置的设备显示名称。
- 未生效时的系统行为：设备管理接口可能只返回出厂默认名称（例如 `MatePad Pro`），不会返回用户自定义名称。HM互传不会用默认型号兜底，而会停止发现与连接服务并提示权限未生效。
- 发布要求：发布 Profile 的 `acls.allowed-acls` 必须包含该权限；是否已包含**必须在 AGC 控制台核对**（本机 `marketRelease` 当前引用的 Profile 不是发布类型，不能作为证据）。

### 2.2 用户选定目录的持久授权

- 权限名：`ohos.permission.FILE_ACCESS_PERSIST`。
- SDK 授权方式：`normal`、`system_grant`（SDK `since` 11）。
- 用途：用户通过系统文件选择器选定接收目录后，保存并在下次启动时激活该目录的读写授权（`ReceiveDirectoryService.ets:23-36`、`:100-110`）。
- 发布要求：包内仍声明该权限，发布 Profile 必须包含同名 ACL；历史上上传 AGC 时，发布 Profile 缺少它会出现 `ACL permission consistency` 错误。当前发布 Profile 是否包含**待 AGC 控制台确认**。
- 不要为了规避校验删除清单声明：删除后用户选定目录的持久授权会失效。

## 3. 为什么不再申请 READ_WRITE_DOWNLOAD_DIRECTORY

旧版本曾声明 `ohos.permission.READ_WRITE_DOWNLOAD_DIRECTORY`，用于自行创建并写入 `Download/HMTrans`。当前版本已经改为使用系统保存/目录选择器返回的授权目录，不再直接拼接公共下载目录路径。

### 3.1 当前实现

- 系统 DOWNLOAD 模式目录（首选）：`apps/harmonyos/entry/src/main/ets/services/ReceiveDirectoryService.ets:15-21` 创建 `picker.DocumentSaveOptions`，设置 `pickerMode = picker.DocumentPickerMode.DOWNLOAD`，调用 `DocumentViewPicker.save()`，取返回数组第一项 URI 的 `path`；返回空数组时抛错。代码没有拼接 `/storage/.../Download` 之类的公共路径。
- 候选与回退顺序：`:62-89` 依次尝试“系统 DOWNLOAD 模式返回的目录 → 用户已授权目录（`savedUri`，激活后使用其下 `HMTrans` 子目录，见 `:23-31`）→ 应用私有目录 `${context.filesDir}/HMTrans/Received`”。每个候选都通过 `:38-50` 的 `.hmtrans-write-test` 真实写入探测，写不进去才换下一个；使用非私有目录时 `:92-94` 的 `usesPublicDownloadDirectory()` 为 `true`，设置页据此展示。
- 用户自选目录：`:100-110` 使用 `DocumentSelectMode.FOLDER`、`maxSelectNumber = 1` 选择文件夹，并对返回 URI 调用 `persistPermission`。

### 3.2 SDK 契约

DevEco Studio 自带 SDK 的 `@ohos.file.picker.d.ts` 中：

- `DocumentPickerMode.DOWNLOAD`（约 `:342-361`）说明：下载模式创建的目录只用于保存文件，目录之间没有访问隔离，不建议保存敏感应用数据。
- `DocumentSaveOptions.pickerMode`（约 `:595-599`）说明：`DOWNLOAD` 模式下 `newFileNames`、`defaultFilePathUri`、`fileSuffixChoices` 不生效；`save()` 返回保存文档的 URI。

因此该目录的写权限来自系统选择器的运行时授权，不需要应用再申请 `READ_WRITE_DOWNLOAD_DIRECTORY`。

### 3.3 一致性规则

1. 包内（`module.json5` 与签名 HAP/APP 的 `module.json`）不得出现 `READ_WRITE_DOWNLOAD_DIRECTORY`；出现即视为规则不一致，应先删除声明，而不是去补 Profile。
2. 发布 Profile 若仍残留该 ACL，不应据此事后加回包内声明；是否需要在 AGC 移除**待 AGC 控制台确认**。
3. 历史上“包内声明了该权限但 Profile 未包含”会触发安装或上传校验错误；现在不再声明，也就不存在这一组合。

## 4. 本地包/清单校验

仓库提供 `apps/harmonyos/scripts/check-release-acl.py`，用于在本地核对包内权限清单、版本号和签名 Profile 的 ACL 子集：

```bash
# 在仓库根目录运行；默认优先校验签名 APP，缺少 APP 时校验签名 HAP
python3 apps/harmonyos/scripts/check-release-acl.py

# 只校验包/清单，不校验 Profile（可在 AGC 之前快速回归）
python3 apps/harmonyos/scripts/check-release-acl.py --package-only

# 指定产物 / Profile，或输出 JSON
python3 apps/harmonyos/scripts/check-release-acl.py --artifact path/to/harmonyos-default-signed.app
python3 apps/harmonyos/scripts/check-release-acl.py --profile path/to/release.p7b
python3 apps/harmonyos/scripts/check-release-acl.py --json
```

退出码：`0` 本地可校验项通过；`1` 包/清单/Profile 内容不一致（例如版本落后、出现已移除权限、缺少必需 ACL）；`2` 本地无法完成校验（Profile 缺失、不是 release 类型、无法解析，或产物不存在），需要转到 AGC 控制台核对。

脚本的规则来源与 `ReceiveDirectoryService.ets` 的目录获取方式一致：必需 ACL 为 `READ_LOCAL_DEVICE_NAME` 与 `FILE_ACCESS_PERSIST`；`READ_WRITE_DOWNLOAD_DIRECTORY` 出现在包内会被判为错误；设备类型必须同时包含 `phone` 和 `tablet`；产物版本必须与 `AppScope/app.json5` 一致；Profile 的 `bundle-name` 必须与包一致，且 `type` 必须是 `release`。

发版前必须以当前源码重新构建 APP。旧缓存产物无法通过版本校验，调试 HAP 不能作为市场上传包。

## 5. AGC / 发布 Profile 核对清单

每次提交市场包前，按 AGC 控制台的实际状态重新确认：

| 检查项 | 期望值 | 说明 |
| --- | --- | --- |
| Profile 类型 | `release` | 如果 `marketRelease` 指向的是 `debug` Profile，请换用与原发布证书配套的 `release` Profile |
| `bundle-name` | `com.HMTrans.app` | 与 `AppScope/app.json5` 一致 |
| `allowed-acls` | 包含 `ohos.permission.READ_LOCAL_DEVICE_NAME` | 否则设备名称读取失败，服务停止 |
| `allowed-acls` | 包含 `ohos.permission.FILE_ACCESS_PERSIST` | 缺失时 AGC 上传会报 `ACL permission consistency` |
| `allowed-acls` | 不含 `ohos.permission.READ_WRITE_DOWNLOAD_DIRECTORY` | 包内已不声明；Profile 残留项是否影响审核未验证，建议在 AGC 按需清理 |
| 发布证书 | 沿用原发布证书 `tppc.top` | 不要为更新 ACL 重新生成密钥或证书 |
| AGC ACL 申请记录 | 上述两项 ACL 已获批/在有效期内 | 以 AGC 控制台显示为准 |

检查 Profile 内容（`/path/to/profile.p7b` 替换为实际发布 Profile）：

```bash
openssl smime -inform DER -verify -noverify -in /path/to/profile.p7b 2>/dev/null \
  | grep -o '"allowed-acls":\[[^]]*\]'
```

预期看到的 ACL 为 `READ_LOCAL_DEVICE_NAME` 与 `FILE_ACCESS_PERSIST`；不应要求 `READ_WRITE_DOWNLOAD_DIRECTORY`。

## 6. AGC 申请/更新路径

1. 登录 AppGallery Connect（AGC），进入 HM互传 所属项目与应用。
2. 在项目的“ACL权限”页签核对 `ohos.permission.READ_LOCAL_DEVICE_NAME`、`ohos.permission.FILE_ACCESS_PERSIST` 的申请/获批状态。
3. **不要**再申请 `ohos.permission.READ_WRITE_DOWNLOAD_DIRECTORY`；历史已授予的记录是否保留以 AGC 控制台为准。
4. 在“证书、APP ID 和 Profile > Profile”创建或更新**发布**类型 Profile，绑定原发布证书 `tppc.top`，使 `allowed-acls` 覆盖第 5 节的两项必需 ACL。
5. 下载新的 `.p7b`，更新本机 `marketRelease` 的 Profile 路径（`build-profile.json5` 已被 gitignore，不提交）。
6. 重新构建发布 APP（`assembleApp`），运行第 4 节的校验脚本，再从 AGC 上传。测试 HAP 不能代替应用市场包。

## 7. 用途说明（可复用于 AGC 申请材料）

**设备显示名称**：

> HM互传是一款由用户主动操作的 Mac 与 HarmonyOS 手机/平板局域网文件互传工具。用户在两端看到附近设备后，通过六位配对码确认连接。应用需要读取“关于本机”中的设备显示名称并展示在对方 Mac 上，帮助用户准确识别正在配对和接收文件的物理设备，避免同型号设备之间误连。设备名称仅随局域网发现包发送给同一局域网内运行 HM互传 的设备，不上传云端、不用于广告、账号画像或跨应用跟踪。用户可通过关闭自动发现或卸载应用停止处理。

**接收目录**：

> HM互传在用户主动接收 Mac 发来的文件后，通过 HarmonyOS 系统保存/目录选择器让用户确认接收位置，并且只在系统返回的授权目录（或用户此前通过系统选择器授权、并在设置中指定的目录）下保存完整校验后的文件；用户未选择或授权失效时退回应用私有目录，保证传输可用。应用不扫描或读取与本次传输无关的文件，也不会上传目录内容到云端。

建议一并提交：设备“关于本机”显示用户自定义名称的截图、Mac 端未获权限时仅显示型号的截图、双端六位配对码页面截图，以及隐私政策链接 `https://hmt.tppc.top/privacy.html`。

## 8. 安装/启动异常排查

- **`install sign info inconsistent` 或 `grant request permissions failed (9568289)`**：包内声明了 Profile 未包含的 ACL。核对包内清单应为第 1 节的 7 项（不含 `READ_WRITE_DOWNLOAD_DIRECTORY`），并确认发布 Profile 覆盖第 5 节必需 ACL；不要通过加回已移除权限来“修复”。
- **设备名称显示为出厂型号或服务无法启动**：发布 Profile 未包含 `READ_LOCAL_DEVICE_NAME`，或 ACL 未生效；换用正确签名的发布包，无需回退代码。
- **接收后找不到文件**：确认系统保存/目录选择界面实际返回并写入的目录；设置页会区分“公共目录”与“应用内兜底目录”。具体目录位置和界面样式随系统版本/机型变化，**待真机确认**。

## 9. 正式签名包的手机 / 平板验收清单

以下项目用于验证正式签名包，不能用调试验收或本地 ACL 检查替代。每项记录设备型号、系统版本与操作步骤；需要附日志时须先脱敏。

### 9.1 手机

| 检查项 | 通过标准 | 状态 |
| --- | --- | --- |
| 安装正式包 | 应用信息版本号与构建配置一致 | 待真机确认 |
| 首次接收 | 出现系统保存/目录选择界面，不出现 `READ_WRITE_DOWNLOAD_DIRECTORY` 权限弹窗 | 待真机确认 |
| 接收完成 | 文件出现在系统返回的授权目录，文件管理器可见、可打开 | 待真机确认 |
| 取消选择 | 取消保存/选择后不崩溃，按候选顺序回退到已授权目录或应用私有目录并给出可理解提示 | 待真机确认 |
| 设置页切换目录 | 重启应用后仍可写入所选目录 | 待真机确认 |
| 拒绝授权场景 | 移除/拒绝必要授权时服务停止并提示原因，不静默使用默认设备名称 | 待真机确认 |

### 9.2 平板

| 检查项 | 通过标准 | 状态 |
| --- | --- | --- |
| 安装正式包 | 应用信息版本号与构建配置一致 | 待真机确认 |
| 首次接收 | 出现系统保存/目录选择界面，不出现 `READ_WRITE_DOWNLOAD_DIRECTORY` 权限弹窗 | 待真机确认 |
| 接收完成 | 文件出现在系统返回的授权目录，平板文件管理器可见、可打开 | 待真机确认 |
| 取消选择 | 取消保存/选择后不崩溃并正确回退 | 待真机确认 |
| 多窗口/分屏 | 分屏或悬浮窗下发起接收，目录选择与写入正常 | 待真机确认 |
| 设置页切换目录 | 重启应用后仍可写入所选目录 | 待真机确认 |

## 10. 变更记录

- 2026-12-10：按 build 23 现状重写。删除 `READ_WRITE_DOWNLOAD_DIRECTORY` 的申请要求，改为系统 DOWNLOAD Picker/目录选择器授权说明；明确 `READ_LOCAL_DEVICE_NAME`、`FILE_ACCESS_PERSIST` 的 ACL 要求；AGC 与手机/平板实测项标记为待确认；同步本地校验脚本的用法与退出码。
