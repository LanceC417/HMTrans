import { common } from '@kit.AbilityKit'
import { wifiManager } from '@kit.ConnectivityKit'
import {
  DeviceInfo,
  DEVICE_TTL_MS,
  FileMeta,
  PairingRequest,
  UnpairRequest,
  wifiIpAddress,
} from '../common/Protocol'
import {
  authenticatedUnpairRequest,
  HMTRANS_SECURITY_VERSION,
  PairingInitiatorSession,
  verifyFileMetaAuthentication,
  verifyUnpairRequest,
} from '../common/PairingSecurity'
import { fileTypeLabel, formatBytes, nowText } from '../common/Formatters'
import { errorText } from '../common/ErrorText'
import { TransferDirection, TransferListItem, TransferState } from '../models/TransferListItem'
import { SendableSource } from '../services/ArchiveService'
import { DiscoveryService, DiscoveryStats } from '../services/DiscoveryService'
import { DeviceIdentityService } from '../services/DeviceIdentityService'
import { PadNetworkHost } from './PadNetworkHost'

/** 24 秒 = 4 个心跳周期。5 秒心跳配 12 秒 TTL 只要连丢两个包就会掉设备，弱网下会反复闪烁。 */
const DEVICE_PRUNE_INTERVAL_MS: number = 4000
const FILE_AUTHENTICATION_WINDOW_MS: number = 5 * 60 * 1000
const MAX_RECENT_FILE_AUTHENTICATIONS: number = 2048
const RECONNECT_PROBE_DELAYS_MS: Array<number> = [650, 1500, 3000, 5000]

