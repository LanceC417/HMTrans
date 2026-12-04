import { common } from '@kit.AbilityKit'
import { taskpool } from '@kit.ArkTS'
import { zlib } from '@kit.BasicServicesKit'
import { fileIo as fs, fileUri } from '@kit.CoreFileKit'
import { fileNameFromUri, fileTypeLabel } from '../common/Formatters'
import { errorText } from '../common/ErrorText'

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
}

export interface ArchiveDirectorySummary {
  size: number
  count: number
}

export interface ArchiveStorage {
  ensureDirectory(path: string): void
  isDirectory(uri: string): boolean
  fileSize(path: string): number
  copyDirectory(sourceUri: string, destinationPath: string): Promise<void>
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

  async copyDirectory(sourceUri: string, destinationPath: string): Promise<void> {
    await fs.copy(sourceUri, fileUri.getUriFromPath(destinationPath))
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

  constructor(storage?: ArchiveStorage) {
    this.storage = storage ?? new SystemArchiveStorage()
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
    try { fs.unlinkSync(source.uri) } catch (_) {}
    const parent = source.uri.substring(0, source.uri.lastIndexOf('/'))
    try { if (fs.listFileSync(parent).length === 0) fs.rmdirSync(parent) } catch (_) {}
  }

  /** 网络传输开始前，将 Picker 内容复制到应用私有存储。 */
  async prepare(uri: string, context: common.UIAbilityContext, transferId: string): Promise<SendableSource> {
    const appRoot = `${context.filesDir}/HMTrans`
    const stagingRoot = `${appRoot}/Staging`
    this.storage.ensureDirectory(appRoot)
    this.storage.ensureDirectory(stagingRoot)
    if (!this.storage.isDirectory(uri)) {
      const displayName = this.safeFileName(fileNameFromUri(uri))
      const sourcesRoot = `${stagingRoot}/Sources`
      const transferRoot = `${sourcesRoot}/${transferId}`
      this.storage.ensureDirectory(sourcesRoot)
      this.storage.ensureDirectory(transferRoot)
      const stagedPath = `${transferRoot}/${displayName}`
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
      try {
        await this.storage.copyDirectory(uri, transferRoot)
      } catch (err) {
        throw new Error(`Unable to stage selected folder: ${errorText(err)}`)
      }
      const sourceSummary = await this.directorySummary(stagedDirectory)
      if (sourceSummary.count === 0) throw new Error('所选文件夹为空，无法发送')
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

  private safeFileName(name: string): string {
    const sanitized = name.replace(/[\\/:*?"<>|]/g, '_').trim()
    if (sanitized.length === 0 || sanitized === '.' || sanitized === '..') {
      return `HMTrans-${Date.now()}`
    }
    return sanitized
  }

}
