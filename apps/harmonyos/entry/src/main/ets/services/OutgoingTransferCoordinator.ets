import { humanizeReceiveRejection, isTransferSizeFailure } from './ReceiveLimits'
import { common } from '@kit.AbilityKit'
import { fileNameFromUri, fileTypeLabel } from '../common/Formatters'
import {
  DeviceInfo,
  FileMeta,
  PairingRequest,
  supportsDirectoryTree,
  supportsStreamingTree,
  supportsTreeDedup,
} from '../common/Protocol'
import { TransferDirection, TransferListItemOptions, TransferState } from '../models/TransferListItem'
import { ArchiveService, SendableSource } from './ArchiveService'
import { TcpTransferService, TransferCallbacks, SendFileOptions } from './TcpTransferService'
import { errorText } from '../common/ErrorText'
import { basenameForLog, logFlow } from '../common/TransferLog'
import { AsyncConcurrencyGate } from './AsyncConcurrencyGate'

export interface OutgoingIdentity {
  deviceId: string
  deviceName: string
  fingerprint: string
  sharedSecrets: Map<string, string>
}

export interface OutgoingTransferCallbacks {
  onStatus: (value: string) => void
  onBegin: (options: TransferListItemOptions, deviceId: string) => void
  onProgress: (transferId: string, current: number, total: number) => void
  onComplete: (transferId: string) => void
  onPermanentFailure: (transferId: string, detail: string) => void
  onWaiting: (transferId: string, detail: string) => void
  onActivity: (active: boolean) => void
  onPreparationFailure: (options: TransferListItemOptions, deviceId: string, detail: string) => void
  /** 准备阶段的进度更新，让大目录复制与哈希期间界面有可见状态。 */
  onPreparationProgress: (transferId: string, deviceId: string, status: string) => void
  /** 字节发完、等待对端校验时切换为明确的校验状态。 */
  onVerifying: (transferId: string) => void
  /** 对端已明确回执成功，立即收敛任务状态，不受后续关连接影响。 */
  onVerified: (transferId: string) => void
  isSourceReferenced: (path: string) => boolean
}

/** 让尚未取得并发名额的任务也能立即响应暂停和取消，而不是排队结束后意外发送。 */
class QueuedTransferControl {
  private paused: boolean = false
  private cancelled: boolean = false
  private waiters: Array<() => void> = []

  pause(): void { if (!this.cancelled) this.paused = true }
  resume(): void { this.paused = false; this.releaseWaiters() }
  cancel(): void { this.cancelled = true; this.paused = false; this.releaseWaiters() }
  isCancelled(): boolean { return this.cancelled }

  async checkpoint(): Promise<void> {
    if (this.cancelled) throw new Error('transfer_cancelled')
    if (this.paused) {
      await new Promise<void>((resolve) => this.waiters.push(resolve))
    }
    if (this.cancelled) throw new Error('transfer_cancelled')
  }

  private releaseWaiters(): void {
    const waiters = this.waiters
    this.waiters = []
    waiters.forEach((resolve: () => void) => resolve())
  }
}

/** 每个源文件只准备一次，并在多个接收端间复用；Pad 端并发上限为两个。 */
export class OutgoingTransferCoordinator {
  private transferService: TcpTransferService
  private archiveService: ArchiveService
  private sendGate: AsyncConcurrencyGate = new AsyncConcurrencyGate(2)
  private queuedControls: Map<string, QueuedTransferControl> = new Map()

  constructor(transferService: TcpTransferService, archiveService: ArchiveService) {
    this.transferService = transferService
    this.archiveService = archiveService
  }

  pause(transferId: string): void {
    this.queuedControls.get(transferId)?.pause()
    this.transferService.pauseTransfer(transferId)
  }

  resume(transferId: string): void {
    this.queuedControls.get(transferId)?.resume()
    this.transferService.resumeTransfer(transferId)
  }

  cancel(transferId: string): void {
    this.queuedControls.get(transferId)?.cancel()
    this.transferService.cancelTransfer(transferId)
  }

  cancelAll(): void {
    this.queuedControls.forEach((control: QueuedTransferControl, id: string) => {
      control.cancel()
      this.transferService.cancelTransfer(id)
    })
  }

  async waitForIdle(timeoutMs: number = 3000): Promise<boolean> {
    const deadline = Date.now() + timeoutMs
    while (Date.now() < deadline) {
      if (this.queuedControls.size === 0) return true
      await new Promise<void>((resolve) => setTimeout(resolve, 50))
    }
    return this.queuedControls.size === 0
  }

