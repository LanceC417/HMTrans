import { stringToArrayBuffer } from './Bytes'

export const APP_NAME: string = 'HMTrans'
export const PROTOCOL_VERSION: string = '0.2.0'
export const DEFAULT_PORT: number = 51888
export const DEFAULT_CHUNK_SIZE: number = 1048576
export const DISCOVERY_PORT: number = 51889
export const DEVICE_TTL_MS: number = 24000
export const DEFAULT_CAST_PORT: number = 51890

export interface FileMeta {
  type: 'file_meta'
  app: string
  version: string
  transferId: string
  senderDeviceId?: string
  senderName?: string
  senderPlatform?: string
  fileName: string
  fileSize: number
  sha256: string
  chunkSize: number
  totalChunks: number
  resumeSupported?: boolean
  sourceKind?: string
  payloadKind?: string
  sourceName?: string
  sourceSize?: number
  sourceFileCount?: number
  senderFingerprint?: string
  authenticationVersion?: number
  authenticationId?: string
  issuedAt?: number
  signature?: string
  /**
   * 目录树清单的字节数与条目数。仅 payloadKind == "tree" 时出现。
   * 故意不纳入 fileMetaAuthenticationText：旧版本计算认证文本时不包含这两个字段，
   * 一旦加入就会让新版本发往旧版本的普通文件传输签名校验失败。
   */
  manifestSize?: number
  entryCount?: number
  /**
   * 目录树协议版本：1 = 清单内带哈希（tree-v1），2 = 结构清单 + 哈希尾帧（tree-v2）。
   * 与 manifestSize/entryCount 一样不参与 fileMetaAuthenticationText。
   */
  treeVersion?: number
  /** 发送端请求内容级去重（仅当接收端广播 tree-dedup-v1 能力）。 */
  dedupe?: boolean
}

/** 去重协商：接收端按「同设备 + 同根目录 + 同相对路径 + 同大小」给出候选内容摘要。 */
export interface TreeDupEntry {
  index: number
  sha256: string
}

export interface TreeDupCandidates {
  type: 'tree_dup_candidates'
  transferId: string
  part: number
  entries: Array<TreeDupEntry>
  last: boolean
}

export interface TreeDupDecision {
  type: 'tree_dup_decision'
  transferId: string
  part: number
  indices: Array<number>
  last: boolean
}

export interface TreeDupReady {
  type: 'tree_dup_ready'
  transferId: string
  accepted: Array<number>
  resend: Array<number>
}

export interface ReceiveDecision {
  type: 'receive_decision'
  accepted: boolean
  reason?: string | null
  resumeOffset?: number
}

/**
 * tree-v2 中紧跟在单个文件字节之后的哈希尾帧。
 * 接收端先按清单长度读取并同时计算 SHA-256，再读这一行做校验；
 * 因此发送端无需在发字节前先读一遍文件，哈希计算与网络发送完全重叠。
 */
export interface TreeEntryResult {
  type: 'tree_entry'
  transferId: string
  index: number
  sha256: string
  /** 已配对链路上用配对密钥对「任务/序号/路径/大小/哈希」做 HMAC。 */
  signature?: string
}

export interface PairingRequest {
  type: 'pairing_request'
  app: string
  version: string
  requesterDeviceId: string
  requesterName: string
  requesterPlatform: string
  requesterSystemVersion: string
  requesterIP: string
  requesterPort: number
  requesterFingerprint: string
  targetDeviceId: string
  targetFingerprint: string
  requestId: string
  /** X.509 SubjectPublicKeyInfo DER 的 Base64，仅用于本次 X25519 临时协商。 */
  requesterPublicKey: string
  securityVersion: number
}

export interface PairingChallenge {
  type: 'pairing_challenge'
  accepted: boolean
  requestId: string
  responderPublicKey: string
  proof: string
  securityVersion: number
  reason?: string | null
}

export interface PairingConfirmation {
  type: 'pairing_confirmation'
  requestId: string
  proof: string
}

