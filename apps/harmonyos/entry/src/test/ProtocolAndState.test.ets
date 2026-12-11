import { describe, expect, it } from '@ohos/hypium'
import { common } from '@kit.AbilityKit'
import { picker } from '@kit.CoreFileKit'
import { DeviceInfo, FileMeta, LinkWatchFrame, TreeEntryResult, linkWatchAuthenticationText } from '../main/ets/common/Protocol'
import { HMTDocumentPicker, PadTransferController, PadTransferHost } from '../main/ets/controllers/PadTransferController'
import { PadNetworkController } from '../main/ets/controllers/PadNetworkController'
import { PadNetworkHost } from '../main/ets/controllers/PadNetworkHost'
import { PairingConfirmationOutcome } from '../main/ets/controllers/PairingConfirmationPolicy'
import { DiscoveryCallbacks, DiscoveryService } from '../main/ets/services/DiscoveryService'
import { ArchiveDirectorySummary, ArchiveService, ArchiveStorage, SendableSource } from '../main/ets/services/ArchiveService'
import { DropUriService } from '../main/ets/services/DropUriService'
import { OutgoingTransferCallbacks, OutgoingTransferCoordinator, OutgoingIdentity } from '../main/ets/services/OutgoingTransferCoordinator'
import { ReceiveDirectoryAccess, ReceiveDirectoryService } from '../main/ets/services/ReceiveDirectoryService'
import { StagingStorageService } from '../main/ets/services/StagingStorageService'
import { LinkWatchCallbacks, LinkWatchHandle, sendTransferAcknowledgement, SendFileOptions, TcpTransferService, TransferCallbacks } from '../main/ets/services/TcpTransferService'
import {
  TreeSource,
  TreeSourceEntry,
  encodeTreeEntryResult,
  parseTreeManifest,
  rebindTreeSource,
  validateTreeManifest,
} from '../main/ets/services/TreeProtocol'
import {
  authenticateTreeEntry,
  treeEntryAuthenticationText,
  verifyTreeEntryAuthentication,
} from '../main/ets/common/PairingSecurity'
import { TransferStore } from '../main/ets/persistence/TransferStore'
import {
  createFileMeta,
  createDeviceInfo,
  createPairingRequest,
  createReceiveDecision,
  createTransferAck,
  encodeJsonLine,
  wifiIpAddress,
} from '../main/ets/common/Protocol'
import { TransferDirection, TransferListItem, TransferListItemOptions, TransferState } from '../main/ets/models/TransferListItem'
import { TransferStateService } from '../main/ets/services/TransferStateService'
import { validateZipEntryName } from '../main/ets/services/ZipSafetyService'
import { ControlLineInbox } from '../main/ets/services/ControlLineInbox'
import { stagingEntryBelongsToTransfer } from '../main/ets/services/StagingStorageService'
import { stringToArrayBuffer } from '../main/ets/common/Bytes'
import {
  buildCastHeader,
  castPacket,
  CastMessageType,
  CastPacketFlags,
  concatBuffers,
  parseCastHeader,
  ScreenCastCipher,
} from '../main/ets/common/ScreenCastProtocol'
import {
  authenticateFileMeta,
  authenticatedUnpairRequest,
  verifyFileMetaAuthentication,
  verifyUnpairRequest,
  verifyLinkWatchFrame,
  matchesLinkWatchAck,
} from '../main/ets/common/PairingSecurity'

class StalledAcknowledgementSender {
  sentLine: string = ''

  sendLine(line: string): Promise<void> {
    this.sentLine = line
    return new Promise<void>(() => {})
  }
}

class DeferredUiTransferHost implements PadTransferHost {
  statusText: string = ''
  currentTransfers: Array<TransferListItem> = []
  historyTransfers: Array<TransferListItem> = []
  selectedDeviceIds: Array<string> = []
  selectedDeviceId: string = 'mac-id'
  deviceId: string = 'pad-id'
  identityFingerprint: string = 'pad-fingerprint'
  trustedSharedSecrets: Map<string, string> = new Map()
  activeTransferDeviceIds: Map<string, string> = new Map()
  connectedDevices: Array<DeviceInfo> = []
  selectedDevice: DeviceInfo | undefined = undefined
  freshDevices: Array<DeviceInfo> = []
  pendingUiTasks: Array<() => void> = []

  abilityContext(): common.UIAbilityContext {
    return { filesDir: '/data/app/files' } as common.UIAbilityContext
  }

  localDeviceName(): string {
    return 'Test Pad'
  }

  runOnUi(task: () => void): void {
    this.pendingUiTasks.push(task)
  }

  persistTransferState(_immediate?: boolean): void {}

  updateBackgroundTransferActivity(_active: boolean): void {}

  resumeWaitingTransfers(_device: DeviceInfo): void {}

  scheduleWaitingTransferRetry(_id: string): void {}

  confirmCancellation(_title: string, _message: string): Promise<number> {
    return Promise.resolve(0)
  }

  showToast(_message: string): void {}
}

class CompletingOutgoingCoordinator extends OutgoingTransferCoordinator {
  async sendPrepared(_source: SendableSource, _device: DeviceInfo, _identity: OutgoingIdentity,
    callbacks: OutgoingTransferCallbacks, transferId: string, _groupId?: string,
    _cleanupSource: boolean = true): Promise<boolean> {
    callbacks.onComplete(transferId)
    return true
  }
}

/** 模拟成功回执已到达、但关连接阶段报错的极端时序。 */
class PostSuccessFailureTransferService extends TcpTransferService {
  async sendDirectoryTreeToMac(options: SendFileOptions, _tree: TreeSource): Promise<void> {
    options.callbacks.onVerifying?.()
    options.callbacks.onVerified?.()
    throw new Error('connection_closed')
  }
}

class RecordingOutgoingCoordinator extends OutgoingTransferCoordinator {
  uris: Array<string> = []
  targets: Array<DeviceInfo> = []

  async sendUris(uris: Array<string>, targets: Array<DeviceInfo>, _context: common.UIAbilityContext,
    _identity: OutgoingIdentity, _callbacks: OutgoingTransferCallbacks): Promise<void> {
    this.uris = uris
    this.targets = targets
  }
}

class ExpiringDocumentPicker implements HMTDocumentPicker {
  private onSelect: () => void
  private selectedUris: Array<string>

  constructor(onSelect: () => void, selectedUris: Array<string>) {
    this.onSelect = onSelect
    this.selectedUris = selectedUris
  }

  async select(_options: picker.DocumentSelectOptions): Promise<Array<string>> {
    this.onSelect()
    return this.selectedUris
  }
}

class PickerTargetSnapshotController extends PadTransferController {
  private documentPicker: HMTDocumentPicker

