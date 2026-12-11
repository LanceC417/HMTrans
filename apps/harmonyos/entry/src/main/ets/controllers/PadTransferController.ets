import { common } from '@kit.AbilityKit'
import { UIUtils } from '@kit.ArkUI'
import { picker } from '@kit.CoreFileKit'
import { DeviceInfo, FileMeta } from '../common/Protocol'
import { formatBytes, nowText } from '../common/Formatters'
import { errorText } from '../common/ErrorText'
import { logFlow } from '../common/TransferLog'
import {
  TransferDirection,
  TransferListItem,
  TransferListItemOptions,
  TransferState,
} from '../models/TransferListItem'
import { ArchiveService, SendableSource } from '../services/ArchiveService'
import { DropUriService } from '../services/DropUriService'
import { OutgoingTransferCallbacks, OutgoingTransferCoordinator } from '../services/OutgoingTransferCoordinator'
import { StagingStorageService } from '../services/StagingStorageService'
import { TcpTransferService } from '../services/TcpTransferService'
import { TransferStateService } from '../services/TransferStateService'
import { TransferStore } from '../persistence/TransferStore'

/** 自动续传退避序列：2s → 5s → 10s → 20s → 30s 封顶，直到任务完成/取消/超次数。 */
const AUTOMATIC_RESUME_DELAYS_MS: Array<number> = [2000, 5000, 10000, 20000, 30000]
const MAX_AUTOMATIC_RESUME_ATTEMPTS: number = 30

/**
 * ArkUI 页面实现的最小桥接接口。控制器负责传输决策，页面仍是响应式界面状态的唯一来源。
 */
export interface PadTransferHost {
  statusText: string
  currentTransfers: Array<TransferListItem>
  historyTransfers: Array<TransferListItem>
  selectedDeviceIds: Array<string>
  selectedDeviceId: string
  deviceId: string
  identityFingerprint: string
  trustedSharedSecrets: Map<string, string>
  activeTransferDeviceIds: Map<string, string>
  connectedDevices: Array<DeviceInfo>
  selectedDevice: DeviceInfo | undefined
  freshDevices: Array<DeviceInfo>

  abilityContext(): common.UIAbilityContext
  localDeviceName(): string
  runOnUi(task: () => void): void
  persistTransferState(immediate?: boolean): void
  updateBackgroundTransferActivity(active: boolean): void
  /**
   * 按当前任务集合重建后台保活与进度通知卡片（force 用于必须立即刷新的终态/启动恢复）。
   * 声明为可选方法：测试替身等轻量 Host 不必关心后台任务；页面实现后即可生效。
   */
  syncBackgroundTransferState?: (force?: boolean) => void
  markManualLiveViewTransfer?: (id: string) => void
  resumeWaitingTransfers(device: DeviceInfo): void
  scheduleWaitingTransferRetry(id: string): void
  confirmCancellation(title: string, message: string): Promise<number>
  showToast(message: string): void
}

export interface HMTDocumentPicker {
  select(options: picker.DocumentSelectOptions): Promise<Array<string>>
}

class SystemDocumentPicker implements HMTDocumentPicker {
  private picker: picker.DocumentViewPicker

  constructor(context: common.UIAbilityContext) {
    this.picker = new picker.DocumentViewPicker(context)
  }

  async select(options: picker.DocumentSelectOptions): Promise<Array<string>> {
    return await this.picker.select(options)
  }
}

/** 协调文件选择、多目标发送与可持久化的任务控制。 */
export class PadTransferController {
  private host: PadTransferHost
  private transferService: TcpTransferService
  private transferStore: TransferStore
  private archiveService: ArchiveService
  private stagingStorageService: StagingStorageService
  private dropUriService: DropUriService
  private transferStateService: TransferStateService
  private outgoingCoordinator: OutgoingTransferCoordinator
  private automaticResumeTimers: Map<string, number> = new Map()
  private automaticResumeAttempts: Map<string, number> = new Map()

