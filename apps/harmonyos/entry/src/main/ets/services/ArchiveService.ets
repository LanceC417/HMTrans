import { common } from '@kit.AbilityKit'
import { taskpool } from '@kit.ArkTS'
import { zlib } from '@kit.BasicServicesKit'
import { fileIo as fs, fileUri } from '@kit.CoreFileKit'
import { fileNameFromUri, fileTypeLabel } from '../common/Formatters'
import { errorText } from '../common/ErrorText'
import { basenameForLog, logFlow } from '../common/TransferLog'
import { buildStreamingTreeSource, buildTreeSource, treeHasEntries, TreeSource } from './TreeProtocol'
import { sha256FileAsync } from './FileHashService'

export interface SendableSource {
  uri: string
  originalUri: string
  displayName: string
  isArchive: boolean
  fileSize: number
  fileType: string
  stagingOwned: boolean
  sourceSize: number
  sourceFileCount: number
  /**
   * 目录树直传源。对端支持 tree 时优先使用它，载荷不再是 zip。
   * 复用暂存目录里的副本，因此不再需要 copy + compress 两遍读写。
   */
  tree?: TreeSource
}

export interface ArchiveDirectorySummary {
  size: number
  count: number
}

/** 与 buildTreeSource 相同的函数签名；测试可注入替身。 */
export type TreeBuildFn = (rootPath: string, rootName: string, transferId: string,
  hashFile: (path: string) => Promise<string>,
  onProgress?: (processed: number, total: number) => void) => Promise<TreeSource>

interface HashCacheEntry {
  key: string
  sha256: string
}

/** 文件内容未变化时复用上一次的 SHA-256，避免 40GB 目录每次重算。 */
class HashCache {
  private path: string
  private entries: Map<string, string> = new Map()
  private loaded: boolean = false

  constructor(path: string) {
    this.path = path
  }

  private load(): void {
    if (this.loaded) return
    this.loaded = true
    try {
      const raw = fs.readTextSync(this.path)
      const list = JSON.parse(raw) as Array<HashCacheEntry>
      for (let index = 0; index < list.length; index += 1) {
        const item = list[index]
        if (item.key.length > 0 && item.sha256.length === 64) this.entries.set(item.key, item.sha256)
      }
    } catch (_) {
      // 缓存损坏时退回全量哈希，不影响发送。
    }
  }

  async hash(uri: string): Promise<string> {
    this.load()
    try {
      const stat = fs.statSync(uri)
      const key = `${uri}|${stat.size}|${stat.mtime}`
      const cached = this.entries.get(key)
      if (cached !== undefined) return cached
      const digest = await sha256FileAsync(uri)
      this.entries.set(key, digest)
      return digest
    } catch (_) {
      return await sha256FileAsync(uri)
    }
  }

  save(): void {
    let file: fs.File | undefined
    try {
      file = fs.openSync(this.path, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.READ_WRITE)
      const list: Array<HashCacheEntry> = []
      this.entries.forEach((sha256: string, key: string) => list.push({ key, sha256 }))
      fs.writeSync(file.fd, JSON.stringify(list))
    } catch (_) {
      // 缓存写入失败只影响下次优化，不影响本次传输。
    } finally {
      if (file) {
        try { fs.closeSync(file) } catch (_) {}
      }
    }
  }
}

export interface ArchiveStorage {
  ensureDirectory(path: string): void
  isDirectory(uri: string): boolean
  fileSize(path: string): number
  copyDirectory(sourceUri: string, destinationPath: string,
    onProgress?: (processed: number, total: number) => void): Promise<void>
  summarizeDirectory(path: string): Promise<ArchiveDirectorySummary>
  compressDirectory(sourcePath: string, archivePath: string): Promise<void>
  removeDirectory(path: string): void
}

class SystemArchiveStorage implements ArchiveStorage {
  ensureDirectory(path: string): void {
    try { fs.mkdirSync(path) } catch (_) {}
  }

  isDirectory(uri: string): boolean {
    try { return fs.statSync(uri).isDirectory() } catch (_) { return false }
  }

  fileSize(path: string): number {
    try { return fs.statSync(path).size } catch (_) { return 0 }
  }

