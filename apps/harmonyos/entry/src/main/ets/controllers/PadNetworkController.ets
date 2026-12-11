import { common } from '@kit.AbilityKit'
import { UIUtils } from '@kit.ArkUI'
import { wifiManager } from '@kit.ConnectivityKit'
import {
  DeviceInfo,
  DEVICE_TTL_MS,
  FileMeta,
  PairingRequest,
  supportsStreamingTree,
  UnpairRequest,
  supportsLinkWatch,
  LINK_WATCH_CAPABILITY,
  wifiIpAddress,
} from '../common/Protocol'
import {
  authenticatedUnpairRequest,
  PairingInitiatorSession,
  verifyFileMetaAuthentication,
  verifyUnpairRequest,
} from '../common/PairingSecurity'
import { humanizeReceiveRejection } from '../services/ReceiveLimits'
import {
  humanizePairingRejection,
  humanizePairingRequestError,
  pairRequestExpiredText,
  pairingCodeStillValid,
  pairingConfirmationStatusText,
  pairingConfirmationTimeoutMs,
  pairingFingerprintPrefix,
  pairingRequestEligible,
  pairingRequestRejectedText,
  pairingRequesterDisplayName,
  pairingWaitingText,
} from './PairingConfirmationPolicy'
import { fileTypeLabel, formatBytes, nowText } from '../common/Formatters'
import { errorText } from '../common/ErrorText'
import { logFlow, logWarn } from '../common/TransferLog'
import { TransferDirection, TransferListItem, TransferState } from '../models/TransferListItem'
import { SendableSource } from '../services/ArchiveService'
import { DiscoveryService, DiscoveryStats } from '../services/DiscoveryService'
import { LinkWatchHandle } from '../services/TcpTransferService'
import { DeviceIdentityService } from '../services/DeviceIdentityService'
import { PadNetworkHost } from './PadNetworkHost'

/** 24 秒 = 4 个心跳周期。5 秒心跳配 12 秒 TTL 只要连丢两个包就会掉设备，弱网下会反复闪烁。 */
const DEVICE_PRUNE_INTERVAL_MS: number = 4000
const FILE_AUTHENTICATION_WINDOW_MS: number = 5 * 60 * 1000
const MAX_RECENT_FILE_AUTHENTICATIONS: number = 2048
const RECONNECT_PROBE_DELAYS_MS: Array<number> = [650, 1500, 3000, 5000]

/** 旧协议保留原有弱网容错。协商长连接的设备另有 3.7 秒证据租约。 */
const LINK_PROBE_INTERVAL_MS: number = 5000
const LINK_PROBE_TIMEOUT_MS: number = 1500
const LINK_FAILURE_THRESHOLD: number = 3
const LINK_ALIVE_TTL_MS: number = 30000
const LINK_WATCH_ALIVE_TTL_MS: number = 3700
const LINK_PROBE_STALE_MS: number = 20000
const LINK_PROBE_RESUME_GAP_MS: number = LINK_PROBE_INTERVAL_MS * 4

interface PeerLinkWatch {
  handle?: LinkWatchHandle
  target: DeviceInfo
  confirmed: boolean
}

/** 在页面之外管理接收、发现、在线状态与配对决策。 */
export class PadNetworkController {
  private host: PadNetworkHost
  private deviceIdentityService: DeviceIdentityService = new DeviceIdentityService()
  private recentFileAuthentications: Map<string, number> = new Map()
  private discoveryGeneration: number = 0
  private peerWatches: Map<string, PeerLinkWatch> = new Map()
  private watchVerifiedPeers: Set<string> = new Set()
  private linkLeaseTimers: Map<string, number> = new Map()
  private watchRetryAt: Map<string, number> = new Map()
  private watchTargetIndex: Map<string, number> = new Map()
  private lastVerifiedDiscoveryEndpoint: Map<string, string> = new Map()
  private reconnectTimers: Map<string, number> = new Map()
  private tcpProbeInFlight: Map<string, boolean> = new Map()
  private lastTcpProbeAt: Map<string, number> = new Map()
  /** 保活成功时间。连接状态以它为准，不再依赖 UDP 到达时间。 */
  private linkAliveAt: Map<string, number> = new Map()
  /** 连续保活失败次数。只有达到阈值才允许降级。 */
  private linkFailureStreak: Map<string, number> = new Map()
  private linkProbeInFlight: Map<string, boolean> = new Map()
  /** 每台设备本轮探测的启动时间，用于回收被后台冻结掐断的遗留 in-flight。 */
  private linkProbeStartedAt: Map<string, number> = new Map()
  private linkProbeTokens: Map<string, number> = new Map()
  private nextLinkProbeToken: number = 0
  /** 最近一次保活循环执行时间，用来识别应用被挂起造成的定时器空档。 */
  private lastLinkProbeRunAt: number = 0
  /** 每台设备最近一次发起探测的时间，用于诊断。 */
  private lastLinkProbeAttemptAt: Map<string, number> = new Map()
  /** 上一次推给界面的在线设备集合，避免时间流逝（TTL 到期）不触发 ArkUI 刷新。 */
  private lastPublishedAliveIds: Array<string> = []
  private lastVerifiedIncomingAt: Map<string, number> = new Map()
  private linkProbeTimer?: number

  constructor(host: PadNetworkHost) {
    this.host = host
  }

  beginIncomingTransfer(meta: FileMeta): void {
    const historyDeviceId = this.host.historyDeviceIdForIncoming(meta)
    if (historyDeviceId.length > 0) {
      this.host.activeTransferDeviceIds.set(meta.transferId, historyDeviceId)
    }
    const existing = this.host.currentTransfers.filter((row: TransferListItem) => row.id === meta.transferId)
    if (existing.length > 0) {
      return
    }
    const sourceSummary = meta.sourceKind === 'folder' ?
      `${meta.sourceFileCount ?? 0} 个文件 · 原始 ${formatBytes(meta.sourceSize ?? meta.fileSize)}` :
      formatBytes(meta.sourceSize ?? meta.fileSize)
    // 文件夹在协议里的 fileName 可能是内部 zip 名，历史记录必须展示真实文件夹名与类型。
    const isFolder = meta.sourceKind === 'folder'
    const displayName = isFolder ? (meta.sourceName ?? meta.fileName) : meta.fileName
    this.host.upsertCurrentTransfer({
      id: meta.transferId,
      fileName: displayName,
      peerName: meta.senderName ?? meta.senderPlatform ?? 'Mac',
      direction: TransferDirection.Receiving,
      progress: 0,
      detail: `等待接收 · ${sourceSummary} · 载荷 ${formatBytes(meta.fileSize)}`,
      state: TransferState.Active,
      timeText: nowText(),
      startedAt: Date.now(),
      fileSize: meta.fileSize,
      fileType: isFolder ? '文件夹' : fileTypeLabel(meta.fileName),
      sourceSize: meta.sourceSize ?? meta.fileSize,
      sourceFileCount: meta.sourceFileCount ?? 1,
      deviceId: historyDeviceId,
    })
  }

  // MARK: 接收与发现回调

  /** 与发送路径的刷新约定一致：模型迁移后必须显式刷新 V2 节点，否则界面停留在旧状态。 */
  private refreshReceiveUi(): void {
    this.host.runOnUi(() => UIUtils.flushUIUpdates())
  }

  showIncomingPrompt(meta: FileMeta): Promise<boolean> {
    const sender = meta.senderName ?? meta.senderPlatform ?? '未知设备'
    const displayName = meta.sourceKind === 'folder' ? (meta.sourceName ?? meta.fileName) : meta.fileName
    return this.host.confirmReceive(sender, displayName, formatBytes(meta.fileSize))
  }

  async ensureReceiverAndDiscovery(): Promise<void> {
    if (this.host.localDeviceName().length === 0) {
      this.host.receiverReady = false
      this.host.statusText = '设备名称权限未生效，发现与连接服务未启动'
      await this.host.transferService.stopReceive()
      await this.stopDiscovery()
      return
    }
    const context = this.host.abilityContext()
    if (this.host.receiverEnabled) {
      await this.startReceiver(context)
    } else {
      this.host.receiverReady = false
      await this.host.transferService.stopReceive()
    }
    if (this.host.discoveryEnabled) {
      if (!this.host.discoveryService) {
        await this.restartDiscovery()
      } else {
        this.host.discoveryService.announce().catch(() => {})
      }
    } else {
      await this.stopDiscovery()
    }
  }