  constructor(host: PadTransferHost, transferService: TcpTransferService, transferStore: TransferStore,
    archiveService: ArchiveService, stagingStorageService: StagingStorageService, dropUriService: DropUriService,
    transferStateService: TransferStateService, outgoingCoordinator: OutgoingTransferCoordinator,
    documentPicker: HMTDocumentPicker) {
    super(host, transferService, transferStore, archiveService, stagingStorageService, dropUriService,
      transferStateService, outgoingCoordinator)
    this.documentPicker = documentPicker
  }

  protected createDocumentPicker(_context: common.UIAbilityContext): HMTDocumentPicker {
    return this.documentPicker
  }
}

class RecordingNetworkDiscovery extends DiscoveryService {
  callbacks: DiscoveryCallbacks | undefined = undefined
  probes: Array<string> = []
  stopCalls: number = 0

  constructor() {
    super('test-peer', 'test-fingerprint')
  }

  override async start(_deviceName: string, _transferPort: number, _discoveryPort: number, _localIp: string,
    _networkName: string, _systemVersion: string, _screenCastPort: number,
    callbacks: DiscoveryCallbacks, _knownTargets: Array<string> = []): Promise<void> {
    this.callbacks = callbacks
  }

  override async stop(): Promise<void> {
    this.stopCalls += 1
  }

  override async probe(address: string): Promise<void> {
    this.probes.push(address)
  }

  emit(device: DeviceInfo): void {
    this.callbacks?.onDevice(device)
  }
}

class RecordingAutoConnectTransfer extends TcpTransferService {
  candidates: Array<string> = []
  legacyCandidates: Array<string> = []
  watches: Array<LinkWatchCallbacks> = []
  cancelled: number = 0
  receiverCallbacks?: TransferCallbacks

  override async startReceiver(_context: common.UIAbilityContext, _port: number,
    callbacks: TransferCallbacks, _receiveDirectory?: string): Promise<void> {
    this.receiverCallbacks = callbacks
  }

  override startLinkWatch(host: string, port: number, _requester: string, _target: string, _secret: string,
    callbacks: LinkWatchCallbacks): LinkWatchHandle {
    this.candidates.push(`${host}:${port}`)
    this.watches.push(callbacks)
    return { cancel: (): void => { this.cancelled += 1 } }
  }

  override async linkPing(host: string, port: number, _requester: string, _target: string,
    _timeout: number = 0): Promise<boolean> {
    this.legacyCandidates.push(`${host}:${port}`)
    return false
  }
}

class NetworkTestHost implements PadNetworkHost {
  transferService: TcpTransferService = new TcpTransferService()
  transferStore: TransferStore = new TransferStore()
  archiveService: ArchiveService = new ArchiveService()
  discoveryService: DiscoveryService | undefined
  deviceId: string = 'pad-id'
  identityFingerprint: string = 'pad-fingerprint'
  receiveDirectory: string = '/data/app/files/HMTrans/Received'
  trustedFingerprints: Map<string, string> = new Map()
  trustedSharedSecrets: Map<string, string> = new Map()
  trustedSecurityVersions: Map<string, number> = new Map()
  deviceLastSeenAt: Map<string, number> = new Map()
  confirmedDeviceLastSeenAt: Map<string, number> = new Map()
  activeTransferDeviceIds: Map<string, string> = new Map()
  pruneTimer: number | undefined = undefined
  pairingTimer: number | undefined = undefined
  persistenceTimer: number | undefined = undefined
  localTcpPort: number = 51888
  discoveryPort: number = 51889
  castPort: number = 51890
  targetIp: string = ''
  portText: string = '51888'
  statusText: string = ''
  networkName: string = 'Test Wi-Fi'
  localIp: string = '192.168.1.10'
  localDeviceDisplayName: string = 'Test Pad'
  nearbyDevices: Array<DeviceInfo> = []
  connectedDevices: Array<DeviceInfo> = []
  selectedDeviceId: string = ''
  selectedDeviceIds: Array<string> = []
  trustedDeviceIds: Array<string> = ['mac-id']
  reconnectingDeviceIds: Array<string> = []
  watchReachableDeviceIds: Array<string> = []
  watchConnectingDeviceIds: Array<string> = []
  currentTransfers: Array<TransferListItem> = []
  pairingCode: string = ''
  pairingSeconds: number = 0
  pairingTarget: DeviceInfo | undefined = undefined
  pairingInput: string = ''
  pairingSubmitting: boolean = false
  receiverEnabled: boolean = false
  discoveryEnabled: boolean = true
  autoReceiveTrustedEnabled: boolean = false
  receiverReady: boolean = false

  constructor(discoveryService?: DiscoveryService) {
    this.discoveryService = discoveryService
  }

  abilityContext(): common.UIAbilityContext {
    return { filesDir: '/data/app/files' } as common.UIAbilityContext
  }

  localDeviceName(): string { return 'Test Pad' }
  localSystemVersion(): string { return 'HarmonyOS 6' }
  runOnUi(task: () => void): void { task() }
  updateBackgroundTransferActivity(_active: boolean): void {}
  async trustDevice(_deviceId?: string, _fingerprint?: string, _sharedSecret?: string): Promise<void> {}
  async forgetTrustedDevice(_deviceId: string, _statusMessage: string): Promise<void> {}
  async rememberDevice(_device: DeviceInfo): Promise<void> {}
  isTrusted(deviceId?: string): boolean { return deviceId === 'mac-id' }
  resumeWaitingTransfers(_device: DeviceInfo): void {}
  scheduleWaitingTransferRetry(_id: string): void {}
  identityMatches(deviceId?: string, fingerprint?: string): boolean {
    return deviceId === 'mac-id' && fingerprint === 'mac-fingerprint'
  }
  persistedDevice(_deviceId: string): DeviceInfo | undefined {
    const device = createDeviceInfo('Mac', 51888, 'mac-id', '192.0.2.10', 'macOS', '26', 'mac-fingerprint')
    device.addressHistory = ['192.0.2.10', '192.0.2.11']
    return device
  }
  async saveTarget(): Promise<void> {}
  async sendPreparedSource(_source: SendableSource, _device: DeviceInfo, _reuseTransferId?: string,
    _groupId?: string, _cleanupSource?: boolean): Promise<boolean> { return false }
  markCurrentTransferState(_id: string, _state: TransferState, _detail: string): void {}
  completeTransfer(_id: string, _success: boolean, _detail: string, _localPath?: string): void {}
  updateCurrentTransfer(_id: string, _progress: number, _detail: string): void {}
  upsertCurrentTransfer(_item: TransferListItemOptions): void {}
  progressDetail(_id: string, _current: number, _total: number): string { return '' }
  historyDeviceIdForIncoming(_meta: FileMeta): string { return '' }
  async markReceivedFilePublished(_transferId: string, _fileName: string, _path: string): Promise<void> {}
  updateHistoryDetail(_id: string, _detailPrefix: string): void {}
  showToast(_message: string): void {}
  async confirmReceive(_sender: string, _fileName: string, _sizeText: string): Promise<boolean> { return false }