  constructor(
    host: PadTransferHost,
    transferService: TcpTransferService,
    transferStore: TransferStore,
    archiveService: ArchiveService,
    stagingStorageService: StagingStorageService,
    dropUriService: DropUriService,
    transferStateService: TransferStateService,
    outgoingCoordinator: OutgoingTransferCoordinator,
  ) {
    this.host = host
    this.transferService = transferService
    this.transferStore = transferStore
    this.archiveService = archiveService
    this.stagingStorageService = stagingStorageService
    this.dropUriService = dropUriService
    this.transferStateService = transferStateService
    this.outgoingCoordinator = outgoingCoordinator
  }

  async selectAndSendFile(): Promise<void> {
    if (this.host.connectedDevices.length === 0) {
      this.host.statusText = '请等待发现并选择 Mac'
      return
    }
    // 选择器可能停留很久，返回后设备已被页面生命周期清理。
    const targets = this.currentSendTargets()
    try {
      const documentPicker = this.createDocumentPicker(this.host.abilityContext())
      const options: picker.DocumentSelectOptions = {}
      if (canIUse('SystemCapability.FileManagement.UserFileService.FolderSelection')) {
        options.selectMode = picker.DocumentSelectMode.MIXED
      }
      const uris = await documentPicker.select(options)
      if (uris.length === 0) {
        this.host.statusText = '未选择文件'
        return
      }
      await this.sendUris(uris, targets)
    } catch (err) {
      this.host.statusText = `发送失败：${errorText(err)}`
      this.host.showToast('无法读取所选文件，请重新选择')
    }
  }

  protected createDocumentPicker(context: common.UIAbilityContext): HMTDocumentPicker {
    return new SystemDocumentPicker(context)
  }

  async sendUris(uris: Array<string>, targets?: Array<DeviceInfo>): Promise<void> {
    const resolvedTargets = targets ?? this.currentSendTargets()
    if (resolvedTargets.length === 0) {
      this.host.statusText = this.host.connectedDevices.length > 1 ? '请至少选择一台接收设备' : '请等待发现并选择 Mac'
      return
    }
    await this.outgoingCoordinator.sendUris(uris, resolvedTargets, this.host.abilityContext(), {
      deviceId: this.host.deviceId,
      deviceName: this.host.localDeviceName(),
      fingerprint: this.host.identityFingerprint,
      sharedSecrets: this.host.trustedSharedSecrets,
    }, this.outgoingCallbacks(true))
  }

  private currentSendTargets(): Array<DeviceInfo> {
    // 同一设备可能因多个网络地址被发现为重复条目；按稳定 ID 去重，避免一次发送生成多条相同任务。
    const seenIds: Array<string> = []
    const devices = this.host.connectedDevices.filter((device: DeviceInfo) => {
      if (seenIds.indexOf(device.deviceId) >= 0) return false
      seenIds.push(device.deviceId)
      return true
    })
    const selectedTargets = devices.filter((device: DeviceInfo) =>
      this.host.selectedDeviceIds.indexOf(device.deviceId) >= 0)
    return selectedTargets.length > 0 ? selectedTargets :
      (devices.length === 1 ? devices : [])
  }

  transferTargetLabel(): string {
    if (this.host.selectedDeviceIds.length > 1) return `${this.host.selectedDeviceIds.length} 台设备`
    if (this.host.selectedDevice) return this.host.selectedDevice.deviceName
    if (this.host.connectedDevices.length === 1) return this.host.connectedDevices[0].deviceName
    if (this.host.connectedDevices.length > 1) return `${this.host.connectedDevices.length} 台设备`
    return ''
  }