  async startReceiver(context: common.UIAbilityContext): Promise<boolean> {
    try {
      // 接收服务必须知道本机设备 ID，否则无法应答对端的连接保活探测。
      this.host.transferService.setLocalDeviceId(this.host.deviceId)
      await this.host.transferService.startReceiver(context, this.host.localTcpPort, {
        onStatus: (value: string) => {
          this.host.runOnUi(() => {
            this.host.statusText = value
            if (value.indexOf('接收服务错误') >= 0) {
              this.host.receiverReady = false
            }
          })
        },
        onProgress: (current: number, total: number, meta?: FileMeta) => {
          // socket 回调回到 ArkTS 运行时；传输模型与持久化不能依赖页面是否正在显示。
          const progressValue = total > 0 ? Math.floor(current / total * 100) : 100
          if (meta) {
            const peerId = meta.senderDeviceId ?? ''
            if (current > 0 && peerId.length > 0 && this.host.isTrusted(peerId) &&
              this.host.identityMatches(peerId, meta.senderFingerprint) &&
              Date.now() - (this.lastVerifiedIncomingAt.get(peerId) ?? 0) >= 1000) {
              const peer = this.host.nearbyDevices.find((device: DeviceInfo) => device.deviceId === peerId) ??
                this.host.persistedDevice(peerId)
              if (peer) {
                // 校验过的入站传输仍有数据时，用实际传输作为连接证据；限制 UI 刷新频率。
                this.lastVerifiedIncomingAt.set(peerId, Date.now())
                this.markLinkAlive(peer)
                this.refreshLinkStateUiIfChanged()
              }
            }
            this.beginIncomingTransfer(meta)
            this.host.updateCurrentTransfer(meta.transferId, progressValue,
              this.host.progressDetail(meta.transferId, current, total))
            this.refreshReceiveUi()
          }
        },
        onReceived: (meta: FileMeta, path: string) => {
          this.host.completeTransfer(meta.transferId, true, `已保存到 ${path}`, path)
          this.refreshReceiveUi()
          this.host.markReceivedFilePublished(meta.transferId, meta.fileName, path).catch((err: Error) => {
            this.host.updateHistoryDetail(meta.transferId, `文件打开索引更新失败：${errorText(err)}`)
          })
        },
        onFailed: (meta: FileMeta, reason: string) => {
          this.host.transferStore.recordDiagnostic(this.errorCodeForReason(reason), reason, meta.transferId).catch(() => {})
          this.host.completeTransfer(meta.transferId, false, this.userMessageForReason(reason))
          this.refreshReceiveUi()
        },
        onInterrupted: (meta: FileMeta, reason: string) => {
          this.host.transferStore.recordDiagnostic('TRN-RECV-INT', reason, meta.transferId).catch(() => {})
          this.host.markCurrentTransferState(meta.transferId, TransferState.Waiting, '连接中断，已保存断点')
          this.refreshReceiveUi()
        },
        onTransferActivity: (active: boolean) => {
          this.host.updateBackgroundTransferActivity(active)
        },
        linkWatchSecret: (deviceId: string): string | undefined => {
          return this.host.isTrusted(deviceId) ? this.host.trustedSharedSecrets.get(deviceId) : undefined
        },
        onLinkWatchPresence: (deviceId: string, present: boolean) => {
          if (present && this.host.isTrusted(deviceId)) {
            this.watchVerifiedPeers.add(deviceId)
            const linked = this.host.nearbyDevices.find((row: DeviceInfo) => row.deviceId === deviceId) ??
              this.host.persistedDevice(deviceId)
            if (linked) this.armLinkLeaseExpiry(linked)
          }
          const hadPresence = this.host.watchReachableDeviceIds.indexOf(deviceId) >= 0
          const verifiedPresence = present && this.host.isTrusted(deviceId)
          const reachable = this.host.watchReachableDeviceIds.filter((id: string) => id !== deviceId)
          this.host.watchReachableDeviceIds = verifiedPresence ? reachable.concat([deviceId]) : reachable
          if (verifiedPresence && !hadPresence && !this.peerWatches.has(deviceId)) {
            // An authenticated incoming Watch is an event to attempt the opposite direction, not a connected label.
            this.watchRetryAt.delete(deviceId)
            this.ensurePeerWatch(deviceId)
          }
          if (!present && hadPresence && !this.isLinkAlive(deviceId) &&
            (this.host.selectedDeviceId === deviceId || this.host.selectedDeviceId.length === 0)) {
            const device = this.host.persistedDevice(deviceId)
            if (device) this.host.statusText = `${device.deviceName} 已离线`
          }
        },
        onLinkPing: (requesterDeviceId: string) => {
          this.host.runOnUi(() => {
            this.markPeerLinkAlive(requesterDeviceId)
          })
        },
        onIncoming: async (meta: FileMeta) => {
          const secret = this.host.trustedSharedSecrets.get(meta.senderDeviceId ?? '') ?? ''
          const authenticated = this.host.identityMatches(meta.senderDeviceId, meta.senderFingerprint) &&
            secret.length === 64 && verifyFileMetaAuthentication(meta, secret) &&
            this.acceptFileAuthentication(meta)
          if (authenticated && this.host.autoReceiveTrustedEnabled) {
            this.host.runOnUi(() => {
              this.beginIncomingTransfer(meta)
              this.host.statusText = `自动接收：${meta.sourceKind === 'folder' ?
                (meta.sourceName ?? meta.fileName) : meta.fileName}`
            })
            return true
          }
          if (authenticated) {
            return await this.showIncomingPrompt(meta)
          }
          this.host.runOnUi(() => {
            this.host.statusText = '已拒绝未配对设备的传输，请先输入六位配对码'
          })
          return false
        },
        onPairingCode: async (request: PairingRequest) => {
          const deviceName = pairingRequesterDisplayName(request.requesterName, request.requesterPlatform)
          // 只有目标身份、安全版本与配对码窗口都匹配时才值得打扰用户。
          if (!pairingRequestEligible(request, this.host.deviceId, this.host.identityFingerprint,
            this.host.pairingSeconds)) {
            this.host.runOnUi(() => {
              this.host.statusText = pairingRequestRejectedText(deviceName)
            })
            return undefined
          }
          const timeoutMs = pairingConfirmationTimeoutMs(this.host.pairingSeconds)
          if (timeoutMs <= 0) {
            this.host.runOnUi(() => {
              this.host.statusText = pairRequestExpiredText(deviceName)
            })
            return undefined
          }
          // 必须由接收方用户显式确认：关闭、拒绝或超时都返回 undefined，绝不返回配对码，
          // 也不会提前写入信任；信任只由 onPairingEstablished（握手成功）建立。
          const presentedCode = this.host.pairingCode
          const outcome = await this.host.confirmPairing(deviceName, request.requesterPlatform,
            pairingFingerprintPrefix(request.requesterFingerprint), timeoutMs)
          if (outcome !== 'approved') {
            this.host.runOnUi(() => {
              this.host.statusText = pairingConfirmationStatusText(deviceName, outcome)
            })
            return undefined
          }
          // 确认期间配对码可能已自动轮换，旧码必须作废而不能继续用于握手。
          if (!pairingCodeStillValid(presentedCode, this.host.pairingCode, this.host.pairingSeconds)) {
            this.host.runOnUi(() => {
              this.host.statusText = pairRequestExpiredText(deviceName)
            })
            return undefined
          }
          return presentedCode
        },
        onPairingEstablished: async (request: PairingRequest, sharedSecret: string) => {
            await this.host.trustDevice(request.requesterDeviceId, request.requesterFingerprint, sharedSecret)
            const pairedDevice: DeviceInfo = {
              app: 'HMTrans',
              version: request.requesterSystemVersion,
              deviceName: request.requesterName,
              platform: request.requesterPlatform,
              ip: request.requesterIP,
              port: request.requesterPort,
              deviceId: request.requesterDeviceId,
              identityFingerprint: request.requesterFingerprint,
            }
            this.host.deviceLastSeenAt.set(pairedDevice.deviceId, Date.now())
            this.host.nearbyDevices = this.host.nearbyDevices
              .filter((item: DeviceInfo) => item.deviceId !== pairedDevice.deviceId)
              .concat([pairedDevice])
            await this.host.rememberDevice(pairedDevice)
            this.host.runOnUi(() => {
              this.selectDevice(pairedDevice)
              this.host.statusText = `已与 ${request.requesterName} 完成安全配对，正在确认连接`
            })
        },
        onUnpair: async (request: UnpairRequest) => {
          const secret = this.host.trustedSharedSecrets.get(request.requesterDeviceId) ?? ''
          const accepted = request.targetDeviceId === this.host.deviceId && secret.length === 64 &&
            this.host.identityMatches(request.requesterDeviceId, request.requesterFingerprint) &&
            verifyUnpairRequest(request, secret)
          if (!accepted) return false
          const device = this.host.nearbyDevices.find((row: DeviceInfo) =>
            row.deviceId === request.requesterDeviceId)
          await this.host.forgetTrustedDevice(
            request.requesterDeviceId,
            `${device?.deviceName ?? '对方设备'} 已解除配对`,
          )
          return true
        },
      }, this.host.receiveDirectory)
      this.host.receiverReady = true
      this.host.statusText = '自动发现和接收服务已开启'
      return true
    } catch (err) {
      this.host.receiverReady = false
      this.host.transferStore.recordDiagnostic('TRN-RECV-001', errorText(err)).catch(() => {})
      this.host.statusText = `接收服务启动失败，可能端口被旧版本占用：${errorText(err)}`
      return false
    }
  }

  private acceptFileAuthentication(meta: FileMeta): boolean {
    const id = meta.authenticationId ?? ''
    if (id.length === 0) return false
    const now = Date.now()
    this.recentFileAuthentications.forEach((seenAt: number, authenticationId: string) => {
      if (now - seenAt > FILE_AUTHENTICATION_WINDOW_MS) this.recentFileAuthentications.delete(authenticationId)
    })
    if (this.recentFileAuthentications.has(id)) return false
    if (this.recentFileAuthentications.size >= MAX_RECENT_FILE_AUTHENTICATIONS) {
      let oldestId: string = ''
      let oldestAt: number = Number.MAX_SAFE_INTEGER
      this.recentFileAuthentications.forEach((seenAt: number, authenticationId: string) => {
        if (seenAt < oldestAt) { oldestAt = seenAt; oldestId = authenticationId }
      })
      if (oldestId.length > 0) this.recentFileAuthentications.delete(oldestId)
    }
    this.recentFileAuthentications.set(id, now)
    return true
  }

