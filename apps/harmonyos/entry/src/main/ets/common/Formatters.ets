import { TransferDirection, TransferListItem, TransferState } from '../models/TransferListItem'

/**
 * 文件类型分类。用于任务列表与历史记录的类型图标，
 * 与 Mac 端的 fileKind 判定规则保持一致。
 */
export enum FileKind {
  Folder = 'folder',
  Image = 'image',
  Video = 'video',
  Audio = 'audio',
  Archive = 'archive',
  Android = 'android',
  Apple = 'apple',
  Document = 'document',
  Code = 'code',
  Font = 'font',
  Other = 'other'
}

const IMAGE_EXTENSIONS: Array<string> = [
  'jpg', 'jpeg', 'png', 'gif', 'heic', 'heif', 'webp', 'bmp', 'tiff', 'tif', 'svg', 'ico', 'avif', 'raw', 'dng',
]

const VIDEO_EXTENSIONS: Array<string> = [
  'mp4', 'mov', 'm4v', 'mkv', 'avi', 'wmv', 'flv', 'webm', 'mpeg', 'mpg', '3gp', 'ts', 'mts', 'm2ts', 'rmvb',
]

const AUDIO_EXTENSIONS: Array<string> = [
  'mp3', 'm4a', 'aac', 'wav', 'flac', 'ogg', 'opus', 'wma', 'aiff', 'aif', 'mid', 'midi', 'ape',
]

const ARCHIVE_EXTENSIONS: Array<string> = [
  'zip', 'rar', '7z', 'tar', 'gz', 'tgz', 'bz2', 'xz', 'zst', 'iso', 'deb', 'rpm',
]

const ANDROID_EXTENSIONS: Array<string> = ['apk', 'xapk', 'apks', 'aab']

const APPLE_EXTENSIONS: Array<string> = ['dmg', 'pkg', 'ipa', 'ipsw']

const DOCUMENT_EXTENSIONS: Array<string> = [
  'pdf', 'doc', 'docx', 'xls', 'xlsx', 'ppt', 'pptx', 'txt', 'rtf', 'md', 'markdown', 'csv', 'pages', 'numbers',
  'key', 'odt', 'ods', 'odp', 'epub', 'mobi',
]

const CODE_EXTENSIONS: Array<string> = [
  'swift', 'ts', 'tsx', 'js', 'jsx', 'ets', 'java', 'kt', 'py', 'go', 'rs', 'c', 'h', 'cpp', 'hpp', 'm', 'mm',
  'rb', 'php', 'sh', 'bash', 'zsh', 'json', 'yaml', 'yml', 'toml', 'xml', 'html', 'css', 'scss', 'sql', 'vue',
]

const FONT_EXTENSIONS: Array<string> = ['ttf', 'otf', 'ttc', 'woff', 'woff2']

function extensionOf(fileName: string): string {
  const index = fileName.lastIndexOf('.')
  if (index <= 0 || index === fileName.length - 1) return ''
  return fileName.substring(index + 1).toLowerCase()
}

function matches(extension: string, candidates: Array<string>): boolean {
  return extension.length > 0 && candidates.indexOf(extension) >= 0
}

/**
 * 判定文件类型。文件夹由调用方传入的 fileType 决定，
 * 因为目录树与 zip 归档的显示名本身不带扩展名。
 */
export function fileKindOf(fileName: string, fileType: string = ''): FileKind {
  if (fileType === '文件夹') return FileKind.Folder
  const extension = extensionOf(fileName)
  if (extension.length === 0) return FileKind.Other
  // 安装包优先于压缩包判定：apk 与 dmg 既是包体也是归档。
  if (matches(extension, ANDROID_EXTENSIONS)) return FileKind.Android
  if (matches(extension, APPLE_EXTENSIONS)) return FileKind.Apple
  if (matches(extension, IMAGE_EXTENSIONS)) return FileKind.Image
  if (matches(extension, VIDEO_EXTENSIONS)) return FileKind.Video
  if (matches(extension, AUDIO_EXTENSIONS)) return FileKind.Audio
  if (matches(extension, ARCHIVE_EXTENSIONS)) return FileKind.Archive
  if (matches(extension, DOCUMENT_EXTENSIONS)) return FileKind.Document
  if (matches(extension, CODE_EXTENSIONS)) return FileKind.Code
  if (matches(extension, FONT_EXTENSIONS)) return FileKind.Font
  return FileKind.Other
}

/**
 * 类型对应的图标资源，与 resources/base/media 下的 SVG 一一对应，也与 macOS 端
 * Resources/icon_kind_*.svg 是同一份文件。这里使用字面量 $r 映射，避免动态拼接资源名
 * 在编译期无法解析导致图标不显示。
 */
