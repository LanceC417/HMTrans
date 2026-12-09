import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit'
import { backgroundTaskManager } from '@kit.BackgroundTasksKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { window } from '@kit.ArkUI'
import { errorText } from '../common/ErrorText'
import {
  ensureNotificationPermissionAvailable,
  isContinuousTaskRunning,
} from '../services/BackgroundTransferService'

const DOMAIN: number = 0x0000
const TAG: string = 'HMTrans'
/**
 * 短时任务申请原因：会记录到系统后台任务/功耗详情，写清楚业务目的。
 * 依据：本地文档「短时任务(ArkTS)/transient-task」与 @ohos.resourceschedule.backgroundTaskManager.d.ts:722-735。
 */
const SUSPEND_DELAY_REASON: string = '保持局域网连接，继续响应 Mac 的链路保活探测'

export default class EntryAbility extends UIAbility {
  /**
   * 当前持有的短时任务 requestId（-1 表示没有）。
   * 限制（本地文档「短时任务(ArkTS)」）：单次最长 3 分钟，低电量单次 1 分钟，
   * 单日配额默认 10 分钟；只用于把「切到后台的短暂时间」桥接过去。
   * 长时间离开前台后应用仍会被系统挂起，此时允许 Mac 断开，
   * 回到前台由既有 LINK-RESUME 逻辑重新探测并恢复连接。
   */
  private suspendDelayRequestId: number = -1

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, TAG, 'EntryAbility onCreate')
    this.dispatchTransferAction(want)
  }

  onNewWant(want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    this.dispatchTransferAction(want)
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.getMainWindow().then((mainWindow: window.Window) => {
      mainWindow.setWindowLayoutFullScreen(true).catch(() => {})
      mainWindow.setWindowSystemBarProperties({
        statusBarColor: '#00000000',
        navigationBarColor: '#00000000',
      }).catch(() => {})
    }).catch(() => {})

    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, TAG, 'Failed to load content: %{public}s', errorText(err))
        return
      }
      // UI 已加载完成：只查询通知授权状态（不弹框）。
      // 真正的授权申请安排在首次开始传输时（BackgroundTransferService.syncTransferTasks），
      // 避免冷启动就把系统授权框压在隐私确认流程上。
      this.refreshNotificationPermission()
    })
  }

  onForeground(): void {
    // 回到前台：立即归还短时任务（配额按后台时间计算），恢复正常的系统冻结策略；
    // 通知授权只刷新状态，不重复弹框（用户拒绝后系统也不会再弹）。
    AppStorage.setOrCreate<boolean>('hmtransLiveViewForeground', true)
    this.cancelSuspendDelay('foreground')
    this.refreshNotificationPermission()
  }

  /**
   * 退到后台时申请短时任务过渡保活：
   * - 文档要求必须在前台或 onBackground 回调内申请，因此这里同步申请，不能等异步任务；
   * - 空闲（没有传输长时任务）时应用切后台很快会被系统挂起，Mac 的 link_ping 连续失败就会判定断开；
   *   短时任务让进程多活几分钟，短暂切走（看消息、锁屏）期间仍能应答链路保活；
   * - 长时间离开后系统恢复挂起属系统限制，允许断开，回前台由 LINK-RESUME 恢复；
   * - 传输长时任务持有期间进程不会被挂起，此时跳过申请，节省短时任务配额。
   * - 任何异常只记录日志，不能影响应用正常切后台。
   */
  onBackground(): void {
    AppStorage.setOrCreate<boolean>('hmtransLiveViewForeground', false)
    this.requestSuspendDelay()
  }

  onDestroy(): void {
    // 进程退出前归还短时任务，避免超时未取消被系统管控、占用当天配额。
    AppStorage.setOrCreate<boolean>('hmtransLiveViewForeground', false)
    this.cancelSuspendDelay('destroy')
  }

  /** 通知授权状态刷新（不弹框）：用于诊断「进度通知不出现」时区分是授权没开还是发布失败。 */
  private refreshNotificationPermission(): void {
    ensureNotificationPermissionAvailable(this.context, false).then((granted: boolean): void => {
      if (granted) return
      hilog.warn(DOMAIN, TAG, '通知未授权，自定义进度通知不会展示（系统长时任务通知仍存在）')
    }).catch((err: Error): void => {
      hilog.warn(DOMAIN, TAG, '通知授权状态查询失败: %{public}s', errorText(err))
    })
  }

  private requestSuspendDelay(): void {
    if (this.suspendDelayRequestId >= 0) return
    if (isContinuousTaskRunning()) {
      hilog.info(DOMAIN, TAG, '传输长时任务已持有，跳过短时任务申请')
      return
    }
    try {
      const info: backgroundTaskManager.DelaySuspendInfo =
        backgroundTaskManager.requestSuspendDelay(SUSPEND_DELAY_REASON, (): void => {
          // 系统一般在超时前约 6 秒回调：必须在这里取消，否则超时会被系统管控（挂起/终止）。
          hilog.warn(DOMAIN, TAG, '短时任务即将超时，主动取消')
          this.cancelSuspendDelay('timeout')
        })
      this.suspendDelayRequestId = info.requestId
      hilog.info(DOMAIN, TAG, '短时任务已申请: id=%{public}d, delayMs=%{public}d',
        info.requestId, info.actualDelayTime)
    } catch (err) {
      // 配额用尽/调用时机不对等都会失败：只记日志，切后台行为保持系统默认。
      this.suspendDelayRequestId = -1
      hilog.warn(DOMAIN, TAG, '短时任务申请失败: %{public}s', errorText(err))
    }
  }

  private cancelSuspendDelay(reason: string): void {
    const requestId: number = this.suspendDelayRequestId
    if (requestId < 0) return
    this.suspendDelayRequestId = -1
    try {
      backgroundTaskManager.cancelSuspendDelay(requestId)
      hilog.info(DOMAIN, TAG, '短时任务已取消: id=%{public}d, reason=%{public}s', requestId, reason)
    } catch (err) {
      hilog.warn(DOMAIN, TAG, '短时任务取消失败: %{public}s', errorText(err))
    }
  }

  /** 将通知操作按钮桥接到已经运行的 ArkUI 页面。 */
  private dispatchTransferAction(want: Want): void {
    const action = want.parameters?.['hmtransAction']
    if (typeof action !== 'string' || action.length === 0 || action.length > 64) return
    // 仅允许已知的通知动作，避免超长或注入字符串进入事件总线。
    if (!/^[a-zA-Z0-9_\-:]+$/.test(action)) return
    if (action === 'open_transfers') AppStorage.setOrCreate<boolean>('hmtransOpenTransfersPending', true)
    this.context.eventHub.emit('hmtransTransferAction', action)
  }
}