  errorCodeForReason(reason: string): string {
    if (reason.indexOf('insufficient_space') >= 0) return 'STO-SPACE-001'
    if (reason.indexOf('hash_mismatch') >= 0) return 'TRN-HASH-001'
    if (reason.indexOf('archive') >= 0 || reason.indexOf('decompress') >= 0) return 'ARC-UNPACK-001'
    if (reason.indexOf('file_too_large') >= 0 || reason.indexOf('tree_too_large') >= 0) return 'TRN-LIMIT-001'
    return 'TRN-RECV-002'
  }

  userMessageForReason(reason: string): string {
    if (reason.indexOf('insufficient_space') >= 0) return '存储空间不足，请清理空间后点击重试'
    if (reason.indexOf('hash_mismatch') >= 0) return '文件校验失败，可由发送端重试'
    if (reason.indexOf('archive') >= 0 || reason.indexOf('decompress') >= 0) return '文件夹归档无效或解压失败'
    return `接收失败：${humanizeReceiveRejection(reason)}`
  }

  async startDiscovery(): Promise<void> {
    if (!this.host.discoveryEnabled || this.host.discoveryService) {
      return
    }
    const service = this.createDiscoveryService()
    this.discoveryGeneration += 1
    const generation = this.discoveryGeneration
    this.host.discoveryService = service
    try {
      const knownTargets = this.host.targetIp.length > 0 ? [this.host.targetIp] : []
      await service.start(this.host.localDeviceName(), this.host.localTcpPort, this.host.discoveryPort,
        this.host.localIp, this.host.networkName,
        this.host.localSystemVersion(), this.host.castPort, {
        onDevice: (device: DeviceInfo) => {
          if (generation !== this.discoveryGeneration || this.host.discoveryService !== service) return
          // 缺少身份指纹的数据包只能视为未验证，不能据此认定已配对设备更换了身份。
          // 只有收到明确且不同的指纹时，才可以撤销本地信任。
          if (this.host.isTrusted(device.deviceId) && device.identityFingerprint &&
            device.identityFingerprint.length > 0 &&
            !this.host.identityMatches(device.deviceId, device.identityFingerprint)) {
            this.forgetLinkState(device.deviceId)
            this.host.trustedDeviceIds = this.host.trustedDeviceIds.filter((id: string) => id !== device.deviceId)
            this.host.trustedFingerprints.delete(device.deviceId)
            this.host.trustedSharedSecrets.delete(device.deviceId)
            this.host.trustedSecurityVersions.delete(device.deviceId)
            this.host.selectedDeviceIds = this.host.selectedDeviceIds.filter((id: string) => id !== device.deviceId)
            this.host.statusText = `设备身份已变化，请重新配对：${device.deviceName}`
            this.host.transferStore.recordDiagnostic(
              'PAIR-IDENTITY-CHANGED', 'stored fingerprint mismatch'
            ).catch(() => {})
          }
          const verifiedPeer = this.host.isTrusted(device.deviceId) &&
            this.host.identityMatches(device.deviceId, device.identityFingerprint)
          if (verifiedPeer && this.usesLinkWatch(device.deviceId) && !supportsLinkWatch(device)) {
            // 缺字段的发现或探测回执不得擦掉已保存的连续保活能力。
            device.transferCapabilities = (device.transferCapabilities ?? []).concat([LINK_WATCH_CAPABILITY])
          }
          this.host.deviceLastSeenAt.set(device.deviceId, Date.now())
          if (device.acknowledgedDeviceId === this.host.deviceId) {
            this.host.confirmedDeviceLastSeenAt.set(device.deviceId, Date.now())
            logFlow('DISC-CONFIRMED', `deviceId=${device.deviceId}|ip=${device.ip}`)
          }
          const filtered = this.host.nearbyDevices.filter((item: DeviceInfo) => item.deviceId !== device.deviceId)
          filtered.push(device)
          filtered.sort((left: DeviceInfo, right: DeviceInfo) => left.deviceName.localeCompare(right.deviceName))
          this.host.nearbyDevices = filtered

          if (verifiedPeer) {
            this.host.rememberDevice(device).catch(() => {})
            if (supportsLinkWatch(device)) {
              this.armLinkLeaseExpiry(device)
              this.connectFromVerifiedDiscovery(device)
            } else if (!this.isLinkAlive(device.deviceId)) {
              // 对端是否 ack 了 UDP 不改变它只是发现线索的事实，立即走应用层校验。
              this.confirmByTcpFallback(device)
            }
          }

          if (device.platform === 'macOS' && this.host.isTrusted(device.deviceId) &&
            this.isBidirectionallyAlive(device.deviceId)) {
            if (this.host.selectedDeviceIds.length === 0) {
              this.selectDevice(device)
            } else {
              // 不把单设备任务静默扩大为“发送给全部设备”。
              this.resumeWaitingTransfers(device)
            }
          }
        },
        onStatus: (value: string) => {
          if (generation === this.discoveryGeneration && this.host.discoveryService === service) {
            this.host.statusText = value
          }
        },
      }, knownTargets)
    } catch (err) {
      if (generation === this.discoveryGeneration && this.host.discoveryService === service) {
        this.host.discoveryService = undefined
      }
      this.host.transferStore.recordDiagnostic('TRN-DISC-001', errorText(err)).catch(() => {})
      this.host.statusText = `发现服务启动失败：${errorText(err)}`
    }
  }

  protected createDiscoveryService(): DiscoveryService {
    return new DiscoveryService(
      this.host.deviceId,
      this.host.identityFingerprint,
      (device: DeviceInfo): boolean =>
        this.host.identityMatches(device.deviceId, device.identityFingerprint),
    )
  }

  startDevicePruning(): void {
    // 页面每次回到前台都会走到这里。后台冻结时 setInterval 可能已被系统回收，
    // 但 pruneTimer/linkProbeTimer 字段仍是旧句柄；如果继续「非空就返回」，
    // 设备清理和连接保活都会永久停摆，手机端就会一直停在「已配对 · 点击重新连接」。
    const resuming: boolean = this.host.pruneTimer !== undefined
    if (this.host.pruneTimer !== undefined) {
      clearInterval(this.host.pruneTimer)
      this.host.pruneTimer = undefined
    }
    this.host.pruneTimer = setInterval(() => {
      this.pruneStaleDevices()
    }, DEVICE_PRUNE_INTERVAL_MS)
    if (resuming) {
      // 回到前台：不信任旧定时器，重挂保活并立即补测。
      this.resumeLinkKeepalive('page_visible')
    } else {
      this.startLinkKeepalive()
    }
  }

  clearLifecycleTimers(): void {
    if (this.host.pruneTimer !== undefined) {
      clearInterval(this.host.pruneTimer)
      this.host.pruneTimer = undefined
    }
    this.stopLinkKeepalive()
    if (this.host.pairingTimer !== undefined) {
      clearInterval(this.host.pairingTimer)
      this.host.pairingTimer = undefined
    }
    if (this.host.persistenceTimer !== undefined) {
      clearTimeout(this.host.persistenceTimer)
      this.host.persistenceTimer = undefined
    }
    this.reconnectTimers.forEach((timer: number) => clearTimeout(timer))
    this.reconnectTimers.clear()
    this.host.reconnectingDeviceIds = []
    this.host.watchReachableDeviceIds = []
  }

  async restartDiscovery(): Promise<void> {
    await this.refreshNetworkName()
    if (!this.host.discoveryEnabled) {
      await this.stopDiscovery()
      return
    }
    await this.stopDiscovery()
    await this.startDiscovery()
  }

  /**
   * 网络属性回调在信号波动、链路速率变化时也会触发，并不等于真的换了网络。
   * 只有 SSID 或本机地址真的变了才重建服务；否则重建只会清空设备列表，
   * 表现成「设备闪一下就消失」。地址没变时只补发一次定向探测。
   */
  handleNetworkChanged(): void {
    this.host.runOnUi(() => {
      const previousName = this.host.networkName
      const previousIp = this.host.localIp
      const apply = async (): Promise<void> => {
        await this.refreshNetworkName()
        const unchanged = this.host.discoveryService !== undefined &&
          previousName === this.host.networkName && previousIp === this.host.localIp
        if (unchanged) {
          this.probeTrustedDevices()
          // 地址没变不代表链路没抖过：强制补测一次，不在旧 in-flight 上干等。
          this.runLinkProbes(true)
          return
        }
        this.host.statusText = '网络已变化，正在重新发现设备'
        await this.host.transferService.stopReceive()
        await this.stopDiscovery()
        await this.ensureReceiverAndDiscovery()
        this.probeTrustedDevices()
        // 换网后旧连接全部失效，保活循环必须重挂并立刻重测。
        this.resumeLinkKeepalive('network_changed')
      }
      apply().catch((err: Error) => {
        this.host.statusText = `网络服务恢复失败：${errorText(err)}`
      })
    })
  }

