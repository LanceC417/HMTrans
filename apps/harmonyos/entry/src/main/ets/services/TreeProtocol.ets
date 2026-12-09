import { fileIo as fs } from '@kit.CoreFileKit'
import { cryptoFramework } from '@kit.CryptoArchitectureKit'
import { stringToArrayBuffer, toHex } from '../common/Bytes'
import { TreeEntryResult } from '../common/Protocol'
import { errorText } from '../common/ErrorText'
import { logWarn } from '../common/TransferLog'

/** 目录树直传能力标识。发现层广播它，发送端据此决定走 tree 还是回退 zip。 */
export const TREE_CAPABILITY: string = 'tree-v1'

/** tree-v2：清单只含结构，逐文件 SHA-256 随发送流以尾帧送达。 */
export const TREE_STREAMING_CAPABILITY: string = 'tree-v2'

/** 与 macOS 端保持同一量级的安全上限。 */
export const MAX_TREE_ENTRY_COUNT: number = 100000
export const MAX_TREE_PATH_LENGTH: number = 4096
export const MAX_TREE_TOTAL_BYTES: number = 512 * 1024 * 1024 * 1024

/**
 * 目录树中的一个条目。
 * 空目录是一等条目：kind 为 directory，size 为 0，不带哈希。
 */
export interface TreeEntry {
  path: string
  kind: string
  size: number
  sha256?: string
}

export interface TreeManifest {
  type: string
  app: string
  version: string
  transferId: string
  rootName: string
  entries: Array<TreeEntry>
}

/** 接收端读完并校验清单后回复，resumeIndex 表示已完整落盘的条目数。 */
export interface TreeManifestAck {
  type: string
  transferId: string
  accepted: boolean
  reason?: string
  resumeIndex: number
}

/** 发送端已解析好的本地条目，携带真实路径以便按序流式发送。 */
export interface TreeSourceEntry {
  entry: TreeEntry
  path: string
}

export interface TreeSource {
  /** 清单构建时的任务 ID。发送到具体目标前可能与实际 transferId 不同，需重绑定。 */
  transferId: string
  rootName: string
  entries: Array<TreeSourceEntry>
  manifestText: string
  manifestSha256: string
  totalSize: number
  fileCount: number
  /** 1 = 清单内带全部哈希（tree-v1）；2 = 结构清单 + 哈希尾帧（tree-v2）。 */
  version: number
}

export function isDirectoryEntry(entry: TreeEntry): boolean {
  return entry.kind === 'directory'
}

/**
 * 拒绝路径穿越、绝对路径和盘符路径；规则与 macOS 端 validateTreeEntryPath 完全一致。
 */
export function validateTreeEntryPath(rawPath: string): void {
  const name = rawPath.replace(/\\/g, '/')
  if (name.length === 0 || name.startsWith('/') || name.endsWith('/')) {
    throw new Error(`目录树条目路径非法：${rawPath}`)
  }
  if (/^[A-Za-z]:/.test(name)) {
    throw new Error(`目录树条目路径非法：${rawPath}`)
  }
  if (name.length > MAX_TREE_PATH_LENGTH) {
    throw new Error('目录树条目路径过长')
  }
  if (name.indexOf('\u0000') >= 0 || /[\x00-\x1F\x7F]/.test(name)) {
    throw new Error('目录树条目路径包含非法字符')
  }
  const components = name.split('/')
  for (let index = 0; index < components.length; index += 1) {
    const component = components[index]
    if (component.length === 0 || component === '.' || component === '..') {
      throw new Error(`目录树条目路径非法：${rawPath}`)
    }
    if (component.length > 255) {
      throw new Error(`目录树条目路径非法：${rawPath}`)
    }
  }
}