  async sendPreparedSource(source: SendableSource, device: DeviceInfo, reuseTransferId?: string,
    groupId?: string, cleanupSource: boolean = true): Promise<boolean> {
    const transferId = reuseTransferId ?? `${Date.now()}-${Math.floor(Math.random() * 100000)}`
    return await this.outgoingCoordinator.sendPrepared(source, device, {
      deviceId: this.host.deviceId,
      deviceName: this.host.localDeviceName(),
      fingerprint: this.host.identityFingerprint,
      sharedSecrets: this.host.trustedSharedSecrets,
    }, this.outgoingCallbacks(), transferId, groupId, cleanupSource)
  }

  handleDrop(event: DragEvent): void {
    try {
      const uris = this.dropUriService.extract(event)
      if (uris.length === 0) {
        this.host.statusText = '拖拽内容没有可读取的文件地址'
        this.host.showToast('拖拽内容没有可读取的文件地址')
        return
      }
      this.sendUris(uris)
    } catch (err) {
      this.host.statusText = `拖拽读取失败：${errorText(err)}`
      this.host.showToast('拖拽读取失败，请改用文件选择或重新拖拽')
    }
  }

  upsertCurrentTransfer(item: TransferListItemOptions): void {
    // 已完成的任务不能再以同一个 id 回到当前列表：同 id 同时出现在当前与历史会让 Repeat
    // 出现重复键（ArkUI 要求键值唯一，否则渲染/顺序异常）。重复的进度/回执回调直接忽略。
    if (this.host.historyTransfers.some((row: TransferListItem) => row.id === item.id)) {
      return
    }
    this.host.currentTransfers = this.transferStateService.upsert(this.host.currentTransfers, item,
      this.host.activeTransferDeviceIds.get(item.id) ?? this.host.selectedDeviceId)
    this.host.persistTransferState(true)
    this.syncBackgroundState(true)
  }

  updateCurrentTransfer(id: string, progress: number, detail: string): void {
    this.transferStateService.updateProgress(this.host.currentTransfers, id, progress, detail)
    this.host.persistTransferState()
    // 节流在 BackgroundTransferService 内完成（>=1s 或进度变化 >=1%），这里只负责同步状态快照。
    this.syncBackgroundState(false)
  }

  toggleTransferPause(item: TransferListItem): void {
    if (item.direction === TransferDirection.Receiving) {
      if (item.state === TransferState.Paused) {
        this.transferService.resumeTransfer(item.id)
        this.markCurrentTransferState(item.id, TransferState.Waiting, '接收已恢复，等待发送端重连')
      } else {
        this.transferService.pauseTransfer(item.id)
        this.markCurrentTransferState(item.id, TransferState.Paused, '接收已暂停，分片已保留')
      }
      return
    }
    if (item.state === TransferState.Waiting) {
      const device = this.matchingDevice(item)
      if (!device) {
        this.host.statusText = `请先重新连接 ${item.peerName}`
        return
      }
      this.host.resumeWaitingTransfers(device)
      return
    }
    if (item.state === TransferState.Paused) {
      this.outgoingCoordinator.resume(item.id)
      this.markCurrentTransferState(item.id, TransferState.Active, '正在继续传输')
    } else {
      this.outgoingCoordinator.pause(item.id)
      this.markCurrentTransferState(item.id, TransferState.Paused, '已暂停网络发送')
    }
  }

  toggleTransferGroup(item: TransferListItem): void {
    const rows = this.host.currentTransfers.filter((row: TransferListItem) => row.groupId === item.groupId)
    const shouldPause = rows.some((row: TransferListItem) => row.state !== TransferState.Paused &&
      row.state !== TransferState.Waiting)
    rows.forEach((row: TransferListItem) => {
      if (shouldPause && row.state !== TransferState.Paused && row.state !== TransferState.Waiting) {
        this.toggleTransferPause(row)
      }
      if (!shouldPause && (row.state === TransferState.Paused || row.state === TransferState.Waiting)) {
        this.toggleTransferPause(row)
      }
    })
  }