  // 测试环境禁止自动同意配对：默认拒绝，需要批准的用例可覆写。
  async confirmPairing(_deviceName: string, _platform: string, _fingerprintPrefix: string,
    _timeoutMs: number): Promise<PairingConfirmationOutcome> { return 'denied' }
}

class FailingNetworkDiscovery extends RecordingNetworkDiscovery {
  override probe(_address: string): Promise<void> {
    throw new Error('socket closed')
  }
}

class NetworkTestController extends PadNetworkController {
  private discoveries: Array<RecordingNetworkDiscovery>

  constructor(host: PadNetworkHost, discoveries: Array<RecordingNetworkDiscovery>) {
    super(host)
    this.discoveries = discoveries
  }

  protected createDiscoveryService(): DiscoveryService {
    const discovery = this.discoveries.shift()
    return discovery ?? new RecordingNetworkDiscovery()
  }

  override async refreshNetworkName(): Promise<void> {}
}

function createNetworkTestHost(discoveryService?: DiscoveryService): PadNetworkHost {
  return new NetworkTestHost(discoveryService)
}

class PreparationFailureCallbacks implements OutgoingTransferCallbacks {
  failedOptions: TransferListItemOptions | undefined = undefined
  failedDetail: string = ''

  onStatus(_value: string): void {}
  onBegin(_options: TransferListItemOptions, _deviceId: string): void {}
  onProgress(_transferId: string, _current: number, _total: number): void {}
  onComplete(_transferId: string): void {}
  onPermanentFailure(_transferId: string, _detail: string): void {}
  onWaiting(_transferId: string, _detail: string): void {}
  onActivity(_active: boolean): void {}
  onPreparationFailure(options: TransferListItemOptions, _deviceId: string, detail: string): void {
    this.failedOptions = options
    this.failedDetail = detail
  }
  onPreparationProgress(_transferId: string, _deviceId: string, _status: string): void {}
  onVerifying(_transferId: string): void {}
  onVerified(_transferId: string): void {}
  isSourceReferenced(_path: string): boolean { return false }
}

class FolderArchiveStorage implements ArchiveStorage {
  calls: Array<string> = []
  copiedSource: string = ''
  copiedDestination: string = ''
  ensuredPaths: Array<string> = []
  summarizedPath: string = ''
  compressedSource: string = ''
  compressedDestination: string = ''
  removedPaths: Array<string> = []
  summary: ArchiveDirectorySummary = { size: 8, count: 2 }
  copyError: string = ''
  compressionError: string = ''

  ensureDirectory(path: string): void { this.ensuredPaths.push(path) }

  isDirectory(_uri: string): boolean { return true }

  fileSize(path: string): number { return path.endsWith('.zip') ? 42 : 0 }

  async copyDirectory(sourceUri: string, destinationPath: string,
    onProgress?: (processed: number, total: number) => void): Promise<void> {
    this.calls.push('copy')
    if (onProgress) onProgress(1, 2)
    this.copiedSource = sourceUri
    this.copiedDestination = destinationPath
    if (this.copyError.length > 0) throw new Error(this.copyError)
  }

  async summarizeDirectory(path: string): Promise<ArchiveDirectorySummary> {
    this.calls.push('summary')
    this.summarizedPath = path
    return this.summary
  }

  async compressDirectory(sourcePath: string, archivePath: string): Promise<void> {
    this.calls.push('compress')
    this.compressedSource = sourcePath
    this.compressedDestination = archivePath
    if (this.compressionError.length > 0) throw new Error(this.compressionError)
  }

  removeDirectory(path: string): void {
    this.calls.push('remove')
    this.removedPaths.push(path)
  }
}

class ReceiveDirectoryAccessFake implements ReceiveDirectoryAccess {
  downloadCalls: number = 0
  downloadDirectory: string = '/storage/Users/currentUser/Download/com.HMTrans.app'
  downloadError: string = ''
  savedDirectory: string = ''
  savedError: string = ''
  persistedUris: Array<string> = []
  verifiedDirectories: Array<string> = []

  async activateDownloadDirectory(_context: common.UIAbilityContext): Promise<string> {
    this.downloadCalls++
    if (this.downloadError.length > 0) throw new Error(this.downloadError)
    return this.downloadDirectory
  }

  async activateSavedDirectory(_uri: string): Promise<string> {
    if (this.savedError.length > 0) throw new Error(this.savedError)
    return this.savedDirectory
  }

  async persistDirectoryPermission(uri: string): Promise<void> {
    this.persistedUris.push(uri)
  }

  ensureWritableDirectory(directory: string): void {
    this.verifiedDirectories.push(directory)
  }
}

