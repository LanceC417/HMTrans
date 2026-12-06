import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0x0000
const TAG: string = 'HMTrans'

/** 只记录事件名与结构化字段；调用方负责脱敏，不传文件内容和配对码。 */
export function logFlow(event: string, fields: string = ''): void {
  hilog.info(DOMAIN, TAG, '%{public}s|%{public}s', event, fields)
}

export function logWarn(event: string, fields: string = ''): void {
  hilog.warn(DOMAIN, TAG, '%{public}s|%{public}s', event, fields)
}

export function logError(event: string, fields: string = ''): void {
  hilog.error(DOMAIN, TAG, '%{public}s|%{public}s', event, fields)
}

/** 日志只保留文件名，不保留完整路径。 */
export function basenameForLog(path: string): string {
  const normalized = path.replace(/\\/g, '/')
  const index = normalized.lastIndexOf('/')
  return index >= 0 ? normalized.substring(index + 1) : normalized
}
