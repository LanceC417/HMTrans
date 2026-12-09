import { common, wantAgent } from '@kit.AbilityKit'
import { backgroundTaskManager } from '@kit.BackgroundTasksKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { notificationManager } from '@kit.NotificationKit'
import { errorText } from '../common/ErrorText'
import { formatBytes } from '../common/Formatters'
import { logFlow, logWarn } from '../common/TransferLog'
import { TransferDirection, TransferState } from '../models/TransferListItem'

/** 进度通知的稳定 ID：更新与取消必须使用同一 ID，否则会留下无法关闭的旧卡片。 */
const TRANSFER_NOTIFICATION_ID: number = 51888
/**
 * 通知右上角跳转与两个按钮的 WantAgent requestCode 必须互不相同，
 * 否则系统会把不同的点击意图折叠成同一个 PendingIntent。
 */
const NOTIFICATION_OPEN_REQUEST_CODE: number = 51880
const PAUSE_ACTION_REQUEST_CODE: number = 51881
const CANCEL_ACTION_REQUEST_CODE: number = 51882

/**
 * 系统内置的上传/下载进度条模板名。
 * 依据：NotificationTemplate（notification/notificationTemplate.d.ts:31-54，API 8 起），
 * 以及本地文档「开发指南/Notification_Kit_用户通知服务/发布通知/发布进度条类型通知/progress-bar-notification」。
 * 第三方应用不能创建 NotificationSystemLiveViewContent（notificationContent.d.ts:504-511），
 * 也拿不到 NotificationContent.progress（同文件 267-272 只属于系统实况窗模板），
 * 因此 downloadTemplate 模板是当前 API 23 下唯一可用的通知进度条能力。
 */
const DOWNLOAD_TEMPLATE_NAME: string = 'downloadTemplate'

/** 进度通知节流：至少间隔 1 秒，或百分比变化达到 1 个点。 */
const NOTIFICATION_MIN_INTERVAL_MS: number = 1000
const NOTIFICATION_MIN_PROGRESS_DELTA: number = 1
/** 只有「等待重连」时也保活连续任务，但最多 10 分钟，避免长期占用系统后台额度。 */
const WAITING_KEEPALIVE_LIMIT_MS: number = 10 * 60 * 1000
/** 连续任务启动失败后的冷却时间，避免每秒进度回调都重复申请一次。 */
const START_FAILURE_BACKOFF_MS: number = 15000
/** 主动 stopBackgroundRunning 后短时间内忽略系统取消回调，避免把主动停止误判成被系统取消。 */
const INTENTIONAL_STOP_GRACE_MS: number = 2000
/** 系统取消连续任务后的重试策略：800ms 后重试；同一窗口内连续超过 2 次则停止自动重试。 */
const CANCEL_RETRY_DELAY_MS: number = 800
const SYSTEM_CANCEL_STREAK_WINDOW_MS: number = 2 * 60 * 1000
const MAX_SYSTEM_CANCEL_RETRIES: number = 2
const NOTIFICATION_TITLE_MAX_CHARS: number = 48
const NOTIFICATION_NAME_MAX_CHARS: number = 64
const PROGRESS_SAMPLE_CACHE_LIMIT: number = 64
/** requestEnableNotification 在用户拒绝/关闭通知时返回的错误码（1600004 - Notification disabled）。 */
const NOTIFICATION_PERMISSION_REFUSED_CODE: number = 1600004

/**
 * 通知授权状态是进程级共享缓存：EntryAbility（应用回到前台/冷启动）和页面里的服务实例
 * 读写的是同一份状态，避免每个调用点各弹一次授权框。
 *
 * 依据：本地文档「请求通知授权/notification-enable」与 @ohos.notificationManager.d.ts：
 * - isNotificationEnabled(): Promise<boolean>（501-520 行，API 11 起）查询真实授权状态；
 * - requestEnableNotification(context: UIAbilityContext): Promise<void>（752-799 行，API 10 起）
 *   拉起系统授权框，必须在 UI 加载完成后调用，且同一进程/安装内只会真正弹窗一次；
 * - 该接口成功后并不代表用户已允许（FAQ「requestEnableNotification接口申请通知权限的机制」），
 *   必须重新 isNotificationEnabled() 才能得到真实结果；
 * - 用户拒绝后再次申请只能通过 notificationManager.openNotificationSettingsWithResult()（940 行）
 *   拉起通知管理半模态弹窗，当前不在传输流程里主动调用，留给设置页入口。
 */
let notificationPermissionChecked: boolean = false
let notificationPermissionGranted: boolean = false
let notificationPermissionRequested: boolean = false

/**
 * 进程内长时任务（DATA_TRANSFER 连续任务）是否持有。
 * 由本服务在申请/释放/被系统取消时维护，EntryAbility.onBackground 用它决定是否还需要申请
 * 短时任务：长时任务持有期间进程不会被挂起，重复申请短时任务只会消耗当天配额。
 */
let continuousTaskRunning: boolean = false

/** 供 EntryAbility 判断长时任务是否已经在保活，避免无意义的短时任务申请。 */
export function isContinuousTaskRunning(): boolean {
  return continuousTaskRunning
}

/**
 * 查询并（必要时）申请通知授权。返回值只作为诊断信息，任何调用方都不能因未授权中断传输。
 *
 * @param allowRequest true 时才可能拉起系统授权框；EntryAbility 回到前台只查询、不弹框。
 * 失败路径全部收敛为日志 + false，不向调用方抛异常。
 */