  async sendUris(uris: Array<string>, targets: Array<DeviceInfo>, context: common.UIAbilityContext,
    identity: OutgoingIdentity, callbacks: OutgoingTransferCallbacks): Promise<void> {
    const groupId = `${Date.now()}-${Math.floor(Math.random() * 100000)}`
    for (let fileIndex = 0; fileIndex < uris.length; fileIndex += 1) {
      const uri = uris[fileIndex]
      let source: SendableSource
      // 大目录的准备阶段要复制并逐文件计算哈希，可能持续数分钟。
      // 必须先建任务再准备，否则用户看到的是「点了完全没反应」。
      const preparingIds = targets.map((_device: DeviceInfo, deviceIndex: number) =>
        `${groupId}-${fileIndex}-${deviceIndex}`)
      logFlow('OUT-SEND-URIS', `groupId=${groupId}|fileIndex=${fileIndex}|uri=${basenameForLog(uris[fileIndex])}|targets=${targets.length}`)
      targets.forEach((device: DeviceInfo, deviceIndex: number) => {
        callbacks.onBegin(this.preparingOptions(uri, device, preparingIds[deviceIndex], groupId), device.deviceId)
      })
      // 准备阶段（复制/枚举，几十 GB 时可达数分钟）也必须持有后台连续任务，
      // 否则用户切到 Mac 或锁屏后应用被冻结，复制进度会停住。
      callbacks.onActivity(true)
      try {
        // 只要有一台目标声明支持目录树直传，就按 tree 准备；否则回退 zip 以兼容旧版本。
        const preferTree = targets.some((device: DeviceInfo) => supportsDirectoryTree(device))
        // 所有目标都支持 tree-v2 时才走「零预哈希」准备；混入旧设备时回退带哈希清单以保持兼容。
        const streamingTree = preferTree &&
          targets.every((device: DeviceInfo) => supportsStreamingTree(device))
        source = await this.archiveService.prepare(uri, context, `${groupId}-${fileIndex}-shared`, preferTree,
          (status: string) => {
            targets.forEach((device: DeviceInfo, deviceIndex: number) => {
              callbacks.onPreparationProgress(preparingIds[deviceIndex], device.deviceId, status)
            })
          }, streamingTree)
      } catch (err) {
        callbacks.onActivity(false)
        targets.forEach((device: DeviceInfo, deviceIndex: number) => {
          const id = preparingIds[deviceIndex]
          const detail = `准备失败：${errorText(err)}`
          logFlow('OUT-PREPARE-FAIL', `transferId=${id}|error=${errorText(err)}`)
          callbacks.onPreparationFailure(this.failureOptions(uri, device, id, groupId, detail), device.deviceId, detail)
        })
        continue
      }
      callbacks.onActivity(false)

      const jobs = targets.map((device: DeviceInfo, deviceIndex: number) => async (): Promise<boolean> => {
        return await this.sendPrepared(source, device, identity, callbacks,
          `${groupId}-${fileIndex}-${deviceIndex}`, groupId, false)
      })
      const results = await Promise.all(jobs.map((job) => job()))
      // 去重比对产生的哈希结果落盘，下次同一文件夹可直接命中，无需重新读盘。
      this.archiveService.saveHashCache()
      const preserve = results.some((value: boolean) => value)
      if (!preserve) this.cleanup(source)
    }
  }

