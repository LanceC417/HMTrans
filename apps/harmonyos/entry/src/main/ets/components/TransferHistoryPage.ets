import { uiMaterial } from '@kit.ArkUI'
import { deviceInfo } from '@kit.BasicServicesKit'

import { TransferDirection, TransferListItem, TransferState } from '../models/TransferListItem'
import { compareCurrentItems, compareHistoryItems, displayTransferDetail, fileKindLabel, fileKindOf,
  fileKindResource, progressPercent, transferDirectionArrow } from '../common/Formatters'

/** 统一展示当前任务与历史记录，任务变更交由上层处理。 */
@ComponentV2
export struct TransferHistoryPage {
  @Param currentTransfers: Array<TransferListItem> = []
  @Param historyTransfers: Array<TransferListItem> = []
  @Param historyFilter: string = 'all'
  @Param compactLayout: boolean = false
  @Param onFilterChanged: (value: string) => void = (_value: string) => {}
  @Param onTogglePause: (item: TransferListItem) => void = (_item: TransferListItem) => {}
  @Param onCancel: (item: TransferListItem) => void = (_item: TransferListItem) => {}
  @Param onToggleGroup: (item: TransferListItem) => void = (_item: TransferListItem) => {}
  @Param onCancelGroup: (item: TransferListItem) => void = (_item: TransferListItem) => {}
  @Param onDeleteHistory: (item: TransferListItem) => void = (_item: TransferListItem) => {}
  @Param onRetryHistory: (item: TransferListItem) => void = (_item: TransferListItem) => {}
  @Param onClearPeer: (deviceKey: string, peerName: string) => void = (_deviceKey: string, _peerName: string) => {}
  @Param onClearAll: () => void = () => {}
  // 多选状态由 Index 持有；筛选范围在多选期间冻结。
  @Param selectionMode: boolean = false
  @Param selectedIds: Array<string> = []
  @Param onEnterSelection: (id: string) => void = (_id: string) => {}
  @Param onToggleSelection: (id: string) => void = (_id: string) => {}
  @Param onToggleGroupSelection: (ids: Array<string>) => void = (_ids: Array<string>) => {}
  private readonly groupChipSurface: SelectionChipSurface = new SelectionChipSurface()

  build() {
    Column({ space: 14 }) {
      this.HistoryContent()
    }
    .width('100%')
  }

  @Builder
  private HistoryContent() {
    if (!this.selectionMode) {
      if (this.compactLayout) {
        this.CompactToolbar()
      } else {
        this.Toolbar()
      }
    }
    if (this.filteredGroupKeys().length === 0) {
      Column({ space: 10 }) {
        Image($r('app.media.icon_transfer_empty')).width(48).height(48)
        Text('暂无匹配的传输记录').fontSize(16).fontWeight(FontWeight.Bold).fontColor($r('app.color.text_primary'))
        Text('正在传输和已结束的任务都会按设备保存在本机')
          .fontSize(this.compactLayout ? 13 : 12).fontColor($r('app.color.text_secondary'))
      }.width('100%').height(360).justifyContent(FlexAlign.Center)
        .backgroundColor($r('app.color.surface_primary')).borderRadius(22)
        .border({ width: 1, color: $r('app.color.border_subtle') })
    } else {
      Repeat<string>(this.filteredGroupKeys())
        .each((item) => { this.DeviceGroup(item.item) })
        .key((deviceKey: string) => deviceKey)
    }
  }

  /** 桌面/平板保留原有文字按钮布局，横向空间充裕，不需要为标签栏腾地方。 */
  @Builder
  private Toolbar() {
    Row() {
      Row({ space: 0 }) {
        this.FilterButton('全部', 'all')
        this.FilterButton('传输中', 'current')
        this.FilterButton('已完成', 'done')
        this.FilterButton('失败', 'failed')
        this.FilterButton('已取消', 'cancelled')
      }
      .width(496).height(42).padding(3)
      .backgroundColor($r('app.color.control_track')).borderRadius(12)
      Blank()
      Text('清空记录').fontSize(11).fontWeight(FontWeight.Medium).fontColor($r('app.color.danger'))
        .height(36).padding({ left: 10, right: 4 }).textAlign(TextAlign.Center)
        .opacity(this.historyTransfers.length > 0 ? 1 : 0.4)
        .onClick(() => { if (this.historyTransfers.length > 0) this.onClearAll() })
        .accessibilityText('清空全部历史记录')
    }.width('100%')
  }