export function fileKindResource(kind: FileKind): Resource {
  switch (kind) {
    case FileKind.Folder:
      return $r('app.media.icon_kind_folder')
    case FileKind.Image:
      return $r('app.media.icon_kind_image')
    case FileKind.Video:
      return $r('app.media.icon_kind_video')
    case FileKind.Audio:
      return $r('app.media.icon_kind_audio')
    case FileKind.Archive:
      return $r('app.media.icon_kind_archive')
    case FileKind.Android:
      return $r('app.media.icon_kind_android')
    case FileKind.Apple:
      return $r('app.media.icon_kind_apple')
    case FileKind.Document:
      return $r('app.media.icon_kind_document')
    case FileKind.Code:
      return $r('app.media.icon_kind_code')
    case FileKind.Font:
      return $r('app.media.icon_kind_font')
    default:
      return $r('app.media.icon_kind_file')
  }
}

/** 方向符号：与 Mac 端历史行的 arrow.up / arrow.down 对齐，只保留小箭头本身。 */
export function transferDirectionArrow(direction: TransferDirection): string {
  return direction === TransferDirection.Sending ? '↑' : '↓'
}

/** 进度收敛到 0–100：0 时仍保留完整轨道，超过 100 不再溢出。 */
export function progressPercent(progress: number): number {
  if (!Number.isFinite(progress) || progress <= 0) {
    return 0
  }
  if (progress >= 100) {
    return 100
  }
  return progress
}

/** 类型的中文说明，用于无障碍朗读。 */
export function fileKindLabel(kind: FileKind): string {
  switch (kind) {
    case FileKind.Folder:
      return '文件夹'
    case FileKind.Image:
      return '图片'
    case FileKind.Video:
      return '视频'
    case FileKind.Audio:
      return '音频'
    case FileKind.Archive:
      return '压缩包'
    case FileKind.Android:
      return '安卓应用'
    case FileKind.Apple:
      return '苹果镜像'
    case FileKind.Document:
      return '文档'
    case FileKind.Code:
      return '代码'
    case FileKind.Font:
      return '字体'
    default:
      return '文件'
  }
}

export function fileTypeLabel(fileName: string): string {
  const index = fileName.lastIndexOf('.')
  if (index < 0 || index === fileName.length - 1) {
    return '文件'
  }
  return fileName.substring(index + 1).toUpperCase()
}

export function fileNameFromUri(uri: string): string {
  const clean = decodeURIComponent(uri.split('?')[0])
  const segments = clean.split('/')
  return segments[segments.length - 1] || `HMTrans-${Date.now()}`
}

export function nowText(): string {
  const date = new Date()
  const hour = `${date.getHours()}`.padStart(2, '0')
  const minute = `${date.getMinutes()}`.padStart(2, '0')
  return `${hour}:${minute}`
}

export function formatBytes(bytes: number): string {
  const units: Array<string> = ['B', 'KB', 'MB', 'GB', 'TB']
  let value = bytes
  let index = 0
  while (value >= 1024 && index < units.length - 1) {
    value = value / 1024
    index++
  }
  return `${value.toFixed(index === 0 ? 0 : 1)} ${units[index]}`
}

/**
 * 秒数格式化为「12 秒」「9 分 55 秒」「1 小时 3 分」这类中文可读时长。
 * 小于 1 秒的传输显示「不足 1 秒」，避免出现「0 秒」这种误导性文案。
 */
export function formatDuration(seconds: number): string {
  if (!Number.isFinite(seconds) || seconds <= 0) {
    return '不足 1 秒'
  }
  const total: number = Math.round(seconds)
  if (total < 1) {
    return '不足 1 秒'
  }
  if (total < 60) {
    return `${total} 秒`
  }
  if (total < 3600) {
    const minutes: number = Math.floor(total / 60)
    const remainder: number = total % 60
    return remainder === 0 ? `${minutes} 分` : `${minutes} 分 ${remainder} 秒`
  }
  const hours: number = Math.floor(total / 3600)
  const minutes: number = Math.floor((total % 3600) / 60)
  return minutes === 0 ? `${hours} 小时` : `${hours} 小时 ${minutes} 分`
}

/**
 * 旧版本把「发送完成，Mac 校验通过」这类实现细节写进了 detail；它们和状态列重复，
 * 展示时统一去掉。状态列已经说明成功/失败，detail 只保留用户关心的信息。
 */