export interface PairingResponse {
  type: 'pairing_response'
  accepted: boolean
  reason?: string | null
  securityVersion: number
}

/** 已配对设备主动通知对端撤销双方的本地信任关系。 */
export interface UnpairRequest {
  type: 'unpair_request'
  app: string
  version: string
  requesterDeviceId: string
  requesterFingerprint: string
  targetDeviceId: string
  requestId: string
  issuedAt: number
  signature: string
}

export const LINK_WATCH_CAPABILITY: string = 'link-watch-v1'

/** 认证过的长连接保活帧。ACK 保留请求的身份、随机数与时间戳。 */
export interface LinkWatchFrame {
  type: 'link_watch' | 'link_watch_ack'
  requesterDeviceId: string
  targetDeviceId: string
  requestId: string
  issuedAt: number
  signature: string
}

export function linkWatchAuthenticationText(frame: LinkWatchFrame): string {
  return canonicalFields([frame.type, frame.requesterDeviceId, frame.targetDeviceId,
    frame.requestId, String(frame.issuedAt)])
}

export function supportsLinkWatch(device: DeviceInfo): boolean {
  return device.transferCapabilities?.includes(LINK_WATCH_CAPABILITY) ?? false
}

export interface UnpairResponse {
  type: 'unpair_response'
  accepted: boolean
  reason?: string | null
}

export interface TransferResult {
  type: 'transfer_success' | 'transfer_failed'
  transferId: string
  sha256?: string | null
  reason?: string | null
}

export interface TransferAck {
  type: 'transfer_ack'
  transferId: string
}

/**
 * 连接保活探测帧。
 *
 * 连接状态不能只依赖 UDP：广播/单播在手机 VPN、系统省电策略和弱网下都会间歇性丢失，
 * 而 TCP 是传输真正使用的通道。用一条独立 TCP 探测确认「对端接收服务此刻可达」，
 * 才能让两端对连接状态得出同一个结论。
 */
export interface LinkPing {
  type: 'link_ping'
  app: string
  version: string
  requesterDeviceId: string
  targetDeviceId: string
  requestId: string
  issuedAt: number
}

export interface LinkPong {
  type: 'link_pong'
  app: string
  version: string
  responderDeviceId: string
  targetDeviceId: string
  requestId: string
  issuedAt: number
}

export interface DeviceInfo {
  app: string
  version: string
  deviceName: string
  platform: string
  ip: string
  port: number
  deviceId: string
  systemVersion?: string
  networkName?: string
  identityFingerprint?: string
  acknowledgedDeviceId?: string
  screenCastPort?: number
  screenCastProtocolVersion?: string
  screenCastCapabilities?: Array<string>
  /** 文件传输能力列表。旧版本不广播该字段，发送端必须回退到 zip 分支。 */
  transferCapabilities?: Array<string>
  /**
   * 已知地址列表，只用于网络切换后逐个探测以找回设备。
   * 它是可选项以便旧版本落盘数据仍能解析，且不参与任何身份判断。
   */
  addressHistory?: Array<string>
}

/** 对端是否声明支持目录树直传。未声明时必须走 zip 归档分支。 */
export function supportsDirectoryTree(device: DeviceInfo): boolean {
  const capabilities = device.transferCapabilities ?? []
  return capabilities.indexOf('tree-v1') >= 0
}

/** tree-v2：清单只含结构，SHA-256 随发送流以尾帧送达，准备阶段不再全量预哈希。 */
export function supportsStreamingTree(device: DeviceInfo): boolean {
  const capabilities = device.transferCapabilities ?? []
  return capabilities.indexOf('tree-v2') >= 0
}

/** tree-dedup-v1：接收端保存已交付内容索引，同一文件夹再次发送时可跳过相同内容。 */
export function supportsTreeDedup(device: DeviceInfo): boolean {
  const capabilities = device.transferCapabilities ?? []
  return capabilities.indexOf('tree-dedup-v1') >= 0
}

