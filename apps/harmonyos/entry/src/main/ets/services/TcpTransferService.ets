import { common } from '@kit.AbilityKit'
import { fileIo as fs, statfs } from '@kit.CoreFileKit'
import { zlib } from '@kit.BasicServicesKit'
import { socket } from '@kit.NetworkKit'
import { arrayBufferToString, sliceArrayBuffer, stringToArrayBuffer } from '../common/Bytes'
import {
  DEFAULT_CHUNK_SIZE,
  DEFAULT_PORT,
  APP_NAME,
  PROTOCOL_VERSION,
  FileMeta,
  PairingRequest,
  PairingChallenge,
  PairingConfirmation,
  PairingResponse,
  UnpairRequest,
  UnpairResponse,
  ReceiveDecision,
  TransferResult,
  LinkPing,
  LinkPong,
  LinkWatchFrame,
  createFileMeta,
  createPairingResponse,
  createUnpairResponse,
  createReceiveDecision,
  createTransferAck,
  createTransferResult,
  createLinkPing,
  createLinkPong,
  encodeJsonLine,
  parseJsonLine,
  parseTreeDupCandidates,
  parseTreeDupReady,
  encodeTreeDupDecision,
  TreeDupEntry,
} from '../common/Protocol'
import { fileNameFromUri } from '../common/Formatters'
import { fileSize, sha256FileAsync } from './FileHashService'
import {
  humanizeReceiveRejection,
  MAX_RECEIVE_SINGLE_FILE_BYTES,
  receiveSizeViolation,
  receiveSizeViolationMessage,
  singleFileSendSizeViolationMessage,
  treeTotalSizeViolation,
  treeTotalSizeViolationMessage,
} from './ReceiveLimits'
import {
  ReceiveBlockHashRecorder,
  receiveSidecarHeaderLine,
  receiveSidecarPath,
  truncateReceiveResumeFiles,
  verifyReceiveResumePrefix,
} from './ReceiveResumeVerifier'
import { TreeByteQueue } from './TreeByteQueue'
import { errorText } from '../common/ErrorText'
import { basenameForLog, logError, logFlow, logWarn } from '../common/TransferLog'
import { withTimeout } from '../common/AsyncTimeout'
import { ZipSafetyService } from './ZipSafetyService'
import {
  encodeTreeEntryResult,
  encodeTreeManifestAck,
  isDirectoryEntry,
  parseTreeManifest,
  parseTreeManifestAck,
  rebindTreeSource,
  TreeManifest,
  TreeSource,
  validateTreeManifest,
} from './TreeProtocol'
import { cryptoFramework } from '@kit.CryptoArchitectureKit'
import { toHex } from '../common/Bytes'
import { ControlLineInbox } from './ControlLineInbox'
import {
  authenticateFileMeta,
  authenticateTreeEntry,
  createLinkWatchFrame,
  matchesLinkWatchAck,
  signLinkWatchFrame,
  verifyLinkWatchFrame,
  HMTRANS_SECURITY_VERSION,
  PairingInitiatorSession,
  PairingResponderSession,
} from '../common/PairingSecurity'

/** 目录树续传进度：记录已完整落盘并通过哈希校验的条目数。 */
interface TreeProgressState {
  manifestSha256: string
  completedIndex: number
}

/** 清单体积很小，直接在内存里算 SHA-256。 */
function sha256Text(text: string): string {
  const md = cryptoFramework.createMd('SHA256')
  const blob: cryptoFramework.DataBlob = { data: new Uint8Array(stringToArrayBuffer(text)) }
  md.updateSync(blob)
  return toHex(md.digestSync().data)
}

const MAX_CONTROL_LINE_CHARS: number = 64 * 1024
const MAX_ACTIVE_CONNECTIONS: number = 16
const MAX_INCOMING_WATCHES: number = 6
const FIRST_CONTROL_FRAME_TIMEOUT_MS: number = 4000
const LINK_WATCH_INTERVAL_MS: number = 2000
const LINK_WATCH_ACK_TIMEOUT_MS: number = 1500
const LINK_WATCH_SERVER_LEASE_MS: number = 3700
const LINK_WATCH_FRESHNESS_MS: number = 15000
// 对端发完最后一帧就会立刻断开：Mac 侧配对、解绑和校验回执都是 send 完即 return，
// 由 defer 关闭连接，因此 close 常和最后一条 message 前后脚到达。若立即判定中断，
// 正常结束会被误伤成失败（配对必现失败）。延后一拍让在途数据先被消费，真正的断线
// 仍能在数百毫秒内快速失败，而不是干等到校验超时。
const CLOSE_GRACE_MS: number = 300
const CONTROL_RESPONSE_TIMEOUT_MS: number = 30 * 1000
// 接收方对文件/目录树仍需用户点“接收”，Mac 弹窗最长 600 秒。只有 receive_decision
// 使用这个更长的等待，避免把其他控制帧（清单确认、解绑、配对）也一并拖到 10 分钟。
const RECEIVE_DECISION_TIMEOUT_MS: number = 610 * 1000
// 接收方配对改为显式确认：Mac 在用户点“允许配对”前不会发 challenge，最长约 180 秒。
// 请求方等待 challenge 与随后的响应各自放宽到 190 秒；等待期间可通过 isCancelled 取消。
const PAIRING_CHALLENGE_TIMEOUT_MS: number = 190 * 1000
const PAIRING_RESPONSE_TIMEOUT_MS: number = 190 * 1000
const VERIFY_RESULT_TIMEOUT_MS: number = 10 * 60 * 1000
const TRANSFER_ACK_TIMEOUT_MS: number = 500
const RECEIVE_IDLE_TIMEOUT_MS: number = 60 * 1000
const STORAGE_SAFETY_MARGIN_BYTES: number = 64 * 1024 * 1024
// HarmonyOS TCPSocket 的默认缓冲在高延迟 Wi-Fi 下容易让逐块 await send 退化为停等发送。
// 4 MiB 足以覆盖常见局域网带宽时延积，同时仍受系统套接字上限约束。
const FILE_TRANSFER_SOCKET_BUFFER_BYTES: number = 8 * 1024 * 1024
// 目录树数据帧：4 MiB × 4 块流水线。1 MiB 逐块 await 在高延迟 Wi-Fi 上是停等发送，
// 实测只有约 60 MB/s；放大块并允许 4 块在途可以覆盖带宽时延积，接近链路上限。
const TREE_SEND_CHUNK_SIZE: number = 4 * 1024 * 1024
const FILE_TRANSFER_SOCKET_OPTIONS: socket.TCPExtraOptions = {
  keepAlive: true,
  TCPNoDelay: true,
  sendBufferSize: FILE_TRANSFER_SOCKET_BUFFER_BYTES,
  receiveBufferSize: FILE_TRANSFER_SOCKET_BUFFER_BYTES,
  socketTimeout: VERIFY_RESULT_TIMEOUT_MS,
}

export async function sendTransferAcknowledgement(sendLine: (line: string) => Promise<void>,
  transferId: string): Promise<void> {
  const acknowledgement = createTransferAck(transferId)
  try {
    await withTimeout(sendLine(encodeJsonLine(acknowledgement)), TRANSFER_ACK_TIMEOUT_MS, 'transfer_ack_timeout')
  } catch (_) {
  }
}

export interface TransferCallbacks {
  onStatus: (value: string) => void
  onProgress: (current: number, total: number, meta?: FileMeta) => void
  onIncoming: (meta: FileMeta) => Promise<boolean>
  onPairingCode: (request: PairingRequest) => Promise<string | undefined>
  onPairingEstablished: (request: PairingRequest, sharedSecret: string) => Promise<void>
  onUnpair?: (request: UnpairRequest) => Promise<boolean>
  onReceived?: (meta: FileMeta, path: string) => void
  onFailed?: (meta: FileMeta, reason: string) => void
  onInterrupted?: (meta: FileMeta, reason: string) => void
  onTransferActivity?: (active: boolean) => void
  /** 字节已发完、正在等对端校验回执。用于把 UI 从「传输中」切到「校验中」。 */
  onVerifying?: () => void
  /**
   * 对端明确回执 transfer_success。此时任务已经成功，
   * 后续 ACK、关连接都不能再把任务改回等待重连。
   */
  onVerified?: () => void
  /**
   * 对端的 link_ping 打到本机监听端口。入站探测是比本机主动探测更强的在线证据，
   * 上层必须据此刷新在线状态，否则本机探测超时时状态会反复翻转。
   */
  onLinkPing?: (requesterDeviceId: string) => void
  linkWatchSecret?: (requesterDeviceId: string) => string | undefined
  onLinkWatchPresence?: (requesterDeviceId: string, present: boolean) => void
}

export interface LinkWatchHandle {
  cancel: () => void
}

export interface LinkWatchCallbacks {
  onConfirmed: () => void
  onClosed: (confirmed: boolean) => void
}

/** 将发送参数收敛到一个对象，避免调用方因位置参数过多而传错字段。 */
export interface SendFileOptions {
  uri: string
  host: string
  port: number
  callbacks: TransferCallbacks
  senderDeviceId?: string
  senderName?: string
  displayName?: string
  transferId?: string
  sourceKind?: string
  originalSourceName?: string
  sourceSize?: number
  sourceFileCount?: number
  senderFingerprint?: string
  sharedSecret?: string
  /** 目录树协议版本：1 = 清单带哈希，2 = 结构清单 + 哈希尾帧。 */
  treeVersion?: number
  /** 对端支持 tree-dedup-v1 时请求内容级去重。 */
  dedupe?: boolean
  /** 去重比对用的哈希函数：上层可复用「路径+大小+mtime」缓存，未变化文件不重复读盘。 */
  hashFile?: (path: string) => Promise<string>
}

export interface PairingRequestOutcome {
  response: PairingResponse
  sharedSecret?: string
}

/** 配对等待期间的状态上报与取消入口；只有显式确认模型下才需要。 */
export interface PairingRequestOptions {
  /** challenge = 已发请求，等待对端用户确认；response = 已发送确认，等待最终结果。 */
  onWaiting?: (stage: 'challenge' | 'response') => void
  /** 返回 true 时立即中止等待并关闭连接，调用方据此展示“已取消”。 */
  isCancelled?: () => boolean
}

interface MessageEnvelope {
  type: string
}

class LineReader {
  private buffer: string = ''

  append(data: ArrayBuffer): Array<string> {
    this.buffer += arrayBufferToString(data)
    if (this.buffer.length > MAX_CONTROL_LINE_CHARS && this.buffer.indexOf('\n') < 0) {
      this.buffer = ''
      throw new Error('控制帧超过 64 KiB 上限')
    }
    const lines: Array<string> = []
    while (true) {
      const index = this.buffer.indexOf('\n')
      if (index < 0) {
        break
      }
      if (index > MAX_CONTROL_LINE_CHARS) {
        this.buffer = ''
        throw new Error('控制帧超过 64 KiB 上限')
      }
      lines.push(this.buffer.substring(0, index))
      this.buffer = this.buffer.substring(index + 1)
    }
    return lines
  }
}

class TransferSessionControl {
  private paused: boolean = false
  private cancelled: boolean = false
  private waiters: Array<() => void> = []
  private cancelHandler?: () => void

  pause(): void {
    if (!this.cancelled) {
      this.paused = true
    }
  }

  resume(): void {
    this.paused = false
    this.releaseWaiters()
  }

  cancel(): void {
    this.cancelled = true
    this.paused = false
    this.releaseWaiters()
    this.cancelHandler?.()
  }