/** 校验整份清单：条目数、路径安全、累计大小与重复路径。 */
export function validateTreeManifest(manifest: TreeManifest, requiresHashes: boolean = true): void {
  if (manifest.type !== 'tree_manifest' || manifest.app !== 'HMTrans') {
    throw new Error('不支持的目录树清单')
  }
  if (manifest.rootName.length === 0 || manifest.rootName.length > MAX_TREE_PATH_LENGTH) {
    throw new Error('目录树缺少根目录名称')
  }
  validateTreeEntryPath(manifest.rootName)
  if (!Number.isSafeInteger(manifest.entries.length) || manifest.entries.length > MAX_TREE_ENTRY_COUNT) {
    throw new Error('目录树条目过多')
  }
  const seen = new Set<string>()
  let total = 0
  for (let index = 0; index < manifest.entries.length; index += 1) {
    const entry = manifest.entries[index]
    validateTreeEntryPath(entry.path)
    if (seen.has(entry.path)) {
      throw new Error(`目录树存在重复条目：${entry.path}`)
    }
    seen.add(entry.path)
    if (isDirectoryEntry(entry)) {
      if (entry.size !== 0 || (entry.sha256 !== undefined && entry.sha256.length > 0)) {
        throw new Error('目录树目录条目不应携带大小或哈希')
      }
      continue
    }
    if (entry.kind !== 'file') {
      throw new Error(`目录树条目类型非法：${entry.kind}`)
    }
    if (!Number.isSafeInteger(entry.size) || entry.size < 0 || entry.size > MAX_TREE_TOTAL_BYTES) {
      throw new Error('目录树条目大小非法')
    }
    if (entry.sha256 !== undefined && entry.sha256.length > 0) {
      if (entry.sha256.length !== 64 || !/^[0-9a-fA-F]{64}$/.test(entry.sha256)) {
        throw new Error('目录树文件条目 SHA-256 格式非法')
      }
    }
    if (requiresHashes && (entry.sha256 === undefined || entry.sha256.length !== 64 || !/^[0-9a-fA-F]{64}$/.test(entry.sha256))) {
      throw new Error('目录树文件条目缺少 SHA-256')
    }
    total += entry.size
    if (!Number.isSafeInteger(total) || total > MAX_TREE_TOTAL_BYTES) {
      throw new Error('目录树总大小超过 512 GiB 上限')
    }
  }
}

/** picker URI 可能带尾部斜杠，直接字符串拼接会产生双斜杠并导致 ENOENT。 */
function joinChildPath(base: string, name: string): string {
  const trimmed = base.endsWith('/') ? base.substring(0, base.length - 1) : base
  return `${trimmed}/${name}`
}

/**
 * 防御性解码：fs.listFile 官方契约只接受应用沙箱路径，若调用方仍传入 URI 形态，
 * 先解码百分号编码段；解码失败时保持原值，让后续 fs 报错带出原始路径。
 */
function decodePickerUri(uri: string): string {
  if (uri.indexOf('%') < 0) return uri
  try {
    return decodeURIComponent(uri)
  } catch (_) {
    return uri
  }
}