export function encodeJsonLine(value: object): string {
  return JSON.stringify(value) + '\n'
}

export function createReceiveDecision(accepted: boolean, reason?: string, resumeOffset?: number): ReceiveDecision {
  return {
    type: 'receive_decision',
    accepted,
    reason: reason ?? null,
    resumeOffset,
  }
}

export function createPairingRequest(
  requesterDeviceId: string,
  requesterName: string,
  requesterPlatform: string,
  requesterSystemVersion: string,
  requesterIP: string,
  requesterPort: number,
  requesterFingerprint: string,
  targetDeviceId: string,
  targetFingerprint: string,
  requestId: string,
  requesterPublicKey: string,
  securityVersion: number = 1
): PairingRequest {
  return {
    type: 'pairing_request',
    app: APP_NAME,
    version: PROTOCOL_VERSION,
    requesterDeviceId,
    requesterName,
    requesterPlatform,
    requesterSystemVersion,
    requesterIP,
    requesterPort,
    requesterFingerprint,
    targetDeviceId,
    targetFingerprint,
    requestId,
    requesterPublicKey,
    securityVersion,
  }
}

export function createPairingResponse(accepted: boolean, reason?: string, securityVersion: number = 1): PairingResponse {
  return {
    type: 'pairing_response',
    accepted,
    reason: reason ?? null,
    securityVersion,
  }
}

export function createUnpairRequest(requesterDeviceId: string, requesterFingerprint: string,
  targetDeviceId: string, requestId: string, issuedAt: number, signature: string): UnpairRequest {
  return {
    type: 'unpair_request',
    app: APP_NAME,
    version: PROTOCOL_VERSION,
    requesterDeviceId,
    requesterFingerprint,
    targetDeviceId,
    requestId,
    issuedAt,
    signature,
  }
}

export function fileMetaAuthenticationText(meta: FileMeta): string {
  return canonicalFields([
    meta.type, meta.app, meta.version, meta.transferId, meta.senderDeviceId ?? '', meta.senderFingerprint ?? '',
    meta.senderName ?? '', meta.senderPlatform ?? '', meta.fileName, `${meta.fileSize}`, meta.sha256,
    `${meta.chunkSize}`, `${meta.totalChunks}`, `${meta.resumeSupported ?? false}`,
    meta.sourceKind ?? '', meta.payloadKind ?? '', meta.sourceName ?? '', `${meta.sourceSize ?? -1}`,
    `${meta.sourceFileCount ?? -1}`, `${meta.authenticationVersion ?? 0}`,
    meta.authenticationId ?? '', `${meta.issuedAt ?? 0}`,
  ])
}

export function unpairAuthenticationText(request: UnpairRequest): string {
  return canonicalFields([
    request.type, request.app, request.version, request.requesterDeviceId, request.requesterFingerprint,
    request.targetDeviceId, request.requestId, `${request.issuedAt}`,
  ])
}

export function createUnpairResponse(accepted: boolean, reason?: string): UnpairResponse {
  return {
    type: 'unpair_response',
    accepted,
    reason: reason ?? null,
  }
}

