import { common } from '@kit.AbilityKit'
import { preferences } from '@kit.ArkData'
import { promptAction } from '@kit.ArkUI'
import { DEFAULT_CAST_PORT, DEFAULT_PORT, DEVICE_TTL_MS, DISCOVERY_PORT, DeviceInfo, FileMeta } from '../common/Protocol'
import { HMTRANS_SECURITY_VERSION } from '../common/PairingSecurity'
import { nowText } from '../common/Formatters'
import { PopupConfirmationPanel, popupBodyHeight, popupWindowSize, showPopupMessage } from '../common/PopupMaterial'
import {
  TransferDirection,
  TransferListItem,
  TransferListItemOptions,
  TransferState,
} from '../models/TransferListItem'
import { PadConnectionPage } from '../components/ConnectionPage'
import { HistorySelectionBar, TransferHistoryPage } from '../components/TransferHistoryPage'
import { PadSettingsPage } from '../components/SettingsPage'
import { BottomDock, BOTTOM_DOCK_TOP_INSET_VP } from '../components/BottomDock'
import { PadPrivacyBlankPage } from '../components/PrivacyBlankPage'
import {
  CastSettingsOverlay,
  InitializationOverlay,
  NativePopupHost,
  NetworkDiagnosisOverlay,
  NetworkTestResultOverlay,
  PairingConfirmationOverlay,
  PairingOverlay,
  PortEditorOverlay,
  PrivacyConsentOverlay,
} from '../components/AppOverlays'
import { ArchiveService, SendableSource } from '../services/ArchiveService'
import { BackgroundTransferService, BackgroundTransferTaskInfo } from '../services/BackgroundTransferService'
import { StagingStorageService } from '../services/StagingStorageService'
import { DiscoveryService } from '../services/DiscoveryService'
import { TcpTransferService } from '../services/TcpTransferService'
import { DropUriService } from '../services/DropUriService'
import { ReceiveDirectoryService } from '../services/ReceiveDirectoryService'
import { PadPreferencesService } from '../services/PadPreferencesService'
import { TransferStateService } from '../services/TransferStateService'
import { OutgoingTransferCoordinator } from '../services/OutgoingTransferCoordinator'
import { NetworkChangeService } from '../services/NetworkChangeService'
import { NetworkDiagnosisReport, NetworkDiagnosisService } from '../services/NetworkDiagnosisService'
import { PadDialogService, PresentPadConfirmation } from '../services/PadDialogService'
import { DeviceIdentityService } from '../services/DeviceIdentityService'
import { TransferNotificationActionService } from '../services/TransferNotificationActionService'
import { TransferLiveViewDirection, TransferLiveViewService } from '../services/TransferLiveViewService'
import { CastNetworkTestState, CastSenderState } from '../services/ScreenCastSenderService'
import { TransferSnapshot, TransferStore } from '../persistence/TransferStore'
import { cryptoFramework } from '@kit.CryptoArchitectureKit'
import { errorText } from '../common/ErrorText'
import { PadTransferController } from '../controllers/PadTransferController'
import { PadNetworkController } from '../controllers/PadNetworkController'
import { PadSettingsController } from '../controllers/PadSettingsController'
import { PadScreenCastController } from '../controllers/PadScreenCastController'
import { PadDiagnosticController } from '../controllers/PadDiagnosticController'
import { PadStorageController } from '../controllers/PadStorageController'
import { PairingConfirmationOutcome } from '../controllers/PairingConfirmationPolicy'

const PREFERENCES_NAME: string = 'HMTrans'
const PRIVACY_ACCEPTED_KEY: string = 'privacyAccepted'
const PRIVACY_ACCEPTED_VERSION_KEY: string = 'privacyAcceptedVersion'
const PRIVACY_VERSION: string = '2026-07-16'
const PRIVACY_POLICY_URL: string = 'https://hmt.tppc.top/privacy.html'
const MAX_PENDING_UI_TASKS: number = 256
const PENDING_UI_TASK_TTL_MS: number = 2 * 60 * 1000
const MAX_PENDING_UI_TASK_ATTEMPTS: number = 2
const MAX_HISTORY_ITEMS: number = 500
// v0.3.5 ships ordinary background progress only; validate the system entitlement in a later release.
const ENABLE_TRANSFER_LIVE_VIEW: boolean = false

const MAX_PAIRING_INPUT_LENGTH: number = 6

interface PadConfirmationRequest {
  id: number
  options: promptAction.ShowDialogOptions
  resolve: (result: promptAction.ShowDialogSuccessResponse) => void
  reject: (error: Error) => void
}

interface PendingUiTask {
  operation: () => void
  enqueuedAt: number
  attempts: number
}

@Entry
@ComponentV2
struct Index {
  // 这里只保留响应式界面状态；文件、网络和存储工作由下层服务负责。
  @Local targetIp: string = ''
  @Local portText: string = `${DEFAULT_PORT}`
  @Local localTcpPortText: string = `${DEFAULT_PORT}`
  @Local discoveryPortText: string = `${DISCOVERY_PORT}`
  @Local statusText: string = '正在启动 HM互传'
  @Local nearbyDevices: Array<DeviceInfo> = []
  @Local selectedDeviceId: string = ''
  @Local selectedDeviceIds: Array<string> = []
  @Local reconnectingDeviceIds: Array<string> = []
  @Local watchReachableDeviceIds: Array<string> = []
  @Local watchConnectingDeviceIds: Array<string> = []
  @Local trustedDeviceIds: Array<string> = []
  @Local persistedDevices: Array<DeviceInfo> = []
  @Local currentTransfers: Array<TransferListItem> = []
  @Local historyTransfers: Array<TransferListItem> = []
  @Local activePage: string = 'connection'
  @Local historyFilter: string = 'all'
  @Local networkName: string = '正在获取网络名称'
  @Local localIp: string = ''
  @Local localDeviceDisplayName: string = ''
  @Local receiverEnabled: boolean = true
  @Local discoveryEnabled: boolean = true
  @Local backgroundProtectionEnabled: boolean = true
  @Local autoReceiveTrustedEnabled: boolean = true
  @Local pairingCode: string = '000 000'
  @Local pairingSeconds: number = 180
  @Local pairingTarget: DeviceInfo | undefined = undefined
  @Local pairingInput: string = ''
  @Local pairingSubmitting: boolean = false
  @Local showPortEditor: boolean = false
  @Local draftUdpPort: string = `${DISCOVERY_PORT}`
  @Local draftTcpPort: string = `${DEFAULT_PORT}`
  @Local castPortText: string = `${DEFAULT_CAST_PORT}`
  @Local castResolution: string = '1080p'
  @Local castFrameRate: number = 60
  @Local supportedCastModes: Array<string> = []
  @Local showCastSettings: boolean = false
  @Local draftCastPort: string = `${DEFAULT_CAST_PORT}`
  @Local draftCastResolution: string = '1080p'
  @Local draftCastFrameRate: number = 60
  @Local castState: CastSenderState = 'idle'
  @Local castDetail: string = '未在投屏'
  @Local castDeviceId: string = ''
  @Local castDeviceName: string = ''
  @Local castFps: number = 0
  @Local castBitrate: number = 0
  @Local castDroppedFrames: number = 0
  @Local networkTestState: CastNetworkTestState = 'idle'
  @Local networkTestDetail: string = '测试本机到 Mac 的实际投屏链路'
  @Local showNetworkTestResult: boolean = false
  @Local networkTestTargetName: string = 'Mac'
  @Local networkTestThroughputMbps: number = 0
  @Local networkTestAverageRttMs: number = 0
  @Local networkTestJitterMs: number = 0
  @Local networkTestRecommendation: string = ''
  @Local networkTestGuidance: string = ''
  @Local showNetworkDiagnosis: boolean = false
  @Local diagnosisRunning: boolean = false
  @Local diagnosisLevel: string = 'idle'
  @Local diagnosisTitle: string = '正在检查局域网链路'
  @Local diagnosisLines: Array<string> = []
  @Local diagnosisAdvice: string = ''
  @Local compactLayout: boolean = false
  @Local historySelectionMode: boolean = false
  @Local historySelectedIds: Array<string> = []
  @Local showPrivacyConsentDialog: boolean = false
  @Local pairingConfirmDeviceName: string = ''
  @Local pairingConfirmPlatform: string = ''
  @Local pairingConfirmFingerprint: string = ''
  @Local pairingConfirmVisible: boolean = false
  @Local contentUnlocked: boolean = false
  @Local initializationComplete: boolean = false
  @Local initializationFailed: boolean = false
  transferService: TcpTransferService = new TcpTransferService()
  transferStore: TransferStore = new TransferStore()
  archiveService: ArchiveService = new ArchiveService()
  private backgroundTransferService: BackgroundTransferService = new BackgroundTransferService()
  private stagingStorageService: StagingStorageService = new StagingStorageService()
  private dropUriService: DropUriService = new DropUriService()
  private receiveDirectoryService: ReceiveDirectoryService = new ReceiveDirectoryService()
  private savedReceiveDirectoryUri: string = ''
  private padPreferencesService: PadPreferencesService = new PadPreferencesService()
  private transferStateService: TransferStateService = new TransferStateService()
  private outgoingCoordinator: OutgoingTransferCoordinator =
    new OutgoingTransferCoordinator(this.transferService, this.archiveService)
  private networkChangeService: NetworkChangeService = new NetworkChangeService()
  @Local activeConfirmation: PadConfirmationRequest[] = []
  private confirmationQueue: PadConfirmationRequest[] = []
  private nextConfirmationId: number = 1
  private readonly presentConfirmation: PresentPadConfirmation = (options: promptAction.ShowDialogOptions) => {
    return new Promise<promptAction.ShowDialogSuccessResponse>((resolve, reject) => {
      if (!this.pageActive) {
        reject(new Error('dialog_cancelled'))
        return
      }
      this.confirmationQueue.push({ id: this.nextConfirmationId++, options, resolve, reject })
      this.presentNextConfirmation()
    })
  }