export async function ensureNotificationPermissionAvailable(context: common.UIAbilityContext,
  allowRequest: boolean): Promise<boolean> {
  try {
    const enabled: boolean = await notificationManager.isNotificationEnabled()
    notificationPermissionChecked = true
    notificationPermissionGranted = enabled
    if (enabled) {
      logFlow('NOTIFY-PERM', 'enabled=true')
      return true
    }
    if (!allowRequest) {
      logFlow('NOTIFY-PERM', 'enabled=false|requestSkipped=true')
      return false
    }
    // 同一进程只真正申请一次：系统授权框被拒后不会再次弹出，重复调用只会白白失败。
    if (notificationPermissionRequested) {
      logFlow('NOTIFY-PERM', 'enabled=false|alreadyRequested=true')
      return false
    }
    notificationPermissionRequested = true
    try {
      await notificationManager.requestEnableNotification(context)
    } catch (err) {
      notificationPermissionGranted = false
      const code: number = (err as BusinessError).code
      if (code === NOTIFICATION_PERMISSION_REFUSED_CODE) {
        logWarn('NOTIFY-PERM-REFUSED', `code=${code}`)
      } else {
        logWarn('NOTIFY-PERM-REQUEST-FAIL', `code=${code}|${errorText(err)}`)
      }
      // 授权被拒不影响传输；系统长时任务通知仍然存在，只是没有自定义进度卡片。
      return false
    }
    // requestEnableNotification 的返回与用户是否允许无关，必须重新查询真实状态。
    try {
      const granted: boolean = await notificationManager.isNotificationEnabled()
      notificationPermissionGranted = granted
      logFlow('NOTIFY-PERM', `requested=true|enabled=${granted}`)
      return granted
    } catch (err) {
      logWarn('NOTIFY-PERM-RECHECK-FAIL', errorText(err))
      return false
    }
  } catch (err) {
    // 查询失败时保持「未知」状态（checked=false），发布通知时仍会尝试一次，由 publish 错误码兜底。
    notificationPermissionChecked = false
    logWarn('NOTIFY-PERM-QUERY-FAIL', errorText(err))
    return false
  }
}

/** 页面交给后台服务的最小任务快照，避免服务直接依赖 UI 模型对象。 */
export interface BackgroundTransferTaskInfo {
  id: string
  fileName: string
  peerName: string
  direction: TransferDirection
  state: TransferState
  progress: number
  fileSize: number
}

interface TransferProgressSample {
  bytes: number
  sampledAt: number
  speed: number
}

interface TransferNotificationView {
  title: string
  text: string
  taskName: string
  progressValue: number
  stateKey: string
}

/**
 * 管理 HarmonyOS 连续数据传输任务（DATA_TRANSFER）与进度通知卡片。
 *
 * 保活策略（Background Tasks Kit / 长时任务）：
 * - 只要存在「准备中/传输中/校验中」任务，或「等待重连」任务未超过 10 分钟，就持有连续任务；
 * - 仅等待重连时设置 10 分钟上限，超时立即释放连续任务并撤掉进度卡片，避免一直占用后台；
 * - 手动 begin/end 引用计数保留给投屏、续传准备等既有调用点，和任务状态驱动互不覆盖；
 * - on('continuousTaskCancel') 区分取消来源：用户删除常驻通知时按用户意图抑制，直到任务状态
 *   真正变化（新任务、等待→传输）才恢复；系统取消（低速/长时间无进度/策略回收）先 800ms
 *   重试一次，短时间内连续取消超过 2 次才抑制，避免短暂回收就让后台传输被冻结。
 *
 * 通知形态说明（用户实测只看到系统长时任务通知，看不到进度卡片）：
 * 1. 系统长时任务通知：startBackgroundRunning(DATA_TRANSFER) 成功后由系统发布，标题固定为
 *    「正在运行数据传输任务」；通知生命周期与长时任务绑定，用户删除通知时系统会自动停止长时任务
 *    （本地文档「长时任务(ArkTS)/continuous-task」）。三方应用不能定制这条通知的文案/进度：
 *    定制进度依赖 ContinuousTaskRequest.progressInfo（@ohos.resourceschedule.backgroundTaskManager.d.ts，
 *    API 26.0.1 起），本项目 compatibleSdkVersion 为 23，不能使用；删除该通知即代表用户希望停止
 *    后台传输，本服务据此进入抑制态。
 * 2. 自定义进度卡片（TRANSFER_NOTIFICATION_ID，downloadTemplate 模板）：只有本应用通知权限开启时
 *    才会展示；bm dump 的 allowEnableNotification=false 时 publish 会失败，只剩上面那条系统通知，
 *    这是「只收到系统长时任务通知」的直接原因。授权由 ensureNotificationPermission 负责：
 *    首次出现活动任务时申请一次，用户拒绝后不再弹框，传输/校验照常进行。
 * 3. 顶部胶囊/实况窗：需要 Live View Kit + AGC 开通「实况窗服务」权益，并发布
 *    NotificationSystemLiveViewContent 等系统实况窗模板；当前未开通，不接入，也不调用任何未开放/私有接口。
 *    将来接入时替换 buildNotificationView/publishNotification 的实现即可，系统槽位与保活逻辑不变。
 *
 * 锁屏说明：
 * - 通知渠道槽位 SOCIAL_COMMUNICATION 支持在锁屏显示（本地文档「管理通知渠道/notification-slot」
 *   的渠道能力表：SOCIAL_COMMUNICATION 与 SERVICE_INFORMATION 的锁屏列为 Y）。
 * - NotificationSlot.lockscreenVisibility（notificationSlot.d.ts:90-97）是预留能力，SDK 注明
 *   「not supported currently」，所以不能在应用侧强制开关锁屏显示，最终取决于渠道类型、通知权限
 *   与用户在系统设置里的「锁屏通知」开关。
 */
