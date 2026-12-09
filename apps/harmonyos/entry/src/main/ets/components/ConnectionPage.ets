import { DialogActionButton } from './AppOverlays'
import { uniformTypeDescriptor } from '@kit.ArkData'
import { DeviceInfo } from '../common/Protocol'
import { PopupPanelSurface, popupBodyHeight, popupScrimColor } from '../common/PopupMaterial'

// 超过这个数量就不再逐台画满宽卡片：十几台设备排下去会把附近设备区撑得很长，
// 把下方发送区挤出屏幕。改为图标网格后单台设备只占约 66vp，一屏能放两三倍数量。
const DEVICE_ICON_GRID_THRESHOLD: number = 2

/** 连接页面只负责展示，发现与配对仍由控制器管理。 */
@ComponentV2
export struct PadConnectionPage {
  @Param compactLayout: boolean = false
  @Param networkName: string = ''
  @Param localIp: string = ''
  @Param udpPort: number = 0
  @Param tcpPort: number = 0
  @Param pairingCode: string = ''
  @Param pairingSeconds: number = 180
  @Param connectedDevices: Array<DeviceInfo> = []
  @Param offlineDevices: Array<DeviceInfo> = []
  @Param watchReachableDeviceIds: Array<string> = []
  @Param watchConnectingDeviceIds: Array<string> = []
  @Param onReconnectDevice: (device: DeviceInfo) => void = (_device: DeviceInfo) => {}
  @Param unpairedDevices: Array<DeviceInfo> = []
  @Param selectedDeviceIds: Array<string> = []
  @Param onRegenerateCode: () => void = () => {}
  @Param onPairDevice: (device: DeviceInfo) => void = (_device: DeviceInfo) => {}
  @Param onToggleTarget: (device: DeviceInfo) => void = (_device: DeviceInfo) => {}
  @Param onForgetDevice: (device: DeviceInfo) => void = (_device: DeviceInfo) => {}
  @Param castState: string = 'idle'
  @Param castDeviceId: string = ''
  @Param castDetail: string = ''
  @Param castStatistics: string = ''
  @Param onStartCast: (device: DeviceInfo) => void = (_device: DeviceInfo) => {}
  @Param onStopCast: () => void = () => {}
  @Param selectedDeviceName: string = ''
  @Param onSelectFile: () => void = () => {}
  @Param onFilesDropped: (event: DragEvent) => void = (_event: DragEvent) => {}

  // 设备数量超过阈值时改用图标网格，点击图标才展开的详情弹层状态，纯本地 UI 状态，
  // 不需要上溯给 Index 页面管理。
  private popupSurface: PopupPanelSurface = new PopupPanelSurface()
  @Local detailWindowHeight: number = 0
  @Local showDeviceDetail: boolean = false
  @Local detailDevice: DeviceInfo | undefined = undefined

  build() {
    Column({ space: this.compactLayout ? 14 : 18 }) {
      if (this.compactLayout) {
        // 手机宽度下网络名和配对码各占一整行会把附近设备、发送区挤到屏幕以外；
        // 合并为一张卡片保持视觉重心居中，同时把总高度降到接近桌面双卡片的一半。
        this.CompactStatusCard()
      } else {
        Flex({ direction: FlexDirection.Row, justifyContent: FlexAlign.SpaceBetween }) {
          this.NetworkCard()
          this.PairingCard()
        }
        .width('100%')
      }
      this.NearbyDevicesCard()
      if (this.castState !== 'idle') {
        this.CastStatusCard()
      }
      this.FileSendSection()
    }
    .width('100%')
    .bindContentCover(this.showDeviceDetail, this.DeviceDetailContent(), {
      modalTransition: ModalTransition.NONE,
      backgroundColor: Color.Transparent,
      onDisappear: () => { this.showDeviceDetail = false },
    })
  }

