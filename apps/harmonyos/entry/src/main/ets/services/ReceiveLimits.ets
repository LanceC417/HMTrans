import { FileMeta } from '../common/Protocol'
import { formatBytes } from '../common/Formatters'

/**
 * 接收端产品上限，与当前 macOS 端保持一致：
 * - 普通单文件：50 GiB（macOS ReceiveResumeVerification.hmTransMaxSingleFileBytes）
 * - 目录树载荷的 fileSize 是树内文件总字节数：512 GiB（macOS TreeProtocol.maxTreeTotalBytes）
 * 目录树清单的结构上限仍由 TreeProtocol 校验，这里只负责跨端产品上限判定。
 */
export const MAX_RECEIVE_SINGLE_FILE_BYTES: number = 50 * 1024 * 1024 * 1024
export const MAX_RECEIVE_TREE_TOTAL_BYTES: number = 512 * 1024 * 1024 * 1024

/** 按载荷类型返回接收上限；目录树沿用 512 GiB，其余按普通单文件 50 GiB。 */
export function receiveSizeLimit(meta: FileMeta): number {
  return meta.payloadKind === 'tree' ? MAX_RECEIVE_TREE_TOTAL_BYTES : MAX_RECEIVE_SINGLE_FILE_BYTES
}

/**
 * 超限时返回与 macOS 端一致的线上原因（file_too_large:limit=<bytes>,size=<bytes>），
 * 未超限返回空字符串。调用方必须在用户确认与落盘之前判定。
 */
export function receiveSizeViolation(meta: FileMeta): string {
  if (!Number.isSafeInteger(meta.fileSize) || meta.fileSize < 0) {
    return 'file_size_invalid'
  }
  const limit = receiveSizeLimit(meta)
  if (meta.fileSize > limit) {
    return `file_too_large:limit=${limit},size=${meta.fileSize}`
  }
  return ''
}

/** 发送前预检：普通文件走 50 GiB 上限，避免先花几分钟算完整文件哈希才被对端拒绝。 */
export function singleFileSendSizeViolation(fileSize: number): string {
  if (!Number.isSafeInteger(fileSize) || fileSize < 0 || fileSize > MAX_RECEIVE_SINGLE_FILE_BYTES) {
    return 'file_too_large'
  }
  return ''
}

export function singleFileSendSizeViolationMessage(fileSize: number): string {
  if (singleFileSendSizeViolation(fileSize).length === 0) return ''
  if (!Number.isSafeInteger(fileSize) || fileSize < 0) return '无法读取有效的文件大小，请重新选择文件'
  return `文件大小 ${formatBytes(fileSize)} 超过单文件发送上限 ${formatBytes(MAX_RECEIVE_SINGLE_FILE_BYTES)}，请拆分后再发送`
}

/** 大小校验是本地/协议拒绝，不是断线，不应该自动重连。 */
export function isTransferSizeFailure(detail: string): boolean {
  return /(?:^|[:\s])(?:file_too_large|file_size_invalid|tree_too_large|tree_size_invalid)(?:[:\s]|$)/.test(detail)
}

/** 目录树清单声明的总大小超过 512 GiB 时的线上原因。 */
export function treeTotalSizeViolation(totalBytes: number): string {
  if (!Number.isSafeInteger(totalBytes) || totalBytes < 0) {
    return 'tree_size_invalid'
  }
  if (totalBytes > MAX_RECEIVE_TREE_TOTAL_BYTES) {
    return `tree_too_large:limit=${MAX_RECEIVE_TREE_TOTAL_BYTES},size=${totalBytes}`
  }
  return ''
}

function limitLabel(meta: FileMeta): string {
  return meta.payloadKind === 'tree' ? '目录树总大小' : '单个文件'
}

/** 面向用户的准确超限说明，必含实际大小与上限。 */
export function receiveSizeViolationMessage(meta: FileMeta): string {
  const limit = receiveSizeLimit(meta)
  return `${limitLabel(meta)} ${formatBytes(meta.fileSize)} 超过接收上限 ${formatBytes(limit)}，` +
    '请拆分后重试'
}

/** 目录树总大小超限的准确说明。 */
export function treeTotalSizeViolationMessage(totalBytes: number): string {
  return `目录树总大小 ${formatBytes(totalBytes)} 超过接收上限 ${formatBytes(MAX_RECEIVE_TREE_TOTAL_BYTES)}，` +
    '请拆分文件夹后重试'
}

/**
 * 把接收端拒绝原因翻译成用户可读文案。
 * 兼容 macOS 的 file_too_large:limit=...,size=... 与本地 tree_too_large:...。
 */
export function humanizeReceiveRejection(reason: string): string {
  const value = reason.trim()
  const fileTooLarge = /(?:^|:)file_too_large:limit=(\d+),size=(\d+)/.exec(value)
  if (fileTooLarge !== null) {
    return `文件实际大小 ${formatBytes(Number(fileTooLarge[2]))}，超过接收上限 ${formatBytes(Number(fileTooLarge[1]))}`
  }
  const treeTooLarge = /(?:^|:)tree_too_large:limit=(\d+),size=(\d+)/.exec(value)
  if (treeTooLarge !== null) {
    return `目录树实际大小 ${formatBytes(Number(treeTooLarge[2]))}，超过接收上限 ${formatBytes(Number(treeTooLarge[1]))}`
  }
  if (value === 'receiver_paused' || value.indexOf('receiver_paused') >= 0) return '接收方已暂停接收'
  if (value === 'receiver_cancelled' || value.indexOf('receiver_cancelled') >= 0) return '接收方已取消接收'
  if (value === 'insufficient_space' || value.indexOf('insufficient_space') >= 0) return '接收方存储空间不足'
  if (value === 'hash_mismatch' || value.indexOf('hash_mismatch') >= 0) return '文件校验失败'
  if (value === 'saved_size_mismatch' || value.indexOf('saved_size_mismatch') >= 0) return '接收方保存大小与声明不一致'
  if (value === 'duplicate_transfer' || value.indexOf('duplicate_transfer') >= 0) return '接收方已有相同任务正在接收'
  if (value === 'user_rejected' || value.indexOf('user_rejected') >= 0) return '接收方拒绝接收'
  if (value === 'invalid_meta' || value.indexOf('invalid_meta') >= 0) return '接收方判定文件信息非法'
  if (value === 'invalid_metadata' || value.indexOf('invalid_metadata') >= 0) return '接收方判定文件元数据不合法'
  if (value === 'sender_not_trusted' || value.indexOf('sender_not_trusted') >= 0) {
    return '接收方未信任本机，请重新配对后再发送'
  }
  if (value === 'pairing_timeout' || value.indexOf('pairing_timeout') >= 0) return '接收方等待配对确认超时'
  if (value === 'user_decision_timeout' || value.indexOf('user_decision_timeout') >= 0) {
    return '接收方等待用户确认接收超时（约 10 分钟）'
  }
  if (value.indexOf('file_size_invalid') >= 0) return '无法读取有效的文件大小，请重新选择文件'
  if (value === 'file_too_large') return '文件超过接收上限'
  if (value === 'tree_too_large') return '目录树超过接收上限'
  // 未知原因码原样返回，保留对端信息，避免被吞成“无原因”。
  return value.length > 0 ? value : '接收方未说明原因'
}