  private dialogService: PadDialogService = new PadDialogService()
  private deviceIdentityService: DeviceIdentityService = new DeviceIdentityService()
  private networkDiagnosisService: NetworkDiagnosisService = new NetworkDiagnosisService()
  private notificationActionService: TransferNotificationActionService =
    new TransferNotificationActionService(this)
  private settingsController: PadSettingsController =
    new PadSettingsController(this, this.padPreferencesService, this.backgroundTransferService)
  private screenCastController: PadScreenCastController =
    new PadScreenCastController(this, this.padPreferencesService)
  private diagnosticController: PadDiagnosticController = new PadDiagnosticController(this)
  private storageController: PadStorageController = new PadStorageController(
    this, this.transferService, this.outgoingCoordinator, this.stagingStorageService,
    this.receiveDirectoryService, this.transferStore,
  )
  discoveryService?: DiscoveryService
  private controllersInitialized: boolean = false
  private bootstrapInFlight: boolean = false
  /** 后台保活/通知同步失败时只提示一次，避免每秒进度都刷新同一条错误。 */
  private lastBackgroundSyncError: string = ''
  // Produces only a generic status-bar capsule. The same privacy-safe progress may appear on system-managed surfaces.
  private liveViewPresent: boolean = false
  private readonly transferLiveView: TransferLiveViewService = new TransferLiveViewService(ENABLE_TRANSFER_LIVE_VIEW, (present: boolean) => {
    this.liveViewPresent = present
    this.syncBackgroundTransferState()
  })
  private readonly manuallyStartedLiveViewIds: Set<string> = new Set()
  private liveViewSessionId: string = ''
  private pageActive: boolean = false
  private pendingUiTasks: Array<PendingUiTask> = []
  private privacyAccepted: boolean = false
  private privacyConsentResolver?: (agreed: boolean) => void
  private pairingConfirmResolver?: (outcome: PairingConfirmationOutcome) => void
  private pairingConfirmTimer?: number
  deviceId: string = ''
  identityFingerprint: string = ''
  trustedFingerprints: Map<string, string> = new Map()
  trustedSharedSecrets: Map<string, string> = new Map()
  trustedSecurityVersions: Map<string, number> = new Map()
  deviceLastSeenAt: Map<string, number> = new Map()
  confirmedDeviceLastSeenAt: Map<string, number> = new Map()
  activeTransferDeviceIds: Map<string, string> = new Map()
  receiveDirectory: string = ''
  receiverReady: boolean = false
  pruneTimer?: number
  pairingTimer?: number
  persistenceTimer?: number
  private transferController?: PadTransferController
  private networkController?: PadNetworkController

  aboutToAppear(): void {
    this.pageActive = true
    this.flushPendingUiTasks()
    if (!this.controllersInitialized) {
      this.transferController = new PadTransferController(
        this, this.transferService, this.transferStore, this.archiveService, this.stagingStorageService,
        this.dropUriService, this.transferStateService, this.outgoingCoordinator,
      )
      this.networkController = new PadNetworkController(this)
      this.controllersInitialized = true
    }
    this.startBootstrap()
  }

  onPageShow(): void {
    this.pageActive = true
    this.flushPendingUiTasks()
    if (!this.initializationComplete || !this.privacyAccepted) {
      return
    }
    this.notificationActionService.register(this.abilityContext())
    if (AppStorage.get<boolean>('hmtransOpenTransfersPending') === true) this.openTransferPage()
    this.syncBackgroundTransferState()
    this.network().startDevicePruning()
    this.networkChangeService.start(() => this.network().handleNetworkChanged())
    this.statusText = this.selectedDevice ? this.statusText : '正在重新发现设备'
    this.screenCastController.syncSnapshot()
    this.network().refreshNetworkName().then(() => {
      if (this.localDeviceDisplayName.length === 0) return
      return this.network().ensureReceiverAndDiscovery()
    }).catch((err: Error) => {
      this.statusText = `服务恢复失败：${errorText(err)}`
    })
  }

  aboutToDisappear(): void {
    this.pageActive = false
    this.rejectOutstandingConfirmations()
    this.network().clearLifecycleTimers()
    this.transfers().clearLifecycleTimers()
    this.notificationActionService.unregister(this.abilityContext())
    this.transferLiveView.sync(this.abilityContext(), undefined, false)
    this.networkChangeService.stop()
    if (this.pairingTimer !== undefined) {
      clearInterval(this.pairingTimer)
      this.pairingTimer = undefined
    }
    // 页面销毁时不能留下悬挂的配对确认；按拒绝结束，不建立信任。
    this.finishPairingConfirmation('denied')
    if (this.persistenceTimer !== undefined) {
      clearTimeout(this.persistenceTimer)
      this.persistenceTimer = undefined
    }
    if (this.pruneTimer !== undefined) {
      clearInterval(this.pruneTimer)
      this.pruneTimer = undefined
    }
    this.persistTransferState(true)
    this.screenCastController.stop('应用已退出').catch(() => {})
    this.network().stopDiscovery().catch(() => {})
    this.transferService.stopReceive().catch(() => {})
  }