  @Builder
  private CompactStatusCard() {
    Column({ space: 12 }) {
      Row({ space: 8 }) {
        Image($r('app.media.icon_wifi_discovery')).width(18).height(18)
          .accessibilityText('Wi-Fi')
        Text(this.networkName).fontSize(15).fontWeight(FontWeight.Bold).fontColor($r('app.color.text_primary'))
          .layoutWeight(1).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.localIp.length > 0 ? this.localIp : '获取地址中')
          .fontSize(11).fontColor($r('app.color.text_secondary')).maxLines(1)
      }.width('100%')
      Divider().strokeWidth(1).color($r('app.color.border_subtle'))
      Row({ space: 14 }) {
        Column({ space: 4 }) {
          Text('本机配对码').fontSize(11).fontColor($r('app.color.text_secondary'))
          Text(this.pairingCode).fontSize(22).fontWeight(FontWeight.Bold).fontColor($r('app.color.accent'))
            .letterSpacing(2)
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        Stack() {
          Progress({ value: this.pairingSeconds, total: 180, type: ProgressType.Ring })
            .width(46).height(46).color($r('app.color.accent'))
          Text(`${this.pairingSeconds}`).fontSize(12).fontWeight(FontWeight.Bold).fontColor($r('app.color.text_primary'))
        }.width(46).height(46).onClick(this.onRegenerateCode)
          .accessibilityText(`配对码剩余 ${this.pairingSeconds} 秒`)
          .accessibilityDescription('点按立即生成新的六位配对码')
      }.width('100%')
      Text('在对方 Mac 输入六位码完成首次配对').fontSize(10).fontColor($r('app.color.text_secondary')).width('100%')
    }
    .width('100%').padding(16).backgroundColor($r('app.color.surface_translucent'))
    .backgroundBlurStyle(BlurStyle.COMPONENT_REGULAR).borderRadius(20)
    .border({ width: 1, color: $r('app.color.border_subtle') })
  }