  cancelTransfer(item: TransferListItem): void {
    this.clearAutomaticResume(item.id)
    if (item.direction === TransferDirection.Sending) this.outgoingCoordinator.cancel(item.id)
    else this.transferService.cancelTransfer(item.id)
    this.host.activeTransferDeviceIds.delete(item.id)
    this.host.currentTransfers = this.host.currentTransfers.filter((row: TransferListItem) => row.id !== item.id)
    // 取消是同一任务的终态：在原对象上收敛，避免同 id 新对象触发 Repeat 键值复用冻结。
    item.state = TransferState.Cancelled
    item.detail = '用户取消'
    item.timeText = nowText()
    // 取消也是终态：完成时刻在入历史前定格，appendHistory 不会再改写它。
    item.updatedAt = Date.now()
    this.appendHistory(item, item.deviceId.length > 0 ? item.deviceId : this.host.selectedDeviceId)
    this.syncBackgroundState(true)
  }

  confirmCancelTransfer(item: TransferListItem): void {
    this.host.confirmCancellation('取消传输？', '可以保留私有分片以便稍后恢复，或同时删除该任务的可恢复数据。')
      .then((policy: number) => {
        if (policy !== 1 && policy !== 2) return
        this.cancelTransfer(item)
        if (policy === 2) {
          this.deleteRecoverableArtifact(item)
          this.host.showToast('已取消传输并删除可恢复数据')
        } else {
          this.host.showToast('已取消传输，可恢复分片已保留')
        }
      })
  }

  confirmCancelTransferGroup(item: TransferListItem): void {
    const rows = this.host.currentTransfers.filter((row: TransferListItem) => row.groupId === item.groupId)
    this.host.confirmCancellation(`取消整组 ${rows.length} 个任务？`,
      '每台设备的任务会分别取消，可以保留或删除共享的可恢复数据。').then((policy: number) => {
      if (policy !== 1 && policy !== 2) return
      rows.forEach((row: TransferListItem) => {
        this.cancelTransfer(row)
        if (policy === 2) this.deleteRecoverableArtifact(row)
      })
      this.host.showToast(policy === 2 ? `已取消整组 ${rows.length} 个任务并删除可恢复数据`
        : `已取消整组 ${rows.length} 个任务，可恢复分片已保留`)
    })
  }

  deleteRecoverableArtifact(item: TransferListItem): void {
    const stagingRoot = `${this.host.abilityContext().filesDir}/HMTrans/Staging`
    this.stagingStorageService.removeRecursively(`${stagingRoot}/${item.id}.part`)
    this.stagingStorageService.removeRecursively(`${stagingRoot}/${item.id}.meta.json`)
    this.stagingStorageService.removeRecursively(`${stagingRoot}/${item.id}.part.blocks.jsonl`)
    this.stagingStorageService.removeRecursively(`${stagingRoot}/${item.id}-tree`)
    this.stagingStorageService.removeRecursively(`${stagingRoot}/${item.id}-tree.manifest.json`)
    this.stagingStorageService.removeRecursively(`${stagingRoot}/${item.id}-tree.progress.json`)
    const source = item.stagingPath
    if (source && !this.host.currentTransfers.some((row: TransferListItem) => row.stagingPath === source)) {
      this.stagingStorageService.removeRecursively(source)
    }
  }

  markCurrentTransferState(id: string, state: TransferState, detail: string): void {
    logFlow('UI-STATE', `transferId=${id}|state=${state}|detail=${detail}`)
    this.transferStateService.mark(this.host.currentTransfers, id, state, detail)
    this.host.persistTransferState(true)
    this.syncBackgroundState(true)
  }