  /**
   * 手机宽度下，五个文字标签挤在固定宽度里字号被迫压到 10sp；改为让标签栏撑满剩余
   * 宽度、每个标签平分空间，字号才能提到与正文一致的档位。删除入口不再常驻在这里，
   * 改由长按进入多选模式承载，页面平时不出现任何红色按钮。
   */
  @Builder
  private CompactToolbar() {
    Row({ space: 8 }) {
      Row({ space: 0 }) {
        this.FilterButton('全部', 'all')
        this.FilterButton('传输中', 'current')
        this.FilterButton('已完成', 'done')
        this.FilterButton('失败', 'failed')
        this.FilterButton('已取消', 'cancelled')
      }
      .layoutWeight(1).height(42).padding(3)
      .backgroundColor($r('app.color.control_track')).borderRadius(12)
    }.width('100%')
  }

  @Builder
  private DeviceGroup(deviceKey: string) {
    Column({ space: 10 }) {
      if (this.compactLayout) {
        this.CompactDeviceGroupHeader(deviceKey)
      } else {
        this.DeviceGroupHeader(deviceKey)
      }
      // 进行中任务单独成卡片：与历史列表用底色、边框和间距明确分开，不再和下面的历史行粘连。
      if (this.currentItemsForGroup(deviceKey).length > 0) {
        Column({ space: 8 }) {
          Text(`进行中 ${this.currentItemsForGroup(deviceKey).length}`)
            .fontSize(11).fontWeight(FontWeight.Bold).fontColor($r('app.color.accent'))
            .width('100%')
          Repeat<TransferListItem>(this.currentItemsForGroup(deviceKey))
            .each((item) => { this.CurrentTaskCard(item.item) })
            .key((item: TransferListItem) => item.id)
        }.width('100%')
      }
      if (this.historyItemsInGroup(deviceKey).length > 0) {
        List({ space: 0 }) {
            Repeat<TransferListItem>(this.historyItemsInGroup(deviceKey))
              .each((item) => { this.HistoryListItem(item.item) })
              .key((item: TransferListItem) => item.id)
        }
        .width('100%').height('auto')
        // 分组 List 与内容等高，只负责 ListItem 的左滑删除，不应抢占外层页面的纵向滚动。
        // 两个方向都让父 Scroll 优先消费手势，避免手指落在历史条目上时内层 List 原地回弹。
        .nestedScroll({
          scrollForward: NestedScrollMode.PARENT_FIRST,
          scrollBackward: NestedScrollMode.PARENT_FIRST,
        })
        .edgeEffect(EdgeEffect.None, { alwaysEnabled: false })
        .scrollBar(BarState.Off).backgroundColor($r('app.color.surface_primary'))
        .borderRadius(14).border({ width: 1, color: $r('app.color.border_subtle') }).clip(true)
      }
    }
    .width('100%').padding(14).backgroundColor($r('app.color.surface_primary'))
    .borderRadius(18).border({ width: 1, color: $r('app.color.border_subtle') })
  }

  @Builder
  private DeviceGroupHeader(deviceKey: string) {
    Row() {
      Image($r('app.media.device_macbook')).width(34).height(30).borderRadius(9)
      Text(this.groupName(deviceKey)).fontSize(13).fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.text_primary')).margin({ left: 9 })
      Blank()
      Text(`${this.itemsForGroup(deviceKey).length} 条记录`).fontSize(10).fontColor($r('app.color.text_secondary'))
      Text('清空本设备记录').fontSize(10).fontWeight(FontWeight.Medium).fontColor($r('app.color.danger'))
        .height(34).padding({ left: 12, right: 2 }).textAlign(TextAlign.Center)
        .opacity(this.historyItemsForGroup(deviceKey).length > 0 ? 1 : 0.45)
        .onClick(() => {
          if (this.historyItemsForGroup(deviceKey).length > 0) {
            this.onClearPeer(deviceKey, this.groupName(deviceKey))
          }
        })
        .accessibilityText(`清空 ${this.groupName(deviceKey)} 的历史记录`)
    }.width('100%')
  }