export class BackgroundTransferService {
  /** 手动持有计数：投屏开始/结束、续传准备等遗留调用点通过 begin/end 成对增减。 */
  private manualHoldCount: number = 0
  /** 页面当前进行中的任务快照，由 syncTransferTasks 整体替换。 */
  private transferTasks: Array<BackgroundTransferTaskInfo> = []
  private enabled: boolean = true
  private running: boolean = false
  private lastStartFailureAt: number = 0
  private lastIntentionalStopAt: number = 0

  /** 连续任务申请/停止串行链，防止并发 begin/end 触发重复申请或重复停止。 */
  private backgroundChain: Promise<void> = Promise.resolve()
  /** 通知发布/取消串行链，保证最终展示状态与最后一次任务状态一致。 */
  private notificationChain: Promise<void> = Promise.resolve()

  private lastNotificationStateSignature: string = ''
  private lastNotificationProgress: number = -1
  private lastNotificationAttemptAt: number = 0
  private templateSupported?: boolean
  private contentAgent?: object
  private pauseAgent?: object
  private cancelAgent?: object

  /** 仅「等待重连」时保活的计时窗口。 */
  private waitingSince: number = 0
  private waitingExpired: boolean = false
  private waitingTimer?: number

  private progressSamples: Map<string, TransferProgressSample> = new Map()
  /** 连续任务被系统/用户取消后，记录当时的任务状态签名；状态真正变化前不自动重启。 */
  private suppressed: boolean = false
  private suppressionStateSignature: string = ''
  /** 系统取消连续任务后的短延时重试：瞬时取消要尽快恢复，连续多次取消则转入抑制。 */
  private lastSystemCancelAt: number = 0
  private systemCancelStreak: number = 0
  private cancelRetryTimer?: number
  private continuousTaskCancelRegistered: boolean = false
  private lastContext?: common.UIAbilityContext

  /** 授权查询/申请进行中的去重标记：进度回调非常密集，同一时刻只允许一个申请流程在跑。 */
  private permissionEnsureInFlight: boolean = false
  /** 未授权时只记录一次日志，避免每个进度回调都刷一条失败日志。 */
  private notificationPermissionWarned: boolean = false

  async setEnabled(enabled: boolean, context: common.UIAbilityContext): Promise<void> {
    this.enabled = enabled
    this.lastContext = context
    if (!enabled) {
      // 不重置 manualHoldCount：投屏等调用方仍持有 begin/end 配对，重新开启后要能恢复。
      this.clearCancelRetryTimer()
      this.clearWaitingTimer()
      this.waitingExpired = false
      this.waitingSince = 0
      await this.cancelNotification()
    } else {
      // 重新开启时即使没有新的进度回调，也要把进行中任务的卡片补回来。
      this.scheduleNotificationUpdate(context, true)
    }
    await this.enqueueBackgroundReconcile(context)
  }

  /**
   * 查询并（必要时）申请通知授权。失败/被拒只记录日志，绝不影响传输。
   * - 页面侧：首次出现活动任务时调用一次（allowRequest=true）；已授权时只是一次轻量查询；
   * - EntryAbility：回到前台时调用（allowRequest=false），只刷新状态，避免反复弹系统授权框；
   * - 设置页后续接入时可调用本方法主动申请（用户拒绝后需用 openNotificationSettingsWithResult 引导，
   *   见文件头 ensureNotificationPermissionAvailable 的注释）。
   */
  async ensureNotificationPermission(context: common.UIAbilityContext,
    allowRequest: boolean = true): Promise<boolean> {
    this.lastContext = context
    const granted: boolean = await ensureNotificationPermissionAvailable(context, allowRequest)
    if (granted) {
      this.notificationPermissionWarned = false
    }
    return granted
  }

  /** 遗留入口：投屏/续传准备期间手动持有连续任务。 */
  async begin(context: common.UIAbilityContext): Promise<void> {
    this.lastContext = context
    this.manualHoldCount += 1
    await this.enqueueBackgroundReconcile(context)
  }

  /** 与 begin 成对调用；引用计数归零后按任务状态决定是否真正释放。 */
  async end(context: common.UIAbilityContext): Promise<void> {
    this.lastContext = context
    this.manualHoldCount = Math.max(0, this.manualHoldCount - 1)
    await this.enqueueBackgroundReconcile(context)
  }

  /** 应用内清空任务时强制释放。 */
  async stopAll(context: common.UIAbilityContext): Promise<void> {
    this.lastContext = context
    this.manualHoldCount = 0
    this.transferTasks = []
    this.progressSamples.clear()
    this.suppressed = false
    this.suppressionStateSignature = ''
    this.systemCancelStreak = 0
    this.clearCancelRetryTimer()
    this.clearWaitingTimer()
    this.waitingExpired = false
    this.waitingSince = 0
    await this.cancelNotification()
    await this.enqueueBackgroundReconcile(context)
  }