/** 在页面之外管理接收、发现、在线状态与配对决策。 */
export class PadNetworkController {
  private host: PadNetworkHost
  private deviceIdentityService: DeviceIdentityService = new DeviceIdentityService()
  private recentFileAuthentications: Map<string, number> = new Map()
  private discoveryGeneration: number = 0
  private reconnectTimers: Map<string, number> = new Map()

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
    this.host.upsertCurrentTransfer({
      id: meta.transferId,
      fileName: meta.fileName,
      peerName: meta.senderName ?? meta.senderPlatform ?? 'Mac',
      direction: TransferDirection.Receiving,
      progress: 0,
      detail: `等待接收 · ${sourceSummary} · 载荷 ${formatBytes(meta.fileSize)}`,
      state: TransferState.Active,
      timeText: nowText(),
      startedAt: Date.now(),
      fileSize: meta.fileSize,
      fileType: fileTypeLabel(meta.fileName),
      sourceSize: meta.sourceSize ?? meta.fileSize,
      sourceFileCount: meta.sourceFileCount ?? 1,
      deviceId: historyDeviceId,
    })
  }

  // MARK: 接收与发现回调

  showIncomingPrompt(meta: FileMeta): Promise<boolean> {
    const sender = meta.senderName ?? meta.senderPlatform ?? '未知设备'
    return this.host.confirmReceive(sender, meta.fileName, formatBytes(meta.fileSize))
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
      }
    } else {
      await this.stopDiscovery()
    }
  }

  async startReceiver(context: common.UIAbilityContext): Promise<boolean> {
    try {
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
            this.beginIncomingTransfer(meta)
            this.host.updateCurrentTransfer(meta.transferId, progressValue,
              this.host.progressDetail(meta.transferId, current, total))
          }
        },
        onReceived: (meta: FileMeta, path: string) => {
          this.host.completeTransfer(meta.transferId, true, `已保存到 ${path}`, path)
          this.host.markReceivedFilePublished(meta.transferId, meta.fileName, path).catch((err: Error) => {
            this.host.updateHistoryDetail(meta.transferId, `文件打开索引更新失败：${errorText(err)}`)
          })
        },
        onFailed: (meta: FileMeta, reason: string) => {
          this.host.transferStore.recordDiagnostic(this.errorCodeForReason(reason), reason, meta.transferId).catch(() => {})
          this.host.completeTransfer(meta.transferId, false, this.userMessageForReason(reason))
        },
        onInterrupted: (meta: FileMeta, reason: string) => {
          this.host.transferStore.recordDiagnostic('TRN-RECV-INT', reason, meta.transferId).catch(() => {})
          this.host.markCurrentTransferState(meta.transferId, TransferState.Waiting, '连接中断，已保存断点')
        },
        onTransferActivity: (active: boolean) => {
          this.host.updateBackgroundTransferActivity(active)
        },
        onIncoming: async (meta: FileMeta) => {
          const secret = this.host.trustedSharedSecrets.get(meta.senderDeviceId ?? '') ?? ''
          const authenticated = this.host.identityMatches(meta.senderDeviceId, meta.senderFingerprint) &&
            secret.length === 64 && verifyFileMetaAuthentication(meta, secret) &&
            this.acceptFileAuthentication(meta)
          if (authenticated && this.host.autoReceiveTrustedEnabled) {
            this.host.runOnUi(() => {
              this.beginIncomingTransfer(meta)
              this.host.statusText = `自动接收：${meta.fileName}`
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
          const accepted = this.host.pairingSeconds > 0 &&
            request.targetDeviceId === this.host.deviceId &&
            request.targetFingerprint === this.host.identityFingerprint &&
            request.requesterFingerprint.length > 0 &&
            request.securityVersion === HMTRANS_SECURITY_VERSION
          return accepted ? this.host.pairingCode : undefined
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
    return 'TRN-RECV-002'
  }

  userMessageForReason(reason: string): string {
    if (reason.indexOf('insufficient_space') >= 0) return '存储空间不足，请清理空间后点击重试'
    if (reason.indexOf('hash_mismatch') >= 0) return '文件校验失败，可由发送端重试'
    if (reason.indexOf('archive') >= 0 || reason.indexOf('decompress') >= 0) return '文件夹归档无效或解压失败'
    return `接收失败：${reason}`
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
          this.host.deviceLastSeenAt.set(device.deviceId, Date.now())
          if (device.acknowledgedDeviceId === this.host.deviceId) {
            this.host.confirmedDeviceLastSeenAt.set(device.deviceId, Date.now())
          }
          const filtered = this.host.nearbyDevices.filter((item: DeviceInfo) => item.deviceId !== device.deviceId)
          filtered.push(device)
          filtered.sort((left: DeviceInfo, right: DeviceInfo) => left.deviceName.localeCompare(right.deviceName))
          this.host.nearbyDevices = filtered

          if (this.host.isTrusted(device.deviceId)) {
            this.host.rememberDevice(device).catch(() => {})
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
    if (this.host.pruneTimer !== undefined) {
      return
    }
    this.host.pruneTimer = setInterval(() => {
      this.pruneStaleDevices()
    }, DEVICE_PRUNE_INTERVAL_MS)
  }

  clearLifecycleTimers(): void {
    if (this.host.pruneTimer !== undefined) {
      clearInterval(this.host.pruneTimer)
      this.host.pruneTimer = undefined
    }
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
          return
        }
        this.host.statusText = '网络已变化，正在重新发现设备'
        await this.host.transferService.stopReceive()
        await this.stopDiscovery()
        await this.ensureReceiverAndDiscovery()
        this.probeTrustedDevices()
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
    const service = this.host.discoveryService
    this.host.discoveryService = undefined
    if (service) {
      await service.stop()
    }
    this.host.nearbyDevices = []
    this.host.deviceLastSeenAt.clear()
    this.host.confirmedDeviceLastSeenAt.clear()
    if (this.host.selectedDeviceId.length > 0) {
      this.host.selectedDeviceId = ''
    }
  }

  pruneStaleDevices(): void {
    const now = Date.now()
    const fresh = this.host.nearbyDevices.filter((device: DeviceInfo) => {
      return now - (this.host.deviceLastSeenAt.get(device.deviceId) ?? 0) < DEVICE_TTL_MS
    })
    const freshDeviceIds = fresh.map((device: DeviceInfo) => device.deviceId)
    this.host.deviceLastSeenAt.forEach((_lastSeenAt: number, deviceId: string) => {
      if (freshDeviceIds.indexOf(deviceId) < 0) {
        this.host.deviceLastSeenAt.delete(deviceId)
      }
    })
    this.host.confirmedDeviceLastSeenAt.forEach((lastSeenAt: number, deviceId: string) => {
      if (freshDeviceIds.indexOf(deviceId) < 0 || now - lastSeenAt >= DEVICE_TTL_MS) {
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

  /** “已连接”要求对端明确确认本 Pad，不能仅凭收到一次广播判定。 */
  isBidirectionallyAlive(deviceId: string): boolean {
    return Date.now() - (this.host.confirmedDeviceLastSeenAt.get(deviceId) ?? 0) < DEVICE_TTL_MS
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
          }
        })
      })
    })
  }

  async resumeTransferItem(item: TransferListItem, device: DeviceInfo): Promise<void> {
    if (!this.host.archiveService.sourceExists(item.stagingPath)) {
      throw new Error('Persistent staging source is missing')
    }
    const source = this.host.archiveService.restore(item.stagingPath ?? '', item.localPath, item.fileName,
      item.fileSize, item.fileType, item.sourceSize, item.sourceFileCount)
    await this.host.sendPreparedSource(source, device, item.id, item.groupId)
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
  }

  async submitPairing(): Promise<void> {
    const device = this.host.pairingTarget
    if (!device || this.host.pairingInput.length !== 6) {
      this.host.statusText = '请输入六位配对码'
      return
    }
    try {
      this.host.statusText = `正在校验 ${device.deviceName} 的配对码`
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
      const outcome = await this.host.transferService.requestPairing(device.ip, device.port, session)
      if (!outcome.response.accepted || !outcome.sharedSecret) {
        this.host.statusText = outcome.response.reason === 'protocol_incompatible' ?
          '配对失败：双端协议版本不一致，请更新到同一版本' : '配对失败：配对码错误或已过期'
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
      this.host.statusText = `配对失败：无法连接对方接收服务（${detail}）`
      this.host.showToast('配对失败，请确认 Mac 接收服务正在运行')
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