  /**
   * 用真正开始发送时的完整任务信息补全准备阶段占位任务。
   * 必须原地更新 @Trace 字段：同 id 换新对象不会触发 Repeat/V2 刷新。
   */
  private mergePreparedTransfer(item: TransferListItem, options: TransferListItemOptions): void {
    item.fileName = options.fileName
    item.peerName = options.peerName
    item.fileSize = options.fileSize
    item.fileType = options.fileType
    item.localPath = options.localPath
    item.stagingPath = options.stagingPath
    item.sourceSize = options.sourceSize ?? options.fileSize
    item.sourceFileCount = options.sourceFileCount ?? item.sourceFileCount
    item.groupId = options.groupId ?? item.groupId
    item.updatedAt = Date.now()
  }

  /** 供网络层在「续传尝试同步抛错」后重新排期，避免一次失败就把任务永久停在等待重连。 */
  rescheduleWaitingTransfer(id: string): void {
    this.scheduleAutomaticResume(id)
  }

  /**
   * 「等待重连」必须能自愈，不能只试一次。
   *
   * 旧实现只安排一次 2 秒后的续传：如果那一刻设备恰好不在 freshDevices（发现包丢失、
   * 链路抖动、Mac 正在重启接收服务），候选过滤为空，之后就再也不会重试——任务永久停在
   * 等待重连，只能手动点继续。现在改为退避重试循环，直到任务完成、取消或次数耗尽。
   */
  scheduleAutomaticResume(id: string): void {
    // 只换定时器，不重置退避计数：每次失败都会再次进入这里，计数必须延续。
    this.clearAutomaticResumeTimer(id)
    const attempt = this.automaticResumeAttempts.get(id) ?? 0
    if (attempt >= MAX_AUTOMATIC_RESUME_ATTEMPTS) {
      logFlow('OUT-RESUME-GIVEUP', `transferId=${id}|attempts=${attempt}`)
      // 退避耗尽必须收敛为可见失败，不能把任务永久留在「等待重连」造成假象。
      const item = this.host.currentTransfers.find((row: TransferListItem) => row.id === id)
      if (item && item.state === TransferState.Waiting) {
        const detail = `等待重连已重试 ${attempt} 次仍未成功，请确认 Mac 已开启接收服务后重新发送`
        this.completeTransfer(id, false, detail)
        this.host.statusText = detail
        this.host.showToast('自动重试已耗尽，传输未完成')
      }
      this.automaticResumeAttempts.delete(id)
      return
    }
    const delay = AUTOMATIC_RESUME_DELAYS_MS[Math.min(attempt, AUTOMATIC_RESUME_DELAYS_MS.length - 1)]
    const timer = setTimeout(() => {
      this.automaticResumeTimers.delete(id)
      const item = this.host.currentTransfers.find((row: TransferListItem) => row.id === id)
      if (!item || item.state !== TransferState.Waiting) {
        this.automaticResumeAttempts.delete(id)
        return
      }
      if (this.host.activeTransferDeviceIds.has(id)) {
        // 手动继续/上一轮尝试已经在跑，等它自己收敛，这里只保留下一轮兜底。
        this.scheduleAutomaticResume(id)
        return
      }
      const device = this.matchingDevice(item)
      this.automaticResumeAttempts.set(id, attempt + 1)
      if (!device) {
        // 设备暂时不可见：保持等待并继续退避重试，等它重新出现在附近设备里。
        logFlow('OUT-RESUME-PENDING', `transferId=${id}|attempt=${attempt}`)
        this.scheduleAutomaticResume(id)
        return
      }
      logFlow('OUT-RESUME-AUTO', `transferId=${id}|attempt=${attempt}`)
      this.host.resumeWaitingTransfers(device)
      this.scheduleAutomaticResume(id)
    }, delay)
    this.automaticResumeTimers.set(id, timer)
  }

  /** 页面退出时撤销所有延迟恢复，避免销毁后的回调继续访问页面状态。 */
  clearLifecycleTimers(): void {
    this.automaticResumeTimers.forEach((timer: number) => clearTimeout(timer))
    this.automaticResumeTimers.clear()
    this.automaticResumeAttempts.clear()
  }