  /** 局域网体检用：把发现链路的收发计数交给诊断服务，不改变任何连接状态。 */
  discoveryStats(): DiscoveryStats {
    const service = this.host.discoveryService
    if (service) {
      return service.stats()
    }
    return {
      sentBeacons: 0,
      failedBeacons: 0,
      receivedPackets: 0,
      lastSentAt: 0,
      lastReceivedAt: 0,
      lastError: '',
    }
  }

  async refreshNetworkName(): Promise<void> {
    try {
      const linkedInfo = await wifiManager.getLinkedInfo()
      this.host.networkName = linkedInfo.ssid.length > 0 ? linkedInfo.ssid : '未连接 Wi-Fi'
      this.host.localIp = wifiIpAddress(wifiManager.getIpInfo().ipAddress)
    } catch (_err) {
      this.host.networkName = '未获取到网络名称'
      this.host.localIp = ''
    }
    try {
      this.host.localDeviceDisplayName =
        await this.deviceIdentityService.loadUserVisibleDeviceName(this.host.abilityContext())
    } catch (err) {
      this.host.localDeviceDisplayName = ''
      this.host.statusText = `设备名称读取失败：${errorText(err)}`
    }
  }

  async stopDiscovery(): Promise<void> {
    this.discoveryGeneration += 1
    this.cancelPeerWatches()
    const service = this.host.discoveryService
    this.host.discoveryService = undefined
    if (service) {
      await service.stop()
    }
    this.host.nearbyDevices = []
    this.host.deviceLastSeenAt.clear()
    this.host.confirmedDeviceLastSeenAt.clear()
    this.linkAliveAt.clear()
    this.linkLeaseTimers.forEach((timer: number) => clearTimeout(timer))
    this.linkLeaseTimers.clear()
    this.linkFailureStreak.clear()
    this.linkProbeInFlight.clear()
    this.linkProbeStartedAt.clear()
    this.linkProbeTokens.clear()
    this.lastLinkProbeAttemptAt.clear()
    this.lastLinkProbeRunAt = 0
    this.lastPublishedAliveIds = []
    if (this.host.selectedDeviceId.length > 0) {
      this.host.selectedDeviceId = ''
    }
  }

  pruneStaleDevices(): void {
    const now = Date.now()
    // 保活在线的设备即使 UDP 发现包全部丢失也必须保留：连接状态由 TCP 保活决定，
    // 设备从列表里消失会让用户看到「刚刚还连着，突然就没了」。
    const fresh = this.host.nearbyDevices.filter((device: DeviceInfo) => {
      if (this.isLinkAlive(device.deviceId)) return true
      return now - (this.host.deviceLastSeenAt.get(device.deviceId) ?? 0) < DEVICE_TTL_MS
    })
    const freshDeviceIds = fresh.map((device: DeviceInfo) => device.deviceId)
    this.host.deviceLastSeenAt.forEach((_lastSeenAt: number, deviceId: string) => {
      if (freshDeviceIds.indexOf(deviceId) < 0 && !this.isLinkAlive(deviceId)) {
        this.host.deviceLastSeenAt.delete(deviceId)
      }
    })
    // confirmedDeviceLastSeenAt 不再承担 TTL 判定，降级只由保活失败计数触发。
    this.host.confirmedDeviceLastSeenAt.forEach((_lastSeenAt: number, deviceId: string) => {
      if (!this.isLinkAlive(deviceId)) {
        this.host.confirmedDeviceLastSeenAt.delete(deviceId)
      }
    })
    if (fresh.length !== this.host.nearbyDevices.length) {
      this.host.nearbyDevices = fresh
    }
    if (this.host.selectedDeviceId.length > 0 && !fresh.some((device: DeviceInfo) => device.deviceId === this.host.selectedDeviceId)) {
      this.host.selectedDeviceId = ''
    }
    this.host.selectedDeviceIds = this.host.selectedDeviceIds.filter((deviceId: string) => {
      return fresh.some((device: DeviceInfo) => device.deviceId === deviceId) &&
        this.isBidirectionallyAlive(deviceId)
    })
  }

  selectDevice(device: DeviceInfo): void {
    if (!this.host.isTrusted(device.deviceId)) {
      this.beginPairing(device)
      return
    }
    this.host.selectedDeviceId = device.deviceId
    if (this.host.selectedDeviceIds.indexOf(device.deviceId) < 0) {
      this.host.selectedDeviceIds = this.host.selectedDeviceIds.concat([device.deviceId])
    }
    this.host.targetIp = device.ip
    this.host.portText = `${device.port}`
    this.host.statusText = this.isBidirectionallyAlive(device.deviceId) ?
      `已连接：${device.deviceName}` : `已选择 ${device.deviceName}，正在等待对端确认`
    this.host.saveTarget()
    this.resumeWaitingTransfers(device)
  }

  /** UDP 回执丢失时，用应用层保活探测补确认；身份仍由已信任的广播指纹保证。 */
  private confirmByTcpFallback(device: DeviceInfo): void {
    const deviceId = device.deviceId
    if (this.usesLinkWatch(deviceId) || supportsLinkWatch(device)) return
    const generation = this.discoveryGeneration
    if (this.tcpProbeInFlight.get(deviceId) === true) return
    const now = Date.now()
    if (now - (this.lastTcpProbeAt.get(deviceId) ?? 0) < 10000) return
    this.lastTcpProbeAt.set(deviceId, now)
    this.tcpProbeInFlight.set(deviceId, true)
    this.host.transferService.linkPing(device.ip, device.port, this.host.deviceId, deviceId,
      LINK_PROBE_TIMEOUT_MS).then((reachable: boolean) => {
      this.tcpProbeInFlight.delete(deviceId)
      if (!reachable) return
      this.host.runOnUi(() => {
        if (generation !== this.discoveryGeneration || !this.host.isTrusted(deviceId) ||
          this.usesLinkWatch(deviceId) || this.isBidirectionallyAlive(deviceId)) return
        this.markLinkAlive(device)
        logFlow('DISC-LINK-FALLBACK-CONFIRMED', `deviceId=${deviceId}|ip=${device.ip}:${device.port}`)
      })
    }).catch((_err: Error) => {
      this.tcpProbeInFlight.delete(deviceId)
    })
  }

  /** “已连接”要求对端明确确认本 Pad，不能仅凭收到一次广播判定。 */
  isBidirectionallyAlive(deviceId: string): boolean {
    return this.isLinkAlive(deviceId)
  }

  /**
   * 连接状态唯一判据：TCP 保活是否在有效期内，且未达到连续失败阈值。
   *
   * 不再使用 confirmedDeviceLastSeenAt 的 TTL——那个时间戳只在收到 UDP 回执时刷新，
   * 丢包就会直接翻转状态，与「对端是否真的可达」没有稳定关系。
   */
  private isLinkAlive(deviceId: string): boolean {
    const aliveAt = this.linkAliveAt.get(deviceId) ?? 0
    if (aliveAt === 0) return false
    const ttl = this.usesLinkWatch(deviceId) ? LINK_WATCH_ALIVE_TTL_MS : LINK_ALIVE_TTL_MS
    if (Date.now() - aliveAt >= ttl) return false
    return (this.linkFailureStreak.get(deviceId) ?? 0) < LINK_FAILURE_THRESHOLD
  }

  private usesLinkWatch(deviceId: string): boolean {
    if (this.watchVerifiedPeers.has(deviceId)) return true
    const discovered = this.host.nearbyDevices.find((row: DeviceInfo) => row.deviceId === deviceId)
    const saved = this.host.persistedDevice(deviceId)
    return (!!discovered && this.host.identityMatches(deviceId, discovered.identityFingerprint) &&
      supportsLinkWatch(discovered)) || (!!saved && supportsLinkWatch(saved))
  }

  /** 首次发现或地址变化时，已验证的当前地址可抢占还未建立的旧地址拨号。 */
  private connectFromVerifiedDiscovery(device: DeviceInfo): void {
    const id = device.deviceId
    const endpoint = `${device.ip}:${device.port}`
    const changed = this.lastVerifiedDiscoveryEndpoint.get(id) !== endpoint
    if (changed) {
      this.lastVerifiedDiscoveryEndpoint.set(id, endpoint)
      const watch = this.peerWatches.get(id)
      if (watch && !watch.confirmed &&
        (watch.target.ip !== device.ip || watch.target.port !== device.port)) {
        this.cancelPeerWatch(id)
      }
      if (!this.peerWatches.has(id)) {
        this.watchRetryAt.delete(id)
        this.watchTargetIndex.delete(id)
      }
    }
    this.ensurePeerWatch(id)
  }