  /**
   * 由页面在任务集合/状态/进度变化时调用。
   * tasks 只包含准备中/传输中/校验中/等待重连的任务；结束、取消、失败的任务不再传入。
   * force 用于应用启动恢复、任务终态等必须立即刷新卡片的场景。
   */
  async syncTransferTasks(context: common.UIAbilityContext, tasks: Array<BackgroundTransferTaskInfo>,
    force: boolean = false, suppressDuplicateLiveViewNotification: boolean = false): Promise<void> {
    this.lastContext = context
    const visibilityChanged = this.suppressDuplicateLiveViewNotification !== suppressDuplicateLiveViewNotification
    this.suppressDuplicateLiveViewNotification = suppressDuplicateLiveViewNotification
    this.transferTasks = tasks
    if (tasks.length > 0 && this.enabled && !notificationPermissionGranted &&
      !notificationPermissionRequested && !this.permissionEnsureInFlight) {
      // 第一次真正出现活动任务时才申请通知授权：此时用户已经进入传输流程，
      // 系统授权框不会压在冷启动的隐私确认弹窗上；失败/被拒只记日志，传输照常。
      this.permissionEnsureInFlight = true
      this.ensureNotificationPermission(context).then((): void => {
        this.permissionEnsureInFlight = false
      }).catch((err: Error): void => {
        this.permissionEnsureInFlight = false
        logWarn('NOTIFY-PERM-ENSURE-FAIL', errorText(err))
      })
    }
    if (tasks.length === 0) {
      this.progressSamples.clear()
      this.suppressed = false
      this.suppressionStateSignature = ''
      this.systemCancelStreak = 0
      this.clearCancelRetryTimer()
    }
    this.refreshWaitingWindow()
    this.scheduleNotificationUpdate(context, force || visibilityChanged)
    await this.enqueueBackgroundReconcile(context)
  }

  // MARK: - 连续任务（后台保活）

  private runningTaskCount(): number {
    let count = 0
    this.transferTasks.forEach((task: BackgroundTransferTaskInfo) => {
      if (task.state === TransferState.Preparing || task.state === TransferState.Active ||
        task.state === TransferState.Verifying) {
        count += 1
      }
    })
    return count
  }

  private waitingTaskCount(): number {
    let count = 0
    this.transferTasks.forEach((task: BackgroundTransferTaskInfo) => {
      if (task.state === TransferState.Waiting) count += 1
    })
    return count
  }

  private shouldRunBackground(): boolean {
    if (!this.enabled) return false
    if (this.manualHoldCount > 0) return true
    if (this.runningTaskCount() > 0) return true
    if (this.waitingTaskCount() > 0 && !this.waitingExpired) return true
    return false
  }

  /**
   * 连续任务被取消后，只有任务状态签名变化（例如等待→传输、出现新任务）才允许重新申请。
   * 单纯进度更新不改变签名，避免和用户删除通知的动作对抗。
   */
  private canArmBackground(): boolean {
    if (!this.suppressed) return true
    if (this.manualHoldCount > 0) {
      // 投屏等手动持有与传输通知无关，不能被传输卡片被删事件一并压制。
      this.suppressed = false
      this.suppressionStateSignature = ''
      return true
    }
    if (this.taskStateSignature() === this.suppressionStateSignature) return false
    this.suppressed = false
    this.suppressionStateSignature = ''
    return true
  }

  private taskStateSignature(): string {
    const parts: Array<string> = []
    this.transferTasks.forEach((task: BackgroundTransferTaskInfo) => {
      parts.push(`${task.id}:${task.state}`)
    })
    return parts.join('|')
  }

  private enqueueBackgroundReconcile(context: common.UIAbilityContext): Promise<void> {
    const next: Promise<void> = this.backgroundChain.then((): Promise<void> => this.applyBackgroundState(context))
    this.backgroundChain = next.then((): void => {}, (): void => {})
    return next
  }

  private async applyBackgroundState(context: common.UIAbilityContext): Promise<void> {
    const shouldRun = this.shouldRunBackground() && this.canArmBackground()
    if (shouldRun) {
      if (this.running) {
        this.registerContinuousTaskCancelListener()
        return
      }
      if (Date.now() - this.lastStartFailureAt < START_FAILURE_BACKOFF_MS) {
        return
      }
      try {
        const agent = await this.openAppAgent(context)
        await backgroundTaskManager.startBackgroundRunning(context,
          backgroundTaskManager.BackgroundMode.DATA_TRANSFER, agent)
        this.running = true
        // 同步给 EntryAbility：长时任务持有期间进程不会被挂起，不需要再申请短时任务。
        continuousTaskRunning = true
        this.registerContinuousTaskCancelListener()
        logFlow('BG-START', `manual=${this.manualHoldCount}|active=${this.runningTaskCount()}|waiting=${this.waitingTaskCount()}`)
      } catch (err) {
        this.running = false
        continuousTaskRunning = false
        this.lastStartFailureAt = Date.now()
        throw new Error(`后台传输保护启动失败：${errorText(err)}`)
      }
      return
    }
    if (!this.running) return
    // 主动停止：记录时间，避免把随后到达的 continuousTaskCancel 当成系统取消。
    this.lastIntentionalStopAt = Date.now()
    await backgroundTaskManager.stopBackgroundRunning(context).catch((err: Error) => {
      logWarn('BG-STOP-FAIL', errorText(err))
    })
    this.running = false
    continuousTaskRunning = false
    logFlow('BG-STOP', `manual=${this.manualHoldCount}|active=${this.runningTaskCount()}|waiting=${this.waitingTaskCount()}`)
    if (!this.shouldShowProgressNotification()) {
      await this.cancelNotification()
    }
  }

