import { common, WantAgent, wantAgent } from '@kit.AbilityKit'
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit'
import { liveViewManager } from '@kit.LiveViewKit'
import { logWarn } from '../common/TransferLog'

const EVENT: string = 'PROGRESS'
const CAPSULE_ICON: string = 'transfer_live_view_icon.png'
const COMPLETE_NODE_ICON: string = 'transfer_live_view_complete.png'
const CAPSULE_BACKGROUND: string = '#FF244672'
const LIVE_VIEW_OPEN_REQUEST_CODE: number = 51884
const MIN_UPDATE_INTERVAL_MS: number = 1000
const STOP_RETRY_INTERVAL_MS: number = 1500
const MAX_STOP_ATTEMPTS: number = 3
const LIVE_VIEW_NOT_FOUND: number = 1003500009
const LIVE_VIEW_ENDED: number = 1003500010

export enum TransferLiveViewDirection {
  SEND = 'send',
  RECEIVE = 'receive'
}

/** sessionId is opaque and local; never pass it, file names or peer names to the OS. */
export interface TransferLiveViewSnapshot {
  sessionId: string
  progressPercent: number
  direction: TransferLiveViewDirection
}

interface TransferLiveViewState {
  snapshot: TransferLiveViewSnapshot
  epoch: number
}

interface OpenTransferLiveView {
  state: TransferLiveViewState
  id: number
  sequence: number
  lastCallAt: number
  stopAttempts: number
}

function boundedPercent(progress: number): number {
  return Number.isFinite(progress) ? Math.floor(Math.max(0, Math.min(100, progress))) : 0
}

/**
 * Optional system surface; independent of transfer, keepalive and notifications.
 * Live View Kit does not expose a top-only placement selector. Do not enable unless
 * the product allows the ordinary OS-managed notification/lock screen representation.
 */
export class TransferLiveViewService {
  private readonly allowSystemManagedSurfaces: boolean
  private readonly onPresentChanged: (present: boolean) => void
  private present: boolean = false
  private context?: common.UIAbilityContext
  private canStart: boolean = false
  private clickAction?: WantAgent
  private desired?: TransferLiveViewState
  private open?: OpenTransferLiveView
  private epoch: number = 0
  private failedEpoch: number = -1
  private running: boolean = false
  private timer: number = -1
  private nextId: number = Math.floor(Math.random() * 2000000000) + 1

  constructor(allowSystemManagedSurfaces: boolean = false,
    onPresentChanged: (present: boolean) => void = (_present: boolean): void => {}) {
    this.allowSystemManagedSurfaces = allowSystemManagedSurfaces
    this.onPresentChanged = onPresentChanged
  }

  private reportPresent(present: boolean): void {
    if (present === this.present) return
    this.present = present
    this.onPresentChanged(present)
  }

  /**
   * Pass one user-initiated aggregate for an active send/receive, or undefined on
   * completion, pause, cancellation or reset. A resume starts a new activity.
   */
  sync(context: common.UIAbilityContext, snapshot: TransferLiveViewSnapshot | undefined, canStart: boolean): void {
    if (!this.allowSystemManagedSurfaces) return
    this.context = context
    this.canStart = canStart
    if (snapshot === undefined || snapshot.sessionId.length === 0) {
      this.desired = undefined
    } else {
      const previous = this.desired
      if (previous === undefined || previous.snapshot.sessionId !== snapshot.sessionId ||
        previous.snapshot.direction !== snapshot.direction) {
        this.epoch++
      }
      const value: TransferLiveViewSnapshot = {
        sessionId: snapshot.sessionId,
        progressPercent: boundedPercent(snapshot.progressPercent),
        direction: snapshot.direction
      }
      this.desired = { snapshot: value, epoch: this.epoch }
    }
    this.pump()
  }

  private pump(): void {
    if (this.running) return
    if (this.timer >= 0) clearTimeout(this.timer)
    this.timer = -1
    this.running = true
    void this.drain().finally((): void => {
      this.running = false
      // A transfer can change state while an OS promise is pending.
      if (this.timer < 0 && this.needsReconcile()) this.pump()
    })
  }

  private needsReconcile(): boolean {
    const desired = this.desired
    const open = this.open
    if (open !== undefined) {
      if (desired === undefined || open.state.epoch !== desired.epoch || this.failedEpoch === desired.epoch) {
        return open.stopAttempts < MAX_STOP_ATTEMPTS
      }
      return open.state.snapshot.progressPercent !== desired.snapshot.progressPercent
    }
    return this.canStart && desired !== undefined && this.failedEpoch !== desired.epoch
  }

  private defer(ms: number): void {
    this.timer = setTimeout((): void => {
      this.timer = -1
      this.pump()
    }, ms)
  }

  private async drain(): Promise<void> {
    const desired = this.desired
    const open = this.open
    if (open !== undefined) {
      if (desired === undefined || open.state.epoch !== desired.epoch || this.failedEpoch === desired.epoch) {
        if (open.stopAttempts >= MAX_STOP_ATTEMPTS) return
        if (open.stopAttempts > 0) {
          const remaining = STOP_RETRY_INTERVAL_MS - (Date.now() - open.lastCallAt)
          if (remaining > 0) { this.defer(remaining); return }
        }
        await this.stop(open)
      } else if (open.state.snapshot.progressPercent !== desired.snapshot.progressPercent) {
        const remaining = MIN_UPDATE_INTERVAL_MS - (Date.now() - open.lastCallAt)
        if (remaining > 0) { this.defer(remaining); return }
        await this.update(open, desired)
      }
    } else if (this.canStart && desired !== undefined && this.failedEpoch !== desired.epoch) {
      await this.start(desired)
    }
  }