  @Builder
  private CastStatusCard() {
    Row({ space: 12 }) {
      Column({ space: 4 }) {
        Text(this.castState === 'casting' ? '正在投屏' : this.castState === 'failed' ? '投屏异常' : '正在建立投屏')
          .fontSize(15).fontWeight(FontWeight.Bold).fontColor($r('app.color.text_primary'))
        Text(this.castDetail).fontSize(11).fontColor($r('app.color.text_secondary')).maxLines(2)
        if (this.castStatistics.length > 0) {
          Text(this.castStatistics).fontSize(10).fontColor($r('app.color.accent'))
        }
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      Button(this.castState === 'failed' ? '关闭' : '停止投屏')
        .fontSize(12).fontColor($r('app.color.danger')).backgroundColor($r('app.color.danger_surface'))
        .borderRadius(14).onClick(this.onStopCast)
    }.width('100%').padding(16).backgroundColor($r('app.color.surface_translucent'))
      .borderRadius(18).border({ width: 1, color: $r('app.color.border_subtle') })
  }

  @Builder
  private NetworkCard() {
    Column({ space: 7 }) {
      Text('当前网络').fontSize(13).fontColor($r('app.color.text_secondary')).width('100%')
      Row({ space: 8 }) {
        Image($r('app.media.icon_wifi_discovery')).width(22).height(22)
          .accessibilityText('Wi-Fi')
        Text(this.networkName).fontSize(19).fontWeight(FontWeight.Bold).fontColor($r('app.color.text_primary'))
      }.width('100%')
      Text(this.localIp.length > 0 ? this.localIp : '正在获取本机地址')
        .fontSize(12).fontColor($r('app.color.text_secondary')).width('100%')
    }
    .width('49%').height(124).padding(18)
    .justifyContent(FlexAlign.Center).alignItems(HorizontalAlign.Start)
    .backgroundColor($r('app.color.surface_translucent'))
    .backgroundBlurStyle(BlurStyle.COMPONENT_REGULAR).borderRadius(20)
    .border({ width: 1, color: $r('app.color.border_subtle') })
  }

  /** 发送目标由已选中的连接设备决定，与 Mac 连接页逻辑一致。 */
  @Builder
  private FileSendSection() {
    Column({ space: 9 }) {
      Text('+').fontSize(38).fontColor($r('app.color.accent_strong')).textAlign(TextAlign.Center)
        .width(56).height(56).backgroundColor($r('app.color.accent_soft_surface')).borderRadius(28)
      Text(this.selectedDeviceName.length > 0 ? '点击选择文件或文件夹并发送' : '暂无已连接设备')
        .fontSize(17).fontWeight(FontWeight.Bold).fontColor($r('app.color.text_primary')).textAlign(TextAlign.Center)
      Text(this.selectedDeviceName.length > 0 ? `发送给 ${this.selectedDeviceName}` : '请先在上方完成发现、配对并选择设备')
        .fontSize(12).fontColor($r('app.color.text_secondary')).textAlign(TextAlign.Center).maxLines(2)
    }
    .width('100%').height(230).justifyContent(FlexAlign.Center).backgroundColor($r('app.color.surface_primary'))
    .borderRadius(24).border({ width: 2, color: $r('app.color.accent'), style: BorderStyle.Dashed })
    .enabled(this.selectedDeviceName.length > 0)
    .onClick(this.onSelectFile)
    .accessibilityText(this.selectedDeviceName.length > 0 ? '选择文件或文件夹并发送' : '暂无已连接设备')
    .accessibilityDescription(this.selectedDeviceName.length > 0 ? `发送给 ${this.selectedDeviceName}` : '请先连接设备')
    .allowDrop([
      uniformTypeDescriptor.UniformDataType.FILE,
      uniformTypeDescriptor.UniformDataType.FOLDER,
      uniformTypeDescriptor.UniformDataType.FILE_URI,
    ])
    .onDrop(this.onFilesDropped)
  }

  @Builder
  private PairingCard() {
    Row({ space: 18 }) {
      Column({ space: 7 }) {
        Text('本机配对码').fontSize(13).fontColor($r('app.color.text_secondary'))
        Text(this.pairingCode).fontSize(26).fontWeight(FontWeight.Bold).fontColor($r('app.color.accent')).letterSpacing(3)
        Text('在对方 Mac 输入六位码完成首次配对').fontSize(11).fontColor($r('app.color.text_secondary'))
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      Stack() {
        Progress({ value: this.pairingSeconds, total: 180, type: ProgressType.Ring })
          .width(58).height(58).color($r('app.color.accent'))
        Column({ space: 0 }) {
          Text(`${this.pairingSeconds}`).fontSize(13).fontWeight(FontWeight.Bold).fontColor($r('app.color.text_primary'))
          Text('秒').fontSize(9).fontColor($r('app.color.text_secondary'))
        }
      }.width(58).height(58).onClick(this.onRegenerateCode)
        .accessibilityText(`配对码剩余 ${this.pairingSeconds} 秒`)
        .accessibilityDescription('点按立即生成新的六位配对码')
    }
    .width('49%').height(124).padding(18)
    .backgroundColor($r('app.color.surface_translucent')).backgroundBlurStyle(BlurStyle.COMPONENT_REGULAR)
    .borderRadius(20).border({ width: 1, color: $r('app.color.border_subtle') })
  }

  @Builder
  private NearbyDevicesCard() {
    Column({ space: 10 }) {
      Row() {
        Text('附近设备').fontSize(17).fontWeight(FontWeight.Bold).fontColor($r('app.color.text_primary'))
        Blank()
        Text(`${this.totalDeviceCount()} 台`)
          .fontSize(12).fontColor($r('app.color.text_secondary'))
      }.width('100%')
      if (this.totalDeviceCount() === 0) {
        Text('暂无设备，正在通过局域网自动发现')
          .fontSize(12).fontColor($r('app.color.text_secondary')).width('100%').height(54).textAlign(TextAlign.Center)
      } else if (this.totalDeviceCount() > DEVICE_ICON_GRID_THRESHOLD) {
        this.DeviceIconGrid()
      } else {
        Flex({ direction: FlexDirection.Row, wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start }) {
          Repeat<DeviceInfo>(this.connectedDevices)
            .each((item) => { this.DeviceCard(item.item, 'alive') })
            .key((device: DeviceInfo) => `alive-${device.deviceId}`)
          Repeat<DeviceInfo>(this.connectingPairedDevices)
            .each((item) => { this.DeviceCard(item.item, 'connecting') })
            .key((device: DeviceInfo) => `connecting-${device.deviceId}`)
          Repeat<DeviceInfo>(this.reachablePairedDevices)
            .each((item) => { this.DeviceCard(item.item, 'reachable') })
            .key((device: DeviceInfo) => `reachable-${device.deviceId}`)
          Repeat<DeviceInfo>(this.unreachablePairedDevices)
            .each((item) => { this.DeviceCard(item.item, 'offline') })
            .key((device: DeviceInfo) => `offline-${device.deviceId}`)
          Repeat<DeviceInfo>(this.unpairedDevices)
            .each((item) => { this.DeviceCard(item.item, 'new') })
            .key((device: DeviceInfo) => `new-${device.deviceId}`)
        }
        .width('100%')
      }
    }
    .width('100%').padding(14).backgroundColor($r('app.color.surface_translucent')).borderRadius(20)
    .border({ width: 1, color: $r('app.color.border_subtle') })
  }

  /**
   * 设备很多时改成图标网格：单台设备只占约 66vp（52 图标 + 间距），比满宽卡片省
   * 下大半空间；状态用外框颜色区分，点击图标才展开详情，而不是把每台设备的名称、
   * 系统版本、连接状态都摊在首页上。
   */
  @Builder
  private DeviceIconGrid() {
    Flex({ direction: FlexDirection.Row, wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start }) {
      Repeat<DeviceInfo>(this.connectedDevices)
        .each((item) => { this.DeviceIcon(item.item, 'alive') })
        .key((device: DeviceInfo) => `alive-${device.deviceId}`)
      Repeat<DeviceInfo>(this.connectingPairedDevices)
        .each((item) => { this.DeviceIcon(item.item, 'connecting') })
        .key((device: DeviceInfo) => `connecting-${device.deviceId}`)
      Repeat<DeviceInfo>(this.reachablePairedDevices)
        .each((item) => { this.DeviceIcon(item.item, 'reachable') })
        .key((device: DeviceInfo) => `reachable-${device.deviceId}`)
      Repeat<DeviceInfo>(this.unreachablePairedDevices)
        .each((item) => { this.DeviceIcon(item.item, 'offline') })
        .key((device: DeviceInfo) => `offline-${device.deviceId}`)
      Repeat<DeviceInfo>(this.unpairedDevices)
        .each((item) => { this.DeviceIcon(item.item, 'new') })
        .key((device: DeviceInfo) => `new-${device.deviceId}`)
    }
    .width('100%')
  }

  @Builder
  private DeviceIcon(device: DeviceInfo, state: string) {
    Stack({ alignContent: Alignment.TopEnd }) {
      Stack() {
        Image(device.platform === 'macOS' ? $r('app.media.device_macbook') : $r('app.media.device_matepad'))
          .width(28).height(28).colorFilter(this.deviceImageFilter(state))
      }
      .width(52).height(52).borderRadius(26)
      .backgroundColor(this.statusSurface(state))
      .border({ width: 2.5, color: this.statusColor(state) })
      if (state === 'alive' && this.selectedDeviceIds.indexOf(device.deviceId) >= 0) {
        Stack() {
          Text('✓').fontSize(9).fontWeight(FontWeight.Bold).fontColor('#FFFFFF')
        }
        .width(16).height(16).borderRadius(8).backgroundColor($r('app.color.success'))
        .border({ width: 1.5, color: $r('app.color.surface_primary') })
      }
    }
    .margin({ right: 14, bottom: 6 })
    .onClick(() => {
      this.detailDevice = device
      this.showDeviceDetail = true
    })
    .accessibilityText(`${device.deviceName}，${this.deviceStatus(device, state)}`)
    .accessibilityDescription('点按查看设备详情')
  }

  private deviceState(device: DeviceInfo): string {
    if (this.connectedDevices.some((item: DeviceInfo) => item.deviceId === device.deviceId)) return 'alive'
    if (this.offlineDevices.some((item: DeviceInfo) => item.deviceId === device.deviceId)) return this.pairedVisualState(device)
    if (this.unpairedDevices.some((item: DeviceInfo) => item.deviceId === device.deviceId)) return 'new'
    return 'unavailable'
  }

  private currentDetailDevice(device: DeviceInfo): DeviceInfo {
    const match = (item: DeviceInfo): boolean => item.deviceId === device.deviceId
    return this.connectedDevices.find(match) ?? this.offlineDevices.find(match) ?? this.unpairedDevices.find(match) ?? device
  }

  @Computed
  get reachablePairedDevices(): Array<DeviceInfo> {
    return this.offlineDevices.filter((device: DeviceInfo) => this.pairedVisualState(device) === 'reachable')
  }

  @Computed
  get connectingPairedDevices(): Array<DeviceInfo> {
    return this.offlineDevices.filter((device: DeviceInfo) => this.pairedVisualState(device) === 'connecting')
  }

  @Computed
  get unreachablePairedDevices(): Array<DeviceInfo> {
    return this.offlineDevices.filter((device: DeviceInfo) => this.watchReachableDeviceIds.indexOf(device.deviceId) < 0)
  }

  // 四种视觉状态独立于配对记录：绿色已连接、琥珀色在线待连接、灰色离线、蓝色未配对。
  private pairedVisualState(device: DeviceInfo): string {
    if (this.watchReachableDeviceIds.indexOf(device.deviceId) < 0) return 'offline'
    return this.watchConnectingDeviceIds.indexOf(device.deviceId) >= 0 ? 'connecting' : 'reachable'
  }

  private deviceStatus(device: DeviceInfo, state: string): string {
    if (state === 'alive') return `已连接 · ${device.ip}`
    if (state === 'reachable') return '对方已在线 · 待连接'
    if (state === 'connecting') return '对方已在线 · 正在自动连接'
    if (state === 'offline') return '已离线 · 已配对'
    if (state === 'unavailable') return '暂未发现该设备'
    return '新设备 · 未配对'
  }

  private statusColor(state: string): ResourceColor {
    if (state === 'alive') return $r('app.color.success')
    if (state === 'reachable' || state === 'connecting') return $r('app.color.device_reachable_text')
    if (state === 'offline' || state === 'unavailable') return $r('app.color.device_offline_text')
    return $r('app.color.accent')
  }

  private statusSurface(state: string): ResourceColor {
    if (state === 'alive') return $r('app.color.state_connected_surface')
    if (state === 'reachable' || state === 'connecting') return $r('app.color.device_reachable_surface')
    if (state === 'offline' || state === 'unavailable') return $r('app.color.device_offline_surface')
    return $r('app.color.accent_surface')
  }

  private statusBorder(state: string, selected: boolean): ResourceColor {
    if (state === 'alive') return selected ? $r('app.color.success') : $r('app.color.state_connected_border')
    if (state === 'reachable' || state === 'connecting') return $r('app.color.device_reachable_border')
    if (state === 'offline' || state === 'unavailable') return $r('app.color.device_offline_border')
    return $r('app.color.accent')
  }

  private deviceImageFilter(state: string): ColorFilter {
    if (state === 'offline' || state === 'unavailable') {
      return new ColorFilter([
        0.2126, 0.7152, 0.0722, 0, 0,
        0.2126, 0.7152, 0.0722, 0, 0,
        0.2126, 0.7152, 0.0722, 0, 0,
        0, 0, 0, 1, 0
      ])
    }
    return new ColorFilter([1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0])
  }

  @Builder
  private DeviceDetailContent() {
    Stack({ alignContent: Alignment.Center }) {
      // 与设置弹窗使用同一颜色的静态蒙版；点外部只关闭，不触发首页动作。
      Column()
        .width('100%').height('100%')
        .backgroundColor(popupScrimColor())
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
        .accessibilityLevel('no')
        .hitTestBehavior(HitTestMode.Block)
        .onClick(() => { this.showDeviceDetail = false })
      if (this.detailDevice) {
        this.DeviceDetailCard(this.currentDetailDevice(this.detailDevice), this.deviceState(this.detailDevice))
      }
    }
    .width('100%').height('100%')
    .onSizeChange((_previous, next) => { this.detailWindowHeight = Number(next.height) })
  }

  @Builder
  private DeviceDetailCard(device: DeviceInfo, state: string) {
    Column({ space: 12 }) {
      Text(device.deviceName).fontSize(17).fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.text_primary')).textAlign(TextAlign.Center)
        .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
      Scroll() {
        Column({ space: 6 }) {
          Stack() {
            Image(device.platform === 'macOS' ? $r('app.media.device_macbook') : $r('app.media.device_matepad'))
              .width(34).height(34).colorFilter(this.deviceImageFilter(state))
          }
          .width(56).height(56).borderRadius(28)
          .backgroundColor(this.statusSurface(state))
          .border({ width: 1, color: this.statusBorder(state, false) })
          Text(this.systemVersionLabel(device)).fontSize(12).fontColor($r('app.color.text_secondary'))
            .textAlign(TextAlign.Center)
          Text(this.deviceStatus(device, state))
            .fontSize(13).fontWeight(FontWeight.Medium).fontColor(this.statusColor(state)).textAlign(TextAlign.Center)
          if (state === 'offline') {
            Text('请在对方设备打开 HM互传，上线后会自动连接。')
              .fontSize(12).fontColor($r('app.color.text_secondary'))
              .textAlign(TextAlign.Center).padding({ top: 4 })
          }
        }.width('100%')
      }.width('100%').constraintSize({ maxHeight: Math.max(44, popupBodyHeight(this.detailWindowHeight) - 45) })
        .scrollable(ScrollDirection.Vertical).scrollBar(BarState.Auto)
      if (state === 'unavailable') {
        Row() {
          this.DetailActionButton('关闭', false, false, () => { this.showDeviceDetail = false })
        }.width('100%').padding({ left: 8, right: 8 })
      } else if (state === 'new') {
        Row() {
          this.DetailActionButton('关闭', false, false, () => { this.showDeviceDetail = false })
          this.DetailDivider()
          this.DetailActionButton('输入配对码', true, false,
            () => { this.onPairDevice(device); this.showDeviceDetail = false })
        }.width('100%').padding({ left: 8, right: 8 })
      } else {
        if (state === 'alive' || state === 'reachable') {
          Row() {
            if (state === 'reachable') {
              this.DetailActionButton('重新连接', true, false,
                () => { this.onReconnectDevice(device); this.showDeviceDetail = false })
            } else {
              this.DetailActionButton(
                this.selectedDeviceIds.indexOf(device.deviceId) >= 0 ? '取消发送目标' : '选为发送目标',
                true, false, () => { this.onToggleTarget(device); this.showDeviceDetail = false })
              if (this.canStartScreenCast(device)) {
                this.DetailDivider()
                this.DetailActionButton(this.isCasting(device) ? '停止投屏' : '开始投屏', false, this.isCasting(device),
                  () => {
                    if (this.isCasting(device)) this.onStopCast(); else this.onStartCast(device)
                    this.showDeviceDetail = false
                  })
              }
            }
          }.width('100%').padding({ left: 8, right: 8 })
        }
        Row() {
          this.DetailActionButton('忘记设备', false, true,
            () => { this.onForgetDevice(device); this.showDeviceDetail = false })
          this.DetailDivider()
          this.DetailActionButton('关闭', false, false, () => { this.showDeviceDetail = false })
        }.width('100%').padding({ left: 8, right: 8 })
      }
    }
    .width('86%').constraintSize({ maxWidth: 380 }).padding(20)
    .attributeModifier(this.popupSurface)
    .onClick(() => {})
  }

  @Builder
  private DetailDivider() {
    Divider().vertical(true).height(20).strokeWidth(0.5)
      .color($r('app.color.text_secondary')).opacity(0.35).hitTestBehavior(HitTestMode.None)
  }

  @Builder
  private DetailActionButton(title: string, primary: boolean, danger: boolean, action: () => void) {
    DialogActionButton({ title, primary, danger, action }).layoutWeight(1)
  }

  private totalDeviceCount(): number {
    return this.connectedDevices.length + this.offlineDevices.length + this.unpairedDevices.length
  }

  private isCasting(device: DeviceInfo): boolean {
    return this.castDeviceId === device.deviceId && this.castState !== 'idle'
  }

  @Builder
  private DeviceCard(device: DeviceInfo, state: string) {
    Row({ space: 9 }) {
      Image(device.platform === 'macOS' ? $r('app.media.device_macbook') : $r('app.media.device_matepad'))
        .width(34).height(34).borderRadius(10).colorFilter(this.deviceImageFilter(state))
      Column({ space: 3 }) {
        Text(device.deviceName).fontSize(13).fontWeight(FontWeight.Bold).fontColor($r('app.color.text_primary')).maxLines(1)
        Text(this.systemVersionLabel(device)).fontSize(9).fontColor($r('app.color.text_secondary')).maxLines(1)
        Text(this.deviceStatus(device, state))
          .fontSize(10).fontColor(this.statusColor(state)).maxLines(1)
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      if (state === 'alive' && this.canStartScreenCast(device)) {
        Button(this.castDeviceId === device.deviceId && this.castState !== 'idle' ? '停止' : '投屏')
          .fontSize(10).height(28).padding({ left: 9, right: 9 })
          .fontColor(this.castDeviceId === device.deviceId && this.castState !== 'idle' ?
            $r('app.color.danger') : $r('app.color.accent'))
          .backgroundColor(this.castDeviceId === device.deviceId && this.castState !== 'idle' ?
            $r('app.color.danger_surface') : $r('app.color.accent_surface'))
          .borderRadius(12).onClick(() => {
            if (this.castDeviceId === device.deviceId && this.castState !== 'idle') this.onStopCast()
            else this.onStartCast(device)
          })
      } else {
        Text(state === 'alive' && this.selectedDeviceIds.indexOf(device.deviceId) >= 0 ? '✓' : state === 'alive' ? '●' : '›')
          .fontSize(state === 'alive' ? 16 : 22)
          .fontColor(this.statusColor(state))
      }
    }
    .width(this.compactLayout ? '100%' : 250).height(66).padding({ left: 11, right: 11 })
    .margin({ right: 10, bottom: 10 })
    .backgroundColor(this.statusSurface(state))
    .borderRadius(17)
    .border({ width: state === 'alive' && this.selectedDeviceIds.indexOf(device.deviceId) >= 0 ? 2 : 1,
      color: this.statusBorder(state, this.selectedDeviceIds.indexOf(device.deviceId) >= 0) })
    .onClick(() => {
      if (state === 'new') this.onPairDevice(device)
      else if (state === 'offline' || state === 'reachable' || state === 'connecting') {
        this.detailDevice = device
        this.showDeviceDetail = true
      } else this.onToggleTarget(device)
    })
    .accessibilityText(`${device.deviceName}，${this.deviceStatus(device, state)}`)
    .accessibilityDescription(state === 'alive' ? '点按选择或取消发送目标，长按可忘记设备' :
      state === 'new' ? '点按输入配对码' : '点按查看设备详情')
    .gesture(
      LongPressGesture({ repeat: false, duration: 600 })
        .onAction(() => {
          if (state !== 'new') this.onForgetDevice(device)
        })
    )
  }

  /** 将 Apple 广播的版本信息规范为双端一致的简洁产品文案。 */
  private systemVersionLabel(device: DeviceInfo): string {
    const raw = device.systemVersion ?? device.version
    if (device.platform !== 'macOS') return `${device.platform} ${raw}`
    let version = raw
    if (version.startsWith('macOS ')) version = version.substring(6)
    if (version.startsWith('Version ')) version = version.substring(8)
    const buildStart = version.indexOf('(Build ')
    if (buildStart < 0) return `macOS ${version}`
    const release = version.substring(0, buildStart).trim()
    const build = version.substring(buildStart + 7, version.lastIndexOf(')')).trim()
    return `macOS ${release} Beta版（${build}）`
  }

  /** 只有明确广播 v0.3 H.264 接收能力的 Mac 才显示投屏入口。 */
  private canStartScreenCast(device: DeviceInfo): boolean {
    const capabilities = device.screenCastCapabilities ?? []
    return device.platform === 'macOS' && device.screenCastProtocolVersion === '0.3.0' &&
      capabilities.indexOf('receive-h264') >= 0 && (device.screenCastPort ?? 0) > 0
  }
}