  /**
   * 监听连续任务取消。API 15 起支持（backgroundTaskManager.d.ts:1158-1184）：
   * 用户删除通知 → 抑制到任务状态变化；系统取消 → 短延时重试，连续多次才抑制。
   */
  private registerContinuousTaskCancelListener(): void {
    if (this.continuousTaskCancelRegistered) return
    try {
      backgroundTaskManager.on('continuousTaskCancel',
        (info: backgroundTaskManager.ContinuousTaskCancelInfo): void => {
          this.handleContinuousTaskCancel(info)
        })
      this.continuousTaskCancelRegistered = true
    } catch (err) {
      logWarn('BG-CANCEL-LISTEN-FAIL', errorText(err))
    }
  }

  private handleContinuousTaskCancel(info: backgroundTaskManager.ContinuousTaskCancelInfo): void {
    const wasRunning = this.running
    this.running = false
    // 系统/用户取消后进程可能随时被冻结，EntryAbility 需要重新用短时任务兜底。
    continuousTaskRunning = false
    if (Date.now() - this.lastIntentionalStopAt < INTENTIONAL_STOP_GRACE_MS) {
      // 主动停止也会回调一次；只同步 running 标记，不算“被取消”。
      return
    }
    logWarn('BG-CANCEL', `id=${info.id}|reason=${info.reason}|wasRunning=${wasRunning}`)
    if (!wasRunning) return
    const userCancelled = info.reason === backgroundTaskManager.ContinuousTaskCancelReason.USER_CANCEL ||
      info.reason === backgroundTaskManager.ContinuousTaskCancelReason.USER_CANCEL_REMOVE_NOTIFICATION
    if (userCancelled) {
      // 用户删除常驻通知即代表不希望继续后台运行：状态真正变化前不再自动申请。
      this.suppressed = true
      this.suppressionStateSignature = this.taskStateSignature()
      this.clearCancelRetryTimer()
      this.cancelNotification().catch((): void => {})
      return
    }
    // 系统取消（低速/长时间无进度/策略回收）：短暂重试一次，避免传输在后台被冻结。
    const now = Date.now()
    this.systemCancelStreak = now - this.lastSystemCancelAt < SYSTEM_CANCEL_STREAK_WINDOW_MS ?
      this.systemCancelStreak + 1 : 1
    this.lastSystemCancelAt = now
    if (this.systemCancelStreak > MAX_SYSTEM_CANCEL_RETRIES) {
      logWarn('BG-CANCEL-SUPPRESS', `streak=${this.systemCancelStreak}`)
      this.suppressed = true
      this.suppressionStateSignature = this.taskStateSignature()
      this.clearCancelRetryTimer()
      this.cancelNotification().catch((): void => {})
      return
    }
    this.cancelNotification().catch((): void => {})
    this.scheduleCancelRetry()
  }

  /** 系统取消后 800ms 再申请一次：瞬时回收能立刻恢复，避免应用被冻结后无法执行定时器。 */
  private scheduleCancelRetry(): void {
    this.clearCancelRetryTimer()
    this.cancelRetryTimer = setTimeout(() => {
      this.cancelRetryTimer = undefined
      const context = this.lastContext
      if (!context) return
      this.enqueueBackgroundReconcile(context).catch((err: Error) => {
        logWarn('BG-CANCEL-RETRY-FAIL', errorText(err))
      })
    }, CANCEL_RETRY_DELAY_MS)
  }

  private clearCancelRetryTimer(): void {
    if (this.cancelRetryTimer === undefined) return
    clearTimeout(this.cancelRetryTimer)
    this.cancelRetryTimer = undefined
  }

  // MARK: - 「等待重连」保活窗口

  private refreshWaitingWindow(): void {
    const activeCount = this.runningTaskCount()
    const waitingCount = this.waitingTaskCount()
    if (waitingCount === 0 || activeCount > 0) {
      this.waitingExpired = false
      this.waitingSince = 0
      this.clearWaitingTimer()
      return
    }
    if (this.waitingSince === 0) {
      this.waitingSince = Date.now()
    }
    if (this.waitingExpired) return
    const elapsed = Date.now() - this.waitingSince
    if (elapsed >= WAITING_KEEPALIVE_LIMIT_MS) {
      this.markWaitingExpired()
      return
    }
    this.armWaitingTimer(WAITING_KEEPALIVE_LIMIT_MS - elapsed)
  }

  /**
   * 连续任务持有期间进程不会被冻结，因此这个定时器可以按预期在后台触发。
   * 超时后立刻释放连续任务：只有等待重连的任务不值得继续占用后台额度。
   */
  private armWaitingTimer(delayMs: number): void {
    if (this.waitingTimer !== undefined) return
    this.waitingTimer = setTimeout(() => {
      this.waitingTimer = undefined
      this.markWaitingExpired()
    }, Math.max(delayMs, 0))
  }

  private clearWaitingTimer(): void {
    if (this.waitingTimer === undefined) return
    clearTimeout(this.waitingTimer)
    this.waitingTimer = undefined
  }