  private async start(candidate: TransferLiveViewState): Promise<void> {
    let phase = 'availability'
    try {
      if (!canIUse('SystemCapability.LiveView.LiveViewService') || deviceInfo.sdkApiVersion < 26 ||
        !deviceInfo.apiAvailable('26.0.0') || !await liveViewManager.isLiveViewEnabled()) {
        this.failedEpoch = candidate.epoch
        return
      }
      const context = this.context
      if (!this.canStart || context === undefined || this.desired?.epoch !== candidate.epoch) return
      phase = 'clickAction'
      this.clickAction = await wantAgent.getWantAgent({
        wants: [{
          bundleName: context.abilityInfo.bundleName,
          abilityName: context.abilityInfo.name,
          parameters: { hmtransAction: 'open_transfers' }
        }],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: LIVE_VIEW_OPEN_REQUEST_CODE,
        actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      })
      const latest = this.desired
      if (!this.canStart || latest === undefined || latest.epoch !== candidate.epoch) return
      const open: OpenTransferLiveView = {
        state: latest, id: this.nextId++, sequence: 1, lastCallAt: Date.now(), stopAttempts: 0
      }
      phase = 'create'
      const result = await liveViewManager.startLiveView(this.payload(open, latest, false))
      // A nonzero result can represent a partial success, so attempt to dismiss.
      this.open = open
      this.reportPresent(result.resultCode === 0)
      if (result.resultCode !== 0) {
        this.failedEpoch = latest.epoch
        logWarn('TransferLiveView start result=' + result.resultCode)
      }
    } catch (error) {
      this.failedEpoch = candidate.epoch
      logWarn('TransferLiveView start phase=' + phase + ' code=' + (error as BusinessError).code)
    }
  }

  private async update(open: OpenTransferLiveView, latest: TransferLiveViewState): Promise<void> {
    open.sequence++
    open.lastCallAt = Date.now()
    try {
      const result = await liveViewManager.updateLiveView(this.payload(open, latest, false))
      if (result.resultCode === 0) {
        open.state = latest
      } else {
        this.failedEpoch = latest.epoch
        this.reportPresent(false)
        logWarn('TransferLiveView update result=' + result.resultCode)
      }
    } catch (error) {
      const code = (error as BusinessError).code
      this.failedEpoch = latest.epoch
      this.reportPresent(false)
      if (code === LIVE_VIEW_NOT_FOUND || code === LIVE_VIEW_ENDED) this.open = undefined
      logWarn('TransferLiveView update code=' + code)
    }
  }

  private async stop(open: OpenTransferLiveView): Promise<void> {
    this.reportPresent(false)
    open.stopAttempts++
    open.sequence++
    open.lastCallAt = Date.now()
    try {
      const result = await liveViewManager.stopLiveView(this.payload(open, open.state, true))
      if (result.resultCode === 0) {
        this.open = undefined
      } else {
        logWarn('TransferLiveView stop result=' + result.resultCode)
      }
    } catch (error) {
      const code = (error as BusinessError).code
      if (code === LIVE_VIEW_NOT_FOUND || code === LIVE_VIEW_ENDED) {
        this.open = undefined
      } else {
        logWarn('TransferLiveView stop code=' + code)
      }
    }
  }

  private payload(open: OpenTransferLiveView, state: TransferLiveViewState, stopped: boolean):
    liveViewManager.LiveView {
    const progress = state.snapshot.progressPercent
    const sending = state.snapshot.direction === TransferLiveViewDirection.SEND
    const name = sending ? '正在发送' : '正在接收'
    const payload: liveViewManager.LiveView = {
      id: open.id,
      event: EVENT,
      sequence: open.sequence,
      isMute: true,
      liveViewData: {
        primary: {
          title: stopped ? '传输已结束' : name,
          content: [{ text: 'HMTrans' }],
          keepTime: 0,
          clickAction: this.clickAction,
          layoutData: {
            layoutType: liveViewManager.LayoutType.LAYOUT_TYPE_PROGRESS,
            progress: progress,
            nodeIcons: [CAPSULE_ICON, COMPLETE_NODE_ICON]
          }
        },
        capsule: {
          type: liveViewManager.CapsuleType.CAPSULE_TYPE_PROGRESS,
          status: stopped ? -1 : 1,
          icon: CAPSULE_ICON,
          backgroundColor: CAPSULE_BACKGROUND,
          max: 100,
          progress: progress,
          indeterminate: true
        }
      }
    }
    if (deviceInfo.apiAvailable('26.0.0')) {
      payload.subEvent = sending ? 'UPLOAD' : 'DOWNLOAD'
      payload.lifeCycleMode = liveViewManager.LifeCycleMode.AUTO_STOP_WHEN_APP_TERMINATE
    }
    return payload
  }
}