/** 枚举目录并为每个文件计算 SHA-256，产出可直接发送的清单。 */
export async function buildTreeSource(
  rootPath: string,
  rootName: string,
  transferId: string,
  hashFile: (path: string) => Promise<string>,
  onProgress: (processed: number, total: number) => void = (_processed: number, _total: number): void => {}
): Promise<TreeSource> {
  validateTreeEntryPath(rootName)
  // 先做一次纯枚举：拿到条目总数，后续哈希阶段才能给出「已处理 N / 共 M」。
  const collected: Array<TreeSourceEntry> = []
  const pendingHashes: Array<number> = []
  const visit = (current: string, relative: string): void => {
    let names: Array<string>
    try {
      names = fs.listFileSync(current)
    } catch (err) {
      // 裸 ENOENT 无法定位是哪一层目录失败，先落日志带上完整路径再抛出。
      logWarn('TREE-LIST-FAIL', `parent=${current}|relative=${relative}|error=${errorText(err)}`)
      throw new Error(`无法读取文件夹内容 ${relative.length > 0 ? relative : rootName}：${errorText(err)}`)
    }
    for (let index = 0; index < names.length; index += 1) {
      const name = names[index]
      let childPath = joinChildPath(current, name)
      const childRelative = relative.length === 0 ? name : `${relative}/${name}`
      validateTreeEntryPath(childRelative)
      let stat: fs.Stat
      try {
        stat = fs.statSync(childPath)
      } catch (err) {
        // 个别 URI 形态要求子名经过百分号编码，重试一次后仍失败才报错，并带上定位信息。
        const encodedPath = joinChildPath(current, encodeURIComponent(name))
        try {
          stat = fs.statSync(encodedPath)
          childPath = encodedPath
        } catch (_) {
          logWarn('TREE-STAT-FAIL', `parent=${current}|name=${name}|error=${errorText(err)}`)
          throw new Error(`无法读取文件夹条目 ${childRelative}：${errorText(err)}`)
        }
      }
      if (stat.isSymbolicLink()) {
        // 符号链接无法在接收端安全还原，与 ZIP 分支一致直接拒绝。
        throw new Error(`文件夹包含符号链接，无法发送：${name}`)
      }
      if (stat.isDirectory()) {
        collected.push({
          entry: { path: childRelative, kind: 'directory', size: 0 },
          path: childPath,
        })
        visit(childPath, childRelative)
      } else {
        pendingHashes.push(collected.length)
        collected.push({
          entry: { path: childRelative, kind: 'file', size: stat.size },
          path: childPath,
        })
      }
    }
  }
  visit(decodePickerUri(rootPath), '')

  // 逐文件算哈希并回报进度；大目录这一步可能持续数分钟，必须让界面可见。
  // 哈希之间互不依赖，按 4 条流水线并行把磁盘与 CPU 吃满，单流 42GB 约 83 秒可压到一半以下。
  const laneCount = Math.min(4, pendingHashes.length)
  const progressState: HashProgressState = { hashed: 0 }
  const lanes: Array<Array<number>> = []
  for (let lane = 0; lane < laneCount; lane += 1) lanes.push([])
  for (let index = 0; index < pendingHashes.length; index += 1) {
    lanes[index % laneCount].push(pendingHashes[index])
  }
  const workers: Array<Promise<void>> = lanes.map((lane: Array<number>): Promise<void> =>
    (async (): Promise<void> => {
      for (let index = 0; index < lane.length; index += 1) {
        const target = collected[lane[index]]
        target.entry.sha256 = await hashFile(target.path)
        progressState.hashed += 1
        onProgress(progressState.hashed, pendingHashes.length)
      }
    })())
  await Promise.all(workers)

  // 父目录必须先于子条目，接收端才能逐级建目录。
  collected.sort((left: TreeSourceEntry, right: TreeSourceEntry): number =>
    left.entry.path < right.entry.path ? -1 : (left.entry.path > right.entry.path ? 1 : 0))

  if (collected.length > MAX_TREE_ENTRY_COUNT) {
    throw new Error('文件夹条目过多，无法发送')
  }
  let totalSize = 0
  let fileCount = 0
  for (let index = 0; index < collected.length; index += 1) {
    if (isDirectoryEntry(collected[index].entry)) continue
    totalSize += collected[index].entry.size
    fileCount += 1
  }
  if (totalSize > MAX_TREE_TOTAL_BYTES) {
    throw new Error('文件夹总大小超过 512 GiB 上限')
  }

  const manifest: TreeManifest = {
    type: 'tree_manifest',
    app: 'HMTrans',
    version: '0.2.0',
    transferId,
    rootName,
    entries: collected.map((item: TreeSourceEntry): TreeEntry => item.entry),
  }
  const manifestText = JSON.stringify(manifest)
  const manifestSha256 = hashText(manifestText)
  return { transferId, rootName, entries: collected, manifestText, manifestSha256, totalSize, fileCount, version: 1 }
}

/**
 * 只枚举结构、不预哈希的 tree-v2 清单构建。
 * 准备阶段从「复制 + 全量哈希」降为「复制 + 枚举」，哈希随发送流增量计算，
 * 首次字节前的等待不再随目录总字节数增长；断点续传重建清单也变成秒级。
 */
