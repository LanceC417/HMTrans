/** 控制器与视图共享的稳定持久化状态。 */
export enum TransferState {
  Preparing = '准备中',
  Active = '传输中',
  Verifying = '校验中',
  Paused = '已暂停',
  Waiting = '等待重连',
  Done = '已完成',
  Failed = '失败',
  Cancelled = '已取消',
}

export enum TransferDirection {
  Sending = '发送',
  Receiving = '接收',
}

export interface TransferListItemOptions {
  id: string
  fileName: string
  peerName: string
  direction: TransferDirection
  progress: number
  detail: string
  state: TransferState
  timeText: string
  startedAt: number
  fileSize: number
  fileType: string
  localPath?: string
  stagingPath?: string
  deviceId?: string
  groupId?: string
  errorCode?: string
  confirmedOffset?: number
  updatedAt?: number
  sourceSize?: number
  sourceFileCount?: number
}

const MAX_ID_LENGTH: number = 128
const MAX_FILE_NAME_LENGTH: number = 255
const MAX_PEER_NAME_LENGTH: number = 128
const MAX_DETAIL_LENGTH: number = 512
const MAX_PATH_LENGTH: number = 1024
const MAX_FILE_SIZE: number = 1099511627776 // 1TB 防御上限
const MAX_SOURCE_FILE_COUNT: number = 100000

function clampInt(value: number | undefined, min: number, max: number, fallback: number): number {
  if (value === undefined || value === null || !Number.isFinite(value) || !Number.isInteger(value)) return fallback
  if (value < min) return min
  if (value > max) return max
  return value
}

function sanitizeString(value: string | undefined, maxLen: number, fallback: string): string {
  if (typeof value !== 'string') return fallback
  const trimmed = value.trim()
  if (trimmed.length === 0) return fallback
  if (trimmed.length > maxLen) return trimmed.substring(0, maxLen)
  return trimmed
}

function sanitizeOptionalPath(value: string | undefined): string | undefined {
  if (value === undefined || value === null) return undefined
  if (typeof value !== 'string') return undefined
  if (value.length === 0) return undefined
  if (value.length > MAX_PATH_LENGTH) return value.substring(0, MAX_PATH_LENGTH)
  return value
}

@ObservedV2
export class TransferListItem {
  @Trace id: string
  @Trace fileName: string
  @Trace peerName: string
  @Trace direction: TransferDirection
  @Trace progress: number
  @Trace detail: string
  @Trace state: TransferState
  @Trace timeText: string
  @Trace startedAt: number
  @Trace fileSize: number
  @Trace fileType: string
  @Trace localPath?: string
  @Trace stagingPath?: string
  @Trace deviceId: string
  @Trace groupId: string
  @Trace errorCode?: string
  @Trace confirmedOffset: number
  @Trace updatedAt: number
  @Trace sourceSize: number
  @Trace sourceFileCount: number

  constructor(options: TransferListItemOptions) {
    this.id = sanitizeString(options.id, MAX_ID_LENGTH, `recovered-${Date.now()}`)
    this.fileName = sanitizeString(options.fileName, MAX_FILE_NAME_LENGTH, '未知文件')
    this.peerName = sanitizeString(options.peerName, MAX_PEER_NAME_LENGTH, '未知设备')
    this.direction = options.direction
    this.progress = Number.isFinite(options.progress) ? Math.min(100, Math.max(0, Math.round(options.progress))) : 0
    this.detail = sanitizeString(options.detail, MAX_DETAIL_LENGTH, '')
    this.state = options.state
    this.timeText = sanitizeString(options.timeText, 32, '')
    this.startedAt = clampInt(options.startedAt, 0, Number.MAX_SAFE_INTEGER, Date.now())
    this.fileSize = clampInt(options.fileSize, 0, MAX_FILE_SIZE, 0)
    this.fileType = sanitizeString(options.fileType, 32, '文件')
    this.localPath = sanitizeOptionalPath(options.localPath)
    this.stagingPath = sanitizeOptionalPath(options.stagingPath)
    const rawDeviceId: string | undefined = options.deviceId
    this.deviceId = typeof rawDeviceId === 'string' && rawDeviceId.length <= MAX_ID_LENGTH ? rawDeviceId : ''
    const rawGroupId: string | undefined = options.groupId ?? options.id
    this.groupId = sanitizeString(rawGroupId, MAX_ID_LENGTH, this.id)
    this.errorCode = options.errorCode !== undefined && typeof options.errorCode === 'string' && options.errorCode.length <= 64 ? options.errorCode : undefined
    this.confirmedOffset = clampInt(options.confirmedOffset ?? 0, 0, this.fileSize, 0)
    this.updatedAt = clampInt(options.updatedAt ?? Date.now(), 0, Number.MAX_SAFE_INTEGER, Date.now())
    this.sourceSize = clampInt(options.sourceSize ?? options.fileSize, 0, MAX_FILE_SIZE, this.fileSize)
    this.sourceFileCount = clampInt(options.sourceFileCount ?? 1, 1, MAX_SOURCE_FILE_COUNT, 1)
  }

  copyWith(progress: number, detail: string, state: TransferState, timeText: string): TransferListItem {
    return new TransferListItem({
      id: this.id,
      fileName: this.fileName,
      peerName: this.peerName,
      direction: this.direction,
      progress,
      detail,
      state,
      timeText,
      startedAt: this.startedAt,
      fileSize: this.fileSize,
      fileType: this.fileType,
      localPath: this.localPath,
      stagingPath: this.stagingPath,
      deviceId: this.deviceId,
      groupId: this.groupId,
      errorCode: this.errorCode,
      confirmedOffset: this.confirmedOffset,
      updatedAt: Date.now(),
      sourceSize: this.sourceSize,
      sourceFileCount: this.sourceFileCount,
    })
  }

  toOptions(): TransferListItemOptions {
    return {
      id: this.id,
      fileName: this.fileName,
      peerName: this.peerName,
      direction: this.direction,
      progress: this.progress,
      detail: this.detail,
      state: this.state,
      timeText: this.timeText,
      startedAt: this.startedAt,
      fileSize: this.fileSize,
      fileType: this.fileType,
      localPath: this.localPath,
      stagingPath: this.stagingPath,
      deviceId: this.deviceId,
      groupId: this.groupId,
      errorCode: this.errorCode,
      confirmedOffset: this.confirmedOffset,
      updatedAt: this.updatedAt,
      sourceSize: this.sourceSize,
      sourceFileCount: this.sourceFileCount,
    }
  }
}