const COMPLETION_NOISE_TEXTS: Array<string> = [
  '发送完成，Mac 校验通过',
  '发送完成，Mac校验通过',
  '发送完成, Mac 校验通过',
  '发送完成,Mac 校验通过',
  'Mac 校验通过',
  'Mac校验通过',
  '发送完成',
]

/** 成功完成类前缀：状态列已经显示“已完成”，只有保存位置值得保留。 */
function isCompletionPrefix(prefix: string): boolean {
  return prefix.indexOf('发送完成') === 0 || prefix.indexOf('已保存到') === 0
}

/** 失败原因保留可读文本；状态列已经说明“失败”，去掉重复的“发送失败：”前缀。 */
function failureDetail(prefix: string): string {
  let reason: string = prefix.trim()
  if (reason.indexOf('发送失败：') === 0) {
    reason = reason.substring('发送失败：'.length).trim()
  } else if (reason.indexOf('接收失败：') === 0) {
    reason = reason.substring('接收失败：'.length).trim()
  }
  return reason.length > 0 ? reason : '传输未完成，请重试'
}

/**
 * 已结束记录的固定完成时刻。
 *
 * 历史排序、耗时与平均速度都必须基于这个时刻：它是记录进入终态时写一次的不可变时间戳，
 * 渲染期不能再调用 Date.now，否则后台刷新（持久化、通知同步、接收发布回调）每次都会
 * 重新计算出一个不同的值，行内容和行顺序就会在用户眼皮底下变化。
 */
export function completionTimeOf(item: TransferListItem): number {
  if (item.updatedAt > 0) return item.updatedAt
  if (item.startedAt > 0) return item.startedAt
  return 0
}

/**
 * 历史记录稳定排序：固定完成时间倒序；同一时刻用发起时间、任务 id 做确定性次级键。
 * 只要输入集合不变，任何次数的重渲染都会得到完全相同的顺序。
 */
export function compareHistoryItems(left: TransferListItem, right: TransferListItem): number {
  const leftTime: number = completionTimeOf(left)
  const rightTime: number = completionTimeOf(right)
  if (leftTime !== rightTime) return rightTime - leftTime
  if (left.startedAt !== right.startedAt) return right.startedAt - left.startedAt
  if (left.id === right.id) return 0
  return left.id < right.id ? -1 : 1
}

/** 进行中的任务排序：最近有进展的靠前，同样用发起时间与 id 兜底保证确定性。 */
export function compareCurrentItems(left: TransferListItem, right: TransferListItem): number {
  if (left.updatedAt !== right.updatedAt) return right.updatedAt - left.updatedAt
  if (left.startedAt !== right.startedAt) return right.startedAt - left.startedAt
  if (left.id === right.id) return 0
  return left.id < right.id ? -1 : 1
}

/** 去掉文件名后的目录部分，统一正斜杠。 */
function directoryOfPath(path: string): string {
  const normalized: string = path.replace(/\\/g, '/').replace(/\/+$/, '')
  const slash: number = normalized.lastIndexOf('/')
  return slash > 0 ? normalized.substring(0, slash) : ''
}

/**
 * 接收目录的用户可读形式：优先从实际保存路径里截出 Download/HMTrans 这种片段，
 * 回退到 HMTrans/Received（应用内目录），再回退最后两级目录，避免展示超长绝对路径。
 */
export function displayReceiveDirectory(path: string): string {
  const directory: string = directoryOfPath(path)
  if (directory.length === 0) return ''
  const downloadIndex: number = directory.indexOf('Download/')
  if (downloadIndex >= 0) return directory.substring(downloadIndex)
  if (directory === 'Download' || directory.endsWith('/Download')) return 'Download'
  const hmtransIndex: number = directory.indexOf('HMTrans/')
  if (hmtransIndex >= 0) return directory.substring(hmtransIndex)
  if (directory === 'HMTrans' || directory.endsWith('/HMTrans')) return 'HMTrans'
  const segments: Array<string> = directory.split('/').filter((segment: string) => segment.length > 0)
  if (segments.length >= 2) return `${segments[segments.length - 2]}/${segments[segments.length - 1]}`
  return directory
}

/**
 * 接收记录的保存位置：优先使用完成回调写入的 localPath（真实发布路径），
 * 旧记录没有 localPath 时从 detail 前缀里解析，最后才回退到约定目录。
 */