export async function buildStreamingTreeSource(
  rootPath: string,
  rootName: string,
  transferId: string
): Promise<TreeSource> {
  validateTreeEntryPath(rootName)
  const collected: Array<TreeSourceEntry> = []
  const visit = (current: string, relative: string): void => {
    let names: Array<string>
    try {
      names = fs.listFileSync(current)
    } catch (err) {
      logWarn('TREE-LIST-FAIL', `parent=${current}|relative=${relative}|error=${errorText(err)}`)
      throw new Error(`无法读取文件夹内容 ${relative.length > 0 ? relative : rootName}：${errorText(err)}`)
    }
    for (let index = 0; index < names.length; index += 1) {
      const name = names[index]
      const childPath = joinChildPath(current, name)
      const childRelative = relative.length === 0 ? name : `${relative}/${name}`
      validateTreeEntryPath(childRelative)
      const stat = fs.statSync(childPath)
      if (stat.isSymbolicLink()) {
        throw new Error(`文件夹包含符号链接，无法发送：${name}`)
      }
      if (stat.isDirectory()) {
        collected.push({
          entry: { path: childRelative, kind: 'directory', size: 0 },
          path: childPath,
        })
        visit(childPath, childRelative)
      } else {
        collected.push({
          entry: { path: childRelative, kind: 'file', size: stat.size },
          path: childPath,
        })
      }
    }
  }
  visit(decodePickerUri(rootPath), '')
  collected.sort((left: TreeSourceEntry, right: TreeSourceEntry): number =>
    left.entry.path < right.entry.path ? -1 : (left.entry.path > right.entry.path ? 1 : 0))
  if (collected.length > MAX_TREE_ENTRY_COUNT) {
    throw new Error('文件夹条目过多，无法发送')
  }
  let totalSize = 0
  let fileCount = 0
  for (let index = 0; index < collected.length; index += 1) {
    if (isDirectoryEntry(collected[index].entry)) continue
    totalSize += collected[index].entry.size
    fileCount += 1
  }
  if (totalSize > MAX_TREE_TOTAL_BYTES) {
    throw new Error('文件夹总大小超过 512 GiB 上限')
  }
  const manifest: TreeManifest = {
    type: 'tree_manifest',
    app: 'HMTrans',
    version: '0.2.0',
    transferId,
    rootName,
    entries: collected.map((item: TreeSourceEntry): TreeEntry => item.entry),
  }
  const manifestText = JSON.stringify(manifest)
  return {
    transferId,
    rootName,
    entries: collected,
    manifestText,
    manifestSha256: hashText(manifestText),
    totalSize,
    fileCount,
    version: 2,
  }
}

interface HashProgressState {
  hashed: number
}

/**
 * 一份清单可能服务多个目标（一次准备、多端发送），构建 ID 与目标任务 ID 不同。
 * 接收端按「清单 transferId == file_meta.transferId」校验绑定，
 * 发送前必须把清单重绑定到目标任务 ID，并同步重算清单哈希。
 */
export function rebindTreeSource(tree: TreeSource, transferId: string): TreeSource {
  if (tree.transferId === transferId) return tree
  const manifest: TreeManifest = {
    type: 'tree_manifest',
    app: 'HMTrans',
    version: '0.2.0',
    transferId,
    rootName: tree.rootName,
    entries: tree.entries.map((item: TreeSourceEntry): TreeEntry => item.entry),
  }
  const manifestText = JSON.stringify(manifest)
  return {
    transferId,
    rootName: tree.rootName,
    entries: tree.entries,
    manifestText,
    manifestSha256: hashText(manifestText),
    totalSize: tree.totalSize,
    fileCount: tree.fileCount,
    version: tree.version,
  }
}

/** 清单没有任何条目时才视为空文件夹；只含空目录的文件夹是可发送对象。 */
export function treeHasEntries(source: TreeSource): boolean {
  return source.entries.length > 0
}

export function encodeTreeManifestAck(transferId: string, accepted: boolean, reason?: string,
  resumeIndex: number = 0): TreeManifestAck {
  return { type: 'tree_manifest_ack', transferId, accepted, reason, resumeIndex }
}

export function parseTreeManifest(text: string): TreeManifest {
  try {
    return JSON.parse(text) as TreeManifest
  } catch (err) {
    throw new Error(`目录树清单解析失败：${errorText(err)}`)
  }
}

export function parseTreeManifestAck(text: string): TreeManifestAck {
  try {
    return JSON.parse(text) as TreeManifestAck
  } catch (err) {
    throw new Error(`目录树清单确认解析失败：${errorText(err)}`)
  }
}

/** tree-v2 哈希尾帧：跟在单文件字节之后，接收端按此校验刚写入的数据。 */
export function encodeTreeEntryResult(transferId: string, index: number, sha256: string,
  signature?: string): TreeEntryResult {
  const result: TreeEntryResult = { type: 'tree_entry', transferId, index, sha256 }
  if (signature !== undefined) result.signature = signature
  return result
}

/** 清单体积很小，直接在内存里算 SHA-256，不需要走文件哈希任务。 */
function hashText(text: string): string {
  const md = cryptoFramework.createMd('SHA256')
  const blob: cryptoFramework.DataBlob = { data: new Uint8Array(stringToArrayBuffer(text)) }
  md.updateSync(blob)
  return toHex(md.digestSync().data)
}
