import { completionDetail, nowText } from '../common/Formatters'
import { TransferListItem, TransferListItemOptions, TransferState } from '../models/TransferListItem'

export interface CompletionResult {
  current: Array<TransferListItem>
  historyItem?: TransferListItem
}

/** 将纯任务列表变更放在页面外部，使持久化时机清晰可见。 */
export class TransferStateService {
  upsert(current: Array<TransferListItem>, options: TransferListItemOptions, fallbackDeviceId: string): Array<TransferListItem> {
    const item = new TransferListItem(options)
    if (item.deviceId.length === 0) item.deviceId = fallbackDeviceId
    return [item].concat(current.filter((row: TransferListItem) => row.id !== options.id))
  }

  updateProgress(current: Array<TransferListItem>, id: string, progress: number, detail: string): void {
    const item = current.find((row: TransferListItem) => row.id === id)
    if (!item) return
    // 收到真实字节进度即表示连接已经恢复；不能继续向用户显示“准备中/等待重连”。
    // 暂停态可能还有一个在途进度回调，不在这里覆盖用户主动暂停的状态。
    if (item.state === TransferState.Preparing || item.state === TransferState.Waiting) {
      item.state = TransferState.Active
    }
    item.progress = progress; item.detail = detail
    item.confirmedOffset = Math.floor(item.fileSize * progress / 100); item.updatedAt = Date.now()
  }

  mark(current: Array<TransferListItem>, id: string, state: TransferState, detail: string): void {
    const item = current.find((row: TransferListItem) => row.id === id)
    if (!item) return
    item.state = state; item.detail = detail; item.updatedAt = Date.now()
  }

  complete(current: Array<TransferListItem>, id: string, success: boolean, detail: string,
    localPath?: string, deviceId?: string): CompletionResult {
    const item = current.find((row: TransferListItem) => row.id === id)
    const remaining = current.filter((row: TransferListItem) => row.id !== id)
    if (!item) return { current: remaining }
    // Repeat 按键值复用节点：同 id 换新对象不会重绑，行会冻结在旧状态（官方文档明确
    // 「键值相同即使数据改变页面也不刷新」）。@ObservedV2 的可见性依赖对象身份稳定，
    // 状态收敛必须在原对象上原地修改 @Trace 字段。
    if (deviceId) item.deviceId = deviceId
    if (localPath) item.localPath = localPath
    if (success) item.progress = 100
    item.state = success ? TransferState.Done : TransferState.Failed
    item.timeText = nowText()
    // 完成时刻只写一次，并且必须在拼 detail 之前写入：completionDetail 的耗时/平均速度
    // 以 updatedAt 为固定完成时刻，之后 updateHistory 重写同一条记录时文本才不会漂移。
    item.updatedAt = Date.now()
    item.detail = completionDetail(detail, item)
    return { current: remaining, historyItem: item }
  }

  appendHistory(history: Array<TransferListItem>, item: TransferListItem, deviceId: string): Array<TransferListItem> {
    item.deviceId = deviceId
    // 已结束记录的完成时间已经在 complete()/cancelTransfer() 里定格，这里绝不能重新盖章：
    // 否则任何再次入历史的路径都会把完成时间改成 now，列表顺序跟着变化。
    if (item.updatedAt <= 0) item.updatedAt = Date.now()
    return [item].concat(history.filter((row: TransferListItem) => row.id !== item.id))
  }

  /** 接收发布完成后的明细回填：只改 detail，不碰完成时间，也不改变历史顺序。 */
  updateHistory(history: Array<TransferListItem>, id: string, detailPrefix: string): Array<TransferListItem> {
    const item = history.find((row: TransferListItem) => row.id === id)
    if (!item) return history
    item.detail = completionDetail(detailPrefix, item)
    return history
  }

  groupHistory(history: Array<TransferListItem>): Map<string, Array<TransferListItem>> {
    const groups: Map<string, Array<TransferListItem>> = new Map()
    history.forEach((item: TransferListItem) => {
      const key = item.deviceId.length > 0 ? item.deviceId : item.peerName
      groups.set(key, (groups.get(key) ?? []).concat([item]))
    })
    return groups
  }
}