function completionLocation(prefix: string, item: TransferListItem): string {
  if (item.direction !== TransferDirection.Receiving) return ''
  if (item.localPath !== undefined && item.localPath.length > 0) {
    const fromItem: string = displayReceiveDirectory(item.localPath)
    if (fromItem.length > 0) return `已保存到 ${fromItem}`
  }
  const marker: string = '已保存到 '
  if (prefix.indexOf(marker) === 0) {
    const fromPrefix: string = displayReceiveDirectory(prefix.substring(marker.length).trim())
    if (fromPrefix.length > 0) return `已保存到 ${fromPrefix}`
  }
  if (prefix.indexOf('下载目录') >= 0) return '已保存到 Download/HMTrans'
  if (prefix.indexOf('已保存') >= 0) return '已保存到接收目录'
  return ''
}

/** 类型展示：文件夹固定为「文件夹」，其余优先用持久化的类型，缺失时从文件名推断。 */
export function displayTypeOf(item: TransferListItem): string {
  if (item.fileType === '文件夹') return '文件夹'
  if (fileKindOf(item.fileName, item.fileType) === FileKind.Folder) return '文件夹'
  const stored: string = item.fileType.trim()
  if (stored.length > 0) return stored.toUpperCase()
  return fileTypeLabel(item.fileName)
}

/** 本次传输耗时（秒）：固定完成时刻 - 发起时刻，渲染期不读 Date.now。 */
function elapsedSecondsOf(item: TransferListItem): number {
  const completedAt: number = completionTimeOf(item)
  if (completedAt <= 0 || item.startedAt <= 0) return 0
  const seconds: number = (completedAt - item.startedAt) / 1000
  if (!Number.isFinite(seconds) || seconds <= 0) return 0.15
  return seconds
}

/** 完成记录的数据摘要（与 Mac 同一口径）：大小 · 类型 · 平均速度 · 耗时。 */
function completionSummaryParts(item: TransferListItem): Array<string> {
  const parts: Array<string> = []
  const size: number = item.fileSize
  parts.push(size > 0 ? formatBytes(size) : '未知大小')
  parts.push(displayTypeOf(item))
  const elapsed: number = elapsedSecondsOf(item)
  if (elapsed > 0) {
    if (size > 0) {
      parts.push(`平均 ${formatBytes(size / elapsed)}/s`)
    }
    parts.push(`耗时 ${formatDuration(elapsed)}`)
  }
  return parts
}

/**
 * 写库用的完成明细：接收记录最前面是真实保存目录，之后与 Mac 一致拼「大小 · 类型 · 平均 · 耗时」。
 * 耗时/平均速度基于 completionTimeOf 的固定完成时刻，所以后续 updateHistory 重写同一条记录时
 * 文本完全不变，不会出现「过一会数字变了」的刷新感。
 */
export function completionDetail(prefix: string, item: TransferListItem): string {
  if (!isCompletionPrefix(prefix)) {
    return failureDetail(prefix)
  }
  const parts: Array<string> = []
  const location: string = completionLocation(prefix, item)
  if (location.length > 0) parts.push(location)
  completionSummaryParts(item).forEach((part: string) => parts.push(part))
  return parts.join(' · ')
}

/** 归一化「 · 」分隔符：去掉重复分隔、连续空格以及首尾分隔符。 */
function trimSeparators(value: string): string {
  const segments: Array<string> = []
  value.split('·').forEach((segment: string) => {
    const trimmed: string = segment.trim()
    if (trimmed.length > 0) {
      segments.push(trimmed)
    }
  })
  return segments.join(' · ')
}

function stripCompletionNoise(detail: string): string {
  let result: string = detail
  COMPLETION_NOISE_TEXTS.forEach((noise: string) => {
    result = result.split(noise).join(' · ')
  })
  return trimSeparators(result)
}

/**
 * 历史行展示用明细。
 * - 已完成记录**不用**持久化的旧字符串，直接按固定完成时刻重建：大小、类型、平均速度、耗时，
 *   接收记录最前面带真实保存目录，旧版本存的「已保存到下载目录 / Mac 校验通过」等噪音自然消失；
 * - 失败/取消记录保留可读原因，只做去噪。
 * 全程不读 Date.now，保证同一记录在任何一次重渲染里都是同一段文本。
 */
export function displayTransferDetail(item: TransferListItem): string {
  if (item.state === TransferState.Done) {
    const parts: Array<string> = []
    const location: string = completionLocation(item.detail, item)
    if (location.length > 0) parts.push(location)
    completionSummaryParts(item).forEach((part: string) => parts.push(part))
    return parts.join(' · ')
  }
  const cleaned: string = stripCompletionNoise(item.detail)
  // 失败/取消记录同样补上文件类型：状态列已经说明失败原因所在的语义，类型对用户仍有信息量。
  const typeText: string = displayTypeOf(item)
  if (cleaned.length === 0) return typeText
  return cleaned.indexOf(typeText) >= 0 ? cleaned : `${cleaned} · ${typeText}`
}