  async copyDirectory(sourceUri: string, destinationPath: string,
    onProgress?: (processed: number, total: number) => void): Promise<void> {
    const options: fs.CopyOptions = {}
    if (onProgress) {
      // 系统复制进度回调让「准备中」不再是一个没有反馈的黑箱。
      options.progressListener = (progress: fs.Progress): void => {
        onProgress(progress.processedSize, progress.totalSize)
      }
    }
    await fs.copy(sourceUri, fileUri.getUriFromPath(destinationPath), options)
  }

  async summarizeDirectory(path: string): Promise<ArchiveDirectorySummary> {
    const values = await taskpool.execute(directorySummaryTask, path) as Array<number>
    return { size: values[0] ?? 0, count: values[1] ?? 0 }
  }

  async compressDirectory(sourcePath: string, archivePath: string): Promise<void> {
    await zlib.compressFile(sourcePath, archivePath, {
      level: zlib.CompressLevel.COMPRESS_LEVEL_DEFAULT_COMPRESSION,
      memLevel: zlib.MemLevel.MEM_LEVEL_DEFAULT,
      strategy: zlib.CompressStrategy.COMPRESS_STRATEGY_DEFAULT_STRATEGY,
    })
  }

  removeDirectory(path: string): void {
    try { fs.rmdirSync(path) } catch (_) {}
  }
}