  /** Watch ACK 是新客户端唯一的在线依据；历史地址只在无法连接当前地址时轮换。 */
  private ensurePeerWatch(deviceId: string): void {
    if (!this.host.discoveryEnabled || !this.host.isTrusted(deviceId) || this.peerWatches.has(deviceId) ||
      Date.now() < (this.watchRetryAt.get(deviceId) ?? 0)) return
    const secret = this.host.trustedSharedSecrets.get(deviceId)
    const targets = this.linkProbeTargets(deviceId)
    if (!secret || secret.length !== 64 || targets.length === 0) return
    const index = (this.watchTargetIndex.get(deviceId) ?? 0) % targets.length
    const target = targets[index]
    const watch: PeerLinkWatch = { target, confirmed: false }
    this.peerWatches.set(deviceId, watch)
    this.setWatchConnecting(deviceId, true)
    try {
      watch.handle = this.host.transferService.startLinkWatch(target.ip, target.port, this.host.deviceId, deviceId, secret, {
        onConfirmed: () => {
          if (this.peerWatches.get(deviceId) !== watch) return
          if (!this.host.isTrusted(deviceId) || this.host.trustedSharedSecrets.get(deviceId) !== secret) {
            this.cancelPeerWatch(deviceId)
            return
          }
          watch.confirmed = true
          this.setWatchConnecting(deviceId, false)
          this.watchVerifiedPeers.add(deviceId)
          this.watchTargetIndex.delete(deviceId)
          this.markLinkAlive(target)
          this.refreshLinkStateUiIfChanged()
        },
        onClosed: (confirmed: boolean) => {
          if (this.peerWatches.get(deviceId) !== watch) return
          this.peerWatches.delete(deviceId)
          this.setWatchConnecting(deviceId, false)
          this.watchRetryAt.set(deviceId, Date.now() + 1000)
          this.watchTargetIndex.set(deviceId, confirmed ? 0 : (index + 1) % targets.length)
          if (confirmed || this.linkAliveAt.has(deviceId)) this.markDeviceOffline(target)
          else if (this.host.watchReachableDeviceIds.indexOf(deviceId) >= 0 &&
            (this.host.selectedDeviceId === deviceId || this.host.selectedDeviceId.length === 0)) {
            this.host.statusText = `${target.deviceName} 已在线，暂未建立连接`
          }
        },
      })
    } catch (_) {
      this.cancelPeerWatch(deviceId)
      this.watchRetryAt.set(deviceId, Date.now() + 1000)
    }
  }

  private setWatchConnecting(deviceId: string, connecting: boolean): void {
    const pending = this.host.watchConnectingDeviceIds
    const has = pending.indexOf(deviceId) >= 0
    if (connecting === has) return
    this.host.watchConnectingDeviceIds = connecting
      ? pending.concat([deviceId]) : pending.filter((id: string) => id !== deviceId)
  }

  private cancelPeerWatch(deviceId: string): void {
    const watch = this.peerWatches.get(deviceId)
    this.peerWatches.delete(deviceId)
    this.setWatchConnecting(deviceId, false)
    this.watchRetryAt.delete(deviceId)
    this.watchTargetIndex.delete(deviceId)
    watch?.handle?.cancel()
  }

  private cancelPeerWatches(): void {
    this.peerWatches.forEach((watch: PeerLinkWatch) => watch.handle?.cancel())
    this.peerWatches.clear()
    this.host.watchConnectingDeviceIds = []
    this.watchRetryAt.clear()
    this.watchTargetIndex.clear()
    this.lastVerifiedDiscoveryEndpoint.clear()
  }

  private markDeviceOffline(device: DeviceInfo): void {
    const id = device.deviceId
    const latestTransfer = this.lastVerifiedIncomingAt.get(id) ?? 0
    if (this.host.isTrusted(id) && Date.now() - latestTransfer < LINK_WATCH_ALIVE_TTL_MS) {
      // 保活探针这一刻失败，不能覆盖刚收到的可信传输进度。
      this.linkAliveAt.set(id, latestTransfer)
      this.linkFailureStreak.delete(id)
      this.armLinkLeaseExpiry(device)
      return
    }
    this.lastVerifiedIncomingAt.delete(id)
    this.linkAliveAt.delete(id)
    const expiryTimer = this.linkLeaseTimers.get(id)
    if (expiryTimer !== undefined) clearTimeout(expiryTimer)
    this.linkLeaseTimers.delete(id)
    this.host.confirmedDeviceLastSeenAt.delete(id)
    this.host.deviceLastSeenAt.delete(id)
    this.host.nearbyDevices = this.host.nearbyDevices.filter((row: DeviceInfo) => row.deviceId !== id)
    this.refreshLinkStateUiIfChanged()
    if (this.host.selectedDeviceId === id || this.host.selectedDeviceId.length === 0) {
      this.host.statusText = this.host.watchReachableDeviceIds.indexOf(id) >= 0 ?
        `${device.deviceName} 已在线，待连接` : `${device.deviceName} 已离线`
    }
  }

  /** TTL 到期主动刷新界面，不能等下一轮 5 秒探测 tick。 */
  private armLinkLeaseExpiry(device: DeviceInfo): void {
    const id = device.deviceId
    const refreshedAt = this.linkAliveAt.get(id)
    if (refreshedAt === undefined) return
    const oldTimer = this.linkLeaseTimers.get(id)
    if (oldTimer !== undefined) clearTimeout(oldTimer)
    const lease = this.usesLinkWatch(id) ? LINK_WATCH_ALIVE_TTL_MS : LINK_ALIVE_TTL_MS
    const remaining = Math.max(0, refreshedAt + lease - Date.now())
    const expiryTimer = setTimeout(() => {
      if (this.linkLeaseTimers.get(id) !== expiryTimer) return
      this.linkLeaseTimers.delete(id)
      if (this.linkAliveAt.get(id) === refreshedAt && !this.isLinkAlive(id)) this.markDeviceOffline(device)
    }, remaining + 20)
    this.linkLeaseTimers.set(id, expiryTimer)
  }

  /** 保活成功：立即恢复在线、清空失败计数，并让设备回到已连接分组。 */
  private markLinkAlive(device: DeviceInfo): void {
    const deviceId = device.deviceId
    const wasAlive = this.isLinkAlive(deviceId)
    this.linkAliveAt.set(deviceId, Date.now())
    this.armLinkLeaseExpiry(device)
    this.linkFailureStreak.delete(deviceId)
    this.host.confirmedDeviceLastSeenAt.set(deviceId, Date.now())
    // 设备列表不能因为 UDP 丢包而把在线设备删掉；保活在线期间持续刷新它。
    this.host.deviceLastSeenAt.set(deviceId, Date.now())
    // 后台期间 UDP 广播可能全部丢失、设备被 TTL 清出附近列表；TCP 探测成功比广播更强，
    // 这里把它补回列表，否则「在线」只存在于 linkAliveAt 里，界面仍显示「已配对 · 点击重新连接」。
    if (!this.host.nearbyDevices.some((item: DeviceInfo) => item.deviceId === deviceId)) {
      this.host.nearbyDevices = this.host.nearbyDevices.concat([device])
      logFlow('LINK-REATTACH', `deviceId=${deviceId}|ip=${device.ip}:${device.port}`)
    }
    if (!wasAlive) {
      logFlow('LINK-ALIVE', `deviceId=${deviceId}|ip=${device.ip}:${device.port}`)
      this.host.nearbyDevices = this.host.nearbyDevices.slice()
      this.host.statusText = `已连接：${device.deviceName}`
      this.resumeWaitingTransfers(device)
    }
  }

  /**
   * 对端的 link_ping 打到本机监听端口：对端可达且 TCP 栈正常，据此刷新在线状态。
   * 本机主动探测超时（高延迟 Wi-Fi、对端忙）时，这条入站证据能阻止状态反复翻转。
   */
  private markPeerLinkAlive(deviceId: string): void {
    if (deviceId.length === 0 || !this.host.isTrusted(deviceId) || this.usesLinkWatch(deviceId)) return
    const known = this.host.nearbyDevices.find((item: DeviceInfo) => item.deviceId === deviceId)
    if (known) {
      this.markLinkAlive(known)
      this.refreshLinkStateUiIfChanged()
      return
    }
    // UDP 广播可能在后台全部丢失；入站 link_ping 是更强的在线证据，
    // 用本机持久化记录把设备补回列表，避免界面仍显示「已配对 · 点击重新连接」。
    const stored = this.host.persistedDevice(deviceId)
    if (stored) {
      logFlow('LINK-PEER-ALIVE', `deviceId=${deviceId}|known=persisted|ip=${stored.ip}:${stored.port}`)
      this.markLinkAlive(stored)
      this.refreshLinkStateUiIfChanged()
      return
    }
    // 没有可信的设备地址时不发布无法验证的在线状态。
  }

  /** 保活失败：累计次数。达到阈值才真正降级，避免单次抖动翻转 UI。 */
  private markLinkFailed(device: DeviceInfo, reason: string): void {
    const deviceId = device.deviceId
    const streak = (this.linkFailureStreak.get(deviceId) ?? 0) + 1
    this.linkFailureStreak.set(deviceId, streak)
    if (streak < LINK_FAILURE_THRESHOLD) {
      logFlow('LINK-RETRY', `deviceId=${deviceId}|streak=${streak}|reason=${reason}|${this.linkDiagnosticSummary()}`)
      return
    }
    if (this.linkAliveAt.get(deviceId) === undefined) return
    logWarn('LINK-DOWN', `deviceId=${deviceId}|streak=${streak}|reason=${reason}|${this.linkDiagnosticSummary()}`)
    this.markDeviceOffline(device)
  }