  async sendPrepared(source: SendableSource, device: DeviceInfo, identity: OutgoingIdentity,
    callbacks: OutgoingTransferCallbacks, transferId: string, groupId?: string,
    cleanupSource: boolean = true): Promise<boolean> {
    const queueControl = new QueuedTransferControl()
    this.queuedControls.set(transferId, queueControl)
    logFlow('OUT-PREPARED-BEGIN', `transferId=${transferId}|deviceId=${device.deviceId}|kind=${source.tree !== undefined ? 'tree' : source.isArchive ? 'zip' : 'file'}|size=${source.fileSize}`)
    callbacks.onBegin({
      id: transferId, groupId: groupId ?? transferId, fileName: source.displayName, peerName: device.deviceName,
      direction: TransferDirection.Sending, progress: 0,
      detail: source.tree !== undefined ? '目录树直传，等待发送' :
        (source.isArchive ? '已压缩为 zip，等待发送' : '排队等待传输'),
      state: TransferState.Preparing, timeText: '', startedAt: Date.now(), fileSize: source.fileSize,
      fileType: source.fileType, localPath: source.originalUri, stagingPath: source.uri,
      sourceSize: source.sourceSize, sourceFileCount: source.sourceFileCount,
    }, device.deviceId)
    try {
      await queueControl.checkpoint()
      return await this.sendGate.run(async (): Promise<boolean> => {
        let preserve = false
        // 对端一旦明确回执成功，后续任何异常都只是连接清理问题，不能再改任务状态。
        let verified = false
        const transferCallbacks: TransferCallbacks = {
          onStatus: callbacks.onStatus,
          onProgress: (current: number, total: number) => {
            if (!verified) callbacks.onProgress(transferId, current, total)
          },
          onIncoming: async (_meta: FileMeta) => false,
          onPairingCode: async (_request: PairingRequest) => undefined,
          onPairingEstablished: async (_request: PairingRequest, _sharedSecret: string) => {},
          onTransferActivity: callbacks.onActivity,
          onVerifying: () => {
            if (!verified) {
              logFlow('OUT-STATE-VERIFYING', `transferId=${transferId}`)
              callbacks.onVerifying(transferId)
            }
          },
          onVerified: () => {
            if (verified) return
            verified = true
            logFlow('OUT-STATE-VERIFIED', `transferId=${transferId}`)
            callbacks.onVerified(transferId)
          },
        }
        await queueControl.checkpoint()
        try {
          const sendOptions: SendFileOptions = {
            uri: source.uri,
            host: device.ip,
            port: device.port,
            callbacks: transferCallbacks,
            senderDeviceId: identity.deviceId,
            senderName: identity.deviceName,
            displayName: source.displayName,
            transferId,
            sourceKind: source.isArchive || source.tree !== undefined ? 'folder' : 'file',
            originalSourceName: source.displayName,
            sourceSize: source.sourceSize,
            sourceFileCount: source.sourceFileCount,
            senderFingerprint: identity.fingerprint,
            sharedSecret: identity.sharedSecrets.get(device.deviceId),
            treeVersion: source.tree !== undefined ? source.tree.version : 1,
            // 目录树 + 对端支持内容去重能力时才请求去重；
            // 普通文件/zip 载荷没有清单可比对。
            dedupe: source.tree !== undefined && source.tree.version === 2 &&
              supportsTreeDedup(device),
            hashFile: (path: string): Promise<string> => this.archiveService.hashFileCached(path),
          }
          // 目录树源直接按清单逐条目发送；zip 与单文件仍走原有单载荷通道。
          if (source.tree !== undefined) {
            await this.transferService.sendDirectoryTreeToMac(sendOptions, source.tree)
          } else {
            await this.transferService.sendFileToMac(sendOptions)
          }
          // 发送返回即代表对端已回执校验通过；这里做幂等兜底，正常路径已由 onVerified 收敛。
          if (!verified) {
            logFlow('OUT-FALLBACK-COMPLETE', `transferId=${transferId}`)
            callbacks.onComplete(transferId)
          }
        } catch (err) {
          if (queueControl.isCancelled()) return true
          if (verified) {
            // 成功回执已到达，关连接或 ACK 阶段的异常不应该把任务改回等待重连。
            logFlow('OUT-POST-VERIFIED-ERROR', `transferId=${transferId}|error=${errorText(err)}`)
            return true
          }
          const detail = errorText(err)
          const paused = detail.indexOf('receiver_paused') >= 0
          const permanent = !paused && (detail.indexOf('接收方拒绝') >= 0 || detail.indexOf('hash_mismatch') >= 0 ||
            detail.indexOf('接收方报告失败') >= 0 || detail.indexOf('insufficient_space') >= 0 ||
            detail.indexOf('13900002') >= 0 || detail.indexOf('SRC-MISSING-001') >= 0 || isTransferSizeFailure(detail))
          if (permanent) {
            // 保留私有源文件供用户主动重试，暂存维护服务会在七天后清理。
            preserve = true
            logFlow('OUT-PERMANENT-FAIL', `transferId=${transferId}|error=${detail}`)
            callbacks.onPermanentFailure(transferId, isTransferSizeFailure(detail) ?
              humanizeReceiveRejection(detail) : detail)
          } else {
            preserve = true
            logFlow('OUT-WAITING', `transferId=${transferId}|error=${detail}`)
            callbacks.onWaiting(transferId, detail)
          }
        } finally {
          if (cleanupSource && !preserve && !callbacks.isSourceReferenced(source.uri)) this.cleanup(source)
        }
        return preserve
      })
    } catch (err) {
      if (queueControl.isCancelled()) return true
      throw new Error(errorText(err))
    } finally {
      if (this.queuedControls.get(transferId) === queueControl) this.queuedControls.delete(transferId)
    }
  }

  /** 准备阶段的任务条目：先占位，让用户立刻看到任务在处理。 */
  private preparingOptions(uri: string, device: DeviceInfo, id: string, groupId: string): TransferListItemOptions {
    const name = fileNameFromUri(uri)
    return {
      id, groupId, fileName: name, peerName: device.deviceName,
      direction: TransferDirection.Sending, progress: 0, detail: '正在准备发送内容',
      state: TransferState.Preparing, timeText: '', startedAt: Date.now(), fileSize: 0,
      fileType: this.archiveService.isDirectory(uri) ? '文件夹' : fileTypeLabel(name), localPath: uri,
    }
  }

  private failureOptions(uri: string, device: DeviceInfo, id: string, groupId: string,
    detail: string): TransferListItemOptions {
    const name = fileNameFromUri(uri)
    return { id, groupId, fileName: name, peerName: device.deviceName,
      direction: TransferDirection.Sending, progress: 0, detail,
      state: TransferState.Failed, timeText: '', startedAt: Date.now(), fileSize: 0,
      fileType: this.archiveService.isDirectory(uri) ? '文件夹' : fileTypeLabel(name), localPath: uri }
  }

  private cleanup(source: SendableSource): void {
    if (!source.stagingOwned) return
    try { this.archiveService.removePrepared(source) } catch (_) {}
  }
}
