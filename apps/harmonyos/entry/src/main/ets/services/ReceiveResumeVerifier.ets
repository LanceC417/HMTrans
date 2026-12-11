import { taskpool } from '@kit.ArkTS'
import { fileIo as fs } from '@kit.CoreFileKit'
import { cryptoFramework } from '@kit.CryptoArchitectureKit'
import { stringToArrayBuffer, toHex } from '../common/Bytes'
import { errorText } from '../common/ErrorText'

/**
 * 断点续传块哈希 sidecar（仅供本机接收端自用，不属于线上协议）。
 *
 * 第 1 行是 JSON header，绑定 fileName/fileSize/sha256/chunkSize；
 * 之后每行 `<块序号> <SHA-256>`，只记录已经完整落盘的块。
 * 恢复时从第 0 块开始逐块复验，只有连续匹配的前缀才能作为 resumeOffset；
 * 缺失、解析失败或任一哈希不一致都退回 0（调用方随后截断或从 0 重收）。
 */
export const RECEIVE_SIDECAR_VERSION: number = 1
export const RECEIVE_SIDECAR_SUFFIX: string = '.blocks.jsonl'
const MAX_SIDECAR_CHUNK_SIZE: number = 16 * 1024 * 1024
const MAX_SIDECAR_STRUCTURAL_BYTES: number = 512 * 1024 * 1024 * 1024
const MAX_SIDECAR_RECORDS: number = 1000000
const SHA256_PATTERN: RegExp = /^[0-9a-fA-F]{64}$/
const RECORD_PATTERN: RegExp = /^(\d+) ([0-9a-fA-F]{64})$/

export interface ReceiveSidecarHeader {
  version: number
  chunkSize: number
  fileSize: number
  fileName: string
  sha256: string
}

export interface ReceiveSidecarParseResult {
  valid: boolean
  header: ReceiveSidecarHeader | null
  hashes: Array<string>
  error: string
}

export interface ReceiveResumePlan {
  verifiedOffset: number
  verifiedBlockCount: number
  partSize: number
  sidecarValid: boolean
}

/** part 文件对应的 sidecar 文件名：`<id>.part.blocks.jsonl`。 */
export function receiveSidecarPath(partPath: string): string {
  return partPath + RECEIVE_SIDECAR_SUFFIX
}

/** 生成 sidecar header 行（不含换行）。 */
export function receiveSidecarHeaderLine(fileName: string, fileSize: number, sha256: string, chunkSize: number): string {
  const header: ReceiveSidecarHeader = {
    version: RECEIVE_SIDECAR_VERSION,
    chunkSize: chunkSize,
    fileSize: fileSize,
    fileName: fileName,
    sha256: sha256,
  }
  return JSON.stringify(header)
}

/**
 * 解析 sidecar 纯文本。任何结构错误都返回 valid=false，调用方必须从 0 重收。
 * 空文本是合法的“没有断点记录”，但有效 sidecar 至少包含 header 行。
 */
export function parseReceiveSidecar(text: string): ReceiveSidecarParseResult {
  const invalid: ReceiveSidecarParseResult = { valid: false, header: null, hashes: [], error: 'empty_sidecar' }
  if (text.length === 0) {
    return invalid
  }
  const lines = text.split('\n')
  if (lines.length === 0) {
    return invalid
  }
  const headerLine = lines[0].trim()
  if (headerLine.length === 0) {
    return invalid
  }
  let header: ReceiveSidecarHeader
  try {
    header = JSON.parse(headerLine) as ReceiveSidecarHeader
  } catch (err) {
    return { valid: false, header: null, hashes: [], error: 'invalid_header_json' }
  }
  if (header === null || header === undefined) {
    return { valid: false, header: null, hashes: [], error: 'invalid_header' }
  }
  if (header.version !== RECEIVE_SIDECAR_VERSION) {
    return { valid: false, header: null, hashes: [], error: 'unsupported_sidecar_version' }
  }
  if (!Number.isSafeInteger(header.chunkSize) || header.chunkSize <= 0 ||
    header.chunkSize > MAX_SIDECAR_CHUNK_SIZE) {
    return { valid: false, header: null, hashes: [], error: 'invalid_sidecar_chunk_size' }
  }
  if (!Number.isSafeInteger(header.fileSize) || header.fileSize < 0 ||
    header.fileSize > MAX_SIDECAR_STRUCTURAL_BYTES) {
    return { valid: false, header: null, hashes: [], error: 'invalid_sidecar_file_size' }
  }
  if (typeof header.fileName !== 'string' || header.fileName.length === 0 ||
    header.fileName.length > 1024) {
    return { valid: false, header: null, hashes: [], error: 'invalid_sidecar_file_name' }
  }
  if (typeof header.sha256 !== 'string' || !SHA256_PATTERN.test(header.sha256)) {
    return { valid: false, header: null, hashes: [], error: 'invalid_sidecar_sha256' }
  }
  const hashes: Array<string> = []
  for (let index = 1; index < lines.length; index++) {
    const line = lines[index].trim()
    if (line.length === 0) {
      if (index === lines.length - 1) {
        break
      }
      return { valid: false, header: null, hashes: [], error: 'blank_sidecar_record' }
    }
    if (hashes.length >= MAX_SIDECAR_RECORDS) {
      return { valid: false, header: null, hashes: [], error: 'too_many_sidecar_records' }
    }
    const match = RECORD_PATTERN.exec(line)
    if (match === null || Number(match[1]) !== hashes.length) {
      return { valid: false, header: null, hashes: [], error: 'invalid_sidecar_record' }
    }
    hashes.push(match[2].toLowerCase())
  }
  return { valid: true, header: header, hashes: hashes, error: '' }
}

