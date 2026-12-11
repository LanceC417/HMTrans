import { PairingRequest } from '../common/Protocol'
import { HMTRANS_SECURITY_VERSION } from '../common/PairingSecurity'

/** 接收端对配对请求的显式确认结果；只有 approved 才允许返回配对码。 */
export type PairingConfirmationOutcome = 'approved' | 'denied' | 'timeout'

export const MIN_PAIRING_CONFIRMATION_TIMEOUT_MS: number = 1000
export const MAX_PAIRING_CONFIRMATION_TIMEOUT_MS: number = 60000

/** 确认框展示的指纹前缀长度，与 macOS 端一致。 */
export const PAIRING_FINGERPRINT_PREFIX_LENGTH: number = 12

/**
 * 确认框最多等待 60 秒，并且绝不超过当前六位配对码剩余的展示窗口。
 * 剩余窗口不足 1 秒时返回 0，调用方必须直接按过期拒绝。
 */
export function pairingConfirmationTimeoutMs(pairingSeconds: number): number {
  if (!Number.isFinite(pairingSeconds) || pairingSeconds <= 0) {
    return 0
  }
  const windowMs = Math.floor(pairingSeconds * 1000)
  if (windowMs < MIN_PAIRING_CONFIRMATION_TIMEOUT_MS) {
    return 0
  }
  return Math.min(windowMs, MAX_PAIRING_CONFIRMATION_TIMEOUT_MS)
}

/**
 * 配对请求是否属于本机且当前可以弹确认框：
 * 目标设备/指纹匹配、请求方指纹非空、安全版本一致、配对码仍在有效窗口。
 */
export function pairingRequestEligible(request: PairingRequest, localDeviceId: string,
  localFingerprint: string, pairingSeconds: number): boolean {
  if (!Number.isFinite(pairingSeconds) || pairingSeconds <= 0) {
    return false
  }
  return request.targetDeviceId === localDeviceId &&
    request.targetFingerprint === localFingerprint &&
    typeof request.requesterFingerprint === 'string' &&
    request.requesterFingerprint.length > 0 &&
    request.securityVersion === HMTRANS_SECURITY_VERSION
}

/** 用户点击“允许配对”后，配对码必须仍是确认框出现时的同一个且未过期。 */
export function pairingCodeStillValid(presentedCode: string, currentCode: string, pairingSeconds: number): boolean {
  if (!Number.isFinite(pairingSeconds) || pairingSeconds <= 0) {
    return false
  }
  return presentedCode.length > 0 && presentedCode === currentCode
}

/** 指纹只展示前缀；空指纹返回“不可用”，避免误显示成设备名。 */
export function pairingFingerprintPrefix(fingerprint: string): string {
  const value = fingerprint.trim()
  if (value.length === 0) {
    return '不可用'
  }
  return value.length <= PAIRING_FINGERPRINT_PREFIX_LENGTH ?
    value : value.substring(0, PAIRING_FINGERPRINT_PREFIX_LENGTH)
}

/** 请求方设备名可能为空，回退到平台或通用文案。 */
export function pairingRequesterDisplayName(name: string, platform: string): string {
  const trimmedName = name.trim()
  if (trimmedName.length > 0) {
    return trimmedName
  }
  const trimmedPlatform = platform.trim()
  return trimmedPlatform.length > 0 ? trimmedPlatform : '未知设备'
}

/** 确认结果对应的可见状态文案，原因必须准确且不暗示已建立信任。 */
export function pairingConfirmationStatusText(deviceName: string, outcome: PairingConfirmationOutcome): string {
  if (outcome === 'approved') {
    return `已允许 ${deviceName} 配对，正在完成安全握手`
  }
  if (outcome === 'timeout') {
    return `配对确认超时，已拒绝 ${deviceName} 的配对请求`
  }
  return `已拒绝 ${deviceName} 的配对请求`
}

/** 配对请求不满足本机条件时的可见原因。 */
export function pairingRequestRejectedText(deviceName: string): string {
  return `已拒绝 ${deviceName} 的配对请求：目标身份不匹配或配对码已过期`
}

/** 确认框展示期间配对码轮换或过期时的可见原因。 */
export function pairRequestExpiredText(deviceName: string): string {
  return `配对码已更新或过期，已拒绝 ${deviceName} 的配对请求，请重新发起配对`
}

/** 配对等待期间的可见状态，说明为什么可能要等数分钟。 */
export function pairingWaitingText(deviceName: string, stage: 'challenge' | 'response'): string {
  if (stage === 'challenge') {
    return `已向 ${deviceName} 发送配对请求，等待对方点击允许配对（最长约 3 分钟）`
  }
  return `${deviceName} 已允许配对，正在等待完成安全握手`
}

/** 对端 PairingResponse.reason 的用户可读文案；未知原因保留原码。 */
export function humanizePairingRejection(reason: string): string {
  const value = reason.trim()
  if (value === 'protocol_incompatible') return '双端协议版本不一致，请更新到同一版本'
  if (value === 'invalid_pairing_code' || value === 'pairing_code_expired') {
    return '配对码错误或已过期，请核对 Mac 上显示的配对码'
  }
  if (value === 'rate_limited') return '配对尝试过于频繁，请稍后再试'
  if (value === 'pairing_timeout' || value === 'user_decision_timeout') {
    return 'Mac 端等待用户确认配对超时，请重试并及时点击允许配对'
  }
  if (value === 'device_busy') return '对方正在处理其他配对请求，请稍后再试'
  if (value === 'invalid_pairing_request' || value === 'invalid_metadata') return '配对请求信息不合法'
  return value.length > 0 ? value : '对方未说明原因'
}

/** requestPairing 抛错的用户可读文案，区分取消、超时与连不上。 */
export function humanizePairingRequestError(detail: string): string {
  const value = detail.trim()
  if (value.indexOf('pairing_cancelled') >= 0) return '已取消配对请求'
  if (value.indexOf('pairing_challenge_timeout') >= 0 || value.indexOf('pairing_timeout') >= 0) {
    return '等待对方确认配对超时，请确认 Mac 上已点击允许配对后重试'
  }
  if (value.indexOf('pairing_response_timeout') >= 0) return '等待配对结果超时，请重试'
  if (value.indexOf('connection_closed') >= 0) return '对方关闭了配对连接，请重试'
  if (value.indexOf('connect') >= 0 || value.indexOf('timeout') >= 0) {
    return '无法连接对方接收服务，请确认 Mac 接收服务正在运行'
  }
  return value.length > 0 ? value : '未知错误'
}