  /**
   * 手机宽度下标题只保留设备名和条数；“清空本设备”不再是常驻按钮，而是多选模式里
   * 的一次全选行为，语义和单条删除、全部删除统一到同一套模型上。
   */
  @Builder
  private CompactDeviceGroupHeader(deviceKey: string) {
    Row({ space: 8 }) {
      Image($r('app.media.device_macbook')).width(32).height(28).borderRadius(8)
      Text(this.groupName(deviceKey)).fontSize(15).fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.text_primary')).layoutWeight(1).maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Text(`${this.itemsForGroup(deviceKey).length} 条`).fontSize(11).fontColor($r('app.color.text_secondary'))
      if (this.selectionMode && this.selectableIdsForGroup(deviceKey).length > 0) {
        Row() {
          Text(this.isGroupFullySelected(deviceKey) ? '取消全选' : '全选')
            .fontSize(12).fontWeight(FontWeight.Medium).fontColor($r('app.color.accent'))
            .hitTestBehavior(HitTestMode.None).accessibilityLevel('no')
        }
        .height(40).padding({ left: 12, right: 12 }).borderRadius(20).clip(true)
        .justifyContent(FlexAlign.Center).alignItems(VerticalAlign.Center)
        .attributeModifier(this.groupChipSurface).focusable(true)
        .onClick(() => this.onToggleGroupSelection(this.selectableIdsForGroup(deviceKey)))
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .accessibilityText(`${this.isGroupFullySelected(deviceKey) ? '取消全选' : '全选'} ${this.groupName(deviceKey)} 的记录`)
      }
    }.width('100%')
  }

  /**
   * 触摸列表保留左滑删除单条的快捷路径；长按进入多选，多选期间点按变成勾选，
   * 左滑关闭，避免两种删除手势在同一行上互相抢。进行中的任务不可勾选。
   */
  @Builder
  private HistoryListItem(item: TransferListItem) {
    if (this.selectionMode) {
      ListItem() {
        this.HistoryRow(item)
      }
      .onClick(() => this.onToggleSelection(item.id))
    } else {
      ListItem() {
        this.HistoryRow(item)
      }
      .swipeAction({
        end: {
          builder: () => { this.SwipeDeleteAction(item) },
          actionAreaDistance: 64,
          onAction: () => this.onDeleteHistory(item),
        },
        edgeEffect: SwipeEdgeEffect.Spring,
      })
      .onClick(() => this.retryIfAvailable(item))
      .gesture(
        LongPressGesture({ repeat: false, duration: 500 })
          .onAction(() => { if (this.compactLayout) this.onEnterSelection(item.id) })
      )
    }
  }

  @Builder
  private SwipeDeleteAction(item: TransferListItem) {
    Stack() {
      Image($r('app.media.icon_delete')).width(22).height(22)
    }
    .width(64).height('100%').backgroundColor($r('app.color.danger'))
    .onClick(() => this.onDeleteHistory(item))
    .accessibilityText(`删除 ${item.fileName} 的传输记录`)
  }

  /**
   * 文件类型图标：与 Mac 端历史行完全同源 —— 同一份 SVG、30×30 图形。
   * 新图标自带彩色圆角底与内边距，因此不再叠加 42×42 的底色块，只保留等宽占位。
   * 方向不再用第二个图标表达，只在副标题里放小箭头。
   */
  @Builder
  private KindBadge(item: TransferListItem) {
    Stack() {
      Image(fileKindResource(fileKindOf(item.fileName, item.fileType)))
        .width(30).height(30)
    }
    .width(42).height(42)
    .accessibilityText(fileKindLabel(fileKindOf(item.fileName, item.fileType)))
  }

  /**
   * 方向标识沿用 Mac 的“箭头 + 文字”层级：小箭头在前、方向文字在后，
   * 不再使用带文件边框的方向图标，避免和左侧类型图标重复成两套图形语义。
   */
  @Builder
  private DirectionLabel(item: TransferListItem) {
    Row({ space: 4 }) {
      Text(transferDirectionArrow(item.direction))
        .fontSize(this.compactLayout ? 13 : 11).fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.text_secondary'))
      Text(item.direction).fontSize(this.compactLayout ? 12 : 10).fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.text_secondary'))
    }
  }