/** header 必须与本次 FileMeta 完全一致，否则旧 sidecar 不可用于续传。 */
export function receiveSidecarHeaderMatches(header: ReceiveSidecarHeader, fileName: string,
  fileSize: number, sha256: string, chunkSize: number): boolean {
  return header.version === RECEIVE_SIDECAR_VERSION &&
    header.fileName === fileName &&
    header.fileSize === fileSize &&
    header.sha256 === sha256.toLowerCase() &&
    header.chunkSize === chunkSize
}

/** 文件里完整块的数量；最后不足一块的尾部不参与块级断点。 */
export function receiveFullBlockCount(fileSize: number, chunkSize: number): number {
  if (!Number.isSafeInteger(fileSize) || fileSize <= 0 || !Number.isSafeInteger(chunkSize) || chunkSize <= 0) {
    return 0
  }
  return Math.floor(fileSize / chunkSize)
}

/** 连续匹配的块数：遇到第一条缺失或哈希不一致立即停止。 */
export function verifiedBlockPrefix(recordedHashes: Array<string>, actualHashes: Array<string>): number {
  const limit = Math.min(recordedHashes.length, actualHashes.length)
  let verified = 0
  while (verified < limit) {
    if (recordedHashes[verified].toLowerCase() !== actualHashes[verified].toLowerCase()) {
      break
    }
    verified++
  }
  return verified
}

/** 只把连续验证通过的块边界作为 resumeOffset。 */
export function resumeOffsetForVerifiedBlocks(verifiedBlocks: number, chunkSize: number): number {
  if (!Number.isSafeInteger(verifiedBlocks) || verifiedBlocks <= 0 ||
    !Number.isSafeInteger(chunkSize) || chunkSize <= 0) {
    return 0
  }
  return verifiedBlocks * chunkSize
}

/** 截断 sidecar 文本到已验证前缀（保留 header 与对应记录行）。 */
export function rewriteReceiveSidecarText(text: string, verifiedBlockCount: number): string {
  const parsed = parseReceiveSidecar(text)
  if (!parsed.valid || parsed.header === null) {
    return ''
  }
  const kept = Math.max(0, Math.min(verifiedBlockCount, parsed.hashes.length))
  let result = receiveSidecarHeaderLine(parsed.header.fileName, parsed.header.fileSize,
    parsed.header.sha256, parsed.header.chunkSize) + '\n'
  for (let index = 0; index < kept; index++) {
    result += `${index} ${parsed.hashes[index]}\n`
  }
  return result
}

function sha256Bytes(bytes: Uint8Array): string {
  const md = cryptoFramework.createMd('SHA256')
  const blob: cryptoFramework.DataBlob = { data: bytes }
  md.updateSync(blob)
  return toHex(md.digestSync().data)
}

function writeAll(fd: number, data: ArrayBuffer): void {
  let piece = data
  while (piece.byteLength > 0) {
    const written = fs.writeSync(fd, piece)
    if (written <= 0) {
      throw new Error('sidecar_write_stalled')
    }
    piece = piece.slice(written)
  }
}

function writeTextFile(path: string, text: string): void {
  const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY)
  try {
    writeAll(file.fd, stringToArrayBuffer(text))
  } finally {
    fs.closeSync(file)
  }
}

/**
 * 每次接收数据块时同步记录完整块的 SHA-256。记录本身只用于本机续传复验；
 * 最终发布仍以整文件 SHA-256 为准。
 */
export class ReceiveBlockHashRecorder {
  private sidecarPath: string
  private headerLine: string
  private chunkSize: number
  private startingOffset: number
  private file: fs.File | null = null
  private buffer: Uint8Array
  private bufferedBytes: number = 0
  private nextIndex: number = 0
  private active: boolean = false