@Concurrent
function copyPickerSourceTask(sourcePath: string, temporaryPath: string, stagedPath: string): void {
  let source: fs.File | undefined
  let target: fs.File | undefined
  try {
    try { fs.unlinkSync(temporaryPath) } catch (_) {}
    source = fs.openSync(sourcePath, fs.OpenMode.READ_ONLY)
    target = fs.openSync(temporaryPath, fs.OpenMode.WRITE_ONLY | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
    fs.copyFileSync(source.fd, target.fd)
    fs.closeSync(target); target = undefined
    fs.closeSync(source); source = undefined
    try { fs.unlinkSync(stagedPath) } catch (_) {}
    fs.renameSync(temporaryPath, stagedPath)
  } catch (_) {
    throw new Error('Unable to copy selected file into staging storage')
  } finally {
    if (target) try { fs.closeSync(target) } catch (_) {}
    if (source) try { fs.closeSync(source) } catch (_) {}
  }
}

@Concurrent
function directorySummaryTask(root: string): Array<number> {
  let size = 0
  let count = 0
  const visit = (path: string): void => {
    fs.listFileSync(path).forEach((name: string) => {
      const child = `${path}/${name}`
      const stat = fs.statSync(child)
      if (stat.isDirectory()) visit(child)
      else { count += 1; size += stat.size }
    })
  }
  visit(root)
  return [size, count]
}

export class ArchiveService {
  private storage: ArchiveStorage
  private treeBuilder: TreeBuildFn
  /** 跨任务复用的内容哈希缓存：去重比对时未变化的文件不必重新读取。 */
  private hashCache?: HashCache

  /**
   * 供目录树去重复用：按「路径 + 大小 + mtime」命中缓存，未变化文件直接返回上次摘要。
   * 首次发送时缓存为空，行为与直接哈希一致。
   */
  async hashFileCached(path: string): Promise<string> {
    if (!this.hashCache) return await sha256FileAsync(path)
    return await this.hashCache.hash(path)
  }

  /** 准备阶段结束后落盘哈希缓存，供下次同一文件夹去重/续传复用。 */
  saveHashCache(): void {
    this.hashCache?.save()
  }

  constructor(storage?: ArchiveStorage, treeBuilder?: TreeBuildFn) {
    this.storage = storage ?? new SystemArchiveStorage()
    this.treeBuilder = treeBuilder ?? buildTreeSource
  }

  /** 只有私有暂存副本仍存在时，发送任务才具备续传条件。 */
  sourceExists(path: string | undefined): boolean {
    if (!path || path.length === 0) return false
    try {
      return fs.accessSync(path)
    } catch (_) {
      return false
    }
  }

  isDirectory(uri: string): boolean {
    return this.storage.isDirectory(uri)
  }

  removePrepared(source: SendableSource): void {
    // 目录树源的暂存路径是目录，必须递归清理；zip 与单文件仍是单文件删除。
    if (source.tree !== undefined) {
      this.removeRecursively(source.uri)
      return
    }
    try { fs.unlinkSync(source.uri) } catch (_) {}
    const parent = source.uri.substring(0, source.uri.lastIndexOf('/'))
    try { if (fs.listFileSync(parent).length === 0) fs.rmdirSync(parent) } catch (_) {}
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

  /**
   * 网络传输开始前，将 Picker 内容复制到应用私有存储。
   * 对端声明支持目录树直传时，文件夹只复制不压缩，直接产出清单。
   */
  async prepare(uri: string, context: common.UIAbilityContext, transferId: string,
    preferTree: boolean = false,
    onProgress: (status: string) => void = (_status: string): void => {},
    streamingTree: boolean = true): Promise<SendableSource> {
    const prepareStartedAt = Date.now()
    logFlow('PREP-BEGIN', `transferId=${transferId}|name=${basenameForLog(fileNameFromUri(uri))}|preferTree=${preferTree}|isDirectory=${this.storage.isDirectory(uri)}`)
    const appRoot = `${context.filesDir}/HMTrans`
    const stagingRoot = `${appRoot}/Staging`
    this.storage.ensureDirectory(appRoot)
    this.storage.ensureDirectory(stagingRoot)
    // 单一缓存实例：prepare 与后续去重哈希共用，避免重复读盘。
    this.hashCache = new HashCache(`${stagingRoot}/HashCache.json`)
    if (!this.storage.isDirectory(uri)) {
      const displayName = this.safeFileName(fileNameFromUri(uri))
      const sourcesRoot = `${stagingRoot}/Sources`
      const transferRoot = `${sourcesRoot}/${transferId}`
      this.storage.ensureDirectory(sourcesRoot)
      this.storage.ensureDirectory(transferRoot)
      const stagedPath = `${transferRoot}/${displayName}`
      onProgress('正在读取所选文件')
      await this.copyPickerSource(uri, stagedPath)
      return {
        uri: stagedPath,
        originalUri: uri,
        displayName,
        isArchive: false,
        fileSize: this.storage.fileSize(stagedPath),
        fileType: fileTypeLabel(displayName),
        stagingOwned: true,
        sourceSize: this.storage.fileSize(stagedPath),
        sourceFileCount: 1,
      }
    }

    const archiveDir = `${stagingRoot}/Archives`
    const baseName = this.safeFileName(fileNameFromUri(uri))
    const sourcesRoot = `${stagingRoot}/Sources`
    const transferRoot = `${sourcesRoot}/${transferId}`
    const stagedDirectory = `${transferRoot}/${baseName}`
    const archivePath = `${archiveDir}/${transferId}-${baseName}.zip`
    this.storage.ensureDirectory(sourcesRoot)
    this.storage.ensureDirectory(transferRoot)
    try {
      if (preferTree) {
        // Picker 目录 URI 无法被三方应用直接枚举：fs.listFile 官方契约只接受应用沙箱路径
        // （stat 类接口自 API 22 才支持 URI），fileAccess 又仅限系统应用。官方支持的唯一
        // 内容获取方式是 fs.copy 把整个目录复制进沙箱，再对真实路径枚举清单。
        onProgress('正在准备文件夹（系统需复制一次）')
        const copyStartedAt = Date.now()
        logFlow('PREP-COPY-START', `transferId=${transferId}|destination=${basenameForLog(transferRoot)}|kind=tree`)
        let lastCopyPercent = -1
        try {
          await this.storage.copyDirectory(uri, transferRoot, (processed: number, total: number): void => {
            if (total <= 0) return
            const percent = Math.floor(processed * 100 / total)
            if (percent === lastCopyPercent) return
            lastCopyPercent = percent
            // HarmonyOS 官方契约下三方应用不能枚举 Picker 目录 URI，必须整目录复制进沙箱
            // 才能生成清单。这一步在 UI 上必须讲清楚原因，否则用户会以为程序在无意义地复制。
            onProgress(`正在准备文件夹（系统需复制一次） ${percent}%`)
          })
        } catch (err) {
          throw new Error(`Unable to stage selected folder: ${errorText(err)}`)
        }
        logFlow('PREP-COPY-END', `transferId=${transferId}|elapsed=${Date.now() - copyStartedAt}`)

        onProgress('正在读取目录结构')
        const treeBuildStartedAt = Date.now()
        logFlow('PREP-TREE-BUILD-START', `transferId=${transferId}|root=${basenameForLog(stagedDirectory)}|streaming=${streamingTree}`)
        let tree: TreeSource
        if (streamingTree) {
          // tree-v2：只枚举结构，SHA-256 随发送流增量计算，准备阶段不再读取任何文件内容。
          tree = await buildStreamingTreeSource(stagedDirectory, baseName, transferId)
        } else {
          const hashCache = this.hashCache ?? new HashCache(`${stagingRoot}/HashCache.json`)
          tree = await this.treeBuilder(stagedDirectory, baseName, transferId,
            (path: string): Promise<string> => hashCache.hash(path),
            (processed: number, total: number) => {
              // 大目录逐文件哈希可能持续数分钟，必须把进度如实告诉用户。
              if (processed === total || processed % 100 === 0) {
                logFlow('PREP-HASH-PROGRESS', `transferId=${transferId}|processed=${processed}|total=${total}|elapsed=${Date.now() - treeBuildStartedAt}`)
              }
              onProgress(total > 0 ? `正在计算校验值 ${processed}/${total} 个文件` : '正在计算校验值')
            })
          hashCache.save()
        }
        logFlow('PREP-TREE-BUILD-END', `transferId=${transferId}|entries=${tree.entries.length}|files=${tree.fileCount}|bytes=${tree.totalSize}|version=${tree.version}|elapsed=${Date.now() - treeBuildStartedAt}`)
        if (!treeHasEntries(tree)) throw new Error('所选文件夹为空，无法发送')
        onProgress(`已准备 ${tree.fileCount} 个文件，即将开始传输`)
        logFlow('PREP-END', `transferId=${transferId}|kind=tree-staged|files=${tree.fileCount}|elapsed=${Date.now() - prepareStartedAt}`)
        return {
          uri: stagedDirectory,
          originalUri: uri,
          displayName: baseName,
          isArchive: false,
          fileSize: tree.totalSize,
          fileType: '文件夹',
          stagingOwned: true,
          sourceSize: tree.totalSize,
          sourceFileCount: tree.fileCount,
          tree,
        }
      }

      onProgress('正在准备文件夹（系统需复制一次）')
      const copyStartedAt = Date.now()
      logFlow('PREP-COPY-START', `transferId=${transferId}|destination=${basenameForLog(transferRoot)}`)
      try {
        await this.storage.copyDirectory(uri, transferRoot)
      } catch (err) {
        throw new Error(`Unable to stage selected folder: ${errorText(err)}`)
      }
      logFlow('PREP-COPY-END', `transferId=${transferId}|elapsed=${Date.now() - copyStartedAt}`)

      const sourceSummary = await this.directorySummary(stagedDirectory)
      if (sourceSummary.count === 0) throw new Error('所选文件夹为空，无法发送')
      onProgress('正在压缩文件夹')
      this.storage.ensureDirectory(archiveDir)
      try {
        await this.storage.compressDirectory(stagedDirectory, archivePath)
      } catch (err) {
        throw new Error(`Unable to compress folder: ${errorText(err)}`)
      }
      this.storage.removeDirectory(transferRoot)
      return {
        uri: archivePath,
        originalUri: uri,
        // 归档只是内部载荷，界面和历史记录仍保留文件夹语义。
        displayName: baseName,
        isArchive: true,
        fileSize: this.storage.fileSize(archivePath),
        fileType: '文件夹',
        stagingOwned: true,
        sourceSize: sourceSummary.size,
        sourceFileCount: sourceSummary.count,
      }
    } catch (err) {
      this.storage.removeDirectory(transferRoot)
      this.storage.removeDirectory(archivePath)
      logFlow('PREP-FAIL', `transferId=${transferId}|error=${errorText(err)}|elapsed=${Date.now() - prepareStartedAt}`)
      throw err instanceof Error ? err : new Error(errorText(err))
    }
  }

  /** 从持久化任务重建发送源，无需重新打开 Picker URI。 */
  restore(stagingPath: string, originalUri: string | undefined, displayName: string,
    fileSize: number, fileType: string, sourceSize?: number, sourceFileCount?: number): SendableSource {
    if (!this.sourceExists(stagingPath)) {
      throw new Error('Persistent staging source is missing')
    }
    const actualSize = this.storage.fileSize(stagingPath)
    return {
      uri: stagingPath,
      originalUri: originalUri ?? stagingPath,
      displayName,
      isArchive: fileType === '文件夹' || stagingPath.toLowerCase().endsWith('.zip'),
      fileSize: actualSize,
      fileType,
      stagingOwned: true,
      sourceSize: sourceSize ?? actualSize,
      sourceFileCount: sourceFileCount ?? (fileType === '文件夹' ? 0 : 1),
    }
  }

  /**
   * 从持久化任务重建目录树源。暂存目录里保留的是完整副本，
   * 因此重建清单即可续传，无需重新打开 Picker URI。
   * 复用 prepare 阶段的哈希缓存：42GB 全量重算要一分多钟，缓存命中后秒级完成，
   * 「等待重连」后的自动续传不再让用户干等。
   */
  async restoreTree(stagingPath: string, originalUri: string | undefined, displayName: string,
    transferId: string, streamingTree: boolean = true): Promise<SendableSource> {
    if (!this.sourceExists(stagingPath)) {
      throw new Error('Persistent staging source is missing')
    }
    let tree: TreeSource
    if (streamingTree) {
      // tree-v2 重建清单只枚举目录，断点续传不再重读几十 GB 计算哈希。
      tree = await buildStreamingTreeSource(stagingPath, displayName, transferId)
    } else {
      const marker = stagingPath.indexOf('/HMTrans/')
      const hashCache = marker >= 0 ?
        new HashCache(`${stagingPath.substring(0, marker)}/HMTrans/Staging/HashCache.json`) : undefined
      tree = await buildTreeSource(stagingPath, displayName, transferId,
        (path: string): Promise<string> => hashCache ? hashCache.hash(path) : sha256FileAsync(path))
      hashCache?.save()
    }
    if (this.hashCache === undefined) {
      const marker = stagingPath.indexOf('/HMTrans/')
      if (marker >= 0) {
        this.hashCache = new HashCache(`${stagingPath.substring(0, marker)}/HMTrans/Staging/HashCache.json`)
      }
    }
    if (!treeHasEntries(tree)) throw new Error('所选文件夹为空，无法发送')
    return {
      uri: stagingPath,
      originalUri: originalUri ?? stagingPath,
      displayName,
      isArchive: false,
      fileSize: tree.totalSize,
      fileType: '文件夹',
      stagingOwned: true,
      sourceSize: tree.totalSize,
      sourceFileCount: tree.fileCount,
      tree,
    }
  }

  private async directorySummary(root: string): Promise<ArchiveDirectorySummary> {
    try {
      return await this.storage.summarizeDirectory(root)
    } catch (err) {
      throw new Error(`Unable to inspect selected folder: ${errorText(err)}`)
    }
  }

  /**
   * Picker 关闭或应用重启后，Picker URI 可能失去授权。
   * 在授权有效时打开 URI 并通过文件描述符复制，网络与续传逻辑即可使用普通的应用私有路径。
   */
  private async copyPickerSource(uri: string, stagedPath: string): Promise<void> {
    const temporaryPath = `${stagedPath}.copying`
    try {
      await taskpool.execute(copyPickerSourceTask, uri, temporaryPath, stagedPath)
    } catch (err) {
      try { fs.unlinkSync(temporaryPath) } catch (_) {}
      throw new Error(`Unable to persist selected file: ${errorText(err)}`)
    }
  }

  public safeFileName(name: string): string {
    let sanitized = name.replace(/[\\/:*?\"<>|]/g, '_').trim()
    sanitized = sanitized.replace(/[\x00-\x1F\x7F]/g, '_')
    if (sanitized.length === 0 || sanitized === '.' || sanitized === '..') {
      return `HMTrans-${Date.now()}`
    }
    if (sanitized.length > 255) sanitized = sanitized.substring(0, 255)
    return sanitized
  }

}