  /**
   * 当前任务的进度条：轨道常亮，0% 时也能看到进度条本身；历史行不再显示进度。
   * 进度条独占一行并占满整行宽度（与 Mac 端一致），避免被图标与按钮挤压。
   */
  @Builder
  private TransferProgress(item: TransferListItem) {
    Progress({ value: progressPercent(item.progress), total: 100, type: ProgressType.Linear })
      .width('100%').height(4)
      .color($r('app.color.accent'))
      .backgroundColor($r('app.color.control_track'))
      .accessibilityText(`传输进度 ${Math.round(progressPercent(item.progress))}%`)
  }

  /**
   * 图标按钮：与 Mac 的 pause/play.fill + xmark 完全一致的语义，44×44 圆角，
   * compact 与平板都用图标，不再用会挤压布局的文字按钮。
   */
  @Builder
  private PauseButton(item: TransferListItem) {
    Button({ type: ButtonType.Normal, stateEffect: true }) {
      if (item.state === TransferState.Paused || item.state === TransferState.Waiting) {
        SymbolGlyph($r('sys.symbol.play_fill')).fontSize(18)
          .fontColor([$r('app.color.accent_strong')])
      } else {
        SymbolGlyph($r('sys.symbol.pause')).fontSize(18)
          .fontColor([$r('app.color.accent_strong')])
      }
    }
    .width(44).height(44).padding(0).borderRadius(14)
    .backgroundColor($r('app.color.accent_soft_surface'))
    .onClick(() => this.onTogglePause(item))
    .accessibilityText(`${this.pauseActionLabel(item)} ${item.fileName}`)
    .accessibilityDescription(`${item.fileName}，${this.pauseActionLabel(item)}`)
  }

  @Builder
  private CancelButton(item: TransferListItem) {
    Button({ type: ButtonType.Normal, stateEffect: true }) {
      SymbolGlyph($r('sys.symbol.xmark')).fontSize(18)
        .fontColor([$r('app.color.danger')])
    }
    .width(44).height(44).padding(0).borderRadius(14)
    .backgroundColor($r('app.color.danger_surface'))
    .onClick(() => this.onCancel(item))
    .accessibilityText(`取消 ${item.fileName}`)
    .accessibilityDescription(`取消 ${item.fileName}`)
  }