export function createFileMeta(
  fileName: string,
  fileSize: number,
  sha256: string,
  senderDeviceId?: string,
  senderName?: string,
  senderPlatform?: string,
  transferId?: string,
  sourceKind?: string,
  sourceName?: string,
  sourceSize?: number,
  sourceFileCount?: number,
  senderFingerprint?: string,
  payloadKind?: string,
  manifestSize?: number,
  entryCount?: number,
  treeVersion?: number,
  dedupe?: boolean
): FileMeta {
  const totalChunks = Math.ceil(fileSize / DEFAULT_CHUNK_SIZE)
  const meta: FileMeta = {
    type: 'file_meta',
    app: APP_NAME,
    version: PROTOCOL_VERSION,
    transferId: transferId ?? `${Date.now()}-${Math.floor(Math.random() * 1000000)}`,
    senderDeviceId: senderDeviceId,
    senderName: senderName,
    senderPlatform: senderPlatform,
    fileName,
    fileSize,
    sha256,
    chunkSize: DEFAULT_CHUNK_SIZE,
    totalChunks,
    resumeSupported: true,
    sourceKind: sourceKind ?? 'file',
    payloadKind: payloadKind ?? (sourceKind === 'folder' ? 'zip' : 'file'),
    sourceName: sourceName ?? fileName,
    sourceSize: sourceSize ?? fileSize,
    sourceFileCount: sourceFileCount ?? 1,
    senderFingerprint,
  }
  // 仅目录树载荷携带清单信息，普通文件与 zip 保持原有字段集合不变。
  if (manifestSize !== undefined) meta.manifestSize = manifestSize
  if (entryCount !== undefined) meta.entryCount = entryCount
  if (treeVersion !== undefined) meta.treeVersion = treeVersion
  if (dedupe !== undefined) meta.dedupe = dedupe
  return meta
}

export function createTransferResult(transferId: string, sha256: string | null, reason?: string): TransferResult {
  return {
    type: reason ? 'transfer_failed' : 'transfer_success',
    transferId,
    sha256,
    reason: reason ?? null,
  }
}

export function createTransferAck(transferId: string): TransferAck {
  return {
    type: 'transfer_ack',
    transferId,
  }
}

export function createLinkPing(requesterDeviceId: string, targetDeviceId: string,
  requestId: string, issuedAt: number): LinkPing {
  return {
    type: 'link_ping',
    app: APP_NAME,
    version: PROTOCOL_VERSION,
    requesterDeviceId,
    targetDeviceId,
    requestId,
    issuedAt,
  }
}

export function createLinkPong(responderDeviceId: string, targetDeviceId: string,
  requestId: string, issuedAt: number): LinkPong {
  return {
    type: 'link_pong',
    app: APP_NAME,
    version: PROTOCOL_VERSION,
    responderDeviceId,
    targetDeviceId,
    requestId,
    issuedAt,
  }
}

function canonicalFields(fields: Array<string>): string {
  return fields.map((value: string) => `${new Uint8Array(stringToArrayBuffer(value)).length}:${value}`).join('|')
}

export function parseJsonLine<T>(line: string): T {
  return JSON.parse(line) as T
}

export function parseTreeDupCandidates(line: string): TreeDupCandidates {
  return JSON.parse(line) as TreeDupCandidates
}

export function parseTreeDupReady(line: string): TreeDupReady {
  return JSON.parse(line) as TreeDupReady
}

export function encodeTreeDupDecision(transferId: string, part: number, indices: Array<number>,
  last: boolean): TreeDupDecision {
  return { type: 'tree_dup_decision', transferId, part, indices, last }
}

export function wifiIpAddress(value: number): string {
  const address = value >>> 0
  if (address === 0) return ''
  return `${(address >>> 24) & 0xFF}.${(address >>> 16) & 0xFF}.${(address >>> 8) & 0xFF}.${address & 0xFF}`
}

export function createDeviceInfo(deviceName: string, port: number, deviceId: string, localIp: string,
  networkName?: string, systemVersion?: string, identityFingerprint?: string,
  acknowledgedDeviceId?: string, screenCastPort?: number, screenCastProtocolVersion?: string,
  screenCastCapabilities?: Array<string>, transferCapabilities?: Array<string>): DeviceInfo {
  return {
    app: APP_NAME,
    version: PROTOCOL_VERSION,
    deviceName,
    platform: 'HarmonyOS',
    ip: localIp.length > 0 ? localIp : '0.0.0.0',
    port,
    deviceId,
    systemVersion,
    networkName,
    identityFingerprint,
    acknowledgedDeviceId,
    screenCastPort,
    screenCastProtocolVersion,
    screenCastCapabilities,
    transferCapabilities,
  }
}