  /** 保活探测候选地址：当前发现地址优先，其后是本机记录的历史地址。 */
  private linkProbeTargets(deviceId: string): Array<DeviceInfo> {
    const result: Array<DeviceInfo> = []
    const seen: Array<string> = []
    const append = (device: DeviceInfo | undefined): void => {
      if (!device || !device.ip || device.ip.length === 0 || seen.indexOf(device.ip) >= 0) return
      if (device.ip === this.host.localIp) return
      seen.push(device.ip)
      result.push(device)
    }
    append(this.host.nearbyDevices.find((item: DeviceInfo) => item.deviceId === deviceId &&
      this.host.identityMatches(deviceId, item.identityFingerprint)))
    const stored = this.host.persistedDevice(deviceId)
    if (stored) {
      append(stored)
      const history = stored.addressHistory ?? []
      history.forEach((address: string) => {
        if (seen.indexOf(address) >= 0 || address === this.host.localIp) return
        seen.push(address)
        result.push({
          app: stored.app,
          version: stored.version,
          deviceName: stored.deviceName,
          platform: stored.platform,
          ip: address,
          port: stored.port,
          deviceId: stored.deviceId,
          systemVersion: stored.systemVersion,
          identityFingerprint: stored.identityFingerprint,
        })
      })
    }
    return result.slice(0, 6)
  }

  /** 独立定时器驱动的保活：不依赖任何 UDP 包是否到达。 */
  private runLinkProbes(force: boolean = false): void {
    const now: number = Date.now()
    const previousRunAt: number = this.lastLinkProbeRunAt
    let forceProbe: boolean = force
    this.lastLinkProbeRunAt = now
    // 定时器间隔明显拉长：应用刚从后台冻结/系统休眠里出来，先清残留再强制补测。
    if (!forceProbe && previousRunAt > 0 && now - previousRunAt > LINK_PROBE_RESUME_GAP_MS) {
      logWarn('LINK-RESUME-GAP', `gapMs=${now - previousRunAt}|${this.linkDiagnosticSummary()}`)
      this.linkProbeInFlight.clear()
      this.linkProbeStartedAt.clear()
      this.linkProbeTokens.clear()
      forceProbe = true
    }
    // 接收服务是否就绪不影响「对端是否在线」：探测发往的是对端监听端口。
    // 这里只以发现开关为准，避免接收服务恢复慢时把发送侧连接状态一起拖成离线。
    if (!this.host.discoveryEnabled) {
      this.refreshLinkStateUiIfChanged()
      return
    }
    // 时间流逝不是 ArkUI 的观察依赖：先按 TTL 收敛一次在线集合，避免界面停在旧状态。
    this.refreshLinkStateUiIfChanged()
    this.host.trustedDeviceIds.forEach((deviceId: string) => {
      if (this.usesLinkWatch(deviceId)) {
        this.ensurePeerWatch(deviceId)
        return
      }
      this.cancelPeerWatch(deviceId)
      if (this.linkProbeInFlight.get(deviceId) === true) {
        const startedAt: number = this.linkProbeStartedAt.get(deviceId) ?? 0
        const age: number = startedAt === 0 ? -1 : now - startedAt
        // 冻结/销毁时 Promise 可能永远不回来；超过阈值就回收，否则该设备永不重测。
        if (!forceProbe && age >= 0 && age < LINK_PROBE_STALE_MS) return
        logWarn('LINK-INFLIGHT-RECLAIM',
          `deviceId=${deviceId}|ageMs=${age}|force=${forceProbe}|${this.linkDiagnosticSummary()}`)
        this.linkProbeInFlight.delete(deviceId)
        this.linkProbeStartedAt.delete(deviceId)
      }
      const targets = this.linkProbeTargets(deviceId)
      if (targets.length === 0) return
      // 换网/关闭连接会 stopDiscovery 并清空在线状态；迟到的探测回调不能把旧链路写回来。
      const generation: number = this.discoveryGeneration
      this.linkProbeInFlight.set(deviceId, true)
      this.linkProbeStartedAt.set(deviceId, now)
      this.lastLinkProbeAttemptAt.set(deviceId, now)
      const token = ++this.nextLinkProbeToken
      this.linkProbeTokens.set(deviceId, token)
      this.probeLinkTargets(deviceId, targets, 0).then((reachable: DeviceInfo | undefined) => {
        if (this.linkProbeTokens.get(deviceId) !== token) return
        this.linkProbeInFlight.delete(deviceId)
        this.linkProbeStartedAt.delete(deviceId)
        this.linkProbeTokens.delete(deviceId)
        if (generation !== this.discoveryGeneration || !this.host.isTrusted(deviceId) || this.usesLinkWatch(deviceId)) return
        if (reachable) {
          this.updatePeerAddress(reachable)
          this.markLinkAlive(reachable)
          this.refreshLinkStateUiIfChanged()
        } else {
          this.markLinkFailed(targets[0], 'link_ping_unreachable')
        }
      }).catch((_err: Error) => {
        if (this.linkProbeTokens.get(deviceId) !== token) return
        this.linkProbeInFlight.delete(deviceId)
        this.linkProbeStartedAt.delete(deviceId)
        this.linkProbeTokens.delete(deviceId)
      })
    })
  }

  /** 逐个候选地址探测，返回真正应答的那台设备；全部失败返回 undefined。 */
  private async probeLinkTargets(deviceId: string, targets: Array<DeviceInfo>,
    index: number): Promise<DeviceInfo | undefined> {
    if (index >= targets.length) return undefined
    const target = targets[index]
    const reachable = await this.host.transferService.linkPing(
      target.ip, target.port, this.host.deviceId, deviceId, LINK_PROBE_TIMEOUT_MS)
    if (reachable) return target
    return await this.probeLinkTargets(deviceId, targets, index + 1)
  }

  /** 只有仍属于当前探测的成功结果可以改写地址。 */
  private updatePeerAddress(target: DeviceInfo): void {
    const deviceId = target.deviceId
    if (this.host.nearbyDevices.some((item: DeviceInfo) => item.deviceId === deviceId)) {
      const updated = this.host.nearbyDevices.map((item: DeviceInfo) => {
        if (item.deviceId !== deviceId || item.ip === target.ip) return item
        return {
          app: item.app,
          version: item.version,
          deviceName: item.deviceName,
          platform: item.platform,
          ip: target.ip,
          port: item.port,
          deviceId: item.deviceId,
          systemVersion: item.systemVersion,
          networkName: item.networkName,
          identityFingerprint: item.identityFingerprint,
          acknowledgedDeviceId: item.acknowledgedDeviceId,
          screenCastPort: item.screenCastPort,
          screenCastProtocolVersion: item.screenCastProtocolVersion,
          screenCastCapabilities: item.screenCastCapabilities,
          transferCapabilities: item.transferCapabilities,
          addressHistory: item.addressHistory,
        }
      })
      this.host.nearbyDevices = updated
    }
  }

  startLinkKeepalive(): void {
    if (this.linkProbeTimer !== undefined) return
    this.linkProbeTimer = setInterval(() => {
      this.runLinkProbes()
    }, LINK_PROBE_INTERVAL_MS)
    // 立即探测一次：setInterval 首次触发要等满一个周期，冷启动会白等 5 秒才显示已连接。
    this.runLinkProbes(true)
  }

  /**
   * 回到前台 / 系统唤醒 / 网络恢复时强制重启保活。
   *
   * 不能只信 `linkProbeTimer !== undefined`：应用被冻结时定时器可能已被系统回收，
   * 字段却仍是旧句柄；此时仅等待只会让 linkAliveAt 过期。这里先清掉所有残留
   * in-flight 标记、重挂定时器并立即补测，保证恢复后一个探测周期内拿到真实结果。
   */
  resumeLinkKeepalive(reason: string): void {
    const staleInFlight = this.linkProbeInFlight.size
    this.linkProbeInFlight.clear()
    this.linkProbeStartedAt.clear()
    this.linkProbeTokens.clear()
    if (this.linkProbeTimer !== undefined) {
      clearInterval(this.linkProbeTimer)
      this.linkProbeTimer = undefined
    }
    this.lastLinkProbeRunAt = 0
    this.linkProbeTimer = setInterval(() => {
      this.runLinkProbes()
    }, LINK_PROBE_INTERVAL_MS)
    logFlow('LINK-RESUME', `reason=${reason}|staleInFlight=${staleInFlight}|${this.linkDiagnosticSummary()}`)
    this.runLinkProbes(true)
  }

  stopLinkKeepalive(): void {
    if (this.linkProbeTimer !== undefined) {
      clearInterval(this.linkProbeTimer)
      this.linkProbeTimer = undefined
    }
    this.cancelPeerWatches()
    this.linkProbeInFlight.clear()
    this.linkProbeStartedAt.clear()
    this.linkProbeTokens.clear()
    this.lastLinkProbeRunAt = 0
  }

  /**
   * 时间流逝不是 ArkUI 的观察依赖：linkAliveAt 到期本身不会触发重绘，
   * 界面可能停在旧的「已连接」。每次保活 tick 比对在线集合，变化时再整体赋值。
   */
  private refreshLinkStateUiIfChanged(): void {
    const aliveIds: Array<string> = []
    this.host.trustedDeviceIds.forEach((deviceId: string) => {
      if (this.isLinkAlive(deviceId)) aliveIds.push(deviceId)
    })
    const previous: Array<string> = this.lastPublishedAliveIds
    let changed: boolean = aliveIds.length !== previous.length
    if (!changed) {
      for (let index = 0; index < aliveIds.length; index += 1) {
        if (previous.indexOf(aliveIds[index]) < 0) {
          changed = true
          break
        }
      }
    }
    if (!changed) return
    // 选中设备刚掉线时同步一次状态文案，避免顶部还写着「已连接」。
    const selectedDeviceId: string = this.host.selectedDeviceId
    if (selectedDeviceId.length > 0 && previous.indexOf(selectedDeviceId) >= 0 &&
      aliveIds.indexOf(selectedDeviceId) < 0) {
      this.host.statusText = '设备已离线，等待重新上线'
    }
    this.lastPublishedAliveIds = aliveIds
    logFlow('LINK-STATE-SYNC', `alive=${aliveIds.length}|${this.linkDiagnosticSummary()}`)
    // 整体赋值固定触发一次 ArkUI 重算 connectedDevices / freshDevices。
    this.host.nearbyDevices = this.host.nearbyDevices.slice()
  }