  /**
   * 当前任务卡片：浅色卡片底 + 边框 + 与历史列表的间距，和下面的历史行明确分开；
   * 图标按钮与文件名同行，进度条独占整行，窄屏也不会被按钮挤掉。
   */
  @Builder
  private CurrentTaskCard(item: TransferListItem) {
    Column({ space: 10 }) {
      Row({ space: 12 }) {
        this.KindBadge(item)
        Column({ space: 4 }) {
          Row({ space: 8 }) {
            Text(item.fileName).fontSize(this.compactLayout ? 14 : 13).fontWeight(FontWeight.Bold)
              .fontColor($r('app.color.text_primary')).maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1)
            Text(this.stateLabel(item)).fontSize(this.compactLayout ? 11 : 10).fontWeight(FontWeight.Bold)
              .fontColor($r('app.color.accent'))
          }.width('100%')
          Row({ space: 6 }) {
            this.DirectionLabel(item)
            Text(item.detail).fontSize(this.compactLayout ? 11 : 10)
              .fontColor($r('app.color.text_secondary')).maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1)
            Text(item.timeText).fontSize(this.compactLayout ? 11 : 10)
              .fontColor($r('app.color.text_secondary'))
          }.width('100%')
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        this.PauseButton(item)
        this.CancelButton(item)
      }.width('100%')
      this.TransferProgress(item)
    }
    .width('100%').padding(12)
    .backgroundColor($r('app.color.accent_surface'))
    .borderRadius(16)
    .border({ width: 1, color: $r('app.color.state_paired_border') })
  }

  /** 历史行只承载已结束记录：不显示进度条与操作按钮，完成明细独占一行。 */
  @Builder
  private HistoryRow(item: TransferListItem) {
    if (item.state === TransferState.Failed) {
      this.FailedHistoryRow(item)
    } else {
      Column({ space: 8 }) {
        // 标题行：类型图标 + 文件名/状态 + 方向/时间副标题（与 Mac 历史行同构）。
        Row({ space: 12 }) {
          if (this.selectionMode) {
            this.SelectionCheckbox(item)
          }
          this.KindBadge(item)
          Column({ space: 4 }) {
            Row({ space: 8 }) {
              Text(item.fileName).fontSize(this.compactLayout ? 15 : 13).fontWeight(FontWeight.Bold)
                .fontColor($r('app.color.text_primary')).maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1)
              Text(this.stateLabel(item)).fontSize(this.compactLayout ? 11 : 10).fontWeight(FontWeight.Bold)
                .fontColor(item.state === TransferState.Done ? $r('app.color.success') : $r('app.color.accent'))
            }.width('100%')
            Row({ space: 6 }) {
              this.DirectionLabel(item)
              Text(item.timeText)
                .fontSize(this.compactLayout ? 12 : 10).fontColor($r('app.color.text_secondary'))
            }.width('100%')
          }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        }.width('100%')
        // 完成明细独占一行并与文字列对齐：大小、类型、平均速度、耗时在窄屏上也能看全。
        Text(this.displayDetail(item))
          .fontSize(this.compactLayout ? 12 : 10).fontColor($r('app.color.text_secondary'))
          .width('100%').padding({ left: this.selectionMode ? 88 : 54 })
          .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .width('100%')
      .padding({ left: 14, right: 14, top: 10, bottom: 10 })
      .backgroundColor(this.selectionMode && this.isSelected(item.id) ?
        $r('app.color.accent_soft_surface') : Color.Transparent)
    }
  }

  @Builder
  private FailedHistoryRow(item: TransferListItem) {
    Column({ space: 6 }) {
      Row({ space: 12 }) {
        if (this.selectionMode) {
          this.SelectionCheckbox(item)
        }
        this.KindBadge(item)
        Text(item.fileName).fontSize(this.compactLayout ? 15 : 13).fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary')).layoutWeight(1).maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.stateLabel(item)).fontSize(this.compactLayout ? 11 : 10).fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.danger'))
      }.width('100%')
      Row({ space: 6 }) {
        this.DirectionLabel(item)
        Text(item.timeText)
          .fontSize(this.compactLayout ? 11 : 10).fontColor($r('app.color.text_secondary'))
      }
      .width('100%')
      .justifyContent(FlexAlign.Start)
      // 与文字列对齐：未多选时让开类型图标（42 + 12），多选时再让开勾选框（22 + 12）。
      .padding({ left: this.selectionMode ? 88 : 54 })
      Text(this.displayDetail(item)).fontSize(this.compactLayout ? 12 : 10).fontColor($r('app.color.danger'))
        .width('100%').padding({ left: this.selectionMode ? 88 : 54 })
        .maxLines(3)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .copyOption(CopyOptions.LocalDevice)
        .accessibilityText(this.displayDetail(item))
    }.width('100%').padding({ left: 14, right: 14, top: 13, bottom: 13 })
    .backgroundColor(this.selectionMode && this.isSelected(item.id) ?
      $r('app.color.accent_soft_surface') : Color.Transparent)
  }

  @Builder
  private SelectionCheckbox(item: TransferListItem) {
    Stack() {
      if (this.isSelected(item.id)) {
        Text('✓').fontSize(12).fontWeight(FontWeight.Bold).fontColor('#FFFFFF')
      }
    }
    .width(22).height(22).borderRadius(11)
    .backgroundColor(this.isSelected(item.id) ? $r('app.color.accent_strong') : Color.Transparent)
    .border({ width: this.isSelected(item.id) ? 0 : 1.5, color: $r('app.color.divider') })
  }

  private isSelected(id: string): boolean {
    return this.selectedIds.indexOf(id) >= 0
  }

  /** 分组里可被批量删除的记录：只包含当前筛选下的历史记录，进行中任务不参与。 */
  private selectableIdsForGroup(deviceKey: string): Array<string> {
    return this.historyItemsInGroup(deviceKey).map((row: TransferListItem) => row.id)
  }

  private isGroupFullySelected(deviceKey: string): boolean {
    const ids = this.selectableIdsForGroup(deviceKey)
    return ids.length > 0 && ids.every((id: string) => this.isSelected(id))
  }

  @Builder
  private FilterButton(label: string, value: string) {
    Button(label).height(36).padding(0).width(98)
      .layoutWeight(this.compactLayout ? 1 : 0)
      .fontSize(this.compactLayout ? 13 : 12)
      .fontWeight(this.historyFilter === value ? FontWeight.Bold : FontWeight.Medium)
      .fontColor(this.historyFilter === value ? '#FFFFFF' : $r('app.color.text_secondary'))
      .backgroundColor(this.historyFilter === value ? $r('app.color.accent') : Color.Transparent).borderRadius(9)
      .enabled(!this.selectionMode)
      .onClick(() => { if (!this.selectionMode) this.onFilterChanged(value) })
      .accessibilityDescription(`仅显示${label}的传输记录`)
  }

  private retryIfAvailable(item: TransferListItem): void {
    if (item.direction === TransferDirection.Sending &&
      (item.state === TransferState.Failed || item.state === TransferState.Cancelled)) {
      this.onRetryHistory(item)
    }
  }

  /** 暂停/继续按钮文案：与 Mac 端 play.fill/pause.fill 的语义一致。 */
  private pauseActionLabel(item: TransferListItem): string {
    return item.state === TransferState.Paused || item.state === TransferState.Waiting ? '继续' : '暂停'
  }

  private stateLabel(item: TransferListItem): string {
    if (item.direction === TransferDirection.Sending &&
      (item.state === TransferState.Failed || item.state === TransferState.Cancelled)) {
      return `${item.state} · 点按重试`
    }
    // 准备和校验阶段本身就有明确状态，不再叠加无信息的补充说明。
    if (item.state === TransferState.Preparing || item.state === TransferState.Verifying) {
      return item.state
    }
    return item.state
  }

  /** 历史行明细：收敛旧版本持久化的冗长完成文案，并给已完成记录补齐耗时。 */
  private displayDetail(item: TransferListItem): string {
    return displayTransferDetail(item)
  }

  /**
   * 当前筛选下的进行中任务。排序只用「最近进展时间 + 发起时间 + id」，
   * 不参与历史记录的顺序，也不会因为历史后台回填而重排。
   */
  private visibleCurrentItems(): Array<TransferListItem> {
    if (this.historyFilter !== 'all' && this.historyFilter !== 'current') {
      return []
    }
    return this.currentTransfers.slice().sort(compareCurrentItems)
  }

  /**
   * 当前筛选下的已结束记录。排序键是**固定完成时刻**（TransferStateService 进入终态时写一次），
   * 次级键为发起时间与任务 id，因此同一份历史在任意次后台刷新/重渲染下顺序完全一致。
   */
  private visibleHistoryItems(): Array<TransferListItem> {
    if (this.historyFilter === 'current') {
      return []
    }
    let rows: Array<TransferListItem> = this.historyTransfers
    if (this.historyFilter === 'done') {
      rows = rows.filter((item: TransferListItem) => item.state === TransferState.Done)
    } else if (this.historyFilter === 'failed') {
      rows = rows.filter((item: TransferListItem) => item.state === TransferState.Failed)
    } else if (this.historyFilter === 'cancelled') {
      rows = rows.filter((item: TransferListItem) => item.state === TransferState.Cancelled)
    }
    return rows.slice().sort(compareHistoryItems)
  }

  private currentItemsForGroup(deviceKey: string): Array<TransferListItem> {
    return this.visibleCurrentItems().filter((item: TransferListItem) => this.deviceKey(item) === deviceKey)
  }

  private historyItemsInGroup(deviceKey: string): Array<TransferListItem> {
    return this.visibleHistoryItems().filter((item: TransferListItem) => this.deviceKey(item) === deviceKey)
  }

  /** 页面内计数/名称用的合并视图：进行中在前，历史在后，顺序已经确定。 */
  private itemsForGroup(deviceKey: string): Array<TransferListItem> {
    return this.currentItemsForGroup(deviceKey).concat(this.historyItemsInGroup(deviceKey))
  }

  /**
   * 分组顺序也是确定性的：先出现进行中任务的设备组，再按历史记录（已完成时间倒序）出现的顺序。
   * 不再用「组内第一条的 updatedAt」做二次动态排序，避免后台刷新引起整组跳动。
   */
  private filteredGroupKeys(): Array<string> {
    const keys: Array<string> = []
    this.visibleCurrentItems().forEach((item: TransferListItem) => {
      const key = this.deviceKey(item)
      if (keys.indexOf(key) < 0) keys.push(key)
    })
    const historyKeys: Array<string> = this.visibleHistoryItems().map((item: TransferListItem) => this.deviceKey(item))
    historyKeys.forEach((key: string) => {
      if (keys.indexOf(key) < 0) keys.push(key)
    })
    return keys
  }

  private historyItemsForGroup(deviceKey: string): Array<TransferListItem> {
    return this.historyTransfers.filter((item: TransferListItem) => this.deviceKey(item) === deviceKey)
  }

  private deviceKey(item: TransferListItem): string {
    return item.deviceId.length > 0 ? item.deviceId : `name:${item.peerName}`
  }

  private groupName(deviceKey: string): string {
    const items = this.itemsForGroup(deviceKey)
    if (items.length > 0) return items[0].peerName
    const history = this.historyItemsForGroup(deviceKey)
    return history.length > 0 ? history[0].peerName : '未知设备'
  }
}

