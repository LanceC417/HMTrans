import { common } from '@kit.AbilityKit'
import { fileIo as fs, fileUri, picker } from '@kit.CoreFileKit'
import { fileShare } from '@kit.CoreFileKit'
import { errorText } from '../common/ErrorText'

/** 默认使用系统 DOWNLOAD 模式创建应用目录，失败时回退到已授权目录或应用私有目录。 */
export interface ReceiveDirectoryAccess {
  activateDownloadDirectory(context: common.UIAbilityContext): Promise<string>
  activateSavedDirectory(uri: string): Promise<string>
  persistDirectoryPermission(uri: string): Promise<void>
  ensureWritableDirectory(directory: string): void
}

class SystemReceiveDirectoryAccess implements ReceiveDirectoryAccess {
  async activateDownloadDirectory(context: common.UIAbilityContext): Promise<string> {
    const options = new picker.DocumentSaveOptions()
    options.pickerMode = picker.DocumentPickerMode.DOWNLOAD
    const selected = await new picker.DocumentViewPicker(context).save(options)
    if (selected.length === 0) throw new Error('系统下载目录未返回路径')
    return new fileUri.FileUri(selected[0]).path
  }

  async activateSavedDirectory(savedUri: string): Promise<string> {
    try {
      await fileShare.activatePermission([{ uri: savedUri,
        operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE }])
    } catch (_) {
      // 已激活或不支持重复激活时仍可继续，真正能否写入由 verify 决定。
    }
    return `${new fileUri.FileUri(savedUri).path}/HMTrans`
  }

  async persistDirectoryPermission(uri: string): Promise<void> {
    await fileShare.persistPermission([{ uri, operationMode: fileShare.OperationMode.READ_MODE |
      fileShare.OperationMode.WRITE_MODE }])
  }

  ensureWritableDirectory(directory: string): void {
    try { fs.mkdirSync(directory, true) } catch (_) {}
    const testPath = `${directory}/.hmtrans-write-test`
    let file: fs.File | undefined
    try {
      file = fs.openSync(testPath, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.READ_WRITE)
    } catch (err) {
      throw new Error(`接收目录不可写：${errorText(err)}`)
    } finally {
      if (file) try { fs.closeSync(file) } catch (_) {}
      try { fs.unlinkSync(testPath) } catch (_) {}
    }
  }
}

export class ReceiveDirectoryService {
  private publicDirectory: boolean = false
  private access: ReceiveDirectoryAccess

  constructor(access?: ReceiveDirectoryAccess) {
    this.access = access ?? new SystemReceiveDirectoryAccess()
  }

  /** 系统应用目录优先；其次使用用户授权目录，最后退回应用目录保证功能可用。 */
  async prepare(context: common.UIAbilityContext, savedUri: string = ''): Promise<string> {
    const candidates: Array<string> = []
    let lastError = ''
    try { candidates.push(await this.access.activateDownloadDirectory(context)) } catch (_) {}
    if (savedUri.length > 0) {
      try {
        const authorized = await this.access.activateSavedDirectory(savedUri)
        if (authorized.length > 0) candidates.push(authorized)
      } catch (err) {
        lastError = errorText(err)
      }
    }
    const privateDirectory = `${context.filesDir}/HMTrans/Received`
    candidates.push(privateDirectory)

    for (const candidate of candidates) {
      // 目录已存在时 mkdir 会抛 File exists，不能据此判定不可用；
      // 唯一判据是 verify 的真实写入探测。
      try {
        this.access.ensureWritableDirectory(candidate)
        this.publicDirectory = candidate !== privateDirectory
        return candidate
      } catch (err) {
        lastError = errorText(err)
      }
    }
    throw new Error(`接收目录准备失败：${lastError}`)
  }

  /** 设置页用它区分文件管理器可见目录与应用内兜底目录。 */
  usesPublicDownloadDirectory(): boolean {
    return this.publicDirectory
  }

  /**
   * 让用户挑选接收目录并持久化授权，返回目录 URI。
   * 调用方负责保存 URI，下次启动交给 prepare 激活。
   */
  async chooseDirectory(context: common.UIAbilityContext): Promise<string> {
    const documentPicker = new picker.DocumentViewPicker(context)
    const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions()
    options.selectMode = picker.DocumentSelectMode.FOLDER
    options.maxSelectNumber = 1
    const selected = await documentPicker.select(options)
    if (selected.length === 0) throw new Error('未选择目录')
    const uri = selected[0]
    await this.access.persistDirectoryPermission(uri)
    return uri
  }

  verify(directory: string): void {
    this.access.ensureWritableDirectory(directory)
  }
}