  private markWaitingExpired(): void {
    if (this.waitingExpired) return
    this.waitingExpired = true
    this.clearWaitingTimer()
    logFlow('BG-WAIT-EXPIRE', `waitingMs=${this.waitingSince > 0 ? Date.now() - this.waitingSince : 0}`)
    const context = this.lastContext
    if (!context) return
    this.cancelNotification().catch((): void => {})
    this.enqueueBackgroundReconcile(context).catch((err: Error) => {
      logWarn('BG-WAIT-EXPIRE-FAIL', errorText(err))
    })
  }

  // MARK: - 进度通知

  private suppressDuplicateLiveViewNotification: boolean = false

  private shouldShowProgressNotification(): boolean {
    if (!this.enabled || this.suppressDuplicateLiveViewNotification) return false
    if (this.runningTaskCount() > 0) return true
    return this.waitingTaskCount() > 0 && !this.waitingExpired
  }

  private scheduleNotificationUpdate(context: common.UIAbilityContext, force: boolean): void {
    if (!this.shouldShowProgressNotification()) {
      this.cancelNotification().catch((): void => {})
      return
    }
    const view = this.buildNotificationView()
    const stateSignature = `${view.stateKey}|${this.taskStateSignature()}`
    const now = Date.now()
    const stateChanged = stateSignature !== this.lastNotificationStateSignature
    const progressChanged = Math.abs(view.progressValue - this.lastNotificationProgress) >=
      NOTIFICATION_MIN_PROGRESS_DELTA
    const intervalElapsed = now - this.lastNotificationAttemptAt >= NOTIFICATION_MIN_INTERVAL_MS
    if (!force && !stateChanged && !progressChanged && !intervalElapsed) return
    this.lastNotificationAttemptAt = now
    this.lastNotificationStateSignature = stateSignature
    this.lastNotificationProgress = view.progressValue
    this.enqueueNotification(context, view)
  }

  private buildNotificationView(): TransferNotificationView {
    const activeTasks: Array<BackgroundTransferTaskInfo> = []
    const waitingTasks: Array<BackgroundTransferTaskInfo> = []
    this.transferTasks.forEach((task: BackgroundTransferTaskInfo) => {
      if (task.state === TransferState.Waiting) {
        waitingTasks.push(task)
      } else if (task.state === TransferState.Preparing || task.state === TransferState.Active ||
        task.state === TransferState.Verifying) {
        activeTasks.push(task)
      }
    })

    let title: string = 'HM互传正在传输'
    let stateKey: string = 'active'
    if (activeTasks.length === 0 && waitingTasks.length > 0) {
      title = 'HM互传等待重连'
      stateKey = 'waiting'
    } else if (activeTasks.length > 0) {
      let activeCount = 0
      let verifyingCount = 0
      activeTasks.forEach((task: BackgroundTransferTaskInfo) => {
        if (task.state === TransferState.Active) activeCount += 1
        if (task.state === TransferState.Verifying) verifyingCount += 1
      })
      if (activeCount === 0 && verifyingCount > 0 && verifyingCount === activeTasks.length) {
        title = 'HM互传校验中'
        stateKey = 'verifying'
      } else if (activeCount === 0 && verifyingCount === 0) {
        title = 'HM互传准备中'
        stateKey = 'preparing'
      }
    }

    const progressTasks: Array<BackgroundTransferTaskInfo> = activeTasks.length > 0 ? activeTasks : waitingTasks
    let totalBytes = 0
    let doneBytes = 0
    let progressSum = 0
    let speedBytes = 0
    progressTasks.forEach((task: BackgroundTransferTaskInfo) => {
      const bytes = this.taskBytes(task)
      totalBytes += task.fileSize > 0 ? task.fileSize : 0
      doneBytes += bytes
      progressSum += this.clampPercent(task.progress)
      if (activeTasks.length > 0) speedBytes += this.sampleSpeed(task, bytes)
    })
    let percent = 0
    if (totalBytes > 0) {
      percent = Math.floor(doneBytes / totalBytes * 100)
    } else if (progressTasks.length > 0) {
      percent = Math.floor(progressSum / progressTasks.length)
    }
    percent = this.clampPercent(percent)

    const primary: BackgroundTransferTaskInfo | undefined =
      progressTasks.length > 0 ? progressTasks[0] : undefined
    let taskName = primary ? primary.fileName : '传输任务'
    if (progressTasks.length > 1) taskName = `${progressTasks.length} 个任务`
    taskName = this.shorten(taskName, NOTIFICATION_NAME_MAX_CHARS)

    const segments: Array<string> = []
    if (progressTasks.length > 1) {
      segments.push(`${progressTasks.length} 个任务`)
    } else if (primary) {
      const arrow = primary.direction === TransferDirection.Sending ? '↑' : '↓'
      segments.push(`${arrow} ${taskName}`)
    }
    segments.push(`${percent}%`)
    if (totalBytes > 0) {
      segments.push(`${formatBytes(doneBytes)}/${formatBytes(totalBytes)}`)
    }
    if (speedBytes > 0) {
      segments.push(`${formatBytes(speedBytes)}/s`)
    }
    if (activeTasks.length > 0 && waitingTasks.length > 0) {
      segments.push(`${waitingTasks.length} 个等待重连`)
    }
    if (stateKey === 'waiting') {
      segments.push(primary && primary.peerName.length > 0 ? `等待 ${primary.peerName} 重连` : '等待设备重连')
    } else if (stateKey === 'verifying') {
      segments.push('正在校验')
    } else if (stateKey === 'preparing') {
      segments.push('正在准备')
    }

    return {
      title: this.shorten(title, NOTIFICATION_TITLE_MAX_CHARS),
      text: segments.join(' · '),
      taskName: taskName,
      progressValue: percent,
      stateKey: stateKey,
    }
  }