  setCancelHandler(handler: () => void): void {
    this.cancelHandler = handler
    if (this.cancelled) {
      handler()
    }
  }

  async checkpoint(): Promise<void> {
    if (this.cancelled) {
      throw new Error('transfer_cancelled')
    }
    if (this.paused) {
      await new Promise<void>((resolve) => {
        this.waiters.push(resolve)
      })
    }
    if (this.cancelled) {
      throw new Error('transfer_cancelled')
    }
  }

  private releaseWaiters(): void {
    const waiters = this.waiters
    this.waiters = []
    waiters.forEach((resolve: () => void) => resolve())
  }
}

export function safeReceiveFileName(fileName: string): string {
  const trimmed = fileName.trim()
  if (trimmed.length === 0 || trimmed === '.' || trimmed === '..') return `HMTrans-${Date.now()}`
  let baseName = trimmed.replace(/[\x00-\x1F\x7F]/g, '_')
  baseName = baseName.replace(/[\/\\:\*\?\"<>\|]/g, '_')
  if (baseName === '.' || baseName === '..' || baseName.length === 0) return `HMTrans-${Date.now()}`
  if (baseName.length > 255) baseName = baseName.substring(0, 255)
  return baseName
}

/** 供回归测试校验 FileMeta 防御性规则：与接收端实际判定完全一致。 */
export function isValidFileMetaForReceive(meta: FileMeta): boolean {
  if (meta.type !== 'file_meta' || meta.app !== APP_NAME || meta.version !== PROTOCOL_VERSION) return false
  if (meta.transferId.length === 0 || meta.transferId.length > 256) return false
  if (meta.fileName.length === 0 || meta.fileName.length > 1024) return false
  if (!Number.isSafeInteger(meta.fileSize) || meta.fileSize < 0) return false
  if (!Number.isSafeInteger(meta.chunkSize) || meta.chunkSize <= 0 || meta.chunkSize > 4 * 1024 * 1024) return false
  if (!Number.isSafeInteger(meta.totalChunks) || meta.totalChunks < 0 || meta.totalChunks > 1000000) return false
  if (meta.sha256.length !== 64 || !/^[0-9a-fA-F]{64}$/.test(meta.sha256)) return false
  if (meta.payloadKind !== undefined && ['file', 'zip', 'tree'].indexOf(meta.payloadKind) < 0) return false
  if (meta.sourceKind !== undefined && ['file', 'folder'].indexOf(meta.sourceKind) < 0) return false
  // 单文件 50 GiB、目录树 512 GiB 的产品上限在结构校验之后单独判定，保证拒绝原因带实际大小。
  if (receiveSizeViolation(meta).length > 0) return false
  if (meta.manifestSize !== undefined && (!Number.isSafeInteger(meta.manifestSize) || meta.manifestSize < 0 || meta.manifestSize > 32 * 1024 * 1024)) return false
  if (meta.entryCount !== undefined && (!Number.isSafeInteger(meta.entryCount) || meta.entryCount < 0 || meta.entryCount > 100000)) return false
  if (/[\x00-\x1F\x7F]/.test(meta.transferId) || /[\x00-\x1F\x7F]/.test(meta.fileName)) return false
  return true
}

/** 配对限次记录：ArkTS 不允许用对象字面量做类型声明（arkts-no-obj-literals-as-types），必须显式声明类。 */
class PairingAttemptRecord {
  count: number
  firstAt: number

  constructor(count: number, firstAt: number) {
    this.count = count
    this.firstAt = firstAt
  }
}

export class TcpTransferService {
  private server?: socket.TCPSocketServer
  private activeConnections: Array<socket.TCPSocketConnection> = []
  private outgoingSessions: Map<string, TransferSessionControl> = new Map()
  private incomingConnections: Map<string, socket.TCPSocketConnection> = new Map()
  private pausedIncomingTransferIDs: Set<string> = new Set()
  private cancelledIncomingTransferIDs: Set<string> = new Set()
  /// 正在接收中的目录树任务：同一 transferId 只允许一个写入者，避免并发连接写坏同一目录。
  private activeTreeTransferIDs: Set<string> = new Set()
  private pairingAttempts: Map<string, PairingAttemptRecord> = new Map()

  public clearPairingAttempts(deviceId?: string): void {
    if (deviceId !== undefined) this.pairingAttempts.delete(deviceId)
    else this.pairingAttempts.clear()
  }
  private zipSafetyService: ZipSafetyService = new ZipSafetyService()
  /** 本机设备 ID，用于应答 link_ping 与校验对端身份。由页面在启动接收服务前写入。 */
  private lastWatchIssuedAt: Map<string, number> = new Map()
  private localDeviceId: string = ''

  setLocalDeviceId(deviceId: string): void {
    this.localDeviceId = deviceId
  }

  public isPairingRateLimited(deviceId: string): boolean {
    const now = Date.now()
    const windowMs = 5 * 60 * 1000
    const maxAttempts = 5
    const record = this.pairingAttempts.get(deviceId)
    if (!record) {
      this.pairingAttempts.set(deviceId, new PairingAttemptRecord(1, now))
      return false
    }
    if (now - record.firstAt > windowMs) {
      this.pairingAttempts.set(deviceId, new PairingAttemptRecord(1, now))
      return false
    }
    record.count += 1
    this.pairingAttempts.set(deviceId, record)
    if (record.count > maxAttempts) {
      return true
    }
    return false
  }

  pauseTransfer(transferId: string): void {
    this.outgoingSessions.get(transferId)?.pause()
    const incoming = this.incomingConnections.get(transferId)
    if (incoming) {
      this.pausedIncomingTransferIDs.add(transferId)
      incoming.close().catch(() => {})
    }
  }

  resumeTransfer(transferId: string): void {
    this.outgoingSessions.get(transferId)?.resume()
    this.pausedIncomingTransferIDs.delete(transferId)
    this.cancelledIncomingTransferIDs.delete(transferId)
  }

  cancelTransfer(transferId: string): void {
    this.outgoingSessions.get(transferId)?.cancel()
    this.cancelledIncomingTransferIDs.add(transferId)
    this.pausedIncomingTransferIDs.delete(transferId)
    const incoming = this.incomingConnections.get(transferId)
    if (incoming) {
      this.incomingConnections.delete(transferId)
      incoming.close().catch(() => {})
    }
  }

  /** 等待已取消任务的文件句柄与套接字退出 finally 清理段。 */
  async waitForIdle(timeoutMs: number = 3000): Promise<boolean> {
    const deadline = Date.now() + timeoutMs
    while (Date.now() < deadline) {
      if (this.outgoingSessions.size === 0 && this.incomingConnections.size === 0) return true
      await new Promise<void>((resolve) => setTimeout(resolve, 50))
    }
    return this.outgoingSessions.size === 0 && this.incomingConnections.size === 0
  }

  /**
   * 等待配对控制行：普通情况直接用 withTimeout；提供 isCancelled 时每 250ms 轮询一次，
   * 用户关闭配对弹层即可中止，不必干等 190 秒。超时/取消都会走 finally 关闭连接。
   */
  private async awaitPairingLine(inbox: ControlLineInbox, timeoutMs: number, timeoutReason: string,
    isCancelled?: () => boolean): Promise<string> {
    if (!isCancelled) {
      return withTimeout(inbox.nextLine(), timeoutMs, timeoutReason)
    }
    const lineTask: Promise<string> = inbox.nextLine()
    lineTask.catch(() => {})
    const deadline = Date.now() + timeoutMs
    while (true) {
      if (isCancelled()) throw new Error('pairing_cancelled')
      const remaining = deadline - Date.now()
      if (remaining <= 0) throw new Error(timeoutReason)
      const pause: Promise<undefined> = new Promise<undefined>((resolve: (value: undefined) => void) => {
        setTimeout(() => resolve(undefined), Math.min(remaining, 250))
      })
      const winner: string | undefined = await Promise.race<string | undefined>([lineTask, pause])
      if (typeof winner === 'string') return winner
    }
  }

  async requestPairing(host: string, port: number,
    session: PairingInitiatorSession, options?: PairingRequestOptions): Promise<PairingRequestOutcome> {
    const client = socket.constructTCPSocketInstance()
    const inbox = new ControlLineInbox()
    client.on('message', (info: socket.SocketMessageInfo) => inbox.append(info.message))
    client.on('error', (err) => inbox.fail(new Error(errorText(err))))
    client.on('close', () => {
      setTimeout(() => inbox.fail(new Error('connection_closed')), CLOSE_GRACE_MS)
    })
    try {
      await client.connect({ address: { address: host, port }, timeout: 10000 })
      await client.send({ data: encodeJsonLine(session.request) })
      options?.onWaiting?.('challenge')
      const challengeLine = await this.awaitPairingLine(inbox, PAIRING_CHALLENGE_TIMEOUT_MS,
        'pairing_challenge_timeout', options?.isCancelled)
      const challenge = parseJsonLine<PairingChallenge>(challengeLine)
      if (challenge.type !== 'pairing_challenge') throw new Error('invalid_pairing_challenge')
      const answer = session.answer(challenge)
      await client.send({ data: encodeJsonLine(answer.confirmation) })
      options?.onWaiting?.('response')
      const responseLine = await this.awaitPairingLine(inbox, PAIRING_RESPONSE_TIMEOUT_MS,
        'pairing_response_timeout', options?.isCancelled)
      const response = parseJsonLine<PairingResponse>(responseLine)
      if (response.type !== 'pairing_response') throw new Error('invalid_pairing_response')
      return {
        response,
        sharedSecret: response.accepted && response.securityVersion === HMTRANS_SECURITY_VERSION ?
          answer.sharedSecret : undefined,
      }
    } catch (err) {
      throw new Error(`pairing_request_failed: ${errorText(err)}`)
    } finally {
      await client.close().catch(() => {})
    }
  }

  /** 通知仍在线的已配对设备立即撤销信任；通知失败不阻止本机完成删除。 */
  async requestUnpair(host: string, port: number, request: UnpairRequest): Promise<UnpairResponse> {
    const client = socket.constructTCPSocketInstance()
    const inbox = new ControlLineInbox()
    client.on('message', (info: socket.SocketMessageInfo) => inbox.append(info.message))
    client.on('error', (err) => inbox.fail(new Error(errorText(err))))
    client.on('close', () => {
      setTimeout(() => inbox.fail(new Error('connection_closed')), CLOSE_GRACE_MS)
    })
    try {
      await client.connect({ address: { address: host, port }, timeout: 10000 })
      await client.send({ data: encodeJsonLine(request) })
      const line = await withTimeout(inbox.nextLine(), CONTROL_RESPONSE_TIMEOUT_MS, 'unpair_response_timeout')
      const response = parseJsonLine<UnpairResponse>(line)
      if (response.type !== 'unpair_response') throw new Error('invalid_unpair_response')
      return response
    } catch (err) {
      throw new Error(`unpair_request_failed: ${errorText(err)}`)
    } finally {
      await client.close().catch(() => {})
    }
  }

  /**
   * 目录树直传：先发清单，再按条目顺序逐个发送原始文件字节。
   * 载荷不再是 zip，因此省掉整轮压缩读写与双倍临时空间。
   * 断点续传粒度是条目：接收端在清单确认帧给出 resumeIndex。
   */
  async sendDirectoryTreeToMac(options: SendFileOptions, tree: TreeSource): Promise<void> {
    const host = options.host
    const port = options.port
    const callbacks = options.callbacks
    const transferId = options.transferId ?? `${Date.now()}-${Math.floor(Math.random() * 1000000)}`
    const treeSendStartedAt = Date.now()
    logFlow('TREE-SEND-BEGIN', `transferId=${transferId}|host=${host}:${port}|root=${basenameForLog(tree.rootName)}|entries=${tree.entries.length}|total=${tree.totalSize}`)
    callbacks.onTransferActivity?.(true)
    callbacks.onStatus(`准备目录树：${tree.rootName}`)

    // 清单构建时用共享 ID，发往具体目标前必须重绑定到本次任务 ID，
    // 否则接收端的「清单任务不匹配」校验会拒绝整个传输。
    const boundTree = rebindTreeSource(tree, transferId)

    const manifestBytes = stringToArrayBuffer(boundTree.manifestText)
    const unsignedMeta = createFileMeta(boundTree.rootName, boundTree.totalSize, boundTree.manifestSha256,
      options.senderDeviceId, options.senderName, 'HarmonyOS', transferId, 'folder', boundTree.rootName,
      boundTree.totalSize, boundTree.fileCount, options.senderFingerprint, 'tree', manifestBytes.byteLength,
      boundTree.entries.length, boundTree.version, options.dedupe === true)
    const meta = options.sharedSecret ? authenticateFileMeta(unsignedMeta, options.sharedSecret) : unsignedMeta
    logFlow('TREE-META-BUILT', `transferId=${transferId}|manifestSize=${manifestBytes.byteLength}|entryCount=${tree.entries.length}|payloadKind=tree`)

    let lastProgressAt = 0
    const reportProgress = (current: number): void => {
      const now = Date.now()
      if (current !== 0 && current < tree.totalSize && now - lastProgressAt < 100) return
      lastProgressAt = now
      callbacks.onProgress(current, tree.totalSize)
    }

    const client = socket.constructTCPSocketInstance()
    const inbox = new ControlLineInbox()
    let senderMessageCount = 0
    client.on('message', (info: socket.SocketMessageInfo) => {
      senderMessageCount += 1
      logFlow('SENDER-MSG', `transferId=${transferId}|seq=${senderMessageCount}|bytes=${info.message.byteLength}`)
      inbox.append(info.message)
    })
    client.on('error', (err) => {
      logError('TREE-CLIENT-ERROR', `transferId=${transferId}|error=${errorText(err)}|elapsed=${Date.now() - treeSendStartedAt}`)
      inbox.fail(new Error(errorText(err)))
    })
    client.on('close', () => {
      logWarn('TREE-CLIENT-CLOSE', `transferId=${transferId}|graceMs=${CLOSE_GRACE_MS}|elapsed=${Date.now() - treeSendStartedAt}`)
      setTimeout(() => inbox.fail(new Error('connection_closed')), CLOSE_GRACE_MS)
    })
    const control = new TransferSessionControl()
    this.outgoingSessions.set(meta.transferId, control)
    control.setCancelHandler(() => {
      client.close().catch(() => {})
    })

    try {
      await control.checkpoint()
      await client.connect({ address: { address: host, port }, timeout: 10000 })
      try { await client.setExtraOptions(FILE_TRANSFER_SOCKET_OPTIONS) } catch (_) {}
      logFlow('TREE-CONNECTED', `transferId=${transferId}|elapsed=${Date.now() - treeSendStartedAt}`)

      callbacks.onStatus(`已连接 ${host}:${port}`)
      await control.checkpoint()
      await client.send({ data: encodeJsonLine(meta) })
      logFlow('TREE-META-SENT', `transferId=${transferId}|elapsed=${Date.now() - treeSendStartedAt}`)

      callbacks.onStatus('等待接收方确认接收（需在 Mac 上点击接收）')
      const decisionLine = await withTimeout(inbox.nextLine(), RECEIVE_DECISION_TIMEOUT_MS,
        'receive_decision_timeout')
      const decision = parseJsonLine<ReceiveDecision>(decisionLine)
      logFlow('TREE-DECISION', `transferId=${transferId}|accepted=${decision.accepted}|reason=${decision.reason ?? ''}|elapsed=${Date.now() - treeSendStartedAt}`)
      if (decision.type !== 'receive_decision') throw new Error('invalid_receive_decision')
      if (!decision.accepted) {
        const reason = humanizeReceiveRejection(decision.reason ?? '')
        callbacks.onStatus(`接收方拒绝：${reason}`)
        throw new Error(`接收方拒绝：${reason}`)
      }

      // 清单始终完整重发：它很小，且接收端靠它的哈希判断能否复用已落盘条目。
      await client.send({ data: manifestBytes })
      logFlow('TREE-MANIFEST-SENT', `transferId=${transferId}|bytes=${manifestBytes.byteLength}|elapsed=${Date.now() - treeSendStartedAt}`)

      const ackLine = await withTimeout(inbox.nextLine(), CONTROL_RESPONSE_TIMEOUT_MS,
        'tree_manifest_ack_timeout')
      const ack = parseTreeManifestAck(ackLine)
      logFlow('TREE-MANIFEST-ACK', `transferId=${transferId}|accepted=${ack.accepted}|reason=${ack.reason ?? ''}|elapsed=${Date.now() - treeSendStartedAt}`)
      if (ack.type !== 'tree_manifest_ack' || ack.transferId !== meta.transferId) {
        throw new Error('目录树清单确认无效')
      }
      if (!ack.accepted) {
        throw new Error(`接收方拒绝目录树：${humanizeReceiveRejection(ack.reason ?? '')}`)
      }
      const resumeIndex = ack.resumeIndex
      logFlow('TREE-RESUME-INDEX', `transferId=${transferId}|resumeIndex=${resumeIndex}|entries=${tree.entries.length}`)
      if (resumeIndex < 0 || resumeIndex > tree.entries.length) {
        throw new Error(`接收方返回了无效断点：${resumeIndex}`)
      }

      // 内容级去重：接收端先给出「同一文件夹里我已存在且大小相同」的候选摘要，
      // 发送端只对这些候选算 SHA-256；内容一致才跳过发送。因此不会退回全量预哈希。
      const skipIndices: Set<number> = new Set<number>()
      if (options.dedupe === true && boundTree.version === 2) {
        callbacks.onStatus('正在比对 Mac 上已有的文件')
        const candidates: Map<number, string> = new Map<number, string>()
        while (true) {
          const candidateLine = await withTimeout(inbox.nextLine(), VERIFY_RESULT_TIMEOUT_MS,
            'tree_dup_candidates_timeout')
          const frame = parseTreeDupCandidates(candidateLine)
          if (frame.transferId !== meta.transferId) throw new Error('目录树去重候选任务不匹配')
          frame.entries.forEach((entry: TreeDupEntry) => { candidates.set(entry.index, entry.sha256) })
          if (frame.last) break
        }
        const candidateIndices: Array<number> = []
        candidates.forEach((_digest: string, index: number) => { candidateIndices.push(index) })
        logFlow('TREE-DUP-CANDIDATES', `transferId=${transferId}|candidates=${candidateIndices.length}|resumeIndex=${resumeIndex}`)
        callbacks.onStatus(candidateIndices.length > 0 ?
          `正在比对 Mac 上已有的 ${candidateIndices.length} 个文件` : '开始传输')
        const matched: Array<number> = []
        const lanes: Array<Array<number>> = []
        for (let lane = 0; lane < 4; lane += 1) lanes.push([])
        candidateIndices.forEach((index: number, order: number) => { lanes[order % 4].push(index) })
        await Promise.all(lanes.map((lane: Array<number>): Promise<void> =>
          (async (): Promise<void> => {
            for (let order = 0; order < lane.length; order += 1) {
              await control.checkpoint()
              const index = lane[order]
              const item = tree.entries[index]
              if (item === undefined || isDirectoryEntry(item.entry)) continue
              const digest = options.hashFile ? await options.hashFile(item.path) :
                await sha256FileAsync(item.path)
              if (digest === candidates.get(index)) matched.push(index)
            }
          })()))
        matched.sort((left: number, right: number): number => left - right)
        const decisionChunk = 1000
        if (matched.length === 0) {
          await client.send({ data: encodeJsonLine(encodeTreeDupDecision(meta.transferId, 0, [], true)) })
        } else {
          for (let part = 0; part * decisionChunk < matched.length; part += 1) {
            const lower = part * decisionChunk
            const upper = Math.min(matched.length, lower + decisionChunk)
            await client.send({
              data: encodeJsonLine(encodeTreeDupDecision(meta.transferId, part,
                matched.slice(lower, upper), upper >= matched.length)),
            })
          }
        }
        const readyLine = await withTimeout(inbox.nextLine(), VERIFY_RESULT_TIMEOUT_MS, 'tree_dup_ready_timeout')
        const ready = parseTreeDupReady(readyLine)
        if (ready.transferId !== meta.transferId) throw new Error('目录树去重确认任务不匹配')
        ready.accepted.forEach((index: number) => { skipIndices.add(index) })
        logFlow('TREE-DUP-READY', `transferId=${transferId}|matched=${matched.length}|accepted=${ready.accepted.length}|resend=${ready.resend.length}`)
        callbacks.onStatus(ready.accepted.length > 0 ?
          `跳过 ${ready.accepted.length} 个已存在文件，开始发送其余内容` : '开始传输')
      }

      // 进度按「全部文件字节」统计，与 file_meta.fileSize 保持一致。
      let sent = 0
      for (let index = 0; index < resumeIndex; index += 1) {
        if (!isDirectoryEntry(tree.entries[index].entry)) sent += tree.entries[index].entry.size
      }
      reportProgress(sent)



      if (boundTree.version === 2) {
        // tree-v2：边读边算 SHA-256，文件字节之后追加哈希尾帧。
        // 哈希计算与网络发送重叠，发送前不再需要先把整个目录读一遍。
        // 数据帧从 1 MiB 提升到 4 MiB：更少的 await/syscall，避免高延迟 Wi-Fi 上的停等开销。
        for (let index = resumeIndex; index < tree.entries.length; index += 1) {
          const item = tree.entries[index]
          await control.checkpoint()
          if (isDirectoryEntry(item.entry)) continue
          if (skipIndices.has(index)) {
            // 接收端已从本地内容索引物化相同内容，等同于已发送。
            sent += item.entry.size
            reportProgress(sent)
            continue
          }
          const base = sent
          const md = cryptoFramework.createMd('SHA256')
          const file = fs.openSync(item.path, fs.OpenMode.READ_ONLY)
          const buffer = new ArrayBuffer(TREE_SEND_CHUNK_SIZE)
          try {
            let entrySent = 0
            while (true) {
              await control.checkpoint()
              const count = fs.readSync(file.fd, buffer)
              if (count <= 0) break
              const payload = sliceArrayBuffer(buffer, count)
              // 同一块数据只拷贝一次：先喂哈希，再发往网络。
              md.updateSync({ data: new Uint8Array(payload) })
              await control.checkpoint()
              await client.send({ data: payload })
              entrySent += count
              reportProgress(base + entrySent)
            }
          } finally {
            try { fs.closeSync(file) } catch (_) {}
          }
          const digest = toHex(md.digestSync().data)
          const trailer = options.sharedSecret ?
            authenticateTreeEntry(options.sharedSecret, transferId, index, item.entry.path, item.entry.size, digest) :
            encodeTreeEntryResult(transferId, index, digest)
          await client.send({ data: encodeJsonLine(trailer) })
          sent += item.entry.size
          reportProgress(sent)
        }
      } else {
        for (let index = resumeIndex; index < tree.entries.length; index += 1) {
          const item = tree.entries[index]
          await control.checkpoint()
          if (isDirectoryEntry(item.entry) || item.entry.size <= 0) continue
          const base = sent
          const file = fs.openSync(item.path, fs.OpenMode.READ_ONLY)
          const buffer = new ArrayBuffer(DEFAULT_CHUNK_SIZE)
          try {
            let entrySent = 0
            while (true) {
              await control.checkpoint()
              const count = fs.readSync(file.fd, buffer)
              if (count <= 0) break
              await control.checkpoint()
              await client.send({ data: sliceArrayBuffer(buffer, count) })
              entrySent += count
              reportProgress(base + entrySent)
            }
          } finally {
            try { fs.closeSync(file) } catch (_) {}
          }
          sent += item.entry.size
          reportProgress(sent)
        }
      }
      logFlow('TREE-BYTES-DONE', `transferId=${transferId}|sent=${sent}|total=${tree.totalSize}|elapsed=${Date.now() - treeSendStartedAt}`)

      callbacks.onVerifying?.()
      callbacks.onStatus('正在等待 Mac 校验结果')
      logFlow('TREE-VERIFYING', `transferId=${transferId}|elapsed=${Date.now() - treeSendStartedAt}`)
      const resultLine = await withTimeout(inbox.nextLine(), VERIFY_RESULT_TIMEOUT_MS, 'transfer_verify_timeout')
      const result = parseJsonLine<TransferResult>(resultLine)
      logFlow('TREE-RESULT-LINE', `transferId=${transferId}|resultType=${result.type}|resultTransferId=${result.transferId}|matches=${result.transferId === meta.transferId}|elapsed=${Date.now() - treeSendStartedAt}`)
      if (result.transferId !== meta.transferId) {
        throw new Error(`接收方回执任务不匹配：${result.transferId}`)
      }
      if (result.type !== 'transfer_success') {
        throw new Error(`接收方报告失败：${humanizeReceiveRejection(result.reason ?? '')}`)
      }
      // 成功回执已经到达，先让界面收敛为完成；ACK 与关连接只影响连接清理，
      // 不能再影响任务状态，否则 Mac 已完成而手机仍显示传输中/等待重连。
      callbacks.onVerified?.()
      logFlow('TREE-VERIFIED', `transferId=${transferId}|elapsed=${Date.now() - treeSendStartedAt}`)
      callbacks.onStatus('Mac 校验通过，正在结束连接')
      await sendTransferAcknowledgement((line: string) => client.send({ data: line }), meta.transferId)
      logFlow('TREE-ACK-SENT', `transferId=${transferId}|elapsed=${Date.now() - treeSendStartedAt}`)
      callbacks.onStatus('发送完成，Mac 校验通过')
    } catch (err) {
      logError('TREE-SEND-CATCH', `transferId=${transferId}|error=${errorText(err)}|elapsed=${Date.now() - treeSendStartedAt}`)
      callbacks.onStatus(`发送错误：${errorText(err)}`)
      throw new Error(errorText(err))
    } finally {
      this.outgoingSessions.delete(meta.transferId)
      // 关连接不能被系统挂住，否则回执已成功但 UI 会永久停在传输中。
      await withTimeout<void>(client.close(), 1000, 'client_close_timeout').catch(() => {})
      logFlow('TREE-SEND-FINALLY', `transferId=${transferId}|elapsed=${Date.now() - treeSendStartedAt}`)
      callbacks.onTransferActivity?.(false)
    }
  }

  async sendFileToMac(options: SendFileOptions): Promise<void> {
    const uri = options.uri
    const host = options.host
    const port = options.port
    const callbacks = options.callbacks
    const senderDeviceId = options.senderDeviceId
    const senderName = options.senderName
    const displayName = options.displayName
    const transferId = options.transferId
    const sourceKind = options.sourceKind
    const originalSourceName = options.originalSourceName
    const sourceSize = options.sourceSize
    const sourceFileCount = options.sourceFileCount
    const senderFingerprint = options.senderFingerprint
    const fileSendStartedAt = Date.now()
    logFlow('FILE-SEND-BEGIN', `transferId=${transferId ?? ''}|host=${host}:${port}|name=${basenameForLog(displayName ?? fileNameFromUri(uri))}`)
    const payloadName = displayName ?? fileNameFromUri(uri)
    callbacks.onStatus(`计算校验值：${payloadName}`)
    const size = fileSize(uri)
    // 与 Mac/接收端一致：普通文件超过 50 GiB 时提前给出准确提示，不再先做整文件哈希。
    const sendLimitViolation = singleFileSendSizeViolationMessage(size)
    if (sendLimitViolation.length > 0) {
      callbacks.onStatus(`发送失败：${sendLimitViolation}`)
      const reason = !Number.isSafeInteger(size) || size < 0 ? 'file_size_invalid' :
        `file_too_large:limit=${MAX_RECEIVE_SINGLE_FILE_BYTES},size=${size}`
      throw new Error(reason)
    }
    const sha256 = await sha256FileAsync(uri)
    const unsignedMeta = createFileMeta(payloadName, size, sha256, senderDeviceId, senderName, 'HarmonyOS', transferId,
      sourceKind, originalSourceName, sourceSize, sourceFileCount, senderFingerprint)
    const meta = options.sharedSecret ? authenticateFileMeta(unsignedMeta, options.sharedSecret) : unsignedMeta
    logFlow('FILE-META-BUILT', `transferId=${transferId ?? ''}|size=${size}|sha256=${sha256}|elapsed=${Date.now() - fileSendStartedAt}`)
    let lastProgressAt = 0
    const reportProgress = (current: number): void => {
      const now = Date.now()
      if (current !== 0 && current < size && now - lastProgressAt < 100) return
      lastProgressAt = now
      callbacks.onProgress(current, size)
    }

    const client = socket.constructTCPSocketInstance()
    const inbox = new ControlLineInbox()
    let senderMessageCount = 0
    client.on('message', (info: socket.SocketMessageInfo) => {
      // 校验阶段若收不到回执，需要区分「事件根本没触发」和「事件触发了但行没进收件箱」。
      senderMessageCount += 1
      logFlow('SENDER-MSG', `transferId=${transferId ?? ''}|seq=${senderMessageCount}|bytes=${info.message.byteLength}`)
      inbox.append(info.message)
    })
    client.on('error', (err) => {
      logError('FILE-CLIENT-ERROR', `transferId=${transferId ?? ''}|error=${errorText(err)}|elapsed=${Date.now() - fileSendStartedAt}`)
      inbox.fail(new Error(errorText(err)))
    })
    client.on('close', () => {
      logWarn('FILE-CLIENT-CLOSE', `transferId=${transferId ?? ''}|graceMs=${CLOSE_GRACE_MS}|elapsed=${Date.now() - fileSendStartedAt}`)
      setTimeout(() => inbox.fail(new Error('connection_closed')), CLOSE_GRACE_MS)
    })
    const control = new TransferSessionControl()
    this.outgoingSessions.set(meta.transferId, control)
    control.setCancelHandler(() => {
      client.close().catch(() => {})
    })

    callbacks.onTransferActivity?.(true)
    try {
      await control.checkpoint()
      await client.connect({
        address: {
          address: host,
          port,
        },
        timeout: 10000,
      })
      // 连接建立后再设置 TCP 属性，和系统 TCPSocket 的推荐调用顺序保持一致。
      // 调优失败不应把一次本可工作的传输变成永久重连，继续使用系统默认值即可。
      try { await client.setExtraOptions(FILE_TRANSFER_SOCKET_OPTIONS) } catch (_) {}
      logFlow('FILE-CONNECTED', `transferId=${transferId ?? ''}|elapsed=${Date.now() - fileSendStartedAt}`)

      callbacks.onStatus(`已连接 ${host}:${port}`)
      await control.checkpoint()
      await client.send({ data: encodeJsonLine(meta) })
      logFlow('FILE-META-SENT', `transferId=${transferId ?? ''}|elapsed=${Date.now() - fileSendStartedAt}`)

      callbacks.onStatus('等待接收方确认接收（需在 Mac 上点击接收）')
      const decisionLine = await withTimeout(inbox.nextLine(), RECEIVE_DECISION_TIMEOUT_MS,
        'receive_decision_timeout')
      const decision = parseJsonLine<ReceiveDecision>(decisionLine)
      logFlow('FILE-DECISION', `transferId=${transferId ?? ''}|accepted=${decision.accepted}|reason=${decision.reason ?? ''}|resumeOffset=${decision.resumeOffset ?? 0}|elapsed=${Date.now() - fileSendStartedAt}`)
      if (decision.type !== 'receive_decision') throw new Error('invalid_receive_decision')

      if (!decision.accepted) {
        const reason = humanizeReceiveRejection(decision.reason ?? '')
        callbacks.onStatus(`接收方拒绝：${reason}`)
        throw new Error(`接收方拒绝：${reason}`)
      }

      const resumeOffset = decision.resumeOffset ?? 0
      if (resumeOffset < 0 || resumeOffset > size) {
        throw new Error(`接收方返回了无效断点：${resumeOffset}/${size}`)
      }
      reportProgress(resumeOffset)

      const file = fs.openSync(uri, fs.OpenMode.READ_ONLY)
      const buffer = new ArrayBuffer(DEFAULT_CHUNK_SIZE)
      let sent = resumeOffset
      try {
        if (resumeOffset > 0) {
          fs.lseek(file.fd, resumeOffset, fs.WhenceType.SEEK_SET)
        }
        while (true) {
          await control.checkpoint()
          const count = fs.readSync(file.fd, buffer)
          if (count <= 0) {
            break
          }
          await control.checkpoint()
          await client.send({ data: sliceArrayBuffer(buffer, count) })
          sent += count
          reportProgress(sent)
        }
      } finally {
        try {
          fs.closeSync(file)
        } catch (_) {
        }
      }
      logFlow('FILE-BYTES-DONE', `transferId=${transferId ?? ''}|sent=${sent}|total=${size}|elapsed=${Date.now() - fileSendStartedAt}`)

      callbacks.onVerifying?.()
      callbacks.onStatus('正在等待 Mac 校验结果')
      logFlow('FILE-VERIFYING', `transferId=${transferId ?? ''}|elapsed=${Date.now() - fileSendStartedAt}`)
      const resultLine = await withTimeout(inbox.nextLine(), VERIFY_RESULT_TIMEOUT_MS, 'transfer_verify_timeout')
      const result = parseJsonLine<TransferResult>(resultLine)
      logFlow('FILE-RESULT-LINE', `transferId=${transferId ?? ''}|resultType=${result.type}|resultTransferId=${result.transferId}|matches=${result.transferId === meta.transferId}|elapsed=${Date.now() - fileSendStartedAt}`)

      if (result.transferId !== meta.transferId) {
        throw new Error(`接收方回执任务不匹配：${result.transferId}`)
      }
      if (result.type !== 'transfer_success') {
        throw new Error(`接收方报告失败：${humanizeReceiveRejection(result.reason ?? '')}`)
      }
      callbacks.onVerified?.()
      logFlow('FILE-VERIFIED', `transferId=${transferId ?? ''}|elapsed=${Date.now() - fileSendStartedAt}`)
      callbacks.onStatus('Mac 校验通过，正在结束连接')
      await sendTransferAcknowledgement((line: string) => client.send({ data: line }), meta.transferId)
      logFlow('FILE-ACK-SENT', `transferId=${transferId ?? ''}|elapsed=${Date.now() - fileSendStartedAt}`)
      callbacks.onStatus('发送完成，Mac 校验通过')
    } catch (err) {
      logError('FILE-SEND-CATCH', `transferId=${transferId ?? ''}|error=${errorText(err)}|elapsed=${Date.now() - fileSendStartedAt}`)
      callbacks.onStatus(`发送错误：${errorText(err)}`)
      throw new Error(errorText(err))
    } finally {
      this.outgoingSessions.delete(meta.transferId)
      // 同上：成功回执已消费后，关连接超时不能再把任务拖回传输中。
      await withTimeout<void>(client.close(), 1000, 'client_close_timeout').catch(() => {})
      logFlow('FILE-SEND-FINALLY', `transferId=${transferId ?? ''}|elapsed=${Date.now() - fileSendStartedAt}`)
      callbacks.onTransferActivity?.(false)
    }
  }

  /**
   * 连接保活探测：向对端接收服务发一条 link_ping 并等待 link_pong。
   *
   * 只有拿到对端应用层回执才算「对端真的在线」——纯 TCP 端口可连只能证明网络可达，
   * 不能证明对端接收服务还活着（端口可能被别的进程占用，或应用已退出但套接字未回收）。
   */
  async linkPing(host: string, port: number, requesterDeviceId: string, targetDeviceId: string,
    timeout: number = 1500): Promise<boolean> {
    const client = socket.constructTCPSocketInstance()
    const inbox = new ControlLineInbox()
    client.on('message', (info: socket.SocketMessageInfo) => inbox.append(info.message))
    client.on('error', (err) => inbox.fail(new Error(errorText(err))))
    client.on('close', () => {
      setTimeout(() => inbox.fail(new Error('connection_closed')), CLOSE_GRACE_MS)
    })
    const requestId = `${Date.now()}-${Math.floor(Math.random() * 1000000)}`
    try {
      await withTimeout(client.connect({ address: { address: host, port }, timeout }), timeout, 'link_ping_connect_timeout')
      await client.send({
        data: encodeJsonLine(createLinkPing(requesterDeviceId, targetDeviceId, requestId, Date.now())),
      })
      const line = await withTimeout(inbox.nextLine(), timeout, 'link_pong_timeout')
      const pong = parseJsonLine<LinkPong>(line)
      return pong.type === 'link_pong' && pong.requestId === requestId &&
        pong.responderDeviceId === targetDeviceId
    } catch (_) {
      return false
    } finally {
      await withTimeout<void>(client.close(), 300, 'link_ping_close_timeout').catch(() => {})
    }
  }

  /** 建立一条长连接，只有对应的签名 ACK 才证明对端存活。 */
  startLinkWatch(host: string, port: number, requesterDeviceId: string, targetDeviceId: string,
    secret: string, callbacks: LinkWatchCallbacks): LinkWatchHandle {
    const client = socket.constructTCPSocketInstance()
    const inbox = new ControlLineInbox()
    let finished = false
    let confirmed = false
    let timer: number | undefined
    const finish = (cancelled: boolean): void => {
      if (finished) return
      finished = true
      if (timer !== undefined) clearTimeout(timer)
      inbox.fail(new Error(cancelled ? 'link_watch_cancelled' : 'link_watch_closed'))
      client.close().catch(() => {})
      if (!cancelled) callbacks.onClosed(confirmed)
    }
    client.on('message', (info: socket.SocketMessageInfo) => inbox.append(info.message))
    client.on('error', () => finish(false))
    client.on('close', () => finish(false))
    const ping = async (): Promise<void> => {
      if (finished) return
      const request = createLinkWatchFrame(requesterDeviceId, targetDeviceId, secret)
      const exchange = async (): Promise<string> => {
        await client.send({ data: encodeJsonLine(request) })
        return await inbox.nextLine()
      }
      const line = await withTimeout(exchange(), LINK_WATCH_ACK_TIMEOUT_MS, 'link_watch_ack_timeout')
      if (finished) return
      const ack = parseJsonLine<LinkWatchFrame>(line)
      if (!matchesLinkWatchAck(ack, request, secret)) throw new Error('link_watch_ack_invalid')
      confirmed = true
      callbacks.onConfirmed()
      if (!finished) timer = setTimeout(() => ping().catch(() => finish(false)), LINK_WATCH_INTERVAL_MS)
    }
    void (async (): Promise<void> => {
      try {
        await withTimeout(client.connect({ address: { address: host, port }, timeout: LINK_WATCH_ACK_TIMEOUT_MS }),
          LINK_WATCH_ACK_TIMEOUT_MS, 'link_watch_connect_timeout')
        await ping()
      } catch (_) {
        finish(false)
      }
    })()
    return { cancel: (): void => finish(true) }
  }

  async startReceiver(context: common.UIAbilityContext, port: number, callbacks: TransferCallbacks, receiveDirectory?: string): Promise<void> {
    if (this.server) {
      callbacks.onStatus('已经在监听')
      return
    }
    if (!receiveDirectory || receiveDirectory.length === 0) {
      throw new Error('下载目录未就绪，无法启动接收服务')
    }

    const server = socket.constructTCPSocketServerInstance()

    server.on('error', (err) => {
      callbacks.onStatus(`接收服务错误：${errorText(err)}`)
      this.closeReceiver(server).catch(() => {})
    })

    const watchPeers: Set<string> = new Set()

    server.on('connect', async (connection: socket.TCPSocketConnection) => {
      if (this.activeConnections.length >= MAX_ACTIVE_CONNECTIONS) {
        callbacks.onStatus('接收连接过多，已拒绝新的局域网连接')
        await connection.close().catch(() => {})
        return
      }
      this.activeConnections.push(connection)
      const reader = new LineReader()
      let meta: FileMeta | undefined
      let pairingRequest: PairingRequest | undefined
      let pairingResponder: PairingResponderSession | undefined
      let targetPath = ''
      let targetPartPath = ''
      let targetMetaPath = ''
      let targetFile: fs.File | undefined
      let targetPartSidecarPath = ''
      let receiveRecorder: ReceiveBlockHashRecorder | undefined
      let received = 0
      let lastProgressAt = 0
      let activityStarted = false
      let connectionFinished = false
      let idleTimer: number | undefined
      let treeQueue: TreeByteQueue | undefined
      let watchPeer = ''
      let firstControlFrameRead = false
      let watchProtocol = false

      /** 所有退出路径共用一个幂等清理入口，避免重复关闭文件、套接字和后台活动。 */
      const finishConnection = async (): Promise<void> => {
        if (connectionFinished) return
        connectionFinished = true
        if (watchPeer.length > 0) {
          watchPeers.delete(watchPeer)
          callbacks.onLinkWatchPresence?.(watchPeer, false)
        }
        if (idleTimer !== undefined) {
          clearTimeout(idleTimer)
          idleTimer = undefined
        }
        if (receiveRecorder) {
          // 中断时保留已完成的整块哈希记录，半块尾部由最终整文件 SHA-256 兜底。
          try { receiveRecorder.finish() } catch (_) {}
          receiveRecorder = undefined
        }
        if (targetFile) {
          try { fs.closeSync(targetFile) } catch (_) {}
          targetFile = undefined
        }
        if (meta) this.incomingConnections.delete(meta.transferId)
        if (activityStarted) {
          callbacks.onTransferActivity?.(false)
          activityStarted = false
        }
        await this.closeConnection(connection)
      }

      /** 静默对端也必须释放资源；中断保留私有分片，供相同任务 ID 续传。 */
      const interruptConnection = async (reason: string): Promise<void> => {
        if (connectionFinished) return
        if (meta && !this.pausedIncomingTransferIDs.has(meta.transferId) &&
          !this.cancelledIncomingTransferIDs.has(meta.transferId)) {
          callbacks.onInterrupted?.(meta, reason)
          callbacks.onStatus(`接收中断，已保留断点：${meta.fileName}`)
        }
        await finishConnection()
      }

      const resetIdleTimer = (timeoutMs: number = RECEIVE_IDLE_TIMEOUT_MS): void => {
        if (idleTimer !== undefined) clearTimeout(idleTimer)
        idleTimer = setTimeout(() => {
          interruptConnection('receive_idle_timeout').catch(() => {})
        }, timeoutMs)
      }
      const reportReceiveProgress = (): void => {
        if (!meta) return
        const now = Date.now()
        if (received !== 0 && received < meta.fileSize && now - lastProgressAt < 100) return
        lastProgressAt = now
        callbacks.onProgress(received, meta.fileSize, meta)
      }
      resetIdleTimer(FIRST_CONTROL_FRAME_TIMEOUT_MS)

      /** 完成统一的校验、发布和回执流程，零字节文件也会走到这里。 */
      const finalizeIncoming = async (): Promise<void> => {
        if (!meta || !targetFile || received < meta.fileSize) return
        const finalMeta = meta
        fs.closeSync(targetFile)
        targetFile = undefined
        if (receiveRecorder) {
          try { receiveRecorder.finish() } catch (_) {}
          receiveRecorder = undefined
        }
        const sha256 = await sha256FileAsync(targetPartPath)
        if (sha256 === finalMeta.sha256) {
          const publishedPath = await this.publishReceivedPayload(
            context,
            finalMeta,
            targetPartPath,
            receiveDirectory,
            `${context.filesDir}/HMTrans/Staging`
          )
          try {
            fs.unlinkSync(targetMetaPath)
            if (targetPartSidecarPath.length > 0) fs.unlinkSync(targetPartSidecarPath)
          } catch (_) {
          }
          if (finalMeta.sourceKind === 'folder' || fs.statSync(publishedPath).size === finalMeta.fileSize) {
            await connection.send({ data: encodeJsonLine(createTransferResult(finalMeta.transferId, sha256)) })
            callbacks.onStatus(`已保存：${publishedPath}`)
            callbacks.onReceived?.(finalMeta, publishedPath)
          } else {
            const savedSize = fs.statSync(publishedPath).size
            const reason = `saved_size_mismatch:${savedSize}/${finalMeta.fileSize}`
            await connection.send({ data: encodeJsonLine(createTransferResult(finalMeta.transferId, sha256, reason)) })
            callbacks.onStatus(`接收失败：文件保存校验失败 ${reason}`)
            callbacks.onFailed?.(finalMeta, reason)
          }
        } else {
          try {
            fs.unlinkSync(targetPartPath)
          } catch (_) {
          }
          try {
            fs.unlinkSync(targetMetaPath)
          } catch (_) {
          }
          try {
            fs.unlinkSync(targetPartSidecarPath.length > 0 ? targetPartSidecarPath : receiveSidecarPath(targetPartPath))
          } catch (_) {
          }
          await connection.send({
            data: encodeJsonLine(createTransferResult(finalMeta.transferId, sha256, 'hash_mismatch')),
          })
          callbacks.onStatus('接收失败：SHA-256 不一致')
          callbacks.onFailed?.(finalMeta, 'hash_mismatch')
        }
        await finishConnection()
      }

      let messageTail: Promise<void> = Promise.resolve()
      connection.on('message', (info: socket.SocketMessageInfo) => {
        // 树模式下分片直接入队，由独立协程按声明长度精确读取。
        if (treeQueue) {
          resetIdleTimer()
          treeQueue.push(info.message)
          return
        }
        messageTail = messageTail.then(async () => {
          if (connectionFinished) return
          if (firstControlFrameRead && watchPeer.length === 0) resetIdleTimer()
          try {
          if (!meta) {
            const lines = reader.append(info.message)
            if (lines.length === 0) {
              return
            }

            const envelope = parseJsonLine<MessageEnvelope>(lines[0])
            if (watchPeer.length > 0 || envelope.type === 'link_watch') {
              watchProtocol = true
              // 一条连接只允许固定已配对身份的递增心跳。错误帧不得续期。
              for (const line of lines) {
                if (line.length > 2048) throw new Error('link_watch_frame_too_large')
                const request = parseJsonLine<LinkWatchFrame>(line)
                if (!request || request.type !== 'link_watch' ||
                  typeof request.requesterDeviceId !== 'string' || request.requesterDeviceId.length > 128 ||
                  request.targetDeviceId !== this.localDeviceId ||
                  (watchPeer.length > 0 && request.requesterDeviceId !== watchPeer) ||
                  pairingRequest !== undefined) throw new Error('link_watch_identity_invalid')
                const secret = callbacks.linkWatchSecret?.(request.requesterDeviceId)
                const now = Date.now()
                if (!secret || !verifyLinkWatchFrame(request, secret, now)) throw new Error('link_watch_authentication_failed')
                this.lastWatchIssuedAt.forEach((issuedAt: number, peerId: string) => {
                  if (now - issuedAt > LINK_WATCH_FRESHNESS_MS) this.lastWatchIssuedAt.delete(peerId)
                })
                if (request.issuedAt <= (this.lastWatchIssuedAt.get(request.requesterDeviceId) ?? 0)) {
                  throw new Error('link_watch_replay')
                }
                const firstWatchFrame = watchPeer.length === 0
                if (firstWatchFrame) {
                  if (watchPeers.size >= MAX_INCOMING_WATCHES || watchPeers.has(request.requesterDeviceId)) {
                    throw new Error('link_watch_capacity')
                  }
                  watchPeer = request.requesterDeviceId
                  watchPeers.add(watchPeer)
                }
                this.lastWatchIssuedAt.set(watchPeer, request.issuedAt)
                resetIdleTimer(LINK_WATCH_SERVER_LEASE_MS)
                const ack = signLinkWatchFrame('link_watch_ack', request.requesterDeviceId,
                  request.targetDeviceId, request.requestId, request.issuedAt, secret)
                await withTimeout(connection.send({ data: encodeJsonLine(ack) }),
                  LINK_WATCH_ACK_TIMEOUT_MS, 'link_watch_ack_send_timeout')
                if (firstWatchFrame && !connectionFinished) callbacks.onLinkWatchPresence?.(watchPeer, true)
              }
              return
            }
            if (!firstControlFrameRead) {
              firstControlFrameRead = true
              resetIdleTimer()
            }
            if (envelope.type === 'link_ping') {
              // 保活探测不携带任何业务数据，必须立即回执并释放连接，
              // 不能进入文件接收状态机，也不能占用接收连接配额。
              const ping = parseJsonLine<LinkPing>(lines[0])
              const compatible = ping.app === APP_NAME && ping.version === PROTOCOL_VERSION &&
                ping.targetDeviceId === this.localDeviceId && ping.requestId.length > 0
              if (compatible) {
                await connection.send({
                  data: encodeJsonLine(createLinkPong(
                    this.localDeviceId, ping.requesterDeviceId, ping.requestId, Date.now())),
                })
                logFlow('LINK-PONG-SENT', `peer=${ping.requesterDeviceId}|requestId=${ping.requestId}`)
                if (callbacks.onLinkPing) {
                  callbacks.onLinkPing(ping.requesterDeviceId)
                }
              }
              await finishConnection()
              return
            }
            if (envelope.type === 'pairing_confirmation' && pairingRequest && pairingResponder) {
              const confirmation = parseJsonLine<PairingConfirmation>(lines[0])
              const accepted = pairingResponder.accepts(confirmation)
              if (accepted) {
                await callbacks.onPairingEstablished(pairingRequest, pairingResponder.sharedSecret)
              }
              await connection.send({
                data: encodeJsonLine(createPairingResponse(
                  accepted,
                  accepted ? undefined : 'invalid_pairing_code',
                  HMTRANS_SECURITY_VERSION,
                )),
              })
              await finishConnection()
              return
            }
            if (envelope.type === 'pairing_request') {
              const request = parseJsonLine<PairingRequest>(lines[0])
              const compatible = request.app === APP_NAME && request.version === PROTOCOL_VERSION &&
                request.requesterDeviceId.length > 0 && request.requesterFingerprint.length > 0 &&
                request.targetDeviceId.length > 0 && request.targetFingerprint.length > 0 &&
                request.requestId.length > 0 && request.requesterPublicKey.length > 0 &&
                request.securityVersion === HMTRANS_SECURITY_VERSION
              if (compatible && this.isPairingRateLimited(request.requesterDeviceId)) {
                const challenge: PairingChallenge = {
                  type: 'pairing_challenge',
                  accepted: false,
                  requestId: request.requestId,
                  responderPublicKey: '',
                  proof: '',
                  securityVersion: HMTRANS_SECURITY_VERSION,
                  reason: 'rate_limited',
                }
                await connection.send({ data: encodeJsonLine(challenge) })
                await finishConnection()
                return
              }
              const code = compatible ? await callbacks.onPairingCode(request) : undefined
              if (!compatible || code === undefined) {
                const challenge: PairingChallenge = {
                  type: 'pairing_challenge',
                  accepted: false,
                  requestId: request.requestId,
                  responderPublicKey: '',
                  proof: '',
                  securityVersion: HMTRANS_SECURITY_VERSION,
                  reason: compatible ? 'pairing_code_expired' : 'protocol_incompatible',
                }
                await connection.send({ data: encodeJsonLine(challenge) })
                await finishConnection()
                return
              }
              try {
                pairingRequest = request
                pairingResponder = new PairingResponderSession(request, code)
                await connection.send({ data: encodeJsonLine(pairingResponder.challenge) })
              } catch (_) {
                const challenge: PairingChallenge = {
                  type: 'pairing_challenge', accepted: false, requestId: request.requestId,
                  responderPublicKey: '', proof: '', securityVersion: HMTRANS_SECURITY_VERSION,
                  reason: 'invalid_pairing_handshake',
                }
                await connection.send({ data: encodeJsonLine(challenge) })
                await finishConnection()
              }
              return
            }

            if (envelope.type === 'unpair_request') {
              const request = parseJsonLine<UnpairRequest>(lines[0])
              const compatible = request.app === APP_NAME && request.version === PROTOCOL_VERSION &&
                request.requesterDeviceId.length > 0 && request.requesterFingerprint.length > 0 &&
                request.targetDeviceId.length > 0 && request.requestId.length > 0 &&
                Number.isSafeInteger(request.issuedAt) && request.signature.length === 64
              const accepted = compatible && (callbacks.onUnpair ? await callbacks.onUnpair(request) : false)
              const reason = accepted ? undefined : compatible ? 'identity_mismatch' : 'protocol_incompatible'
              await connection.send({ data: encodeJsonLine(createUnpairResponse(accepted, reason)) })
              await finishConnection()
              return
            }

            meta = parseJsonLine<FileMeta>(lines[0])
            if (meta.type !== 'file_meta' || meta.app !== APP_NAME || meta.version !== PROTOCOL_VERSION ||
              meta.transferId.length === 0 || meta.transferId.length > 256 || meta.fileName.length === 0 || meta.fileName.length > 1024 ||
              !Number.isSafeInteger(meta.fileSize) || meta.fileSize < 0 ||
              !Number.isSafeInteger(meta.chunkSize) || meta.chunkSize <= 0 || meta.chunkSize > 4 * 1024 * 1024 ||
              !Number.isSafeInteger(meta.totalChunks) || meta.totalChunks < 0 || meta.totalChunks > 1000000 || meta.sha256.length !== 64 || !/^[0-9a-fA-F]{64}$/.test(meta.sha256)) {
              await connection.send({ data: encodeJsonLine(createReceiveDecision(false, 'invalid_meta')) })
              await finishConnection()
              return
            }
            // 额外防御：校验 payloadKind / sourceKind 枚举与声明大小一致性
            if (meta.payloadKind !== undefined && ['file', 'zip', 'tree'].indexOf(meta.payloadKind) < 0) {
              await connection.send({ data: encodeJsonLine(createReceiveDecision(false, 'invalid_meta')) })
              await finishConnection()
              return
            }
            if (meta.sourceKind !== undefined && ['file', 'folder'].indexOf(meta.sourceKind) < 0) {
              await connection.send({ data: encodeJsonLine(createReceiveDecision(false, 'invalid_meta')) })
              await finishConnection()
              return
            }
            if (meta.manifestSize !== undefined && (!Number.isSafeInteger(meta.manifestSize) || meta.manifestSize < 0 || meta.manifestSize > 32 * 1024 * 1024)) {
              await connection.send({ data: encodeJsonLine(createReceiveDecision(false, 'invalid_meta')) })
              await finishConnection()
              return
            }
            if (meta.entryCount !== undefined && (!Number.isSafeInteger(meta.entryCount) || meta.entryCount < 0 || meta.entryCount > 100000)) {
              await connection.send({ data: encodeJsonLine(createReceiveDecision(false, 'invalid_meta')) })
              await finishConnection()
              return
            }
            if (meta.transferId.length > 0 && /[\x00-\x1F\x7F]/.test(meta.transferId)) {
              await connection.send({ data: encodeJsonLine(createReceiveDecision(false, 'invalid_meta')) })
              await finishConnection()
              return
            }
            if (meta.fileName.length > 0 && /[\x00-\x1F\x7F]/.test(meta.fileName)) {
              await connection.send({ data: encodeJsonLine(createReceiveDecision(false, 'invalid_meta')) })
              await finishConnection()
              return
            }
            if (this.pausedIncomingTransferIDs.has(meta.transferId) ||
              this.cancelledIncomingTransferIDs.has(meta.transferId)) {
              const reason = this.pausedIncomingTransferIDs.has(meta.transferId) ? 'receiver_paused' : 'receiver_cancelled'
              await connection.send({ data: encodeJsonLine(createReceiveDecision(false, reason)) })
              await finishConnection()
              return
            }
            // 50 GiB / 512 GiB 产品上限必须在用户确认前判定，并把实际大小与上限回给发送端。
            const sizeViolation = receiveSizeViolation(meta)
            if (sizeViolation.length > 0) {
              const violationMessage = meta.payloadKind === 'tree'
                ? treeTotalSizeViolationMessage(meta.fileSize) : receiveSizeViolationMessage(meta)
              await connection.send({ data: encodeJsonLine(createReceiveDecision(false, sizeViolation)) })
              callbacks.onStatus(`接收失败：${violationMessage}`)
              callbacks.onFailed?.(meta, sizeViolation)
              await finishConnection()
              return
            }
            const accepted = await callbacks.onIncoming(meta)
            if (!accepted) {
              await connection.send({ data: encodeJsonLine(createReceiveDecision(false, 'user_rejected')) })
              await finishConnection()
              return
            }

            const receiveDir = receiveDirectory
            const stagingDir = `${context.filesDir}/HMTrans/Staging`
            try {
              fs.mkdirSync(receiveDir)
            } catch (_) {
            }
            try {
              fs.mkdirSync(stagingDir)
            } catch (_) {
            }

            // 目录树载荷走独立状态机：不落单文件分片，而是按清单重建目录结构。
            if (meta.payloadKind === 'tree') {
              // 闭包内必须用固定常量，避免 meta 被推断为可能为 undefined。
              const treeMeta: FileMeta = meta
              if (this.activeTreeTransferIDs.has(treeMeta.transferId)) {
                // 发送端重试时序异常时可能出现同一任务的第二条连接；拒绝第二条，
                // 否则两个协程会同时写同一个暂存目录，校验必然失败。
                await connection.send({ data: encodeJsonLine(createReceiveDecision(false, 'duplicate_transfer')) })
                await finishConnection()
                return
              }
              this.activeTreeTransferIDs.add(treeMeta.transferId)
              const queue = new TreeByteQueue()
              treeQueue = queue
              await connection.send({ data: encodeJsonLine(createReceiveDecision(true, undefined, 0)) })
              this.incomingConnections.set(treeMeta.transferId, connection)
              callbacks.onTransferActivity?.(true)
              activityStarted = true
              // 独立协程消费队列，避免在 messageTail 链内 await 后续分片造成死锁。
              this.receiveDirectoryTree(connection, treeMeta, stagingDir, receiveDir, callbacks, queue)
                .then((publishedPath: string) => {
                  callbacks.onStatus(`已保存：${publishedPath}`)
                  callbacks.onReceived?.(treeMeta, publishedPath)
                })
                .catch(async (err: Error) => {
                  const detail = errorText(err)
                  logError('IN-TREE-RECEIVE-FAIL', `transferId=${treeMeta.transferId}|error=${detail}`)
                  // 断开前先把失败回执发给发送端，否则对端只能看到「连接已关闭」。
                  try {
                    await connection.send({
                      data: encodeJsonLine(createTransferResult(treeMeta.transferId, null, `receive_exception:${detail}`)),
                    })
                  } catch (_) {
                  }
                  callbacks.onStatus(`接收失败：${detail}`)
                  callbacks.onFailed?.(treeMeta, `receive_exception:${detail}`)
                })
                .finally(() => {
                  treeQueue = undefined
                  this.activeTreeTransferIDs.delete(treeMeta.transferId)
                  finishConnection().catch(() => {})
                })
              return
            }

            const safeName = safeReceiveFileName(meta.fileName)
            targetPath = `${receiveDir}/${safeName}`
            targetPartPath = `${stagingDir}/${safeReceiveFileName(meta.transferId)}.part`
            targetMetaPath = `${stagingDir}/${safeReceiveFileName(meta.transferId)}.meta.json`
            targetPartSidecarPath = receiveSidecarPath(targetPartPath)
            let resumeOffset = 0
            if (meta.resumeSupported === true) {
              // 续传点不能只看 .part 大小：必须用本地 sidecar 的块哈希逐块复验已落盘前缀，
              // 只恢复到连续验证通过的块边界；sidecar 缺失/损坏/不匹配一律从 0 重收。
              const plan = await verifyReceiveResumePrefix(targetPartPath, targetPartSidecarPath, meta.fileName,
                meta.fileSize, meta.sha256, meta.chunkSize)
              if (plan.sidecarValid && plan.verifiedBlockCount > 0 && plan.verifiedOffset > 0) {
                truncateReceiveResumeFiles(targetPartPath, targetPartSidecarPath, plan)
                resumeOffset = plan.verifiedOffset
              }
            }
            if (resumeOffset === 0) {
              try {
                fs.unlinkSync(targetPartPath)
              } catch (_) {
              }
              try {
                fs.unlinkSync(targetMetaPath)
              } catch (_) {
              }
              try {
                fs.unlinkSync(targetPartSidecarPath)
              } catch (_) {
              }
            }
            const remainingBytes = meta.fileSize - resumeOffset
            const availableBytes = statfs.getFreeSizeSync(stagingDir)
            if (availableBytes < remainingBytes + STORAGE_SAFETY_MARGIN_BYTES) {
              await connection.send({ data: encodeJsonLine(createReceiveDecision(false, 'insufficient_space')) })
              callbacks.onStatus('接收失败：存储空间不足，请清理空间后继续')
              callbacks.onFailed?.(meta, 'insufficient_space')
              await finishConnection()
              return
            }
            const metaFile = fs.openSync(targetMetaPath, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.READ_WRITE)
            try {
              fs.writeSync(metaFile.fd, JSON.stringify(meta))
            } finally {
              fs.closeSync(metaFile)
            }
            targetFile = fs.openSync(targetPartPath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE)
            if (resumeOffset > 0) {
              fs.lseek(targetFile.fd, resumeOffset, fs.WhenceType.SEEK_SET)
            }
            try {
              const recorder = new ReceiveBlockHashRecorder(targetPartSidecarPath,
                receiveSidecarHeaderLine(meta.fileName, meta.fileSize, meta.sha256, meta.chunkSize),
                meta.chunkSize, resumeOffset)
              recorder.start()
              receiveRecorder = recorder
            } catch (err) {
              // sidecar 不可写时仍可接收，但本轮不提供块级续传；最终整文件哈希仍会校验。
              logWarn('IN-RESUME-SIDECAR', `transferId=${meta.transferId}|error=${errorText(err)}`)
              receiveRecorder = undefined
            }
            received = resumeOffset
            this.incomingConnections.set(meta.transferId, connection)
            callbacks.onTransferActivity?.(true)
            activityStarted = true
            await connection.send({ data: encodeJsonLine(createReceiveDecision(true, undefined, resumeOffset)) })
            reportReceiveProgress()
            callbacks.onStatus(`接收中：${safeName}`)
            await finalizeIncoming()
            return
          }

          if (!targetFile || !meta) {
            return
          }

          let piece: ArrayBuffer = info.message
          while (piece.byteLength > 0) {
            const bytesWritten = fs.writeSync(targetFile.fd, piece)
            if (bytesWritten <= 0) throw new Error(`分片写入停滞：offset=${received}`)
            piece = piece.slice(bytesWritten)
          }
          if (receiveRecorder) {
            try {
              receiveRecorder.append(info.message)
            } catch (err) {
              // sidecar 写入失败不能中断正在进行的接收：放弃块级续传记录，最终整文件哈希仍会校验。
              logWarn('IN-RESUME-SIDECAR', `transferId=${meta.transferId}|error=${errorText(err)}`)
              try { receiveRecorder.close() } catch (_) {}
              receiveRecorder = undefined
            }
          }
          received += info.message.byteLength
          reportReceiveProgress()

          await finalizeIncoming()
          } catch (err) {
            if (watchProtocol) {
              await finishConnection()
              return
            }
            const errorDetail = errorText(err)
            const storageFull = errorDetail.indexOf('ENOSPC') >= 0 || errorDetail.indexOf('No space') >= 0 ||
              errorDetail.indexOf('errno:28') >= 0 || errorDetail.indexOf('code:28') >= 0
            const failureReason = storageFull ? 'insufficient_space' : `receive_exception:${errorDetail}`
            callbacks.onStatus(storageFull ? '接收失败：存储空间不足，请清理空间后继续' : `接收错误：${errorDetail}`)
            if (meta) {
              await connection.send({
                data: encodeJsonLine(createTransferResult(meta.transferId, null, failureReason)),
              }).catch(() => {})
              callbacks.onFailed?.(meta, failureReason)
            }
            await finishConnection()
          }
        })
      })
      connection.on('close', () => {
        treeQueue?.close()
        interruptConnection('connection_closed').catch(() => {})
      })
      connection.on('error', (err) => {
        treeQueue?.fail(new Error(`connection_error:${errorText(err)}`))
        interruptConnection(`connection_error:${errorText(err)}`).catch(() => {})
      })
    })

    try {
      // Server 端不允许对 TCPSocketConnection 单独设置属性；监听前设置，让接收连接使用服务器配置。
      try { await server.setExtraOptions(FILE_TRANSFER_SOCKET_OPTIONS) } catch (_) {}
      await server.listen({
        address: '0.0.0.0',
        port: port || DEFAULT_PORT,
      })
      this.server = server
      callbacks.onStatus(`监听端口 ${port || DEFAULT_PORT}`)
    } catch (err) {
      this.server = undefined
      await server.close().catch(() => {})
      throw new Error(errorText(err))
    }
  }

  async stopReceive(): Promise<void> {
    if (!this.server) {
      return
    }
    const server = this.server
    await this.closeReceiver(server)
  }

  private async closeConnection(connection: socket.TCPSocketConnection): Promise<void> {
    this.activeConnections = this.activeConnections.filter((item: socket.TCPSocketConnection) => item !== connection)
    await connection.close().catch(() => {})
  }

  private async closeReceiver(server: socket.TCPSocketServer): Promise<void> {
    if (this.server === server) {
      this.server = undefined
    }
    const connections = this.activeConnections
    this.activeConnections = []
    this.incomingConnections.clear()
    await Promise.all(connections.map((connection: socket.TCPSocketConnection) => {
      return connection.close().catch(() => {})
    }))
    await server.close().catch(() => {})
  }

  /**
   * 接收目录树：读清单、建目录、逐条目落盘并校验，全部通过后原子发布。
   * 断点续传粒度是条目：进度文件记录已完整落盘并通过哈希的条目数。
   */
  private async receiveDirectoryTree(
    connection: socket.TCPSocketConnection,
    meta: FileMeta,
    stagingDir: string,
    receiveDirectory: string,
    callbacks: TransferCallbacks,
    queue: TreeByteQueue
  ): Promise<string> {
    const manifestSize = meta.manifestSize ?? 0
    if (manifestSize <= 0 || manifestSize > 32 * 1024 * 1024) {
      throw new Error('目录树清单大小非法')
    }

    const safeId = safeReceiveFileName(meta.transferId)
    const treeRoot = `${stagingDir}/${safeId}-tree`
    const manifestPath = `${stagingDir}/${safeId}-tree.manifest.json`
    const progressPath = `${stagingDir}/${safeId}-tree.progress.json`
    try { fs.mkdirSync(treeRoot) } catch (_) {}

    // 清单按声明长度精确读取，随后立即校验哈希，避免把伪造清单落到磁盘。
    const manifestBytes = await this.readExactBytes(queue, manifestSize)
    const manifestText = arrayBufferToString(manifestBytes)
    const manifestDigest = await sha256Text(manifestText)
    if (manifestDigest !== meta.sha256) {
      throw new Error('目录树清单 SHA-256 不一致')
    }
    const manifest = parseTreeManifest(manifestText)
    if (manifest.transferId !== meta.transferId) {
      throw new Error('目录树清单任务不匹配')
    }
    try {
      validateTreeManifest(manifest)
    } catch (err) {
      // 清单总大小超限要回显实际值与上限，而不是只给通用协议错误。
      let manifestTotal = 0
      for (let index = 0; index < manifest.entries.length; index += 1) {
        if (!isDirectoryEntry(manifest.entries[index])) manifestTotal += manifest.entries[index].size
      }
      const manifestViolation = treeTotalSizeViolation(manifestTotal)
      if (manifestViolation.length > 0) {
        throw new Error(treeTotalSizeViolationMessage(manifestTotal))
      }
      throw err as Error
    }

    let declaredTotal = 0
    for (let index = 0; index < manifest.entries.length; index += 1) {
      if (!isDirectoryEntry(manifest.entries[index])) declaredTotal += manifest.entries[index].size
    }
    if (declaredTotal !== meta.fileSize) {
      throw new Error('目录树清单大小与元数据不一致')
    }
    if (meta.entryCount !== undefined && meta.entryCount !== manifest.entries.length) {
      throw new Error('目录树条目数与元数据不一致')
    }

    // 断点续传必须重新校验已落盘条目的真实内容，不能只看大小；
    // 任一已声明条目缺失或哈希不符就整树从 0 重收，绝不发布未经验证的目录。
    let verifiedIndex = 0
    const savedIndex = this.loadTreeProgress(progressPath, meta.sha256)
    if (savedIndex > 0) {
      verifiedIndex = await this.verifyTreePrefix(manifest, treeRoot, Math.min(savedIndex, manifest.entries.length))
    }
    if (verifiedIndex !== savedIndex) {
      verifiedIndex = 0
    }
    if (verifiedIndex === 0) {
      this.removeRecursively(treeRoot)
      try { fs.mkdirSync(treeRoot) } catch (_) {}
    }

    // 空间检查按剩余条目计算，避免与已完成部分重复占用。
    let remainingBytes = 0
    for (let index = verifiedIndex; index < manifest.entries.length; index += 1) {
      if (!isDirectoryEntry(manifest.entries[index])) remainingBytes += manifest.entries[index].size
    }
    const availableBytes = statfs.getFreeSizeSync(stagingDir)
    if (availableBytes < remainingBytes + STORAGE_SAFETY_MARGIN_BYTES) {
      await connection.send({
        data: encodeJsonLine(encodeTreeManifestAck(meta.transferId, false, 'insufficient_space', 0)),
      })
      throw new Error('目录树接收空间不足')
    }

    try {
      const manifestFile = fs.openSync(manifestPath, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.READ_WRITE)
      try { fs.writeSync(manifestFile.fd, manifestText) } finally { fs.closeSync(manifestFile) }
    } catch (_) {}
    await connection.send({ data: encodeJsonLine(encodeTreeManifestAck(meta.transferId, true, undefined, verifiedIndex)) })

    let completed = verifiedIndex
    let receivedBytes = 0
    for (let index = 0; index < verifiedIndex; index += 1) {
      if (!isDirectoryEntry(manifest.entries[index])) receivedBytes += manifest.entries[index].size
    }
    let lastReportedAt = 0
    let lastReportedBytes = -1
    const reportTreeProgress = (bytes: number): void => {
      const now = Date.now()
      if (bytes === lastReportedBytes || (bytes < meta.fileSize && now - lastReportedAt < 100)) return
      lastReportedAt = now
      lastReportedBytes = bytes
      callbacks.onProgress(bytes, meta.fileSize, meta)
    }
    reportTreeProgress(receivedBytes)

    for (let index = verifiedIndex; index < manifest.entries.length; index += 1) {
      const entry = manifest.entries[index]
      const destination = `${treeRoot}/${entry.path}`
      if (isDirectoryEntry(entry)) {
        // 空目录是合法条目，必须原样建出来。
        try { fs.mkdirSync(destination, true) } catch (_) {}
      } else {
        const parent = destination.substring(0, destination.lastIndexOf('/'))
        try { fs.mkdirSync(parent, true) } catch (_) {}
        const base = receivedBytes
        await this.writeEntryBytes(queue, destination, entry.size, (current: number) => {
          reportTreeProgress(base + current)
        })
        const actual = await sha256FileAsync(destination)
        if (actual !== entry.sha256) {
          throw new Error(`目录树条目校验失败：${entry.path}`)
        }
        receivedBytes += entry.size
        reportTreeProgress(receivedBytes)
      }
      completed = index + 1
      this.saveTreeProgress(progressPath, meta.sha256, completed)
    }

    // 全部条目校验通过后才整体发布，用户不会看到半成品目录。
    const destination = this.availableDestination(receiveDirectory, safeReceiveFileName(manifest.rootName))
    this.movePathSafely(treeRoot, destination)
    try { fs.unlinkSync(manifestPath) } catch (_) {}
    try { fs.unlinkSync(progressPath) } catch (_) {}
    await connection.send({ data: encodeJsonLine(createTransferResult(meta.transferId, meta.sha256)) })
    return destination
  }

  /** 从队列精确读取指定字节数。 */
  private async readExactBytes(queue: TreeByteQueue, count: number): Promise<ArrayBuffer> {
    const result = new Uint8Array(count)
    let filled = 0
    while (filled < count) {
      const chunk = await queue.next(count - filled)
      if (chunk === undefined) throw new Error('目录树清单读取中断')
      result.set(new Uint8Array(chunk), filled)
      filled += chunk.byteLength
    }
    return result.buffer
  }

  /** 把一个条目的字节写入目标文件，按声明长度精确落盘。 */
  private async writeEntryBytes(queue: TreeByteQueue, destination: string, size: number,
    onProgress: (current: number) => void): Promise<void> {
    const file = fs.openSync(destination, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY)
    let written = 0
    try {
      while (written < size) {
        const chunk = await queue.next(size - written)
        if (chunk === undefined) throw new Error('目录树条目读取中断')
        // 官方文档规定 writeSync 返回实际写入长度且可能小于请求长度，必须按返回值补写剩余字节。
        let piece: ArrayBuffer = chunk
        while (piece.byteLength > 0) {
          const bytesWritten = fs.writeSync(file.fd, piece)
          if (bytesWritten <= 0) {
            throw new Error(`目录树条目写入停滞：${basenameForLog(destination)}|offset=${written}`)
          }
          piece = piece.slice(bytesWritten)
        }
        written += chunk.byteLength
        onProgress(written)
      }
    } finally {
      try { fs.closeSync(file) } catch (_) {}
    }
    const actualSize = fs.statSync(destination).size
    if (actualSize !== size) {
      throw new Error(`目录树条目落盘大小不符：期望 ${size} 实际 ${actualSize}|${basenameForLog(destination)}`)
    }
  }

  private loadTreeProgress(path: string, manifestSha256: string): number {
    try {
      const state = JSON.parse(fs.readTextSync(path)) as TreeProgressState
      if (state.manifestSha256 !== manifestSha256 || state.completedIndex < 0) return 0
      return state.completedIndex
    } catch (_) {
      return 0
    }
  }

  private saveTreeProgress(path: string, manifestSha256: string, completedIndex: number): void {
    const state: TreeProgressState = { manifestSha256, completedIndex }
    try {
      const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.READ_WRITE)
      try { fs.writeSync(file.fd, JSON.stringify(state)) } finally { fs.closeSync(file) }
    } catch (_) {}
  }

  /**
   * 按大小与类型校验可续传前缀，返回从第 0 条起连续完整的条目数。
   * 不做哈希：大目录的逐条 SHA-256 会拖过控制帧超时，而完整哈希在逐条目
   * 接收阶段仍会校验一次，因此这里只需排除明显缺失或被截断的分片。
   */
  private verifyTreePrefixBySize(manifest: TreeManifest, root: string, count: number): number {
    let verified = 0
    for (let index = 0; index < count; index += 1) {
      const entry = manifest.entries[index]
      const path = `${root}/${entry.path}`
      try {
        const stat = fs.statSync(path)
        if (isDirectoryEntry(entry)) {
          if (!stat.isDirectory()) break
        } else {
          if (stat.isDirectory() || stat.size !== entry.size) break
        }
      } catch (_) {
        break
      }
      verified = index + 1
    }
    return verified
  }

  /** 返回从第 0 条起连续完整的条目数；一旦发现缺失或损坏就停止。 */
  private async verifyTreePrefix(manifest: TreeManifest, root: string, count: number): Promise<number> {
    let verified = 0
    for (let index = 0; index < count; index += 1) {
      const entry = manifest.entries[index]
      const path = `${root}/${entry.path}`
      try {
        const stat = fs.statSync(path)
        if (isDirectoryEntry(entry)) {
          if (!stat.isDirectory()) break
        } else {
          if (stat.isDirectory() || stat.size !== entry.size) break
          if (await sha256FileAsync(path) !== entry.sha256) break
        }
      } catch (_) {
        break
      }
      verified = index + 1
    }
    return verified
  }

  private removeRecursively(path: string): void {
    try {
      const stat = fs.statSync(path)
      if (!stat.isDirectory()) {
        fs.unlinkSync(path)
        return
      }
      fs.listFileSync(path).forEach((name: string) => {
        this.removeRecursively(`${path}/${name}`)
      })
      fs.rmdirSync(path)
    } catch (_) {}
  }

  /** 私有暂存与公共下载目录属于不同文件系统，rename 会抛 Cross-device link，需回退为复制后删除。 */
  private movePathSafely(source: string, destination: string): void {
    try {
      fs.renameSync(source, destination)
      return
    } catch (err) {
      logWarn('MOVE-RENAME-FALLBACK', `dest=${basenameForLog(destination)}|error=${errorText(err)}`)
    }
    const stat = fs.statSync(source)
    if (stat.isDirectory()) {
      this.copyDirectoryRecursively(source, destination)
      this.removeRecursively(source)
    } else {
      fs.copyFileSync(source, destination)
      fs.unlinkSync(source)
    }
  }

  private copyDirectoryRecursively(source: string, destination: string): void {
    fs.mkdirSync(destination, true)
    fs.listFileSync(source).forEach((name: string) => {
      const childSource = `${source}/${name}`
      const childDestination = `${destination}/${name}`
      if (fs.statSync(childSource).isDirectory()) {
        this.copyDirectoryRecursively(childSource, childDestination)
      } else {
        fs.copyFileSync(childSource, childDestination)
      }
    })
  }

  /** 在私有目录解压已校验的文件夹，最后只发布一个完整目录。 */
  private async publishReceivedPayload(context: common.UIAbilityContext, meta: FileMeta, payloadPath: string,
    receiveDirectory: string, stagingDir: string): Promise<string> {
    try {
      if (meta.sourceKind !== 'folder' || meta.payloadKind !== 'zip') {
        const destination = this.availableDestination(receiveDirectory, safeReceiveFileName(meta.fileName))
        this.movePathSafely(payloadPath, destination)
        return destination
      }

      const validation = this.zipSafetyService.validate(payloadPath)
      const availableBytes = statfs.getFreeSizeSync(stagingDir)
      if (availableBytes < validation.expandedSize + STORAGE_SAFETY_MARGIN_BYTES) {
        throw new Error('insufficient_space_for_archive_expansion')
      }
      const unpackRoot = `${stagingDir}/${safeReceiveFileName(meta.transferId)}-unpack`
      try {
        fs.rmdirSync(unpackRoot)
      } catch (_) {
      }
      await zlib.decompressFile(payloadPath, unpackRoot)
      const sourceName = safeReceiveFileName(meta.sourceName ?? '接收的文件夹')
      const destination = this.availableDestination(receiveDirectory, sourceName)
      const children = fs.listFileSync(unpackRoot).filter((name: string) => name !== '__MACOSX')
      if (children.length === 1) {
        const childPath = `${unpackRoot}/${children[0]}`
        if (fs.statSync(childPath).isDirectory()) {
          this.movePathSafely(childPath, destination)
          try {
            fs.rmdirSync(unpackRoot)
          } catch (_) {
          }
        } else {
          this.movePathSafely(unpackRoot, destination)
        }
      } else {
        fs.renameSync(unpackRoot, destination)
      }
      fs.unlinkSync(payloadPath)
      return destination
    } catch (err) {
      throw new Error(`publish_received_payload_failed: ${errorText(err)}`)
    }
  }

  private availableDestination(directory: string, fileName: string): string {
    let candidate = `${directory}/${fileName}`
    const dotIndex = fileName.lastIndexOf('.')
    const hasExtension = dotIndex > 0 && dotIndex < fileName.length - 1
    const stem = hasExtension ? fileName.substring(0, dotIndex) : fileName
    const extension = hasExtension ? fileName.substring(dotIndex) : ''
    let index = 1
    while (true) {
      try {
        fs.statSync(candidate)
        candidate = `${directory}/${stem}-${index}${extension}`
        index += 1
      } catch (_) {
        return candidate
      }
    }
  }
}