  /** LINK-* 诊断：把定时器、in-flight、失败计数、在线时长压成一行，便于复现长期静默问题。 */
  private linkDiagnosticSummary(): string {
    const now: number = Date.now()
    const inFlight: Array<string> = []
    this.linkProbeInFlight.forEach((value: boolean, deviceId: string) => {
      if (!value) return
      const startedAt: number = this.linkProbeStartedAt.get(deviceId) ?? 0
      inFlight.push(`${deviceId}:${startedAt === 0 ? -1 : now - startedAt}`)
    })
    const streaks: Array<string> = []
    this.linkFailureStreak.forEach((streak: number, deviceId: string) => {
      if (streak <= 0) return
      streaks.push(`${deviceId}:${streak}`)
    })
    const alive: Array<string> = []
    this.linkAliveAt.forEach((aliveAt: number, deviceId: string) => {
      alive.push(`${deviceId}:${now - aliveAt}`)
    })
    const lastProbe: Array<string> = []
    this.lastLinkProbeAttemptAt.forEach((attemptAt: number, deviceId: string) => {
      lastProbe.push(`${deviceId}:${now - attemptAt}`)
    })
    const timerState: string = this.linkProbeTimer !== undefined ? 'on' : 'off'
    const lastRunAgo: number = this.lastLinkProbeRunAt === 0 ? -1 : now - this.lastLinkProbeRunAt
    return `timer=${timerState}|lastRunAgoMs=${lastRunAgo}|inFlight=[${inFlight.join(',')}]` +
      `|lastProbe=[${lastProbe.join(',')}]|streak=[${streaks.join(',')}]|aliveAge=[${alive.join(',')}]`
  }

  /** 设备被移除或解除配对时，保活状态必须一并清除，否则会继续探测已不存在的信任关系。 */
  forgetLinkState(deviceId: string): void {
    const expiryTimer = this.linkLeaseTimers.get(deviceId)
    if (expiryTimer !== undefined) clearTimeout(expiryTimer)
    this.linkLeaseTimers.delete(deviceId)
    this.watchVerifiedPeers.delete(deviceId)
    this.cancelPeerWatch(deviceId)
    this.lastVerifiedDiscoveryEndpoint.delete(deviceId)
    this.linkProbeTokens.delete(deviceId)
    this.linkAliveAt.delete(deviceId)
    this.linkFailureStreak.delete(deviceId)
    this.linkProbeInFlight.delete(deviceId)
    this.linkProbeStartedAt.delete(deviceId)
    this.lastLinkProbeAttemptAt.delete(deviceId)
    this.tcpProbeInFlight.delete(deviceId)
    this.lastTcpProbeAt.delete(deviceId)
  }

  // MARK: 配对与传输目标选择

  toggleTransferTarget(device: DeviceInfo): void {
    if (!this.host.isTrusted(device.deviceId)) {
      this.beginPairing(device)
      return
    }
    const selected = this.host.selectedDeviceIds.indexOf(device.deviceId) >= 0
    if (selected && this.host.selectedDeviceIds.length > 1) {
      this.host.selectedDeviceIds = this.host.selectedDeviceIds.filter((id: string) => id !== device.deviceId)
      this.host.statusText = `已取消选择：${device.deviceName}`
      return
    }
    if (!selected) {
      this.host.selectedDeviceIds = this.host.selectedDeviceIds.concat([device.deviceId])
    }
    this.host.selectedDeviceId = device.deviceId
    this.host.targetIp = device.ip
    this.host.portText = `${device.port}`
    this.host.statusText = `已选择发送目标：${device.deviceName}`
  }

  resumeWaitingTransfers(device: DeviceInfo): void {
    const sameNameCount = this.host.nearbyDevices.filter((candidate: DeviceInfo) =>
      candidate.deviceName === device.deviceName).length
    const candidates = this.host.currentTransfers.filter((item: TransferListItem) => {
      const hasSource = this.host.archiveService.sourceExists(item.stagingPath)
      const routesToDevice = item.deviceId.length > 0 ? item.deviceId === device.deviceId :
        item.peerName === device.deviceName && sameNameCount === 1
      return item.direction === TransferDirection.Sending && item.state === TransferState.Waiting && hasSource &&
        routesToDevice && !this.host.activeTransferDeviceIds.has(item.id)
    })
    candidates.forEach((item: TransferListItem) => {
      this.host.activeTransferDeviceIds.set(item.id, device.deviceId)
      this.host.markCurrentTransferState(item.id, TransferState.Preparing, '设备已恢复，正在协商断点')
      this.resumeTransferItem(item, device).catch((err: Error) => {
        this.host.runOnUi(() => {
          this.host.activeTransferDeviceIds.delete(item.id)
          const detail = errorText(err)
          if (detail.indexOf('Persistent staging source is missing') >= 0 || detail.indexOf('13900002') >= 0) {
            this.host.completeTransfer(item.id, false, '源文件不可用，请重新选择文件发送')
          } else {
            this.host.markCurrentTransferState(item.id, TransferState.Waiting, '网络仍未恢复，稍后自动重试')
            // 续传在真正发出前就失败时不会触发 onWaiting，必须在这里重新排期，
            // 否则一次失败就会让任务永久停在等待重连。
            this.host.scheduleWaitingTransferRetry(item.id)
          }
        })
      })
    })
  }

  async resumeTransferItem(item: TransferListItem, device: DeviceInfo): Promise<void> {
    if (!this.host.archiveService.sourceExists(item.stagingPath)) {
      throw new Error('Persistent staging source is missing')
    }
    const stagingPath = item.stagingPath ?? ''
    // 续传重建清单（旧协议可能仍要全量哈希）与再次发送同样需要后台保护，
    // 否则用户切走应用后会被冻结，续传停在中途。
    this.host.updateBackgroundTransferActivity(true)
    try {
      // 目录树源的暂存内容是目录，必须重建 tree manifest；
      // 用旧的单文件 restore 会把目录当成普通文件发送，续传必然失败。
      const source = this.host.archiveService.isDirectory(stagingPath) ?
        await this.host.archiveService.restoreTree(stagingPath, item.localPath, item.fileName, item.id,
          this.host.isTrusted(device.deviceId) && supportsStreamingTree(device)) :
        this.host.archiveService.restore(stagingPath, item.localPath, item.fileName,
          item.fileSize, item.fileType, item.sourceSize, item.sourceFileCount)
      await this.host.sendPreparedSource(source, device, item.id, item.groupId)
    } finally {
      this.host.updateBackgroundTransferActivity(false)
    }
  }

  beginPairing(device: DeviceInfo): void {
    if (!device.identityFingerprint || device.identityFingerprint.length === 0) {
      this.host.statusText = '对端版本过旧或身份信息缺失，请将两端升级到 v0.2 后重新配对'
      return
    }
    this.host.pairingTarget = device
    this.host.pairingInput = ''
    this.host.statusText = `等待输入 ${device.deviceName} 的六位配对码`
  }

  /**
   * 重新连接只负责把设备找回来：向已知地址发定向探测，然后等对端带身份的确认。
   *
   * 配对信任不会因网络不可达或对端暂时没有回应而被删除。它只有两个清除入口：
   * 用户主动移除设备，以及对端发来的带签名解除配对请求。
   */
  /** 仅在对端通过另一条已认证的 Watch 主动联络本机时提供手动重连。 */
  reconnectReachableDevice(device: DeviceInfo): void {
    if (!this.host.discoveryEnabled || this.isLinkAlive(device.deviceId) ||
      this.host.watchConnectingDeviceIds.indexOf(device.deviceId) >= 0 ||
      this.host.watchReachableDeviceIds.indexOf(device.deviceId) < 0) return
    this.cancelPeerWatch(device.deviceId)
    this.host.statusText = `正在连接：${device.deviceName}`
    this.ensurePeerWatch(device.deviceId)
  }

