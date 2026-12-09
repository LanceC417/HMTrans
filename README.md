# HMTrans · HM互传

HMTrans 是 macOS 和 HarmonyOS 之间的局域网文件互传与投屏工具。两端在同一局域网内直接连接，不需要账号或云端中转。

- **Mac**：macOS 26 或更高版本，[下载最新 DMG](https://github.com/LanceC417/HMTrans/releases/latest/download/HMTrans.dmg)。
- **HarmonyOS**：在华为应用市场搜索「HM互传」。仓库代码最低支持 HarmonyOS 6.1（API 23）；商店可用版本和机型以商店显示为准。
- **官网**：[hmt.tppc.top](https://hmt.tppc.top/) · [连接排查](https://hmt.tppc.top/connection-help.html) · [隐私政策](https://hmt.tppc.top/privacy.html)。

## 开始使用

1. 让两端接入同一局域网并打开 HMTrans；Mac 需允许「本地网络」访问。
2. 首次连接在 Mac 输入鸿蒙端显示的六位配对码。以后无需因普通断网或切换 Wi‑Fi 重新配对。
3. 在连接页选择文件或文件夹发送；Mac 也支持拖放。用「历史」查看进度、暂停、继续及处理记录。
4. 要投屏，在鸿蒙端向已连接的 Mac 发起并同意系统采集提示。Mac 可使用系统全屏、置顶或停止。

## 文档

- [项目与功能边界](docs/项目说明.md)
- [版本历史](docs/版本历史.md) · [v0.3.6 更新说明](docs/release-notes/v0.3.6.md)
- [Mac 开发与打包](apps/macos/README.md) · [HarmonyOS 开发与签名](apps/harmonyos/README.md)
- [文档索引与维护规则](docs/README.md)

[MIT 许可证](LICENSE)
