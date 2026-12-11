import pasteboard from '@ohos.pasteboard'
import { bundleManager } from '@kit.AbilityKit'
import { deviceInfo } from '@kit.BasicServicesKit'
import { TransferStore } from '../persistence/TransferStore'
import { errorText } from '../common/ErrorText'

export interface PadDiagnosticSnapshot {
  receiverReady: boolean
  discoveryEnabled: boolean
  udpPort: number
  tcpPort: number
  nearbyCount: number
  currentCount: number
  historyCount: number
  status: string
  castPort: number
  castState: string
  castDetail: string
  castFps: number
  castBitrate: number
  castDroppedFrames: number
}

/** 生成支持诊断报告，同时移除 IP 地址和本地路径。 */
export class DiagnosticService {
  async copy(snapshot: PadDiagnosticSnapshot, store: TransferStore): Promise<void> {
    const errors = (await store.recentDiagnosticSummary()).map((value: string) => this.redact(value)).join('\n')
    const report = `HM互传诊断信息
应用版本：${this.applicationVersion()}
系统版本：${deviceInfo.osFullName}
接收服务：${snapshot.receiverReady ? '运行正常' : '已关闭或异常'}
自动发现：${snapshot.discoveryEnabled ? '已开启' : '已关闭'}
UDP/TCP：${snapshot.udpPort}/${snapshot.tcpPort}
发现设备：${snapshot.nearbyCount}
当前任务：${snapshot.currentCount}
历史记录：${snapshot.historyCount}
投屏端口：${snapshot.castPort}
投屏状态：${snapshot.castState}
投屏详情：${this.redact(snapshot.castDetail)}
投屏统计：${snapshot.castFps} fps / ${snapshot.castBitrate} bps / 丢帧 ${snapshot.castDroppedFrames}
最近状态：${this.redact(snapshot.status)}
最近错误：
${errors.length > 0 ? errors : '无'}`
    try {
      await pasteboard.getSystemPasteboard().setData(pasteboard.createData('text/plain', report))
    } catch (err) {
      throw new Error(`诊断信息写入剪贴板失败：${errorText(err)}`)
    }
  }

  /** 真实读取安装包版本，失败时如实显示未知，不再硬编码历史版本号。 */
  private applicationVersion(): string {
    try {
      const info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT)
      const versionName = info.versionName ?? ''
      const versionCode = info.versionCode
      return versionName.length > 0 ? `${versionName} (${versionCode})` : `build ${versionCode}`
    } catch (_) {
      return '未知'
    }
  }

  private redact(value: string): string {
    return value.replace(/\b(?:\d{1,3}\.){3}\d{1,3}\b/g, '<local-ip>')
      // 只匹配标准完整或压缩 IPv6，避免把 20:24:31 之类的时间戳误判成地址。
      .replace(/\b(?:[0-9a-fA-F]{1,4}:){7}[0-9a-fA-F]{1,4}\b/g, '<local-ipv6>')
      .replace(/\b(?:[0-9a-fA-F]{1,4}:){1,7}:(?:[0-9a-fA-F]{1,4}(?::[0-9a-fA-F]{1,4}){0,6})?/g, '<local-ipv6>')
      .replace(/\/(?:Users|data|storage|private|var|sdcard)\/[^\s,;]+/g, '<local-path>')
      // 指纹、SHA-256、配对密钥等长十六进制串一律视为敏感值。
      .replace(/\b[0-9a-fA-F]{32,}\b/g, '<hex>')
  }
}