  private taskBytes(task: BackgroundTransferTaskInfo): number {
    if (task.fileSize <= 0) return 0
    return Math.floor(task.fileSize * this.clampPercent(task.progress) / 100)
  }

  private clampPercent(progress: number): number {
    if (!Number.isFinite(progress) || progress <= 0) return 0
    if (progress >= 100) return 100
    return Math.floor(progress)
  }

  private sampleSpeed(task: BackgroundTransferTaskInfo, bytes: number): number {
    const now = Date.now()
    const previous = this.progressSamples.get(task.id)
    if (!previous) {
      this.progressSamples.set(task.id, { bytes: bytes, sampledAt: now, speed: 0 })
      return 0
    }
    const elapsed = now - previous.sampledAt
    // 进度通知本来就节流在 1 秒级；窗口太短时沿用上一次速度，避免进度抖动放大成异常速度。
    if (elapsed < 250) return previous.speed
    let speed = 0
    if (bytes > previous.bytes) {
      speed = (bytes - previous.bytes) * 1000 / elapsed
    }
    this.progressSamples.set(task.id, { bytes: bytes, sampledAt: now, speed: speed })
    if (this.progressSamples.size > PROGRESS_SAMPLE_CACHE_LIMIT) {
      this.pruneProgressSamples()
    }
    return speed
  }

  private pruneProgressSamples(): void {
    const aliveIds: Array<string> = []
    this.transferTasks.forEach((task: BackgroundTransferTaskInfo) => {
      aliveIds.push(task.id)
    })
    const staleIds: Array<string> = []
    this.progressSamples.forEach((_value: TransferProgressSample, key: string) => {
      if (aliveIds.indexOf(key) < 0) staleIds.push(key)
    })
    staleIds.forEach((key: string) => {
      this.progressSamples.delete(key)
    })
  }

  private shorten(text: string, maxChars: number): string {
    if (text.length <= maxChars) return text
    return `${text.substring(0, maxChars - 1)}…`
  }

  private enqueueNotification(context: common.UIAbilityContext, view: TransferNotificationView): void {
    const next: Promise<void> = this.notificationChain.then(
      (): Promise<void> => this.publishNotification(context, view))
    this.notificationChain = next.then((): void => {}, (err: Error): void => {
      // 通知失败不能影响传输：只记录日志，进度回调照常收敛。
      logWarn('BG-NOTIFY-FAIL', errorText(err))
    })
    next.catch((): void => {})
  }

  /**
   * 发布前用同步接口确认通知授权：用户可能随时在系统设置里开关通知，
   * 异步缓存（EntryAbility/首次传输查询）只能作为兜底。查询失败按「未知」处理，仍然尝试发布。
   */
  private canPublishProgressNotification(): boolean {
    try {
      const enabled: boolean = notificationManager.isNotificationEnabledSync()
      notificationPermissionChecked = true
      notificationPermissionGranted = enabled
      if (enabled) this.notificationPermissionWarned = false
      return enabled
    } catch (err) {
      logWarn('BG-NOTIFY-PERM-QUERY-FAIL', errorText(err))
      return !notificationPermissionChecked || notificationPermissionGranted
    }
  }

  private async publishNotification(context: common.UIAbilityContext,
    view: TransferNotificationView): Promise<void> {
    if (!this.shouldShowProgressNotification()) return
    if (!this.canPublishProgressNotification()) {
      // 未授权时 publish 必定失败：只记录一次并跳过，避免每个进度回调都刷一条错误日志。
      // 系统长时任务通知仍由系统发布，传输/校验完全不受影响。
      if (!this.notificationPermissionWarned) {
        this.notificationPermissionWarned = true
        logWarn('BG-NOTIFY-SKIP', 'notification permission disabled')
      }
      return
    }
    const openAgent = await this.openAppAgent(context)
    const pauseAgent = await this.optionalActionAgent(context, 'pause_all', PAUSE_ACTION_REQUEST_CODE)
    const cancelAgent = await this.optionalActionAgent(context, 'cancel_all', CANCEL_ACTION_REQUEST_CODE)
    const templateSupported = await this.isTemplateSupported()
    if (!this.shouldShowProgressNotification()) return
    try {
      await notificationManager.publish(this.createNotificationRequest(view, templateSupported,
        openAgent, pauseAgent, cancelAgent))
    } catch (err) {
      if ((err as BusinessError).code === NOTIFICATION_PERMISSION_REFUSED_CODE) {
        // 授权在发布瞬间被关闭（例如用户刚在系统设置里关掉通知）：收敛状态，不影响传输。
        notificationPermissionChecked = true
        notificationPermissionGranted = false
        if (!this.notificationPermissionWarned) {
          this.notificationPermissionWarned = true
          logWarn('BG-NOTIFY-PERM-DISABLED', 'publish rejected: notification disabled')
        }
        return
      }
      if (!templateSupported) throw new Error(errorText(err))
      // 模板可能因系统版本/渠道被拒绝：退回纯文本卡片，至少保证控制入口存在。
      logWarn('BG-NOTIFY-TEMPLATE-FALLBACK', errorText(err))
      this.templateSupported = false
      if (!this.shouldShowProgressNotification()) return
      try {
        await notificationManager.publish(this.createNotificationRequest(view, false,
          openAgent, pauseAgent, cancelAgent))
      } catch (fallbackErr) {
        // 纯文本卡片也失败时只记日志：通知不可用不能中断传输。
        logWarn('BG-NOTIFY-FALLBACK-FAIL', errorText(fallbackErr))
      }
    } finally {
      // We already hold notificationChain; don't enqueue a cancellation behind this publish.
      if (!this.shouldShowProgressNotification()) await this.cancelNotificationInternal()
    }
  }