  constructor(sidecarPath: string, headerLine: string, chunkSize: number, startingOffset: number) {
    this.sidecarPath = sidecarPath
    this.headerLine = headerLine
    this.chunkSize = chunkSize
    this.startingOffset = startingOffset
    this.buffer = new Uint8Array(chunkSize)
  }

  /** 开始记录；startingOffset 必须是 chunkSize 的整数倍且 sidecar header 匹配。 */
  start(): void {
    if (this.active) {
      return
    }
    if (this.chunkSize <= 0 || this.startingOffset < 0 || this.startingOffset % this.chunkSize !== 0) {
      throw new Error('invalid_resume_recorder_offset')
    }
    if (this.startingOffset === 0) {
      writeTextFile(this.sidecarPath, this.headerLine + '\n')
      this.nextIndex = 0
    } else {
      const existing = fs.readTextSync(this.sidecarPath)
      const lines = existing.split('\n')
      if (lines.length === 0 || lines[0].trim() !== this.headerLine) {
        throw new Error('resume_sidecar_header_mismatch')
      }
      this.nextIndex = this.startingOffset / this.chunkSize
      const file = fs.openSync(this.sidecarPath, fs.OpenMode.READ_WRITE)
      fs.lseek(file.fd, 0, fs.WhenceType.SEEK_END)
      this.file = file
      this.active = true
      return
    }
    const file = fs.openSync(this.sidecarPath, fs.OpenMode.READ_WRITE)
    fs.lseek(file.fd, 0, fs.WhenceType.SEEK_END)
    this.file = file
    this.active = true
  }

  /** 追加一段已落盘数据；只有凑满一个完整块时才写一条记录。 */
  append(data: ArrayBuffer): void {
    if (!this.active || data.byteLength === 0) {
      return
    }
    const bytes = new Uint8Array(data)
    let offset = 0
    while (offset < bytes.length) {
      const room = this.chunkSize - this.bufferedBytes
      const take = Math.min(room, bytes.length - offset)
      this.buffer.set(bytes.subarray(offset, offset + take), this.bufferedBytes)
      this.bufferedBytes += take
      offset += take
      if (this.bufferedBytes === this.chunkSize) {
        this.flushBuffer()
      }
    }
  }

  /** 结束记录：不足一块的尾部不记录，由最终整文件 SHA-256 兜底校验。 */
  finish(): void {
    this.bufferedBytes = 0
    this.close()
  }

  close(): void {
    this.active = false
    this.bufferedBytes = 0
    if (this.file !== null) {
      try {
        fs.closeSync(this.file)
      } catch (_) {
      }
      this.file = null
    }
  }

  private flushBuffer(): void {
    const digest = sha256Bytes(this.buffer)
    if (this.file !== null) {
      writeAll(this.file.fd, stringToArrayBuffer(`${this.nextIndex} ${digest}\n`))
    }
    this.nextIndex++
    this.bufferedBytes = 0
  }
}

interface VerifyResumeTaskRequest {
  partPath: string
  sidecarPath: string
  chunkSize: number
  fullBlocks: number
}

interface VerifyResumeTaskResponse {
  verifiedBlocks: number
  error: string
}

/** 在 taskpool 中逐块读取已落盘前缀并计算 SHA-256，避免阻塞 UI 线程。 */
@Concurrent
function verifyResumeBlocksTask(requestJson: string): string {
  const response: VerifyResumeTaskResponse = { verifiedBlocks: -1, error: '' }
  let request: VerifyResumeTaskRequest
  try {
    request = JSON.parse(requestJson) as VerifyResumeTaskRequest
  } catch (err) {
    response.error = 'invalid_request'
    return JSON.stringify(response)
  }
  let file: fs.File | null = null
  try {
    // 并发任务内保持自包含：不使用模块级函数/正则，避免工作线程依赖共享状态。
    const recordPattern: RegExp = /^(\d+) ([0-9a-fA-F]{64})$/
    const sidecarText = fs.readTextSync(request.sidecarPath)
    const lines = sidecarText.split('\n')
    const hashes: Array<string> = []
    for (let index = 1; index < lines.length && hashes.length < request.fullBlocks; index++) {
      const match = recordPattern.exec(lines[index].trim())
      if (match === null || Number(match[1]) !== hashes.length) {
        break
      }
      hashes.push(match[2].toLowerCase())
    }
    if (hashes.length === 0) {
      response.verifiedBlocks = 0
      return JSON.stringify(response)
    }
    file = fs.openSync(request.partPath, fs.OpenMode.READ_ONLY)
    const buffer = new ArrayBuffer(request.chunkSize)
    let verified = 0
    while (verified < hashes.length) {
      const count = fs.readSync(file.fd, buffer, { offset: verified * request.chunkSize, length: request.chunkSize })
      if (count !== request.chunkSize) {
        break
      }
      const md = cryptoFramework.createMd('SHA256')
      const blob: cryptoFramework.DataBlob = { data: new Uint8Array(buffer.slice(0, count)) }
      md.updateSync(blob)
      const digestBytes = md.digestSync().data
      let digest = ''
      for (let byteIndex = 0; byteIndex < digestBytes.length; byteIndex++) {
        digest += digestBytes[byteIndex].toString(16).padStart(2, '0')
      }
      if (digest !== hashes[verified]) {
        break
      }
      verified++
    }
    response.verifiedBlocks = verified
    return JSON.stringify(response)
  } catch (err) {
    response.error = 'verify_failed'
    response.verifiedBlocks = -1
    return JSON.stringify(response)
  } finally {
    if (file !== null) {
      try {
        fs.closeSync(file)
      } catch (_) {
      }
    }
  }
}