  build() {
    Stack() {
      if (this.contentUnlocked) {
        if (this.initializationComplete) {
          this.MainLayout()
        } else {
          InitializationOverlay({
            detail: this.statusText,
            failed: this.initializationFailed,
            onRetry: () => this.startBootstrap(),
          })
        }
      } else {
        PadPrivacyBlankPage()
      }
      if (this.showPrivacyConsentDialog) {
        PrivacyConsentOverlay({
          onOpenPolicy: () => this.openPrivacyPolicy(),
          onResolve: (agreed: boolean) => this.resolvePrivacyConsent(agreed),
        })
      }
      ForEach(this.activeConfirmation, (request: PadConfirmationRequest) => {
        NativePopupHost({
          content: () => { this.ConfirmationBody(request) },
          onBack: () => { this.finishConfirmation(request.id, -1) },
        })
      }, (request: PadConfirmationRequest) => String(request.id))
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  private MainLayout() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column() {
        // Keep the selection actions reachable even for a long-pressed row deep in the list.
        if (this.historySelectionMode && this.activePage === 'history') {
          Column() {
            HistorySelectionBar({
              selectedCount: this.historySelectedIds.length,
              allSelected: this.isAllHistorySelected(),
              canSelect: this.selectableHistoryIds().length > 0,
              onExit: () => this.exitHistorySelection(),
              onToggleSelectAll: () => this.toggleSelectAllHistory(),
              onDelete: () => this.confirmDeleteSelectedHistory(),
            })
          }
          .width('100%')
          .padding({ left: this.compactLayout ? 18 : 30, right: this.compactLayout ? 18 : 30, top: 52, bottom: 4 })
          .backgroundColor($r('app.color.app_background'))
        }
        Scroll() {
          this.PageContent()
        }
        .width('100%').layoutWeight(1)
        .scrollable(ScrollDirection.Vertical)
        .scrollBar(BarState.Off)
        .backgroundColor($r('app.color.app_background'))
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
      }
      .width('100%').height('100%')
      .onAreaChange((_oldArea, newArea) => {
        const width = Number.parseFloat('' + newArea.width)
        this.compactLayout = Number.isFinite(width) && width < 760
      })

      if (!this.historySelectionMode) {
        BottomDock({ activePage: this.activePage, onPageChanged: (page: string) => { this.activePage = page } })
      }
      if (this.pairingTarget) {
        PairingOverlay({
          deviceName: this.pairingTarget.deviceName,
          input: this.pairingInput,
          waiting: this.pairingSubmitting,
          onInputChanged: (value: string) => { this.pairingInput = value.replace(/\D/g, '').substring(0, MAX_PAIRING_INPUT_LENGTH) },
          onCancel: () => { this.pairingTarget = undefined; this.pairingInput = '' },
          onSubmit: () => this.network().submitPairing(),
        })
      }
      if (this.pairingConfirmVisible) {
        PairingConfirmationOverlay({
          deviceName: this.pairingConfirmDeviceName,
          platform: this.pairingConfirmPlatform,
          fingerprintPrefix: this.pairingConfirmFingerprint,
          onDeny: () => this.finishPairingConfirmation('denied'),
          onApprove: () => this.finishPairingConfirmation('approved'),
        })
      }
      if (this.showPortEditor) {
        PortEditorOverlay({
          udpPort: this.draftUdpPort,
          tcpPort: this.draftTcpPort,
          castPort: this.draftCastPort,
          onUdpChanged: (value: string) => { this.draftUdpPort = value },
          onTcpChanged: (value: string) => { this.draftTcpPort = value },
          onCastChanged: (value: string) => { this.draftCastPort = value },
          onCancel: () => { this.showPortEditor = false },
          onSave: () => { this.applyNetworkPorts() },
        })
      }
      if (this.showCastSettings) {
        CastSettingsOverlay({
          resolution: this.draftCastResolution,
          frameRate: this.draftCastFrameRate,
          supportedModes: this.supportedCastModes,
          onResolutionChanged: (value: string) => { this.draftCastResolution = value },
          onFrameRateChanged: (value: number) => { this.draftCastFrameRate = value },
          onCancel: () => { this.showCastSettings = false },
          onSave: () => this.screenCastController.saveSettings(),
        })
      }
      if (this.showNetworkTestResult) {
        NetworkTestResultOverlay({
          state: this.networkTestState,
          targetName: this.networkTestTargetName,
          throughputMbps: this.networkTestThroughputMbps,
          averageRttMs: this.networkTestAverageRttMs,
          jitterMs: this.networkTestJitterMs,
          recommendation: this.networkTestRecommendation,
          detail: this.networkTestDetail,
          guidance: this.networkTestGuidance,
          onClose: () => { this.showNetworkTestResult = false },
          onRetry: () => { this.screenCastController.runNetworkTest() },
        })
      }
      if (this.showNetworkDiagnosis) {
        NetworkDiagnosisOverlay({
          running: this.diagnosisRunning,
          level: this.diagnosisLevel,
          title: this.diagnosisTitle,
          lines: this.diagnosisLines,
          advice: this.diagnosisAdvice,
          onClose: () => { this.showNetworkDiagnosis = false },
          onRetry: () => { this.runNetworkDiagnosis() },
        })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.app_background'))
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
  }

  @Builder
  private PageContent() {
    Column({ space: 18 }) {
      // 三个主页面常驻组件树，只切换可见性；避免每次点击 Dock 都销毁并重建
      // 设备卡片、历史列表和设置控件，从而减少切页时的主线程抖动。
      Stack({ alignContent: Alignment.TopStart }) {
        Column() {
          this.ConnectionPage()
        }
        .width('100%')
        .visibility(this.activePage === 'connection' ? Visibility.Visible : Visibility.None)

        Column() {
          this.TransferPage()
        }
        .width('100%')
        .visibility(this.activePage === 'history' ? Visibility.Visible : Visibility.None)

        Column() {
          this.SettingsPage()
        }
        .width('100%')
        .visibility(this.activePage === 'settings' ? Visibility.Visible : Visibility.None)
      }
      .width('100%')
    }
    .width('100%')
    .constraintSize({ minHeight: '100%' })
    .alignItems(HorizontalAlign.Start)
    .justifyContent(FlexAlign.Start)
    .padding({ left: this.compactLayout ? 18 : 30, right: this.compactLayout ? 18 : 30,
      top: this.historySelectionMode && this.activePage === 'history' ? 4 : 52,
      // Let content scroll behind the capsule, but stop its last item 20vp above the capsule.
      bottom: this.historySelectionMode ? 28 : BOTTOM_DOCK_TOP_INSET_VP + 20 })
  }

  @Builder
  private ConnectionPage() {
    PadConnectionPage({
      compactLayout: this.compactLayout,
      networkName: this.networkName,
      localIp: this.localIp,
      udpPort: this.discoveryPort,
      tcpPort: this.localTcpPort,
      pairingCode: this.pairingCode,
      pairingSeconds: this.pairingSeconds,
      connectedDevices: this.connectedDevices,
      offlineDevices: this.offlineDevices,
      watchReachableDeviceIds: this.watchReachableDeviceIds,
      watchConnectingDeviceIds: this.watchConnectingDeviceIds,
      onReconnectDevice: (device: DeviceInfo) => this.network().reconnectReachableDevice(device),
      unpairedDevices: this.unpairedDevices,
      selectedDeviceIds: this.selectedDeviceIds,
      onRegenerateCode: () => this.regeneratePairingCode(),
      onPairDevice: (device: DeviceInfo) => this.network().beginPairing(device),
      onToggleTarget: (device: DeviceInfo) => this.network().toggleTransferTarget(device),
      onForgetDevice: (device: DeviceInfo) => this.confirmForgetDevice(device),
      castState: this.castState,
      castDeviceId: this.castDeviceId,
      castDetail: this.castDetail,
      castStatistics: this.screenCastController.statisticsText(),
      onStartCast: (device: DeviceInfo) => this.screenCastController.start(device),
      onStopCast: () => this.screenCastController.stop(),
      selectedDeviceName: this.transferTargetLabel(),
      onSelectFile: () => { this.selectAndSendFile() },
      onFilesDropped: (event: DragEvent) => this.handleDrop(event),
    })
  }

  @Builder
  private TransferPage() {
    TransferHistoryPage({
      currentTransfers: this.currentTransfers,
      historyTransfers: this.historyTransfers,
      historyFilter: this.historyFilter,
      compactLayout: this.compactLayout,
      onFilterChanged: (value: string) => { if (!this.historySelectionMode) this.historyFilter = value },
      onTogglePause: (item: TransferListItem) => this.toggleTransferPause(item),
      onCancel: (item: TransferListItem) => this.confirmCancelTransfer(item),
      onToggleGroup: (item: TransferListItem) => this.toggleTransferGroup(item),
      onCancelGroup: (item: TransferListItem) => this.confirmCancelTransferGroup(item),
      onDeleteHistory: (item: TransferListItem) => this.confirmDeleteHistoryItem(item),
      onRetryHistory: (item: TransferListItem) => this.retryHistoryItem(item),
      onClearPeer: (deviceKey: string, peerName: string) => this.confirmClearHistoryPeer(deviceKey, peerName),
      onClearAll: () => this.confirmClearAllHistory(),
      selectionMode: this.historySelectionMode,
      selectedIds: this.historySelectedIds,
      onEnterSelection: (id: string) => this.enterHistorySelection(id),
      onToggleSelection: (id: string) => this.toggleHistorySelection(id),
      onToggleGroupSelection: (ids: Array<string>) => this.toggleHistoryGroupSelection(ids),
    })
  }

  @Builder
  private SettingsPage() {
    PadSettingsPage({
      receiverEnabled: this.receiverEnabled,
      discoveryEnabled: this.discoveryEnabled,
      backgroundProtectionEnabled: this.backgroundProtectionEnabled,
      autoReceiveTrustedEnabled: this.autoReceiveTrustedEnabled,
      udpPort: this.discoveryPort,
      tcpPort: this.localTcpPort,
      networkServiceReady: this.receiverReady && this.discoveryEnabled,
      castPort: this.castPort,
      castResolution: this.castResolution,
      castFrameRate: this.castFrameRate,
      downloadDirectoryReady: this.receiveDirectory.length > 0,
      downloadDirectoryPublic: this.receiveDirectoryService.usesPublicDownloadDirectory(),
      onReceiverChanged: (enabled: boolean) => this.settingsController.setReceiverEnabled(enabled),
      onDiscoveryChanged: (enabled: boolean) => this.settingsController.setDiscoveryEnabled(enabled),
      onBackgroundChanged: (enabled: boolean) => this.settingsController.setBackgroundProtectionEnabled(enabled),
      onAutoReceiveChanged: (enabled: boolean) => this.settingsController.setAutoReceiveTrustedEnabled(enabled),
      onCheckDownload: () => { this.storageController.checkReceiveDirectory() },
      onClearStaging: () => this.confirmClearHistory(),
      onEditPorts: () => this.openPortEditor(),
      onEditCast: () => this.screenCastController.openSettings(),
      onOpenCastNetworkTest: () => this.openNetworkTestDialog(),
      onOpenPrivacy: () => this.openPrivacyPolicy(),
      onCopyDiagnostics: () => this.diagnosticController.copy(),
      onOpenNetworkDiagnosis: () => this.openNetworkDiagnosis(),
    })
  }

  @Builder
  private ConfirmationBody(request: PadConfirmationRequest) {
    PopupConfirmationPanel({
      options: request.options,
      bodyMaxHeight: this.confirmationBodyHeight(),
      choose: (index: number) => { this.finishConfirmation(request.id, index) },
    })
  }

  private confirmationBodyHeight(): number {
    const height = popupWindowSize(this.getUIContext()).height
    return popupBodyHeight(typeof height === 'number' ? height : 0)
  }

  private presentNextConfirmation(): void {
    if (!this.pageActive || this.activeConfirmation.length !== 0) return
    const next = this.confirmationQueue.shift()
    if (next !== undefined) this.activeConfirmation = [next]
  }

  private finishConfirmation(id: number, index: number): void {
    const current = this.activeConfirmation[0]
    if (current === undefined || current.id !== id) return
    this.activeConfirmation = []
    if (index < 0) current.reject(new Error('dialog_cancelled'))
    else current.resolve({ index })
    this.presentNextConfirmation()
  }

  private rejectOutstandingConfirmations(): void {
    const pending: PadConfirmationRequest[] = this.activeConfirmation.concat(this.confirmationQueue)
    this.activeConfirmation = []
    this.confirmationQueue = []
    pending.forEach((request: PadConfirmationRequest) => { request.reject(new Error('dialog_cancelled')) })
  }

  private confirmClearHistory(): void {
    this.dialogService.confirm(
      this.presentConfirmation,
      '清除临时传输空间？',
      '将清除未完成任务的临时分片，不会删除已完成文件和历史记录。',
      '确认清除',
    ).then((confirmed: boolean) => {
      if (confirmed) {
        this.storageController.clearTemporaryStorage().catch((err: Error) => {
          this.statusText = `临时空间清理失败：${errorText(err)}`
          this.showToast('临时空间清理失败，请查看状态栏原因后重试')
        })
      }
    })
  }

  showToast(message: string): void {
    showPopupMessage(this.getUIContext(), message)
  }

  confirmCancellation(title: string, message: string): Promise<number> {
    return this.dialogService.cancellationPolicy(this.presentConfirmation, title, message)
  }

  confirmReceive(sender: string, fileName: string, sizeText: string): Promise<boolean> {
    return this.dialogService.confirmReceive(this.presentConfirmation, sender, fileName, sizeText)
  }

  /**
   * 接收方显式确认配对：必须由页面内 Overlay 呈现，不能自动同意。
   * 超时、关闭页面或新的请求到来都会以 denied/timeout 结束，且不会建立信任。
   */
  confirmPairing(deviceName: string, platform: string, fingerprintPrefix: string,
    timeoutMs: number): Promise<PairingConfirmationOutcome> {
    return new Promise<PairingConfirmationOutcome>((resolve: (outcome: PairingConfirmationOutcome) => void) => {
      this.runOnUi(() => {
        if (this.pairingConfirmResolver !== undefined) {
          // 旧请求尚未确认就被新请求覆盖：旧请求按拒绝结束，避免对端无限等待。
          this.finishPairingConfirmation('denied')
        }
        this.pairingConfirmResolver = resolve
        this.pairingConfirmDeviceName = deviceName
        this.pairingConfirmPlatform = platform
        this.pairingConfirmFingerprint = fingerprintPrefix
        this.pairingConfirmVisible = true
        const waitMs = timeoutMs > 0 ? timeoutMs : 1000
        this.pairingConfirmTimer = setTimeout(() => {
          this.finishPairingConfirmation('timeout')
        }, waitMs)
      })
    })
  }

  private finishPairingConfirmation(outcome: PairingConfirmationOutcome): void {
    if (this.pairingConfirmTimer !== undefined) {
      clearTimeout(this.pairingConfirmTimer)
      this.pairingConfirmTimer = undefined
    }
    const resolver = this.pairingConfirmResolver
    this.pairingConfirmResolver = undefined
    this.pairingConfirmVisible = false
    this.pairingConfirmDeviceName = ''
    this.pairingConfirmPlatform = ''
    this.pairingConfirmFingerprint = ''
    if (resolver !== undefined) {
      resolver(outcome)
    }
  }

  private confirmDeleteHistoryItem(item: TransferListItem): void {
    this.confirmHistoryMutation('删除这条传输记录？', item.fileName, () => {
      this.historyTransfers = this.historyTransfers.filter((row: TransferListItem) => row.id !== item.id)
      this.persistTransferState(true)
    })
  }

  private retryHistoryItem(item: TransferListItem): void {
    const matches = item.deviceId.length > 0 ?
      this.freshDevices.filter((device: DeviceInfo) => device.deviceId === item.deviceId) :
      this.freshDevices.filter((device: DeviceInfo) => device.deviceName === item.peerName)
    if (item.direction !== TransferDirection.Sending || matches.length !== 1) {
      this.statusText = `请先重新连接 ${item.peerName}`
      return
    }
    if (!this.isSafeStagingPath(item.stagingPath) || !this.archiveService.sourceExists(item.stagingPath)) {
      this.statusText = '源文件副本已不存在，请重新选择文件发送'
      return
    }
    this.historyTransfers = this.historyTransfers.filter((row: TransferListItem) => row.id !== item.id)
    // 重试是同一任务回到进行中：原地改字段，保持 Repeat 绑定的对象身份稳定。
    item.state = TransferState.Waiting
    item.detail = '用户重试，正在协商断点'
    item.timeText = nowText()
    item.updatedAt = Date.now()
    this.currentTransfers = [item].concat(this.currentTransfers.filter((row: TransferListItem) => row.id !== item.id))
    this.persistTransferState(true)
    // 历史任务回到「等待重连」也要立刻纳入后台保活与通知卡片。
    this.syncBackgroundTransferState(true)
    this.resumeWaitingTransfers(matches[0])
  }

  private confirmClearHistoryPeer(deviceKey: string, peerName: string): void {
    this.confirmHistoryMutation('清空此设备的历史？', peerName, () => {
      this.historyTransfers = this.historyTransfers.filter((row: TransferListItem) =>
        (row.deviceId.length > 0 ? row.deviceId : `name:${row.peerName}`) !== deviceKey)
      this.persistTransferState(true)
    })
  }

  private confirmClearAllHistory(): void {
    this.confirmHistoryMutation('清空全部历史？', '已完成文件不会被删除。', () => {
      this.historyTransfers = []
      this.persistTransferState(true)
    })
  }

  private enterHistorySelection(id: string): void {
    this.historySelectionMode = true
    this.historySelectedIds = [id]
  }

  private exitHistorySelection(): void {
    this.historySelectionMode = false
    this.historySelectedIds = []
  }

  private toggleHistorySelection(id: string): void {
    this.historySelectedIds = this.historySelectedIds.indexOf(id) >= 0 ?
      this.historySelectedIds.filter((row: string) => row !== id) : this.historySelectedIds.concat([id])
  }

  /** 分组全选：组内还有未选中的就补齐，已经全选则整组取消。 */
  private toggleHistoryGroupSelection(ids: Array<string>): void {
    const fullySelected = ids.every((id: string) => this.historySelectedIds.indexOf(id) >= 0)
    if (fullySelected) {
      this.historySelectedIds = this.historySelectedIds.filter((row: string) => ids.indexOf(row) < 0)
      return
    }
    const added = ids.filter((id: string) => this.historySelectedIds.indexOf(id) < 0)
    this.historySelectedIds = this.historySelectedIds.concat(added)
  }

  /**
   * 可批量删除的记录只包含当前筛选下的历史条目；进行中的任务只能暂停或取消，
   * 不进入删除范围。
   */
  private selectableHistoryIds(): Array<string> {
    if (this.historyFilter === 'current') return []
    let rows = this.historyTransfers
    if (this.historyFilter === 'done') {
      rows = rows.filter((row: TransferListItem) => row.state === TransferState.Done)
    } else if (this.historyFilter === 'failed') {
      rows = rows.filter((row: TransferListItem) => row.state === TransferState.Failed)
    } else if (this.historyFilter === 'cancelled') {
      rows = rows.filter((row: TransferListItem) => row.state === TransferState.Cancelled)
    }
    return rows.map((row: TransferListItem) => row.id)
  }

  private isAllHistorySelected(): boolean {
    const ids = this.selectableHistoryIds()
    return ids.length > 0 && ids.every((id: string) => this.historySelectedIds.indexOf(id) >= 0)
  }

  private toggleSelectAllHistory(): void {
    if (this.selectableHistoryIds().length === 0) return
    this.historySelectedIds = this.isAllHistorySelected() ? [] : this.selectableHistoryIds()
  }

  private confirmDeleteSelectedHistory(): void {
    const ids = this.historySelectedIds
    if (ids.length === 0) return
    this.confirmHistoryMutation(`删除选中的 ${ids.length} 条记录？`, '已完成的文件不会被删除。', () => {
      this.historyTransfers = this.historyTransfers.filter((row: TransferListItem) => ids.indexOf(row.id) < 0)
      this.persistTransferState(true)
      this.exitHistorySelection()
    })
  }

  private confirmHistoryMutation(title: string, message: string, action: () => void): void {
    this.dialogService.confirm(this.presentConfirmation, title, message).then((confirmed: boolean) => {
      if (confirmed) action()
    })
  }

  private confirmForgetDevice(device: DeviceInfo): void {
    this.dialogService.confirm(
      this.presentConfirmation,
      `移除 ${device.deviceName}？`,
      '将删除本机保存的配对关系；下次连接需要重新输入六位配对码。传输历史不会被删除。',
      '移除设备',
    ).then((confirmed: boolean) => {
      if (!confirmed) return
      this.network().forgetDevice(device).catch((err: Error) => {
        this.statusText = `移除设备失败：${errorText(err)}`
      })
    })
  }

  @Computed
  get connectedDevices(): Array<DeviceInfo> {
    if (!this.discoveryEnabled) {
      return []
    }
    return this.freshDevices.filter((device: DeviceInfo) =>
      this.identityMatches(device.deviceId, device.identityFingerprint) && this.network().isBidirectionallyAlive(device.deviceId))
  }

  @Computed
  private get unpairedDevices(): Array<DeviceInfo> {
    return this.freshDevices.filter((device: DeviceInfo) => !this.isTrusted(device.deviceId))
  }

  @Computed
  private get offlineDeviceIds(): Array<string> {
    const onlineIds = this.discoveryEnabled ? this.connectedDevices.map((device: DeviceInfo) => device.deviceId) : []
    return this.trustedDeviceIds.filter((deviceId: string) => onlineIds.indexOf(deviceId) < 0)
  }

  @Computed
  private get offlineDevices(): Array<DeviceInfo> {
    const devices: Array<DeviceInfo> = []
    this.offlineDeviceIds.forEach((deviceId: string) => {
      const device = this.persistedDevice(deviceId)
      if (device) {
        devices.push(device)
      }
    })
    return devices
  }

  persistedDevice(deviceId: string): DeviceInfo | undefined {
    const matches = this.persistedDevices.filter((device: DeviceInfo) => device.deviceId === deviceId)
    return matches.length > 0 ? matches[0] : undefined
  }

  private startBootstrap(): void {
    if (this.bootstrapInFlight || this.initializationComplete) return
    this.bootstrapInFlight = true
    this.initializationFailed = false
    this.statusText = '正在准备本机身份和偏好设置'
    this.bootstrap().then((completed: boolean) => {
      this.runOnUi(() => {
        this.initializationComplete = completed
        this.initializationFailed = !completed && this.privacyAccepted
        if (completed && AppStorage.get<boolean>('hmtransOpenTransfersPending') === true) this.openTransferPage()
      })
    }).catch((err: Error) => {
      this.runOnUi(() => {
        this.statusText = `启动失败：${errorText(err)}`
        this.initializationComplete = false
        this.initializationFailed = true
      })
    }).finally(() => {
      this.bootstrapInFlight = false
    })
  }

  private async bootstrap(): Promise<boolean> {
    const context = this.abilityContext()
    this.notificationActionService.register(context)
    const accepted = await this.ensurePrivacyConsent(context)
    if (!accepted) {
      this.statusText = '未同意隐私政策，服务未启动'
      return false
    }
    await this.loadPreferences(context)
    try {
      this.localDeviceDisplayName = await this.deviceIdentityService.loadUserVisibleDeviceName(context)
    } catch (err) {
      this.localDeviceDisplayName = ''
      this.statusText = `设备名称初始化失败：${errorText(err)}`
      this.showToast('设备名称权限未生效，发现与连接服务未启动')
      return false
    }
    await this.restoreTransferState(context)
    // 恢复出来的任务（活动态会被降级成等待重连）也要重新申请后台保活并重建进度卡片。
    this.syncBackgroundTransferState(true)
    // 七天过期清理会跳过所有从本地状态恢复、仍可续传的任务。
    this.stagingStorageService.pruneExpired(
      `${context.filesDir}/HMTrans/Staging`,
      this.currentTransfers.flatMap((item: TransferListItem) => [item.id, item.groupId]),
      7 * 24 * 60 * 60 * 1000
    )
    await this.network().refreshNetworkName()
    if (this.localDeviceDisplayName.length === 0) return false
    this.regeneratePairingCode()
    await this.prepareReceiveDirectory(context)
    await this.network().ensureReceiverAndDiscovery()
    this.network().startDevicePruning()
    this.networkChangeService.start(() => this.network().handleNetworkChanged())
    return true
  }

  // MARK: 隐私、存储与持久化偏好

  private async ensurePrivacyConsent(context: common.UIAbilityContext): Promise<boolean> {
    try {
      const store = await preferences.getPreferences(context, PREFERENCES_NAME)
      const acceptedVersion = await store.get(PRIVACY_ACCEPTED_VERSION_KEY, '') as string
      if (acceptedVersion === PRIVACY_VERSION) {
        this.privacyAccepted = true
        this.contentUnlocked = true
        return true
      }
      const agreed = await this.showPrivacyPrompt()
      if (!agreed) {
        this.privacyAccepted = false
        return false
      }
      await store.put(PRIVACY_ACCEPTED_KEY, true)
      await store.put(PRIVACY_ACCEPTED_VERSION_KEY, PRIVACY_VERSION)
      await store.flush()
      this.privacyAccepted = true
      this.contentUnlocked = true
      return true
    } catch (err) {
      this.statusText = `隐私政策确认失败：${errorText(err)}`
      this.privacyAccepted = false
      this.contentUnlocked = false
      return false
    }
  }

  private showPrivacyPrompt(): Promise<boolean> {
    return new Promise<boolean>((resolve) => {
      this.runOnUi(() => {
        this.privacyConsentResolver = resolve
        this.showPrivacyConsentDialog = true
      })
    })
  }

  private resolvePrivacyConsent(agreed: boolean): void {
    this.showPrivacyConsentDialog = false
    const resolver = this.privacyConsentResolver
    this.privacyConsentResolver = undefined
    if (resolver) {
      resolver(agreed)
    }
    if (!agreed) {
      this.exitForPrivacyDecline()
    }
  }

  private openPrivacyPolicy(): void {
    const context = this.abilityContext()
    context.startAbility({
      action: 'ohos.want.action.viewData',
      uri: PRIVACY_POLICY_URL,
    }).catch((_err: Error) => {
      this.statusText = `请手动访问隐私政策：${PRIVACY_POLICY_URL}`
    })
  }

  private exitForPrivacyDecline(): void {
    this.privacyAccepted = false
    this.contentUnlocked = false
    const context = this.abilityContext()
    context.terminateSelf().catch((_err: Error) => {
      this.statusText = '未同意隐私政策，服务未启动'
    })
  }

  async prepareReceiveDirectory(context: common.UIAbilityContext): Promise<void> {
    try {
      this.receiveDirectory = await this.receiveDirectoryService.prepare(context, this.savedReceiveDirectoryUri)
      this.statusText = `接收目录：${this.receiveDirectory}`
      if (this.receiverEnabled && !this.receiverReady) {
        await this.network().startReceiver(context)
      }
    } catch (err) {
      this.receiveDirectory = ''
      this.statusText = `下载目录初始化失败：${errorText(err)}`
    }
  }

  private async loadPreferences(context: common.UIAbilityContext): Promise<void> {
    try {
      const saved = await this.padPreferencesService.load(context)
      this.targetIp = saved.host; this.portText = saved.remotePort
      this.localTcpPortText = saved.localTcpPort; this.discoveryPortText = saved.discoveryPort
      this.deviceId = saved.deviceId; this.identityFingerprint = saved.identityFingerprint
      this.trustedDeviceIds = saved.trustedDeviceIds; this.trustedFingerprints = saved.trustedFingerprints
      this.trustedSharedSecrets = saved.trustedSharedSecrets
      this.trustedSecurityVersions = saved.trustedSecurityVersions
      this.castPortText = saved.castPort
      this.castResolution = saved.castResolution
      this.castFrameRate = saved.castFrameRate
      this.backgroundProtectionEnabled = saved.backgroundProtectionEnabled
      this.autoReceiveTrustedEnabled = saved.autoReceiveTrustedEnabled
      this.receiverEnabled = saved.receiverEnabled; this.discoveryEnabled = saved.discoveryEnabled
      this.savedReceiveDirectoryUri = saved.receiveDirectoryUri
      await this.backgroundTransferService.setEnabled(saved.backgroundProtectionEnabled, context)
    } catch (err) {
      this.statusText = `偏好读取失败：${errorText(err)}`
      // 不能以只存在于内存中的临时身份启动配对服务；否则下一次启动会被识别为另一台设备。
      this.deviceId = ''
      this.identityFingerprint = ''
      throw new Error(this.statusText)
    }
  }

  private async restoreTransferState(context: common.UIAbilityContext): Promise<void> {
    try {
      await this.transferStore.initialize(context)
      this.persistedDevices = await this.transferStore.loadDevices()
      const snapshot: TransferSnapshot = await this.transferStore.loadSnapshot()
      const restoredCurrent: Array<TransferListItem> = []
      const unavailableHistory: Array<TransferListItem> = []
      snapshot.current.forEach((item: TransferListItem) => {
        if (item.direction === TransferDirection.Sending) {
          const sp = item.stagingPath
          const safe = this.isSafeStagingPath(sp) && this.archiveService.sourceExists(sp)
          if (!safe) {
            unavailableHistory.push(this.sourceUnavailableItem(item))
            return
          }
        }
        if (item.state === TransferState.Active || item.state === TransferState.Preparing ||
          item.state === TransferState.Verifying) {
          restoredCurrent.push(item.copyWith(item.progress, '应用重新打开，等待设备连接后继续',
            TransferState.Waiting, nowText()))
          return
        }
        restoredCurrent.push(item)
      })
      this.currentTransfers = restoredCurrent
      // 历史列表按任务 ID 去重：重复键会让 Repeat 渲染出多条相同记录。
      const seenHistoryIds: Array<string> = []
      const deduped = unavailableHistory.concat(snapshot.history).filter((item: TransferListItem) => {
        if (seenHistoryIds.indexOf(item.id) >= 0) return false
        seenHistoryIds.push(item.id)
        return true
      })
      this.historyTransfers = deduped.length > MAX_HISTORY_ITEMS ? deduped.slice(0, MAX_HISTORY_ITEMS) : deduped
      this.persistTransferState(true)
    } catch (err) {
      this.statusText = `传输记录恢复失败：${errorText(err)}`
    }
  }

  /** 迁移仅依赖旧 Picker 的任务，避免对已过期 URI 无限重试。 */
  private sourceUnavailableItem(item: TransferListItem): TransferListItem {
    return new TransferListItem({
      id: item.id, groupId: item.groupId, fileName: item.fileName, peerName: item.peerName,
      direction: item.direction, progress: item.progress,
      detail: '源文件授权已失效，请重新选择文件发送', state: TransferState.Failed, timeText: nowText(),
      startedAt: item.startedAt, fileSize: item.fileSize, fileType: item.fileType,
      localPath: item.localPath, stagingPath: item.stagingPath, deviceId: item.deviceId,
      errorCode: 'SRC-MISSING-001', confirmedOffset: item.confirmedOffset,
      sourceSize: item.sourceSize, sourceFileCount: item.sourceFileCount,
    })
  }

  persistTransferState(immediate: boolean = false): void {
    if (this.historyTransfers.length > MAX_HISTORY_ITEMS) {
      this.historyTransfers = this.historyTransfers.slice(0, MAX_HISTORY_ITEMS)
    }
    if (immediate) {
      if (this.persistenceTimer !== undefined) {
        clearTimeout(this.persistenceTimer)
        this.persistenceTimer = undefined
      }
      this.transferStore.saveSnapshot(this.currentTransfers, this.historyTransfers).catch((err: Error) => {
        this.runOnUi(() => { this.statusText = `传输状态保存失败：${errorText(err)}` })
      })
      return
    }
    if (this.persistenceTimer !== undefined) {
      return
    }
    this.persistenceTimer = setTimeout(() => {
      this.persistenceTimer = undefined
      if (this.historyTransfers.length > MAX_HISTORY_ITEMS) {
        this.historyTransfers = this.historyTransfers.slice(0, MAX_HISTORY_ITEMS)
      }
      this.transferStore.saveSnapshot(this.currentTransfers, this.historyTransfers).catch((err: Error) => {
        this.runOnUi(() => { this.statusText = `传输状态保存失败：${errorText(err)}` })
      })
    }, 750)
  }

  private regeneratePairingCode(): void {
    let codeNumber: number = 0
    try {
      const random = cryptoFramework.createRandom().generateRandomSync(4)
      const bytes = random.data
      const value = (bytes[0] << 24 | bytes[1] << 16 | bytes[2] << 8 | bytes[3]) >>> 0
      codeNumber = 100000 + (value % 900000)
    } catch (_e) {
      codeNumber = 100000 + Math.floor(Math.random() * 900000)
    }
    const raw = `${codeNumber}`.padStart(6, '0')
    this.pairingCode = `${raw.substring(0, 3)} ${raw.substring(3, 6)}`
    this.pairingSeconds = 180
    if (this.pairingTimer !== undefined) {
      clearInterval(this.pairingTimer)
    }
    this.pairingTimer = setInterval(() => {
      this.pairingSeconds -= 1
      if (this.pairingSeconds <= 0) {
        this.regeneratePairingCode()
      }
    }, 1000)
  }

  private async applyNetworkPorts(): Promise<void> {
    const tcp = Number(this.draftTcpPort)
    const udp = Number(this.draftUdpPort)
    const cast = Number(this.draftCastPort)
    if (!Number.isInteger(tcp) || tcp <= 0 || tcp > 65535 ||
      !Number.isInteger(udp) || udp <= 0 || udp > 65535 ||
      !Number.isInteger(cast) || cast <= 0 || cast > 65535) {
      this.statusText = '端口必须是 1 到 65535 之间的整数'
      this.showToast(this.statusText)
      return
    }
    if (tcp === udp || tcp === cast || udp === cast) {
      this.statusText = '发现、传输和投屏端口不能重复'
      this.showToast(this.statusText)
      return
    }
    this.localTcpPortText = `${tcp}`
    this.discoveryPortText = `${udp}`
    this.castPortText = `${cast}`
    try {
      await this.padPreferencesService.savePorts(
        this.abilityContext(), this.localTcpPortText, this.discoveryPortText, this.castPortText,
      )
      this.receiverReady = false
      await this.transferService.stopReceive()
      await this.network().stopDiscovery()
      await this.network().ensureReceiverAndDiscovery()
      this.statusText = `已应用 UDP ${udp} · 传输 TCP ${tcp} · 投屏 TCP ${cast}`
      this.showPortEditor = false
      this.showToast('网络端口已保存，服务已重新启动')
    } catch (err) {
      this.statusText = `端口保存失败：${errorText(err)}`
      this.showToast('端口保存失败，请检查端口是否被占用')
    }
  }

  private openPortEditor(): void {
    this.draftUdpPort = this.discoveryPortText
    this.draftTcpPort = this.localTcpPortText
    this.draftCastPort = this.castPortText
    this.showPortEditor = true
  }

  private openNetworkTestDialog(): void {
    if (this.networkTestState !== 'running') {
      this.networkTestState = 'idle'
      this.networkTestDetail = '测试本机到 Mac 的实际投屏链路'
      this.networkTestGuidance = ''
    }
    this.showNetworkTestResult = true
  }

  /** 局域网体检：与投屏测试独立，未配对、未选设备时也能运行，用来解释「为什么看不到对方」。 */
  openNetworkDiagnosis(): void {
    this.showNetworkDiagnosis = true
    this.runNetworkDiagnosis()
  }

  async runNetworkDiagnosis(): Promise<void> {
    if (this.diagnosisRunning) {
      return
    }
    this.diagnosisRunning = true
    this.diagnosisLevel = 'idle'
    this.diagnosisTitle = '正在检查局域网链路'
    this.diagnosisLines = []
    this.diagnosisAdvice = ''
    try {
      const targetIp = this.diagnosisTargetIp()
      const port = Number(this.portText)
      const report: NetworkDiagnosisReport = await this.networkDiagnosisService.run({
        localIp: this.localIp,
        discoveryPort: this.discoveryPort,
        targetIp: targetIp,
        targetPort: Number.isInteger(port) && port > 0 && port <= 65535 ? port : this.localTcpPort,
        stats: this.network().discoveryStats(),
      })
      this.diagnosisLevel = report.level
      this.diagnosisTitle = report.title
      this.diagnosisLines = report.lines
      this.diagnosisAdvice = report.advice
    } catch (err) {
      this.diagnosisLevel = 'bad'
      this.diagnosisTitle = '体检未完成'
      this.diagnosisLines = []
      this.diagnosisAdvice = `读取网络状态失败：${errorText(err as Error)}`
    } finally {
      this.diagnosisRunning = false
    }
  }

  /** 优先用当前发送目标；没有目标时退回最近一次见过的设备地址。 */
  private diagnosisTargetIp(): string {
    if (this.targetIp.length > 0) {
      return this.targetIp
    }
    if (this.nearbyDevices.length > 0) {
      return this.nearbyDevices[0].ip
    }
    if (this.persistedDevices.length > 0) {
      return this.persistedDevices[0].ip
    }
    return ''
  }

  async saveTarget(): Promise<void> {
    try {
      await this.padPreferencesService.saveTarget(this.abilityContext(), this.targetIp, this.portText)
    } catch (err) {
      this.statusText = `目标保存失败：${errorText(err)}`
    }
  }

  async trustDevice(deviceId?: string, fingerprint?: string, sharedSecret?: string): Promise<void> {
    if (!deviceId || deviceId.length === 0 || !fingerprint || fingerprint.length === 0) {
      return
    }
    if (this.trustedDeviceIds.indexOf(deviceId) < 0) {
      this.trustedDeviceIds = this.trustedDeviceIds.concat([deviceId])
    }
    this.trustedFingerprints.set(deviceId, fingerprint)
    if (sharedSecret && sharedSecret.length === 64 && /^[0-9a-fA-F]{64}$/.test(sharedSecret)) {
      this.trustedSharedSecrets.set(deviceId, sharedSecret.toLowerCase())
      this.trustedSecurityVersions.set(deviceId, HMTRANS_SECURITY_VERSION)
    }
    try {
      await this.padPreferencesService.saveTrust(this.abilityContext(), this.trustedDeviceIds,
        this.trustedFingerprints, this.trustedSharedSecrets, this.trustedSecurityVersions)
    } catch (err) {
      this.statusText = `配对信任保存失败：${errorText(err)}`
      throw new Error(errorText(err))
    }
  }

  /** 只清理本机信任与在线确认；远端通知由网络控制器负责，避免相互回送解除配对。 */
  async forgetTrustedDevice(deviceId: string, statusMessage: string): Promise<void> {
    this.trustedDeviceIds = this.trustedDeviceIds.filter((id: string) => id !== deviceId)
    this.trustedFingerprints.delete(deviceId)
    this.trustedSharedSecrets.delete(deviceId)
    this.trustedSecurityVersions.delete(deviceId)
    this.persistedDevices = this.persistedDevices.filter((row: DeviceInfo) => row.deviceId !== deviceId)
    this.selectedDeviceIds = this.selectedDeviceIds.filter((id: string) => id !== deviceId)
    this.confirmedDeviceLastSeenAt.delete(deviceId)
    this.network().forgetLinkState(deviceId)
    if (this.selectedDeviceId === deviceId) this.selectedDeviceId = ''
    const device = this.nearbyDevices.find((row: DeviceInfo) => row.deviceId === deviceId)
    if (device && this.targetIp === device.ip) {
      this.targetIp = ''
      this.portText = '51888'
      await this.saveTarget()
    }
    try {
      await this.padPreferencesService.saveTrust(this.abilityContext(), this.trustedDeviceIds,
        this.trustedFingerprints, this.trustedSharedSecrets, this.trustedSecurityVersions)
      await this.transferStore.removeDevice(deviceId)
      this.statusText = statusMessage
    } catch (err) {
      // 内存信任已经移除，但持久化失败时不能谎报成功：提示重启后可能恢复。
      this.statusText = `已在本机移除信任，但保存失败：${errorText(err)}（重启后可能恢复）`
      this.showToast('移除信任保存失败，请重试')
    }
  }

  async rememberDevice(device: DeviceInfo): Promise<void> {
    const previous = this.persistedDevices.find((item: DeviceInfo) => item.deviceId === device.deviceId)
    // 已知地址只用于换网后回连探测，永远不会参与身份判断。
    device.addressHistory = this.mergeAddressHistory(previous?.addressHistory, device.ip)
    this.persistedDevices = this.persistedDevices
      .filter((item: DeviceInfo) => item.deviceId !== device.deviceId)
      .concat([device])
    await this.transferStore.upsertDevice(device)
  }

  /** 校验本地暂存路径是否在应用私有目录内，防止数据库篡改导致的路径穿越。 */
  private isSafeStagingPath(path: string | undefined): boolean {
    if (!path || path.length === 0) return false
    if (path.length > 1024) return false
    if (path.indexOf('..') >= 0) return false
    // 正常暂存路径必含 /HMTrans/，且为绝对路径。
    if (path.indexOf('/HMTrans/') < 0) return false
    if (path.indexOf('\0') >= 0) return false
    return true
  }

  /** 保留最近若干个已知地址供回连探测，当前地址始终排在最前。 */
  private mergeAddressHistory(history: Array<string> | undefined, current: string): Array<string> {
    if (!current || current.length === 0 || current === '0.0.0.0') {
      return history ?? []
    }
    const result: Array<string> = [current]
    const previous = history ?? []
    for (let index = 0; index < previous.length && result.length < 6; index++) {
      if (previous[index] !== current && previous[index].length > 0) {
        result.push(previous[index])
      }
    }
    return result
  }

  isTrusted(deviceId?: string): boolean {
    if (!deviceId || deviceId.length === 0) {
      return false
    }
    return this.trustedDeviceIds.indexOf(deviceId) >= 0 &&
      this.trustedSecurityVersions.get(deviceId) === HMTRANS_SECURITY_VERSION &&
      (this.trustedSharedSecrets.get(deviceId)?.length ?? 0) === 64
  }

  identityMatches(deviceId?: string, fingerprint?: string): boolean {
    if (!deviceId || !fingerprint || fingerprint.length === 0 || !this.isTrusted(deviceId)) {
      return false
    }
    return this.trustedFingerprints.get(deviceId) === fingerprint
  }

  runOnUi(task: () => void): void {
    if (!this.pageActive) {
      // 页面切到后台时网络关闭是异步的，最后一批完成/失败回执仍必须保留；
      // 返回页面后按原顺序回放，任务本身会同步持久化传输快照。
      this.enqueueUiTask(task)
      return
    }
    try {
      this.getUIContext().runScopedTask(task)
    } catch (_) {
      // 作用域任务失败通常意味着页面或其 UI 上下文已经销毁。
      // 此时直接执行回调会从任意工作线程修改已经失效的响应式状态。
      this.enqueueUiTask(task)
    }
  }

  private flushPendingUiTasks(): void {
    if (!this.pageActive || this.pendingUiTasks.length === 0) return
    const tasks = this.pendingUiTasks
    this.pendingUiTasks = []
    const now = Date.now()
    tasks.forEach((pending: PendingUiTask) => {
      if (now - pending.enqueuedAt > PENDING_UI_TASK_TTL_MS ||
        pending.attempts >= MAX_PENDING_UI_TASK_ATTEMPTS) return
      try {
        this.getUIContext().runScopedTask(pending.operation)
      } catch (_) {
        // 若页面上下文又被销毁，把尚未执行的状态变更留到下一次 onPageShow。
        this.enqueueUiTask(pending.operation, pending.enqueuedAt, pending.attempts + 1)
      }
    })
  }

  private enqueueUiTask(operation: () => void, enqueuedAt: number = Date.now(), attempts: number = 0): void {
    if (this.pendingUiTasks.length >= MAX_PENDING_UI_TASKS) this.pendingUiTasks.shift()
    this.pendingUiTasks.push({ operation, enqueuedAt, attempts })
  }

  /** 遗留入口：投屏与续传准备通过 begin/end 引用计数手动持有连续任务。 */
  updateBackgroundTransferActivity(active: boolean): void {
    const context = this.abilityContext()
    if (active) {
      this.backgroundTransferService.begin(context).catch((err: Error) => {
        this.runOnUi(() => {
          this.statusText = `后台传输保护启动失败：${errorText(err)}`
        })
      })
    } else {
      this.backgroundTransferService.end(context).catch(() => {})
    }
  }

  /**
   * 把当前进行中的任务同步给后台服务：连续任务保活与进度通知卡片都由任务状态驱动。
   * 只有准备中/传输中/校验中/等待重连参与保活；暂停、完成、失败、取消不占用后台。
   * force 用于启动恢复、任务终态等必须立即刷新的场景。
   */
  syncBackgroundTransferState(force: boolean = false): void {
    const context = this.tryAbilityContext()
    if (!context) return
    const tasks: Array<BackgroundTransferTaskInfo> = []
    this.currentTransfers.forEach((item: TransferListItem) => {
      if (item.state !== TransferState.Preparing && item.state !== TransferState.Active &&
        item.state !== TransferState.Verifying && item.state !== TransferState.Waiting) {
        return
      }
      tasks.push({
        id: item.id,
        fileName: item.fileName,
        peerName: item.peerName,
        direction: item.direction,
        state: item.state,
        progress: item.progress,
        fileSize: item.fileSize,
      })
    })
    this.syncTransferLiveView(context)
    const covered = this.liveViewPresent && tasks.length > 0 && tasks.every((task: BackgroundTransferTaskInfo) =>
      task.direction === TransferDirection.Sending && this.manuallyStartedLiveViewIds.has(task.id) &&
      task.state !== TransferState.Waiting)
    this.backgroundTransferService.syncTransferTasks(context, tasks, force, covered).catch((err: Error) => {
      const message = errorText(err)
      if (message === this.lastBackgroundSyncError) return
      this.lastBackgroundSyncError = message
      this.runOnUi(() => {
        this.statusText = message
      })
    })
  }

  markManualLiveViewTransfer(id: string): void {
    if (ENABLE_TRANSFER_LIVE_VIEW && this.initializationComplete && this.privacyAccepted) this.manuallyStartedLiveViewIds.add(id)
  }

  openTransferPage(): void {
    if (!this.initializationComplete || !this.privacyAccepted) return
    this.activePage = 'history'
    AppStorage.setOrCreate<boolean>('hmtransOpenTransfersPending', false)
  }

  private syncTransferLiveView(context: common.UIAbilityContext): void {
    if (!ENABLE_TRANSFER_LIVE_VIEW) return
    // Ignore restored rows on app start and unprompted incoming transfers.
    const ids = new Set<string>(this.currentTransfers.map((row: TransferListItem) => row.id))
    const outgoing = this.currentTransfers.filter((row: TransferListItem) =>
      this.manuallyStartedLiveViewIds.has(row.id) && row.direction === TransferDirection.Sending &&
      (row.state === TransferState.Preparing || row.state === TransferState.Active ||
        row.state === TransferState.Verifying))
    if (outgoing.length === 0 || !this.privacyAccepted) {
      this.manuallyStartedLiveViewIds.forEach((id: string) => {
        if (!ids.has(id)) this.manuallyStartedLiveViewIds.delete(id)
      })
      this.liveViewSessionId = ''
      this.transferLiveView.sync(context, undefined, false)
      return
    }
    // Keep completed members in this batch until the capsule closes, so progress
    // does not jump backwards just because a completed row moved to history.
    const done = this.historyTransfers.filter((row: TransferListItem) =>
      row.state === TransferState.Done && this.manuallyStartedLiveViewIds.has(row.id) && !ids.has(row.id))
    const doneIds = new Set<string>(done.map((row: TransferListItem) => row.id))
    this.manuallyStartedLiveViewIds.forEach((id: string) => {
      if (!ids.has(id) && !doneIds.has(id)) this.manuallyStartedLiveViewIds.delete(id)
    })
    let sum = 0
    let weight = 0
    outgoing.concat(done).forEach((row: TransferListItem) => {
      const bytes = row.fileSize > 0 && Number.isFinite(row.fileSize) ? row.fileSize : 1
      const percent = row.state === TransferState.Done ? 100 :
        (Number.isFinite(row.progress) ? Math.min(99, Math.max(0, row.progress)) : 0)
      sum += percent * bytes
      weight += bytes
    })
    if (this.liveViewSessionId.length === 0) this.liveViewSessionId = `hmt-${Date.now()}`
    this.transferLiveView.sync(context, {
      sessionId: this.liveViewSessionId,
      direction: TransferLiveViewDirection.SEND,
      progressPercent: Math.min(99, Math.floor(sum / weight)),
    }, AppStorage.get<boolean>('hmtransLiveViewForeground') === true)
  }

  /** 页面生命周期边界上取不到 UIAbilityContext 时静默跳过，后台同步不能打断传输回调。 */
  private tryAbilityContext(): common.UIAbilityContext | undefined {
    try {
      return this.abilityContext()
    } catch (_) {
      return undefined
    }
  }

  abilityContext(): common.UIAbilityContext {
    const context = this.getUIContext().getHostContext()
    if (!context) throw new Error('当前页面尚未绑定 UIAbilityContext')
    return context as common.UIAbilityContext
  }

  async startReceiverForSettings(): Promise<boolean> {
    const context = this.abilityContext()
    if (this.receiveDirectory.length > 0) {
      await this.network().startReceiver(context)
    } else {
      await this.prepareReceiveDirectory(context)
    }
    return this.receiverReady
  }

  stopReceiverForSettings(): Promise<void> {
    return this.transferService.stopReceive()
  }

  restartDiscoveryForSettings(): Promise<void> {
    return this.network().restartDiscovery()
  }

  stopDiscoveryForSettings(): Promise<void> {
    return this.network().stopDiscovery()
  }

  private network(): PadNetworkController {
    if (!this.networkController) this.networkController = new PadNetworkController(this)
    return this.networkController
  }

  resumeWaitingTransfers(device: DeviceInfo): void {
    this.network().resumeWaitingTransfers(device)
  }

  scheduleWaitingTransferRetry(id: string): void {
    this.transfers().rescheduleWaitingTransfer(id)
  }

  @Computed
  get selectedDevice(): DeviceInfo | undefined {
    const matched = this.connectedDevices.filter((device: DeviceInfo) => device.deviceId === this.selectedDeviceId)
    return matched.length > 0 ? matched[0] : undefined
  }

  @Computed
  get freshDevices(): Array<DeviceInfo> {
    const now = Date.now()
    return this.nearbyDevices.filter((device: DeviceInfo) => {
      // 保活在线的设备不参与 UDP TTL 判定，否则发现包一丢设备就会从列表消失。
      if (this.network().isBidirectionallyAlive(device.deviceId)) return true
      return now - (this.deviceLastSeenAt.get(device.deviceId) ?? 0) < DEVICE_TTL_MS
    })
  }

  @Computed
  get localTcpPort(): number {
    const value = Number(this.localTcpPortText)
    return Number.isInteger(value) && value > 0 && value <= 65535 ? value : DEFAULT_PORT
  }

  @Computed
  get discoveryPort(): number {
    const value = Number(this.discoveryPortText)
    return Number.isInteger(value) && value > 0 && value <= 65535 ? value : DISCOVERY_PORT
  }

  @Computed
  get castPort(): number {
    const value = Number(this.castPortText)
    return Number.isInteger(value) && value > 0 && value <= 65535 ? value : DEFAULT_CAST_PORT
  }

  localDeviceName(): string {
    return this.deviceIdentityService.deviceName(this.localDeviceDisplayName)
  }

  /** 对外广播用户可见的 HarmonyOS 版本，而不是 OpenHarmony 构建字符串。 */
  localSystemVersion(): string {
    return this.deviceIdentityService.systemVersion()
  }

  private transfers(): PadTransferController {
    if (!this.transferController) {
      this.transferController = new PadTransferController(
        this, this.transferService, this.transferStore, this.archiveService, this.stagingStorageService,
        this.dropUriService, this.transferStateService, this.outgoingCoordinator,
      )
    }
    return this.transferController
  }

  private selectAndSendFile(): void {
    this.transfers().selectAndSendFile()
  }

  private sendUris(uris: Array<string>): Promise<void> {
    return this.transfers().sendUris(uris)
  }

  private transferTargetLabel(): string {
    return this.transfers().transferTargetLabel()
  }

  sendPreparedSource(source: SendableSource, device: DeviceInfo, reuseTransferId?: string,
    groupId?: string, cleanupSource: boolean = true): Promise<boolean> {
    return this.transfers().sendPreparedSource(source, device, reuseTransferId, groupId, cleanupSource)
  }

  private handleDrop(event: DragEvent): void {
    this.transfers().handleDrop(event)
  }

  upsertCurrentTransfer(item: TransferListItemOptions): void {
    this.transfers().upsertCurrentTransfer(item)
  }

  updateCurrentTransfer(id: string, progress: number, detail: string): void {
    this.transfers().updateCurrentTransfer(id, progress, detail)
  }

  toggleTransferPause(item: TransferListItem): void {
    this.transfers().toggleTransferPause(item)
  }

  private toggleTransferGroup(item: TransferListItem): void {
    this.transfers().toggleTransferGroup(item)
  }

  private confirmCancelTransfer(item: TransferListItem): void {
    this.transfers().confirmCancelTransfer(item)
  }

  cancelTransfer(item: TransferListItem): void {
    this.transfers().cancelTransfer(item)
  }

  private confirmCancelTransferGroup(item: TransferListItem): void {
    this.transfers().confirmCancelTransferGroup(item)
  }

  markCurrentTransferState(id: string, state: TransferState, detail: string): void {
    this.transfers().markCurrentTransferState(id, state, detail)
  }

  completeTransfer(id: string, success: boolean, detail: string, localPath?: string): void {
    this.transfers().completeTransfer(id, success, detail, localPath)
  }

  historyDeviceIdForIncoming(meta: FileMeta): string {
    return this.transfers().historyDeviceIdForIncoming(meta)
  }

  markReceivedFilePublished(transferId: string, fileName: string, path: string): Promise<void> {
    return this.transfers().markReceivedFilePublished(transferId, fileName, path)
  }

  updateHistoryDetail(id: string, detailPrefix: string): void {
    this.transfers().updateHistoryDetail(id, detailPrefix)
  }

  progressDetail(id: string, current: number, total: number): string {
    return this.transfers().progressDetail(id, current, total)
  }
}