/** Independent capsule surfaces, matching AuthyH rather than one floating material container. */
class SelectionChipSurface implements AttributeModifier<RowAttribute> {
  applyNormalAttribute(instance: RowAttribute): void {
    if (deviceInfo.apiAvailable('26.0.0')) {
      try {
        if (uiMaterial.isImmersiveMaterialSupported()) {
          instance.systemMaterial(new uiMaterial.ImmersiveMaterial({
            style: uiMaterial.ImmersiveStyle.ULTRA_THIN,
            interactive: true,
            lightEffect: {},
            applyShadow: false,
          }))
          return
        }
      } catch (_) {}
    }
    instance.backgroundColor($r('app.color.control_track'))
  }
}

@ComponentV2
export struct HistorySelectionBar {
  @Param selectedCount: number = 0
  @Param allSelected: boolean = false
  @Param canSelect: boolean = false
  @Param onToggleSelectAll: () => void = () => {}
  @Param onExit: () => void = () => {}
  @Param onDelete: () => void = () => {}
  private readonly chipSurface: SelectionChipSurface = new SelectionChipSurface()

  build() {
    Row({ space: 8 }) {
      this.IconChip($r('sys.symbol.xmark'), '退出多选', $r('app.color.text_primary'), true, this.onExit)
      Text('已选 ' + this.selectedCount + ' 项')
        .fontSize(14).fontWeight(FontWeight.Medium).fontColor($r('app.color.text_primary'))
        .layoutWeight(1).textAlign(TextAlign.Center)
        .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      Row() {
        Text(this.allSelected ? '取消全选' : '全选')
          .fontSize(14).fontWeight(FontWeight.Medium).fontColor($r('app.color.text_primary'))
          .maxLines(1).hitTestBehavior(HitTestMode.None).accessibilityLevel('no')
      }
      .height(44).constraintSize({ minWidth: 54 }).padding({ left: 14, right: 14 })
      .justifyContent(FlexAlign.Center).alignItems(VerticalAlign.Center).borderRadius(22).clip(true)
      .attributeModifier(this.chipSurface).enabled(this.canSelect).focusable(true)
      .onClick(() => this.onToggleSelectAll())
      .accessibilityRole(AccessibilityRoleType.BUTTON)
      .accessibilityText(this.allSelected ? '取消全选' : '全选')
      this.IconChip($r('sys.symbol.trash'), '删除选中的 ' + this.selectedCount + ' 条记录',
        this.selectedCount > 0 ? $r('app.color.danger') : $r('app.color.text_secondary'),
        this.selectedCount > 0, this.onDelete)
    }
    .width('100%').height(52).alignItems(VerticalAlign.Center)
  }

  @Builder
  private IconChip(symbol: Resource, label: string, tint: ResourceColor, available: boolean, action: () => void) {
    Row() {
      SymbolGlyph(symbol).fontSize(18).fontColor([tint])
        .hitTestBehavior(HitTestMode.None).accessibilityLevel('no')
    }
    .width(44).height(44).justifyContent(FlexAlign.Center).alignItems(VerticalAlign.Center)
    .borderRadius(22).clip(true).attributeModifier(this.chipSurface)
    .enabled(available).focusable(true).onClick(action)
    .accessibilityRole(AccessibilityRoleType.BUTTON).accessibilityText(label)
  }
}