/**
 * 恢复前复验已落盘前缀：只返回连续验证通过的块边界。
 * 任何不可验证状态都返回 0，调用方应删除 part/sidecar 并从 0 重收。
 */
export async function verifyReceiveResumePrefix(partPath: string, sidecarPath: string,
  fileName: string, fileSize: number, sha256: string, chunkSize: number): Promise<ReceiveResumePlan> {
  const empty: ReceiveResumePlan = { verifiedOffset: 0, verifiedBlockCount: 0, partSize: 0, sidecarValid: false }
  if (!Number.isSafeInteger(fileSize) || fileSize < 0 || !Number.isSafeInteger(chunkSize) || chunkSize <= 0) {
    return empty
  }
  let partSize = 0
  try {
    partSize = fs.statSync(partPath).size
  } catch (err) {
    return empty
  }
  if (partSize < 0 || partSize > fileSize) {
    return { verifiedOffset: 0, verifiedBlockCount: 0, partSize: partSize, sidecarValid: false }
  }
  let text = ''
  try {
    text = fs.readTextSync(sidecarPath)
  } catch (err) {
    return { verifiedOffset: 0, verifiedBlockCount: 0, partSize: partSize, sidecarValid: false }
  }
  const parsed = parseReceiveSidecar(text)
  if (!parsed.valid || parsed.header === null ||
    !receiveSidecarHeaderMatches(parsed.header, fileName, fileSize, sha256, chunkSize)) {
    return { verifiedOffset: 0, verifiedBlockCount: 0, partSize: partSize, sidecarValid: false }
  }
  const fullBlocks = Math.min(receiveFullBlockCount(partSize, chunkSize),
    receiveFullBlockCount(fileSize, chunkSize), parsed.hashes.length)
  if (fullBlocks <= 0) {
    return { verifiedOffset: 0, verifiedBlockCount: 0, partSize: partSize, sidecarValid: true }
  }
  const request: VerifyResumeTaskRequest = {
    partPath: partPath,
    sidecarPath: sidecarPath,
    chunkSize: chunkSize,
    fullBlocks: fullBlocks,
  }
  let verifiedBlocks = 0
  try {
    const responseText = await taskpool.execute(verifyResumeBlocksTask, JSON.stringify(request)) as string
    const response = JSON.parse(responseText) as VerifyResumeTaskResponse
    if (response.verifiedBlocks < 0) {
      return { verifiedOffset: 0, verifiedBlockCount: 0, partSize: partSize, sidecarValid: false }
    }
    verifiedBlocks = Math.min(response.verifiedBlocks, fullBlocks)
  } catch (err) {
    return { verifiedOffset: 0, verifiedBlockCount: 0, partSize: partSize, sidecarValid: false }
  }
  const offset = resumeOffsetForVerifiedBlocks(verifiedBlocks, chunkSize)
  return {
    verifiedOffset: offset,
    verifiedBlockCount: verifiedBlocks,
    partSize: partSize,
    sidecarValid: true,
  }
}

/** 把 part 与 sidecar 一并截断到复验通过的边界；失败时调用方回退到从 0 重收。 */
export function truncateReceiveResumeFiles(partPath: string, sidecarPath: string,
  plan: ReceiveResumePlan): void {
  if (plan.verifiedOffset <= 0) {
    return
  }
  if (plan.partSize > plan.verifiedOffset) {
    fs.truncateSync(partPath, plan.verifiedOffset)
  }
  const text = fs.readTextSync(sidecarPath)
  writeTextFile(sidecarPath, rewriteReceiveSidecarText(text, plan.verifiedBlockCount))
}