  /** 把当前任务集合交给后台服务：连续任务保活与进度通知都由任务状态驱动。 */
  private syncBackgroundState(force: boolean = false): void {
    this.host.syncBackgroundTransferState?.(force)
  }

  completeTransfer(id: string, success: boolean, detail: string, localPath?: string): void {
    this.clearAutomaticResume(id)
    const historyDeviceId = this.host.activeTransferDeviceIds.get(id) ?? this.host.selectedDeviceId
    this.host.activeTransferDeviceIds.delete(id)
    const result = this.transferStateService.complete(this.host.currentTransfers, id, success, detail, localPath,
      historyDeviceId)
    logFlow('UI-COMPLETE', `transferId=${id}|success=${success}|found=${result.historyItem !== undefined}|detail=${detail}`)
    this.host.currentTransfers = result.current
    if (result.historyItem) this.appendHistory(result.historyItem, historyDeviceId)
    // 完成/失败是终态：立即收敛后台保活与通知，不能再等节流窗口。
    this.syncBackgroundState(true)
  }

  appendHistory(item: TransferListItem, deviceId: string): void {
    if (deviceId.length === 0) return
    this.host.historyTransfers = this.transferStateService.appendHistory(this.host.historyTransfers, item, deviceId)
    this.host.persistTransferState(true)
  }

  historyDeviceIdForIncoming(meta: FileMeta): string {
    if (meta.senderDeviceId && meta.senderDeviceId.length > 0) return meta.senderDeviceId
    return this.host.selectedDeviceId
  }

  async markReceivedFilePublished(transferId: string, _fileName: string, path: string): Promise<void> {
    // 把真实发布路径带回历史记录：完成回调里 localPath 已写入，这里也把路径放进前缀，
    // 旧记录或 localPath 缺失时展示层仍能解析出 Download/HMTrans，不再只说“下载目录”。
    this.updateHistoryDetail(transferId, path.length > 0 ? `已保存到 ${path}` : '已保存到接收目录')
  }

  updateHistoryDetail(id: string, detailPrefix: string): void {
    this.host.historyTransfers = this.transferStateService.updateHistory(this.host.historyTransfers, id, detailPrefix)
    this.host.persistTransferState(true)
  }

  progressDetail(id: string, current: number, total: number): string {
    if (total <= 0) return TransferState.Active
    const matched = this.host.currentTransfers.filter((row: TransferListItem) => row.id === id)
    const startedAt = matched.length > 0 ? matched[0].startedAt : Date.now()
    const speed = current / Math.max((Date.now() - startedAt) / 1000, 0.15)
    return `${formatBytes(current)} / ${formatBytes(total)} · ${formatBytes(speed)}/s`
  }