  reconnectTrustedDevice(device: DeviceInfo): void {
    if (!this.host.discoveryEnabled) {
      this.host.statusText = '请先开启连接服务'
      return
    }
    this.cancelReconnect(device.deviceId)
    if (this.host.reconnectingDeviceIds.indexOf(device.deviceId) < 0) {
      this.host.reconnectingDeviceIds = this.host.reconnectingDeviceIds.concat([device.deviceId])
    }
    const addresses = this.candidateAddresses(device.deviceId)
    this.host.statusText = `正在重新连接：${device.deviceName}`
    const reconnect = async (): Promise<void> => {
      const rebuildExistingDiscovery = this.host.discoveryService !== undefined
      await this.ensureReceiverAndDiscovery()
      if (rebuildExistingDiscovery) {
        await this.restartDiscovery()
      }
      const service = this.host.discoveryService
      if (!service) {
        this.finishReconnect(device.deviceId)
        this.host.statusText = '发现服务不可用，请稍后重试'
        return
      }
      const generation = this.discoveryGeneration
      this.host.statusText = `正在重新连接：${device.deviceName}`
      const probe = (): void => {
        if (!this.isReconnectCurrent(device.deviceId, generation, service)) {
          this.finishReconnect(device.deviceId)
          return
        }
        this.probeTrustedDevices(device.deviceId)
        this.completeReconnectIfReady(device)
      }
      const waitAfterLastProbe = (): void => {
        const timer = setTimeout(() => {
          this.reconnectTimers.delete(device.deviceId)
          if (!this.isReconnectCurrent(device.deviceId, generation, service)) {
            this.finishReconnect(device.deviceId)
            return
          }
          if (this.completeReconnectIfReady(device)) return
          if (!this.host.isTrusted(device.deviceId)) {
            this.finishReconnect(device.deviceId)
            return
          }
          this.finishReconnect(device.deviceId)
          this.host.statusText = addresses.length === 0 ?
            `尚未保存 ${device.deviceName} 的地址，等待它出现在附近设备` :
            `暂未收到 ${device.deviceName} 的回应，配对关系保持不变，可稍后重试`
        }, 850)
        this.reconnectTimers.set(device.deviceId, timer)
      }
      const scheduleProbe = (index: number): void => {
        if (index >= RECONNECT_PROBE_DELAYS_MS.length) {
          waitAfterLastProbe()
          return
        }
        const timer = setTimeout(() => {
          this.reconnectTimers.delete(device.deviceId)
          if (!this.isReconnectCurrent(device.deviceId, generation, service)) {
            this.finishReconnect(device.deviceId)
            return
          }
          probe()
          if (this.host.reconnectingDeviceIds.indexOf(device.deviceId) >= 0) {
            scheduleProbe(index + 1)
          }
        }, RECONNECT_PROBE_DELAYS_MS[index])
        this.reconnectTimers.set(device.deviceId, timer)
      }
      probe()
      if (this.host.reconnectingDeviceIds.indexOf(device.deviceId) >= 0) {
        scheduleProbe(0)
      }
    }
    reconnect().catch((err: Error) => {
      this.finishReconnect(device.deviceId)
      this.host.statusText = `连接服务恢复失败：${errorText(err)}`
    })
  }

  private isReconnectCurrent(deviceId: string, generation: number, service: DiscoveryService): boolean {
    return this.host.reconnectingDeviceIds.indexOf(deviceId) >= 0 &&
      this.discoveryGeneration === generation && this.host.discoveryService === service
  }

  private completeReconnectIfReady(device: DeviceInfo): boolean {
    const fresh = this.host.nearbyDevices.find((item: DeviceInfo) => item.deviceId === device.deviceId)
    if (!fresh || !this.isBidirectionallyAlive(device.deviceId)) return false
    this.host.targetIp = fresh.ip
    this.host.portText = `${fresh.port}`
    this.host.saveTarget().catch(() => {})
    this.host.statusText = `已连接：${fresh.deviceName}`
    this.finishReconnect(device.deviceId)
    return true
  }

  private cancelReconnect(deviceId: string): void {
    const timer = this.reconnectTimers.get(deviceId)
    if (timer !== undefined) {
      clearTimeout(timer)
      this.reconnectTimers.delete(deviceId)
    }
  }

  private finishReconnect(deviceId: string): void {
    this.cancelReconnect(deviceId)
    this.host.reconnectingDeviceIds =
      this.host.reconnectingDeviceIds.filter((id: string) => id !== deviceId)
  }

  /** 已配对设备的回连候选地址：当前地址优先，其后是历史地址。 */
  candidateAddresses(deviceId: string): Array<string> {
    const result: Array<string> = []
    const append = (value: string): void => {
      if (!value || value.length === 0 || value === '0.0.0.0' || value === '127.0.0.1') return
      if (value === this.host.localIp) return
      if (result.indexOf(value) >= 0) return
      result.push(value)
    }
    const stored = this.host.persistedDevice(deviceId)
    if (stored) {
      append(stored.ip)
      const history = stored.addressHistory ?? []
      history.forEach((item: string) => append(item))
    }
    return result.slice(0, 6)
  }

  /** 网络恢复或用户点重新连接时主动找回已配对设备，不等下一次广播周期。 */
  probeTrustedDevices(deviceId?: string): void {
    const service = this.host.discoveryService
    if (!service) return
    const ids = deviceId ? [deviceId] : this.host.trustedDeviceIds
    ids.forEach((id: string) => {
      this.candidateAddresses(id).forEach((address: string) => this.probeAddress(service, address))
    })
  }

  private probeAddress(service: DiscoveryService, address: string): void {
    const onFailure = (err: Error): void => {
      const detail = errorText(err)
      this.host.transferStore.recordDiagnostic('TRN-DISC-002', detail).catch(() => {})
      this.host.statusText = `设备探测失败：${detail}`
    }
    try {
      service.probe(address).catch(onFailure)
    } catch (err) {
      onFailure(err as Error)
    }
  }

  /** 用户主动移除设备时，先发出远端撤销通知，再立即清除本机状态。 */
  async forgetDevice(device: DeviceInfo): Promise<void> {
    this.cancelPeerWatch(device.deviceId)
    this.host.watchReachableDeviceIds = this.host.watchReachableDeviceIds.filter((id: string) => id !== device.deviceId)
    const secret = this.host.trustedSharedSecrets.get(device.deviceId)
    if (secret) {
      const request = authenticatedUnpairRequest(
        this.host.deviceId,
        this.host.identityFingerprint,
        device.deviceId,
        secret,
      )
      this.notifyUnpairWithRetry(device, request)
    }
    await this.host.forgetTrustedDevice(device.deviceId, `已移除设备：${device.deviceName}`)
    // 解除信任不关闭发现，也不要求用户从 Mac 反过来发起配对。
    this.host.discoveryService?.announce().catch(() => {})
  }

  async submitPairing(): Promise<void> {
    if (this.host.pairingSubmitting) return
    const device = this.host.pairingTarget
    if (!device || this.host.pairingInput.length !== 6) {
      this.host.statusText = '请输入六位配对码'
      return
    }
    this.host.pairingSubmitting = true
    try {
      this.host.statusText = `已向 ${device.deviceName} 发送配对请求，等待对方点击允许配对`
      const session = new PairingInitiatorSession({
        requesterDeviceId: this.host.deviceId,
        requesterName: this.host.localDeviceName(),
        requesterPlatform: 'HarmonyOS',
        requesterSystemVersion: this.host.localSystemVersion(),
        requesterIP: this.host.localIp.length > 0 ? this.host.localIp : '0.0.0.0',
        requesterPort: this.host.localTcpPort,
        requesterFingerprint: this.host.identityFingerprint,
        targetDeviceId: device.deviceId,
        targetFingerprint: device.identityFingerprint ?? '',
        code: this.host.pairingInput,
      })
      // 对端接收方现在需要用户显式点“允许配对”，challenge 最长可能等约 180 秒。
      // 用户关闭配对弹层（pairingTarget 被清空）时通过 isCancelled 立即中止等待。
      const targetDeviceId = device.deviceId
      const outcome = await this.host.transferService.requestPairing(device.ip, device.port, session, {
        onWaiting: (stage: 'challenge' | 'response'): void => {
          this.host.statusText = pairingWaitingText(device.deviceName, stage)
        },
        isCancelled: (): boolean => {
          const currentTarget = this.host.pairingTarget
          return !currentTarget || currentTarget.deviceId !== targetDeviceId
        },
      })
      if (!outcome.response.accepted || !outcome.sharedSecret) {
        this.host.statusText = `配对失败：${humanizePairingRejection(outcome.response.reason ?? '')}`
        return
      }
      await this.host.trustDevice(device.deviceId, device.identityFingerprint, outcome.sharedSecret)
      await this.host.rememberDevice(device)
      this.host.pairingTarget = undefined
      this.host.pairingInput = ''
      this.selectDevice(device)
      this.host.statusText = `配对成功，正在确认连接：${device.deviceName}`
      this.host.showToast(`已与 ${device.deviceName} 完成配对`)
    } catch (err) {
      const detail = errorText(err)
      const reason = humanizePairingRequestError(detail)
      this.host.statusText = `配对失败：${reason}`
      if (detail.indexOf('pairing_cancelled') < 0) {
        this.host.showToast('配对未完成，请按状态提示重试')
      }
    } finally {
      this.host.pairingSubmitting = false
    }
  }

  private notifyUnpairWithRetry(device: DeviceInfo, request: UnpairRequest): void {
    const notify = async (): Promise<void> => {
      let finalError = ''
      for (let attempt = 0; attempt < 2; attempt += 1) {
        try {
          const response = await this.host.transferService.requestUnpair(device.ip, device.port, request)
          if (response.accepted) return
          await this.host.transferStore.recordDiagnostic(
            'PAIR-UNPAIR-REJECTED', response.reason ?? 'remote rejected unpair', undefined,
          )
          return
        } catch (err) {
          finalError = errorText(err)
          if (attempt === 0) await new Promise<void>((resolve) => setTimeout(resolve, 600))
        }
      }
      await this.host.transferStore.recordDiagnostic('PAIR-UNPAIR-NOTIFY', finalError, undefined)
    }
    notify().catch(() => {})
  }

}