  private createNotificationRequest(view: TransferNotificationView, useTemplate: boolean,
    openAgent: object, pauseAgent?: object, cancelAgent?: object): notificationManager.NotificationRequest {
    const buttons: Array<notificationManager.NotificationActionButton> = []
    if (pauseAgent) {
      buttons.push({ title: '暂停/继续', wantAgent: pauseAgent })
    }
    if (cancelAgent) {
      buttons.push({ title: '取消全部', wantAgent: cancelAgent })
    }
    const request: notificationManager.NotificationRequest = {
      id: TRANSFER_NOTIFICATION_ID,
      // 槽位决定提醒级别与锁屏可见性：SOCIAL_COMMUNICATION 在渠道能力表中「锁屏=Y」。
      notificationSlotType: notificationManager.SlotType.SOCIAL_COMMUNICATION,
      // isOngoing/isUnremovable 在 API 23 的 .d.ts 里标注「Not supported currently」，
      // 但常驻语义仍要声明；真正的后台存活由连续任务保证。
      isOngoing: true,
      // 进度更新会频繁复用同一通知：只提醒一次，避免每秒响铃/弹横幅。
      isAlertOnce: true,
      // 点击按钮后保留卡片，暂停/取消动作仍可继续使用。
      tapDismissed: false,
      wantAgent: openAgent,
      actionButtons: buttons,
      content: {
        notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
        normal: {
          title: view.title,
          text: view.text,
        },
      },
    }
    if (useTemplate) {
      request.template = {
        name: DOWNLOAD_TEMPLATE_NAME,
        data: {
          title: view.title,
          fileName: view.taskName,
          progressValue: view.progressValue,
        },
      }
    }
    return request
  }

  private async isTemplateSupported(): Promise<boolean> {
    if (this.templateSupported !== undefined) return this.templateSupported
    try {
      this.templateSupported = await notificationManager.isSupportTemplate(DOWNLOAD_TEMPLATE_NAME)
    } catch (err) {
      logWarn('BG-NOTIFY-TEMPLATE-QUERY-FAIL', errorText(err))
      this.templateSupported = false
    }
    return this.templateSupported
  }

  private cancelNotification(): Promise<void> {
    this.lastNotificationStateSignature = ''
    this.lastNotificationProgress = -1
    this.lastNotificationAttemptAt = 0
    const next: Promise<void> = this.notificationChain.then((): Promise<void> => this.cancelNotificationInternal())
    this.notificationChain = next.then((): void => {}, (): void => {})
    return next
  }

  private async cancelNotificationInternal(): Promise<void> {
    await notificationManager.cancel(TRANSFER_NOTIFICATION_ID).catch((err: Error) => {
      logWarn('BG-NOTIFY-CANCEL-FAIL', errorText(err))
    })
  }

  // MARK: - WantAgent

  /** 点击通知主体回到应用（不带动作参数，EntryAbility 会忽略未知 action）。 */
  private async openAppAgent(context: common.UIAbilityContext): Promise<object> {
    if (this.contentAgent) return this.contentAgent
    try {
      const agent = await wantAgent.getWantAgent({
        wants: [{
          bundleName: context.abilityInfo.bundleName,
          abilityName: context.abilityInfo.name,
        }],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: NOTIFICATION_OPEN_REQUEST_CODE,
        actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG],
      })
      this.contentAgent = agent
      return agent
    } catch (err) {
      throw new Error(`通知跳转意图创建失败：${errorText(err)}`)
    }
  }

  private async optionalActionAgent(context: common.UIAbilityContext, action: string,
    requestCode: number): Promise<object | undefined> {
    try {
      return await this.actionAgent(context, action, requestCode)
    } catch (err) {
      // 按钮创建失败不应阻止进度卡片发布，后续刷新会再次尝试。
      logWarn('BG-NOTIFY-ACTION-FAIL', `action=${action}|${errorText(err)}`)
      return undefined
    }
  }

  private async actionAgent(context: common.UIAbilityContext, action: string,
    requestCode: number): Promise<object> {
    if (action === 'pause_all' && this.pauseAgent) return this.pauseAgent
    if (action === 'cancel_all' && this.cancelAgent) return this.cancelAgent
    try {
      const agent = await wantAgent.getWantAgent({
        wants: [{
          bundleName: context.abilityInfo.bundleName,
          abilityName: context.abilityInfo.name,
          parameters: { hmtransAction: action },
        }],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode,
        actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG],
      })
      if (action === 'pause_all') this.pauseAgent = agent
      if (action === 'cancel_all') this.cancelAgent = agent
      return agent
    } catch (err) {
      throw new Error(`通知操作意图创建失败：${errorText(err)}`)
    }
  }
}