  private outgoingCallbacks(userInitiated: boolean = false): OutgoingTransferCallbacks {
    return {
      onStatus: (value: string) => {
        this.host.statusText = value
        this.refreshOutgoingUi()
      },
      onBegin: (options: TransferListItemOptions, deviceId: string) => {
        if (userInitiated) this.host.markManualLiveViewTransfer?.(options.id)
        this.host.activeTransferDeviceIds.set(options.id, deviceId)
        const existing = this.host.currentTransfers.find((item: TransferListItem) => item.id === options.id)
        if (existing) {
          // 准备阶段只是占位任务（只有名字）；真正开始发送时必须补齐 stagingPath、
          // 真实大小与源统计，否则「等待重连」后的自动续传找不到暂存源，任务会永久卡住。
          this.mergePreparedTransfer(existing, options)
          this.markCurrentTransferState(options.id, TransferState.Preparing, '正在协商断点')
        } else {
          options.timeText = nowText()
          this.upsertCurrentTransfer(options)
        }
        this.refreshOutgoingUi()
      },
      onProgress: (id: string, current: number, total: number) => {
        // 收到真实字节进度说明连接已恢复，重置自动续传的退避计数。
        this.automaticResumeAttempts.delete(id)
        const progress = total > 0 ? Math.floor(current / total * 100) : 100
        this.updateCurrentTransfer(id, progress, this.progressDetail(id, current, total))
        this.refreshOutgoingUi()
      },
      onComplete: (id: string) => {
        this.completeTransfer(id, true, '发送完成')
        this.refreshOutgoingUi()
      },
      onPermanentFailure: (id: string, detail: string) => {
        this.host.statusText = `发送失败：${detail}`
        this.transferStore.recordDiagnostic('TRN-SEND-001', detail, id).catch(() => {})
        this.completeTransfer(id, false, `发送失败：${detail}`)
        this.refreshOutgoingUi()
      },
      onWaiting: (id: string, detail: string) => {
        this.host.activeTransferDeviceIds.delete(id)
        this.transferStore.recordDiagnostic('TRN-SEND-INT', detail, id).catch(() => {})
        const message = detail.length > 0 ? `等待重连：${detail}` : '连接中断，已保存断点'
        this.markCurrentTransferState(id, TransferState.Waiting, message)
        this.scheduleAutomaticResume(id)
        this.refreshOutgoingUi()
      },
      // 发送/准备阶段的起止不再用独立引用计数：任务状态（准备中/传输中）已经是唯一事实来源，
      // 连续任务由 syncBackgroundState 统一驱动，避免 onActivity 与任务状态两套计数互相泄漏。
      onActivity: (_active: boolean) => this.syncBackgroundState(true),
      onPreparationFailure: (options: TransferListItemOptions, deviceId: string, detail: string) => {
        this.host.activeTransferDeviceIds.set(options.id, deviceId)
        options.timeText = nowText()
        this.upsertCurrentTransfer(options)
        this.completeTransfer(options.id, false, detail)
        this.refreshOutgoingUi()
      },
      onPreparationProgress: (id: string, deviceId: string, status: string) => {
        this.host.activeTransferDeviceIds.set(id, deviceId)
        this.markCurrentTransferState(id, TransferState.Preparing, status)
        this.refreshOutgoingUi()
      },
      onVerifying: (id: string) => {
        this.markCurrentTransferState(id, TransferState.Verifying, 'Mac 正在校验文件')
        this.refreshOutgoingUi()
      },
      onVerified: (id: string) => {
        // 对端成功回执到达即可收敛；后续 ACK/关连接失败不能再改回等待重连。
        this.completeTransfer(id, true, '发送完成，Mac 校验通过')
        this.refreshOutgoingUi()
      },
      isSourceReferenced: (path: string) => this.host.currentTransfers.some((item: TransferListItem) =>
        item.stagingPath === path),
    }
  }

  private refreshOutgoingUi(): void {
    // 模型先同步迁移，再在 UI 线程刷新 V2 节点。
    this.host.runOnUi(() => UIUtils.flushUIUpdates())
  }

  private clearAutomaticResume(id: string): void {
    this.clearAutomaticResumeTimer(id)
    this.automaticResumeAttempts.delete(id)
  }

  private clearAutomaticResumeTimer(id: string): void {
    const timer = this.automaticResumeTimers.get(id)
    if (timer !== undefined) clearTimeout(timer)
    this.automaticResumeTimers.delete(id)
  }

  /** 恢复任务必须按稳定设备 ID 路由；旧记录仅在设备名称唯一时兼容匹配。 */
  private matchingDevice(item: TransferListItem): DeviceInfo | undefined {
    if (item.deviceId.length > 0) {
      return this.host.freshDevices.find((device: DeviceInfo) => device.deviceId === item.deviceId)
    }
    const legacyMatches = this.host.freshDevices.filter((device: DeviceInfo) => device.deviceName === item.peerName)
    return legacyMatches.length === 1 ? legacyMatches[0] : undefined
  }
}