export default function protocolAndStateTest(): void {
  describe('HMTrans protocol and state', () => {
    it('normalizes pairing code and keeps identity fields', 0, () => {
      const request = createPairingRequest(
        'pad-id', 'MatePad', 'HarmonyOS', '6.1.0', '192.168.1.10', 51888, 'fingerprint',
        'mac-id', 'mac-fingerprint', 'request-1', 'public-key', 1,
      )
      expect(request.requesterFingerprint).assertEqual('fingerprint')
      expect(request.targetDeviceId).assertEqual('mac-id')
      expect(request.version).assertEqual('0.2.0')
    })

    it('advertises resumable one-megabyte chunks', 0, () => {
      const meta = createFileMeta('large.bin', 3 * 1048576 + 1, 'digest')
      expect(meta.totalChunks).assertEqual(4)
      expect(meta.resumeSupported).assertTrue()
      const decision = createReceiveDecision(true, undefined, 1048576)
      expect(decision.resumeOffset).assertEqual(1048576)
      expect(encodeJsonLine(meta).endsWith('\n')).assertTrue()
    })

    it('creates a final-result acknowledgement bound to the transfer', 0, () => {
      const acknowledgement = createTransferAck('transfer-ack-1')
      expect(acknowledgement.type).assertEqual('transfer_ack')
      expect(acknowledgement.transferId).assertEqual('transfer-ack-1')
      expect(encodeJsonLine(acknowledgement)).assertEqual('{"type":"transfer_ack","transferId":"transfer-ack-1"}\n')
    })

    it('finishes a confirmed transfer when the acknowledgement send never settles', 0, async () => {
      const sender = new StalledAcknowledgementSender()

      await sendTransferAcknowledgement((line: string) => sender.sendLine(line), 'transfer-stalled-ack')

      expect(sender.sentLine).assertEqual('{"type":"transfer_ack","transferId":"transfer-stalled-ack"}\n')
    })

    it('does not revert to waiting after receiver success', 0, async () => {
      const device: DeviceInfo = createDeviceInfo('Mac', 51888, 'mac-id', '192.168.1.2', 'macOS', '26', 'mac-fingerprint')
      const identity: OutgoingIdentity = {
        deviceId: 'pad-id', deviceName: 'MatePad', fingerprint: 'pad-fingerprint', sharedSecrets: new Map<string, string>(),
      }
      const tree: TreeSource = {
        transferId: 'shared-1', rootName: 'folder', entries: [], manifestText: '{}',
        manifestSha256: 'a'.repeat(64), totalSize: 0, fileCount: 0, version: 1,
      }
      const source: SendableSource = {
        uri: '/data/app/files/folder', originalUri: 'file://docs/folder', displayName: 'folder',
        isArchive: false, fileSize: 0, fileType: '文件夹', stagingOwned: false,
        sourceSize: 0, sourceFileCount: 0, tree,
      }
      let verified: number = 0
      let waiting: number = 0
      let failed: number = 0
      const callbacks: OutgoingTransferCallbacks = {
        onStatus: (_value: string) => {},
        onBegin: (_options: TransferListItemOptions, _deviceId: string) => {},
        onProgress: (_transferId: string, _current: number, _total: number) => {},
        onComplete: (_transferId: string) => {},
        onPermanentFailure: (_transferId: string, _detail: string) => { failed += 1 },
        onWaiting: (_transferId: string, _detail: string) => { waiting += 1 },
        onActivity: (_active: boolean) => {},
        onPreparationFailure: (_options: TransferListItemOptions, _deviceId: string, _detail: string) => {},
        onPreparationProgress: (_transferId: string, _deviceId: string, _status: string) => {},
        onVerifying: (_transferId: string) => {},
        onVerified: (_transferId: string) => { verified += 1 },
        isSourceReferenced: (_path: string) => false,
      }
      const coordinator = new OutgoingTransferCoordinator(
        new PostSuccessFailureTransferService(), new ArchiveService())

      await coordinator.sendPrepared(source, device, identity, callbacks, 'transfer-verified')

      expect(verified).assertEqual(1)
      expect(waiting).assertEqual(0)
      expect(failed).assertEqual(0)
    })

    it('binds unpair request to both stable device identities', 0, () => {
      const secret = '33'.repeat(32)
      const request = authenticatedUnpairRequest('pad-id', 'pad-fingerprint', 'mac-id', secret)
      expect(request.type).assertEqual('unpair_request')
      expect(request.requesterDeviceId).assertEqual('pad-id')
      expect(request.requesterFingerprint).assertEqual('pad-fingerprint')
      expect(request.targetDeviceId).assertEqual('mac-id')
      expect(verifyUnpairRequest(request, secret)).assertTrue()
    })

    it('rejects tampered authenticated file metadata', 0, () => {
      const secret = '44'.repeat(32)
      const signed = authenticateFileMeta(
        createFileMeta('report.pdf', 123, 'a'.repeat(64), 'mac-id', 'Mac', 'macOS', 'transfer-1',
          'file', 'report.pdf', 123, 1, 'mac-fingerprint'),
        secret,
      )
      expect(verifyFileMetaAuthentication(signed, secret)).assertTrue()
      signed.senderName = '伪造名称'
      expect(verifyFileMetaAuthentication(signed, secret)).assertFalse()
    })

    it('advertises and displays the Pad local IPv4 address', 0, () => {
      const localIp = wifiIpAddress(0xC0A80121)
      expect(localIp).assertEqual('192.168.1.33')
      expect(wifiIpAddress(0xC0A803CC)).assertEqual('192.168.3.204')
      const device = createDeviceInfo('Linksc的MatePad Pro', 51888, 'pad-id', localIp,
        'HUAWEI Q6', 'HarmonyOS6.1.0', 'fingerprint')
      expect(device.deviceName).assertEqual('Linksc的MatePad Pro')
      expect(device.ip).assertEqual('192.168.1.33')
    })

    it('moves a completed task into durable history', 0, () => {
      const state = new TransferStateService()
      const item = new TransferListItem({
        id: 'transfer-1', fileName: 'photo.jpg', peerName: 'Mac', direction: TransferDirection.Sending, progress: 50,
        detail: '传输中', state: TransferState.Active, timeText: '12:00', startedAt: Date.now(), fileSize: 100,
        fileType: 'JPG', deviceId: 'mac-id',
      })
      const result = state.complete([item], item.id, true, '发送完成', undefined, 'mac-id')
      expect(result.current.length).assertEqual(0)
      expect(result.historyItem?.state).assertEqual('已完成')
      expect(result.historyItem?.progress).assertEqual(100)
    })

    it('refreshes visible history after send completion without delaying state migration', 0, async () => {
      const host = new DeferredUiTransferHost()
      const item = new TransferListItem({
        id: 'transfer-ui-complete', fileName: 'photo.jpg', peerName: 'Mac', direction: TransferDirection.Sending,
        progress: 100, detail: '传输中', state: TransferState.Active, timeText: '12:00', startedAt: Date.now(),
        fileSize: 100, fileType: 'JPG', deviceId: 'mac-id',
      })
      host.currentTransfers = [item]
      const archiveService = new ArchiveService()
      const coordinator = new CompletingOutgoingCoordinator(new TcpTransferService(), archiveService)
      const controller = new PadTransferController(host, new TcpTransferService(), new TransferStore(), archiveService,
        new StagingStorageService(), new DropUriService(), new TransferStateService(), coordinator)
      const source: SendableSource = {
        uri: '/staging/photo.jpg', originalUri: 'file://docs/photo.jpg', displayName: 'photo.jpg', isArchive: false,
        fileSize: 100, fileType: 'JPG', stagingOwned: false, sourceSize: 100, sourceFileCount: 1,
      }
      const device: DeviceInfo = createDeviceInfo('Mac', 51888, 'mac-id', '192.168.1.2', 'macOS', '26', 'mac-fingerprint')

      await controller.sendPreparedSource(source, device, item.id)

      expect(host.currentTransfers.length).assertEqual(0)
      expect(host.historyTransfers.length).assertEqual(1)
      expect(host.historyTransfers[0].state).assertEqual('已完成')
      // Repeat 按键值复用节点：完成后历史行必须是原对象实例，否则行会冻结在旧状态。
      expect(host.historyTransfers[0] === item).assertTrue()
      expect(host.pendingUiTasks.length).assertEqual(1)
    })

    it('converges completion on the same item instance for Repeat key reuse', 0, () => {
      const state = new TransferStateService()
      const item = new TransferListItem({
        id: 'transfer-same-instance', fileName: 'video.mp4', peerName: 'Mac', direction: TransferDirection.Sending,
        progress: 80, detail: '传输中', state: TransferState.Active, timeText: '12:00', startedAt: Date.now(),
        fileSize: 200, fileType: 'MP4', deviceId: 'mac-id',
      })
      const result = state.complete([item], item.id, true, '发送完成', '/download/video.mp4', 'mac-id')
      expect(result.current.length).assertEqual(0)
      expect(result.historyItem === item).assertTrue()
      expect(item.progress).assertEqual(100)
      expect(item.state).assertEqual('已完成')
      expect(item.localPath).assertEqual('/download/video.mp4')
      expect(item.detail.startsWith('发送完成')).assertFalse()
      expect(item.detail.indexOf('MP4') >= 0).assertTrue()
      expect(item.detail.indexOf('200 B') >= 0).assertTrue()
    })

    it('keeps the picker-time target when a deep folder selection outlives discovery', 0, async () => {
      const host = new DeferredUiTransferHost()
      const device: DeviceInfo = createDeviceInfo('Mac', 51888, 'mac-id', '192.168.1.2', 'macOS', '26', 'mac-fingerprint')
      const pickerUri = 'pickerfile://docs/storage/Users/currentUser/Images/%E5%8E%86%E5%8F%B2%E5%9B%BE%E5%BA%93'
      host.connectedDevices = [device]
      host.freshDevices = [device]
      host.selectedDevice = device
      host.selectedDeviceId = device.deviceId
      host.selectedDeviceIds = [device.deviceId]
      const documentPicker = new ExpiringDocumentPicker(() => {
        host.connectedDevices = []
        host.freshDevices = []
        host.selectedDevice = undefined
        host.selectedDeviceId = ''
        host.selectedDeviceIds = []
      }, [pickerUri])
      const archiveService = new ArchiveService()
      const coordinator = new RecordingOutgoingCoordinator(new TcpTransferService(), archiveService)
      const controller = new PickerTargetSnapshotController(host, new TcpTransferService(), new TransferStore(),
        archiveService, new StagingStorageService(), new DropUriService(), new TransferStateService(),
        coordinator, documentPicker)

      await controller.selectAndSendFile()

      expect(coordinator.uris.length).assertEqual(1)
      expect(coordinator.uris[0]).assertEqual(pickerUri)
      expect(coordinator.targets.length).assertEqual(1)
      expect(coordinator.targets[0].deviceId).assertEqual('mac-id')
    })

    it('keeps running discovery and selection when the page resumes', 0, async () => {
      const discovery = new RecordingNetworkDiscovery()
      const host = createNetworkTestHost(discovery)
      const controller = new NetworkTestController(host, [])
      const device = createDeviceInfo('Mac', 51888, 'mac-id', '192.0.2.10', 'macOS', '26', 'mac-fingerprint')
      host.nearbyDevices = [device]
      host.deviceLastSeenAt.set(device.deviceId, Date.now())
      host.selectedDeviceId = device.deviceId
      host.selectedDeviceIds = [device.deviceId]

      await controller.ensureReceiverAndDiscovery()

      expect(host.discoveryService === discovery).assertTrue()
      expect(discovery.stopCalls).assertEqual(0)
      expect(host.nearbyDevices.length).assertEqual(1)
      expect(host.selectedDeviceId).assertEqual('mac-id')
    })

    it('rejects a probe when the discovery service is stopped', 0, async () => {
      const discovery = new DiscoveryService('pad-id', 'pad-fingerprint')
      let failure = ''

      try {
        await discovery.probe('192.0.2.10')
      } catch (err) {
        failure = `${err}`
      }

      expect(failure.length > 0).assertTrue()
    })

    it('surfaces discovery probe failures instead of silently reconnecting', 0, () => {
      const host = createNetworkTestHost(new FailingNetworkDiscovery())
      const controller = new PadNetworkController(host)
      let failure = ''

      try {
        controller.probeTrustedDevices('mac-id')
      } catch (err) {
        failure = `${err}`
      }

      expect(failure).assertEqual('')
      expect(host.statusText).assertEqual('设备探测失败：Error: socket closed')
    })

    it('retries trusted-device probes after the first packet is lost', 0, async () => {
      const staleDiscovery = new RecordingNetworkDiscovery()
      const discovery = new RecordingNetworkDiscovery()
      const host = createNetworkTestHost(staleDiscovery)
      const controller = new NetworkTestController(host, [discovery])
      const device = createDeviceInfo('Mac', 51888, 'mac-id', '192.0.2.10', 'macOS', '26', 'mac-fingerprint')

      controller.reconnectTrustedDevice(device)
      for (let attempt = 0; attempt < 20 && discovery.probes.length < 2; attempt += 1) {
        await new Promise<void>((resolve) => setTimeout(resolve, 50))
      }

      expect(staleDiscovery.stopCalls).assertEqual(1)
      expect(discovery.probes.join(',')).assertEqual('192.0.2.10,192.0.2.11')
      for (let attempt = 0; attempt < 20 && discovery.probes.length < 4; attempt += 1) {
        await new Promise<void>((resolve) => setTimeout(resolve, 100))
      }
      expect(discovery.probes.length >= 4).assertTrue()
      expect(discovery.probes.slice(0, 4).join(',')).assertEqual('192.0.2.10,192.0.2.11,192.0.2.10,192.0.2.11')
      await new Promise<void>((resolve) => setTimeout(resolve, 5600))
    })

    it('starts Watch immediately on a verified discovery without requiring a card tap', 0, async () => {
      const discovery = new RecordingNetworkDiscovery()
      const host = createNetworkTestHost()
      const transport = new RecordingAutoConnectTransfer()
      host.transferService = transport
      host.trustedSharedSecrets.set('mac-id', 'a'.repeat(64))
      const controller = new NetworkTestController(host, [discovery])
      await controller.startDiscovery()

      const first = createDeviceInfo('Mac', 51888, 'mac-id', '192.0.2.10', 'macOS', '26', 'mac-fingerprint')
      first.transferCapabilities = ['link-watch-v1']
      first.acknowledgedDeviceId = 'pad-id'
      discovery.emit(first)
      expect(transport.candidates.join(',')).assertEqual('192.0.2.10:51888')
      expect(controller.isBidirectionallyAlive('mac-id')).assertFalse()

      const fresh = createDeviceInfo('Mac', 51889, 'mac-id', '192.0.2.25', 'macOS', '26', 'mac-fingerprint')
      fresh.transferCapabilities = ['link-watch-v1']
      discovery.emit(fresh)
      discovery.emit(fresh)
      expect(transport.cancelled).assertEqual(1)
      expect(transport.candidates.join(',')).assertEqual('192.0.2.10:51888,192.0.2.25:51889')
      transport.watches[0].onConfirmed()
      expect(controller.isBidirectionallyAlive('mac-id')).assertFalse()
      transport.watches[1].onConfirmed()
      expect(controller.isBidirectionallyAlive('mac-id')).assertTrue()
      await controller.stopDiscovery()
    })

    it('responds to authenticated inbound Watch with one outbound attempt, not an online label', 0, async () => {
      const host = createNetworkTestHost()
      const transport = new RecordingAutoConnectTransfer()
      host.transferService = transport
      host.trustedSharedSecrets.set('mac-id', 'a'.repeat(64))
      const controller = new NetworkTestController(host, [new RecordingNetworkDiscovery()])
      await controller.startReceiver(host.abilityContext())
      transport.receiverCallbacks?.onLinkWatchPresence?.('mac-id', true)
      transport.receiverCallbacks?.onLinkWatchPresence?.('mac-id', true)
      expect(transport.candidates.join(',')).assertEqual('192.0.2.10:51888')
      expect(host.watchReachableDeviceIds.join(',')).assertEqual('mac-id')
      expect(host.watchConnectingDeviceIds.join(',')).assertEqual('mac-id')
      expect(controller.isBidirectionallyAlive('mac-id')).assertFalse()
      transport.watches[0].onConfirmed()
      expect(host.watchConnectingDeviceIds.length).assertEqual(0)
      expect(controller.isBidirectionallyAlive('mac-id')).assertTrue()
      await controller.stopDiscovery()
    })

    it('checks acknowledged legacy discovery over TCP without trusting the UDP acknowledgement', 0, async () => {
      const discovery = new RecordingNetworkDiscovery()
      const host = createNetworkTestHost()
      const transport = new RecordingAutoConnectTransfer()
      host.transferService = transport
      const controller = new NetworkTestController(host, [discovery])
      await controller.startDiscovery()
      const device = createDeviceInfo('Mac', 51888, 'mac-id', '192.0.2.10', 'macOS', '26', 'mac-fingerprint')
      device.acknowledgedDeviceId = 'pad-id'
      discovery.emit(device)
      expect(transport.legacyCandidates.join(',')).assertEqual('192.0.2.10:51888')
      expect(controller.isBidirectionallyAlive('mac-id')).assertFalse()
      await controller.stopDiscovery()
    })

    it('ignores callbacks from a stopped discovery service', 0, async () => {
      const first = new RecordingNetworkDiscovery()
      const second = new RecordingNetworkDiscovery()
      const host = createNetworkTestHost()
      const controller = new NetworkTestController(host, [first, second])
      const device = createDeviceInfo('Mac', 51888, 'mac-id', '192.0.2.10', 'macOS', '26', 'mac-fingerprint')

      await controller.startDiscovery()
      await controller.stopDiscovery()
      await controller.startDiscovery()
      first.emit(device)

      expect(host.nearbyDevices.length).assertEqual(0)
      expect(host.deviceLastSeenAt.size).assertEqual(0)
    })

    it('uses the native bundle-owned Download directory by default', 0, async () => {
      const access = new ReceiveDirectoryAccessFake()
      const service = new ReceiveDirectoryService(access)
      const context = { filesDir: '/data/app/files' } as common.UIAbilityContext

      const directory = await service.prepare(context, 'file://docs/custom')

      expect(directory).assertEqual(access.downloadDirectory)
      expect(access.downloadCalls).assertEqual(1)
      expect(service.usesPublicDownloadDirectory()).assertTrue()
    })

    it('falls back to the private directory when native and saved directories are invalid', 0, async () => {
      const access = new ReceiveDirectoryAccessFake()
      access.downloadError = 'download unavailable'
      access.savedError = 'invalid saved uri'
      const service = new ReceiveDirectoryService(access)
      const context = { filesDir: '/data/app/files' } as common.UIAbilityContext

      const directory = await service.prepare(context, 'file://docs/custom')

      expect(directory).assertEqual('/data/app/files/HMTrans/Received')
      expect(access.verifiedDirectories.join(',')).assertEqual('/data/app/files/HMTrans/Received')
      expect(service.usesPublicDownloadDirectory()).assertFalse()
    })

    it('stages a picker folder URI before summarizing and compressing it', 0, async () => {
      const storage = new FolderArchiveStorage()
      const context = { filesDir: '/data/app/files' } as common.UIAbilityContext
      const pickerUri = 'file://docs/storage/Users/currentUser/Images/%E5%8E%86%E5%8F%B2%E5%9B%BE%E5%BA%93'
      const stagedDirectory = `${context.filesDir}/HMTrans/Staging/Sources/transfer-folder/历史图库`
      const archivePath = `${context.filesDir}/HMTrans/Staging/Archives/transfer-folder-历史图库.zip`

      const source = await new ArchiveService(storage).prepare(pickerUri, context, 'transfer-folder')

      expect(source.displayName).assertEqual('历史图库')
      expect(source.isArchive).assertTrue()
      expect(source.fileType).assertEqual('文件夹')
      expect(source.sourceSize).assertEqual(8)
      expect(source.sourceFileCount).assertEqual(2)
      expect(source.uri).assertEqual(archivePath)
      expect(source.fileSize).assertEqual(42)
      expect(storage.copiedSource).assertEqual(pickerUri)
      expect(storage.copiedDestination).assertEqual(`${context.filesDir}/HMTrans/Staging/Sources/transfer-folder`)
      expect(storage.ensuredPaths.indexOf(stagedDirectory) < 0).assertTrue()
      expect(storage.summarizedPath).assertEqual(stagedDirectory)
      expect(storage.compressedSource).assertEqual(stagedDirectory)
      expect(storage.compressedDestination).assertEqual(archivePath)
      expect(storage.calls.join(',')).assertEqual('copy,summary,compress,remove')
      expect(storage.removedPaths.length).assertEqual(1)
      expect(storage.removedPaths[0]).assertEqual(`${context.filesDir}/HMTrans/Staging/Sources/transfer-folder`)
    })

    it('stages the picker folder before building the tree manifest', 0, async () => {      const storage = new FolderArchiveStorage()
      const context = { filesDir: '/data/app/files' } as common.UIAbilityContext
      const pickerUri = 'file://docs/storage/Users/currentUser/Images/%E5%8E%86%E5%8F%B2%E5%9B%BE%E5%BA%93'
      const stagedDirectory = `${context.filesDir}/HMTrans/Staging/Sources/transfer-tree/历史图库`
      const fakeEntries: Array<TreeSourceEntry> = [{
        entry: { path: '历史图库/a.jpg', kind: 'file', size: 8, sha256: '0'.repeat(64) },
        path: `${stagedDirectory}/a.jpg`,
      }]
      const fakeTree: TreeSource = {
        transferId: 'transfer-tree',
        rootName: '历史图库',
        entries: fakeEntries,
        manifestText: '{}', manifestSha256: 'f'.repeat(64), totalSize: 8, fileCount: 1, version: 1,
      }
      const builtRoots: Array<string> = []
      const archiveService = new ArchiveService(storage,
        (rootPath: string, rootName: string, _transferId: string,
          _hashFile: (path: string) => Promise<string>,
          _onProgress?: (processed: number, total: number) => void): Promise<TreeSource> => {
          builtRoots.push(rootPath)
          expect(rootName).assertEqual('历史图库')
          return Promise.resolve(fakeTree)
        })

      const source = await archiveService.prepare(pickerUri, context, 'transfer-tree', true,
        (_status: string): void => {}, false)

      expect(storage.copiedSource).assertEqual(pickerUri)
      expect(storage.copiedDestination).assertEqual(`${context.filesDir}/HMTrans/Staging/Sources/transfer-tree`)
      // 官方契约：fs.listFile 只接受沙箱路径，树清单必须对暂存后的真实路径枚举。
      expect(builtRoots.length).assertEqual(1)
      expect(builtRoots[0]).assertEqual(stagedDirectory)
      expect(source.uri).assertEqual(stagedDirectory)
      expect(source.isArchive).assertFalse()
      expect(source.stagingOwned).assertTrue()
      expect(source.tree !== undefined).assertTrue()
      expect(source.fileSize).assertEqual(8)
      expect(source.sourceFileCount).assertEqual(1)
      expect(storage.calls.join(',')).assertEqual('copy')
    })

    it('rebinds a shared tree manifest to the per-target transfer id', 0, () => {
      const entries: Array<TreeSourceEntry> = [{
        entry: { path: '图库/a.jpg', kind: 'file', size: 8, sha256: '0'.repeat(64) },
        path: '/staging/图库/a.jpg',
      }]
      const tree: TreeSource = {
        transferId: 'group-0-shared',
        rootName: '图库',
        entries,
        manifestText: '{}',
        manifestSha256: 'a'.repeat(64),
        totalSize: 8,
        fileCount: 1,
        version: 1,
      }

      const rebound = rebindTreeSource(tree, 'group-0-0')

      expect(rebound === tree).assertFalse()
      expect(rebound.transferId).assertEqual('group-0-0')
      expect(rebound.entries === entries).assertTrue()
      expect(rebound.totalSize).assertEqual(8)
      expect(rebound.fileCount).assertEqual(1)
      const manifest = parseTreeManifest(rebound.manifestText)
      expect(manifest.transferId).assertEqual('group-0-0')
      expect(manifest.rootName).assertEqual('图库')
      expect(manifest.entries.length).assertEqual(1)
      expect(manifest.entries[0].sha256).assertEqual('0'.repeat(64))
      // 清单内容变了，哈希必须跟着变，否则接收端校验失败。
      expect(rebound.manifestSha256 === tree.manifestSha256).assertFalse()
      expect(rebound.manifestSha256.length).assertEqual(64)
      // 同一 ID 重绑定时必须原样返回，避免发送路径重复重算。
      expect(rebindTreeSource(rebound, 'group-0-0') === rebound).assertTrue()
    })

    it('keeps tree-v2 structural manifests hash-free and version-stable', 0, () => {
      const entries: Array<TreeSourceEntry> = [
        { entry: { path: '图库', kind: 'directory', size: 0 }, path: '/staging/图库' },
        { entry: { path: '图库/a.jpg', kind: 'file', size: 8 }, path: '/staging/图库/a.jpg' },
      ]
      const tree: TreeSource = {
        transferId: 'group-1-shared',
        rootName: '图库',
        entries,
        manifestText: '{}',
        manifestSha256: 'b'.repeat(64),
        totalSize: 8,
        fileCount: 1,
        version: 2,
      }

      const rebound = rebindTreeSource(tree, 'group-1-0')
      expect(rebound.version).assertEqual(2)
      const manifest = parseTreeManifest(rebound.manifestText)
      expect(manifest.transferId).assertEqual('group-1-0')
      expect(manifest.entries[1].sha256 === undefined).assertTrue()
      // 结构清单在 tree-v2 下允许没有逐文件哈希。
      validateTreeManifest(manifest, false)
      expect(() => validateTreeManifest(manifest, true)).assertThrowError('目录树文件条目缺少 SHA-256')
    })

    it('authenticates and rejects tampered tree-v2 entry digests', 0, () => {
      const secret = 'cd'.repeat(32)
      const digest = '1'.repeat(64)
      const trailer = authenticateTreeEntry(secret, 'transfer-v2', 7, '图库/a.jpg', 8, digest)
      const text = treeEntryAuthenticationText('transfer-v2', 7, '图库/a.jpg', 8, digest)
      expect(text.length > 0).assertTrue()
      expect(encodeTreeEntryResult('transfer-v2', 7, digest).type).assertEqual('tree_entry')
      expect(trailer.signature !== undefined).assertTrue()
      expect(verifyTreeEntryAuthentication(trailer, 'transfer-v2', '图库/a.jpg', 8, secret)).assertTrue()
      const tampered: TreeEntryResult = {
        type: 'tree_entry',
        transferId: 'transfer-v2',
        index: 7,
        sha256: '2'.repeat(64),
        signature: trailer.signature,
      }
      expect(verifyTreeEntryAuthentication(tampered, 'transfer-v2', '图库/a.jpg', 8, secret)).assertFalse()
    })

    it('keeps folder semantics when picker preparation fails', 0, async () => {
      const storage = new FolderArchiveStorage()
      storage.copyError = 'permission denied'
      const context = { filesDir: '/data/app/files' } as common.UIAbilityContext
      const device: DeviceInfo = createDeviceInfo('Mac', 51888, 'mac-id', '192.168.1.2', 'macOS', '26', 'mac-fingerprint')
      const identity: OutgoingIdentity = {
        deviceId: 'pad-id', deviceName: 'MatePad', fingerprint: 'pad-fingerprint', sharedSecrets: new Map<string, string>(),
      }
      const callbacks = new PreparationFailureCallbacks()
      const coordinator = new OutgoingTransferCoordinator(new TcpTransferService(), new ArchiveService(storage))

      await coordinator.sendUris(['file://docs/历史图库'], [device], context, identity, callbacks)

      expect(callbacks.failedOptions?.fileType).assertEqual('文件夹')
      expect(callbacks.failedOptions?.fileName).assertEqual('历史图库')
      expect(callbacks.failedDetail.indexOf('permission denied') >= 0).assertTrue()
    })

    it('rejects an empty picked folder and removes its staging copy', 0, async () => {
      const storage = new FolderArchiveStorage()
      storage.summary = { size: 0, count: 0 }
      const context = { filesDir: '/data/app/files' } as common.UIAbilityContext
      let detail = ''
      try {
        await new ArchiveService(storage).prepare('file://docs/empty', context, 'transfer-empty')
      } catch (err) {
        detail = err instanceof Error ? err.message : `${err}`
      }

      expect(detail).assertEqual('所选文件夹为空，无法发送')
      expect(storage.compressedSource).assertEqual('')
      expect(storage.calls.join(',')).assertEqual('copy,summary,remove,remove')
      expect(storage.removedPaths[0]).assertEqual(`${context.filesDir}/HMTrans/Staging/Sources/transfer-empty`)
      expect(storage.removedPaths[1]).assertEqual(`${context.filesDir}/HMTrans/Staging/Archives/transfer-empty-empty.zip`)
    })

    it('removes staged folder content when compression fails', 0, async () => {
      const storage = new FolderArchiveStorage()
      storage.compressionError = 'disk full'
      const context = { filesDir: '/data/app/files' } as common.UIAbilityContext
      let detail = ''
      try {
        await new ArchiveService(storage).prepare('file://docs/folder', context, 'transfer-failed')
      } catch (err) {
        detail = err instanceof Error ? err.message : `${err}`
      }

      expect(detail).assertEqual('Unable to compress folder: Error: disk full')
      expect(storage.removedPaths.length).assertEqual(2)
      expect(storage.removedPaths[0]).assertEqual(`${context.filesDir}/HMTrans/Staging/Sources/transfer-failed`)
      expect(storage.removedPaths[1]).assertEqual(`${context.filesDir}/HMTrans/Staging/Archives/transfer-failed-folder.zip`)
    })

    it('returns a reconnecting task to active when byte progress resumes', 0, () => {
      const state = new TransferStateService()
      const item = new TransferListItem({
        id: 'transfer-resumed', fileName: 'video.mp4', peerName: 'Mac', direction: TransferDirection.Sending,
        progress: 25, detail: '连接中断，已保存断点', state: TransferState.Waiting, timeText: '12:00',
        startedAt: Date.now(), fileSize: 400, fileType: 'MP4', deviceId: 'mac-id',
      })
      state.updateProgress([item], item.id, 50, '200 B / 400 B')
      expect(item.state).assertEqual(TransferState.Active)
      expect(item.progress).assertEqual(50)
    })

    it('rejects zip traversal and absolute entry names', 0, () => {
      expect(() => validateZipEntryName('../escape.txt')).assertThrowError('文件夹归档包含不安全路径')
      expect(() => validateZipEntryName('safe/../../escape.txt')).assertThrowError('文件夹归档包含不安全路径')
      expect(() => validateZipEntryName('/absolute/file.txt')).assertThrowError('文件夹归档包含不安全路径')
      expect(() => validateZipEntryName('C:/absolute/file.txt')).assertThrowError('文件夹归档包含不安全路径')
      expect(() => validateZipEntryName('safe\\..\\escape.txt')).assertThrowError('文件夹归档包含不安全路径')
      validateZipEntryName('folder/nested/photo.jpg')
    })

    it('keeps an early final response until the sender awaits it', 0, async () => {
      const inbox = new ControlLineInbox()
      inbox.append(stringToArrayBuffer('{"type":"receive_decision","accepted":true}\n' +
        '{"type":"transfer_success","transferId":"transfer-1"}\n'))
      const decision = await inbox.nextLine()
      const result = await inbox.nextLine()
      expect(decision.indexOf('receive_decision') >= 0).assertTrue()
      expect(result.indexOf('transfer_success') >= 0).assertTrue()
    })

    it('matches only exact staging artifacts for an active transfer', 0, () => {
      expect(stagingEntryBelongsToTransfer('transfer-1.part', 'transfer-1')).assertTrue()
      expect(stagingEntryBelongsToTransfer('transfer-1.meta.json', 'transfer-1')).assertTrue()
      expect(stagingEntryBelongsToTransfer('transfer-1-folder.zip', 'transfer-1')).assertTrue()
      expect(stagingEntryBelongsToTransfer('transfer-10.part', 'transfer-1')).assertFalse()
      expect(stagingEntryBelongsToTransfer('old-transfer-1.part', 'transfer-1')).assertFalse()
    })

    it('encodes HMCS header fields with big-endian lengths', 0, () => {
      const payload = stringToArrayBuffer('frame')
      const packet = castPacket(CastMessageType.VIDEO_FRAME,
        CastPacketFlags.ENCRYPTED | CastPacketFlags.KEY_FRAME, payload, 42, 9000)
      const header = parseCastHeader(packet.slice(0, 32))
      expect(header.type).assertEqual(CastMessageType.VIDEO_FRAME)
      expect(header.flags).assertEqual(CastPacketFlags.ENCRYPTED | CastPacketFlags.KEY_FRAME)
      expect(header.sequence).assertEqual(42)
      expect(header.ptsUs).assertEqual(9000)
      expect(header.payloadLength).assertEqual(payload.byteLength)
    })

    it('encrypts cast frames and rejects modified authentication data', 0, async () => {
      const secret = '11'.repeat(32)
      const cipher = new ScreenCastCipher(secret, 'session-1')
      const plain = stringToArrayBuffer('screen-frame')
      const header = buildCastHeader(CastMessageType.VIDEO_FRAME, CastPacketFlags.ENCRYPTED,
        plain.byteLength + 28, 1, 100)
      const sealed = await cipher.encrypt(plain, header)
      const opened = await cipher.decrypt(sealed, header)
      expect(new Uint8Array(opened).length).assertEqual(new Uint8Array(plain).length)
      const modifiedHeader = concatBuffers([header.slice(0, 31), new Uint8Array([1]).buffer])
      let rejected = false
      try { await cipher.decrypt(sealed, modifiedHeader) } catch (_) { rejected = true }
      expect(rejected).assertTrue()
    })

    it('orders watch authentication fields and rejects stale or misdirected acknowledgements', 0, () => {
      const secret = '22'.repeat(32)
      const now = 1700000000000
      const request: LinkWatchFrame = {
        type: 'link_watch', requesterDeviceId: 'fixture-mac', targetDeviceId: 'fixture-pad',
        requestId: '00000000-0000-4000-8000-000000000001', issuedAt: now,
        signature: '2f334a8d4912fdb0628e37e2ed243e4d4651082adac35826885431b4c5b1b599',
      }
      const ack: LinkWatchFrame = {
        type: 'link_watch_ack', requesterDeviceId: request.requesterDeviceId, targetDeviceId: 'different-pad',
        requestId: request.requestId, issuedAt: now,
        signature: 'a014f31d5dfe6770c890f3babfb581756c22836af3d107919ba3ef6008a02bee',
      }
      // The host TextEncoder mock reports zero bytes. Real UTF-8 lengths and the HMAC
      // are exercised by the native interoperability fixture.
      expect(linkWatchAuthenticationText(request).replace(/(^|\|)\d+:/g, '$1')).assertEqual(
        'link_watch|fixture-mac|fixture-pad|00000000-0000-4000-8000-000000000001|1700000000000')
      expect(verifyLinkWatchFrame(request, secret, now + 16000)).assertFalse()
      expect(verifyLinkWatchFrame(request, 'invalid-secret', now)).assertFalse()
      expect(matchesLinkWatchAck(request, request, secret)).assertFalse()
      expect(matchesLinkWatchAck(ack, request, secret)).assertFalse()
    })

    it('rejects media ciphertext replayed after a TCP reconnect', 0, async () => {
      const secret = '22'.repeat(32)
      const previous = new ScreenCastCipher(secret, 'session|connection-a')
      const reconnected = new ScreenCastCipher(secret, 'session|connection-b')
      const plain = stringToArrayBuffer('old-frame')
      const header = buildCastHeader(CastMessageType.VIDEO_FRAME, CastPacketFlags.ENCRYPTED,
        plain.byteLength + 28, 1, 100)
      const sealed = await previous.encrypt(plain, header)
      let rejected = false
      try { await reconnected.decrypt(sealed, header) } catch (_) { rejected = true }
      expect(rejected).assertTrue()
    })
  })
}
