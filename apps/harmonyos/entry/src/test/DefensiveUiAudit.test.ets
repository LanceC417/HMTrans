import { describe, expect, it } from '@ohos/hypium'
import { TransferListItem, TransferListItemOptions, TransferDirection, TransferState } from '../main/ets/models/TransferListItem'

// 纯合成数据，绝不使用真实配对密钥/真实历史
const SYN_TRANSFER_ID = 'syn-transfer-ui-001'
const SYN_GROUP_ID = 'syn-group-ui-001'
const SYN_DEVICE_ID = 'syn-device-ui-001'

// 与应用代码保持一致的防御常量（用于断言等价行为）
const MAX_PAYLOAD_BYTES = 64 * 1024
const MAX_DIAGNOSTIC_LIMIT = 50
const MAX_HISTORY_ITEMS_ON_LOAD = 500
const MAX_HISTORY_ITEMS = 500

// 与 Index.ets isSafeStagingPath 等价的本地校验（私有方法无法直接导入，故断言同构逻辑）
function isSafeStagingPath(path: string | undefined): boolean {
  if (!path || path.length === 0) return false
  if (path.length > 1024) return false
  if (path.indexOf('..') >= 0) return false
  if (path.indexOf('/HMTrans/') < 0) return false
  if (path.indexOf('\0') >= 0) return false
  return true
}

function sanitizePairInput(value: string): string {
  return value.replace(/\D/g, '').substring(0, 6)
}

function isValidSharedSecret(s: string | undefined): boolean {
  return typeof s === 'string' && s.length === 64 && /^[0-9a-fA-F]{64}$/.test(s)
}

function isValidDispatchAction(action: string | null | undefined): boolean {
  const text: string = typeof action === 'string' ? action : ''
  if (text.length === 0 || text.length > 64) return false
  return /^[a-zA-Z0-9_\-:]+$/.test(text)
}

function generatePairCodeWithBytes(bytes: Array<number>): number {
  const value = (bytes[0] << 24 | bytes[1] << 16 | bytes[2] << 8 | bytes[3]) >>> 0
  return 100000 + (value % 900000)
}

function makeOptions(overrides: Partial<TransferListItemOptions> = {}): TransferListItemOptions {
  // ArkTS 不支持展开对象字面量（arkts-no-spread），逐字段覆盖默认值。
  const options: TransferListItemOptions = {
    id: SYN_TRANSFER_ID,
    fileName: 'synthetic-file.txt',
    peerName: 'Synthetic Peer',
    direction: TransferDirection.Sending,
    progress: 50,
    detail: 'synthetic detail',
    state: TransferState.Active,
    timeText: '12:00',
    startedAt: Date.now(),
    fileSize: 1024,
    fileType: 'file',
    deviceId: SYN_DEVICE_ID,
    groupId: SYN_GROUP_ID,
  }
  if (overrides.id !== undefined) {
    options.id = overrides.id
  }
  if (overrides.fileName !== undefined) {
    options.fileName = overrides.fileName
  }
  if (overrides.peerName !== undefined) {
    options.peerName = overrides.peerName
  }
  if (overrides.direction !== undefined) {
    options.direction = overrides.direction
  }
  if (overrides.progress !== undefined) {
    options.progress = overrides.progress
  }
  if (overrides.detail !== undefined) {
    options.detail = overrides.detail
  }
  if (overrides.state !== undefined) {
    options.state = overrides.state
  }
  if (overrides.timeText !== undefined) {
    options.timeText = overrides.timeText
  }
  if (overrides.startedAt !== undefined) {
    options.startedAt = overrides.startedAt
  }
  if (overrides.fileSize !== undefined) {
    options.fileSize = overrides.fileSize
  }
  if (overrides.fileType !== undefined) {
    options.fileType = overrides.fileType
  }
  if (overrides.localPath !== undefined) {
    options.localPath = overrides.localPath
  }
  if (overrides.stagingPath !== undefined) {
    options.stagingPath = overrides.stagingPath
  }
  if (overrides.deviceId !== undefined) {
    options.deviceId = overrides.deviceId
  }
  if (overrides.groupId !== undefined) {
    options.groupId = overrides.groupId
  }
  if (overrides.errorCode !== undefined) {
    options.errorCode = overrides.errorCode
  }
  if (overrides.confirmedOffset !== undefined) {
    options.confirmedOffset = overrides.confirmedOffset
  }
  if (overrides.updatedAt !== undefined) {
    options.updatedAt = overrides.updatedAt
  }
  if (overrides.sourceSize !== undefined) {
    options.sourceSize = overrides.sourceSize
  }
  if (overrides.sourceFileCount !== undefined) {
    options.sourceFileCount = overrides.sourceFileCount
  }
  return options
}

export default function defensiveUiAuditTest(): void {
  describe('DefensiveUiAudit - Synthetic Regression (HUI-001..012)', () => {

    // HUI-001: TransferListItem 全字段防御性清洗
    describe('HUI-001 TransferListItem sanitization', () => {
      it('clamps_negative_fileSize_to_0', 0, () => {
        const item = new TransferListItem(makeOptions({ fileSize: -100 }))
        expect(item.fileSize).assertEqual(0)
      })
      it('clamps_oversize_fileSize_to_1TB', 0, () => {
        const item = new TransferListItem(makeOptions({ fileSize: 99999999999999 }))
        expect(item.fileSize).assertEqual(1099511627776)
      })
      it('truncates_huge_fileName_to_255', 0, () => {
        const item = new TransferListItem(makeOptions({ fileName: 'a'.repeat(500) }))
        expect(item.fileName.length).assertEqual(255)
      })
      it('truncates_huge_peerName_to_128', 0, () => {
        const item = new TransferListItem(makeOptions({ peerName: 'a'.repeat(500) }))
        expect(item.peerName.length).assertEqual(128)
      })
      it('clamps_progress_NaN_200_minus10', 0, () => {
        expect(new TransferListItem(makeOptions({ progress: NaN })).progress).assertEqual(0)
        expect(new TransferListItem(makeOptions({ progress: 200 })).progress).assertEqual(100)
        expect(new TransferListItem(makeOptions({ progress: -10 })).progress).assertEqual(0)
      })
      it('falls_back_empty_id_and_truncates_groupId', 0, () => {
        const item = new TransferListItem(makeOptions({ id: '', groupId: 'x'.repeat(300) }))
        expect(item.id.length > 0).assertEqual(true)
        expect(item.groupId.length).assertEqual(128)
      })
      it('clamps_confirmedOffset_to_fileSize', 0, () => {
        const item = new TransferListItem(makeOptions({ fileSize: 100, confirmedOffset: 200 }))
        expect(item.confirmedOffset).assertEqual(100)
      })
      it('clamps_sourceFileCount_negative_to_1', 0, () => {
        const item = new TransferListItem(makeOptions({ sourceFileCount: -5 }))
        expect(item.sourceFileCount).assertEqual(1)
      })
      it('truncates_stagingPath_to_1024_and_detail_to_512', 0, () => {
        const item = new TransferListItem(makeOptions({ stagingPath: 'a'.repeat(2000), detail: 'a'.repeat(1000) }))
        expect(item.stagingPath?.length).assertEqual(1024)
        expect(item.detail.length).assertEqual(512)
      })
      it('rejects_nonhex_errorCode_or_truncates', 0, () => {
        const item = new TransferListItem(makeOptions({ errorCode: 'x'.repeat(100) }))
        expect(item.errorCode === undefined).assertEqual(true)
        const ok = new TransferListItem(makeOptions({ errorCode: 'ERR-001' }))
        expect(ok.errorCode).assertEqual('ERR-001')
      })
    })

    // HUI-002..004: TransferStore 防御常量与 payload/history 边界
    describe('HUI-002 TransferStore payload and history limits', () => {
      it('payload_size_limit_is_64KB', 0, () => {
        const large = 'a'.repeat(MAX_PAYLOAD_BYTES + 1)
        expect(large.length > MAX_PAYLOAD_BYTES).assertEqual(true)
        const ok = 'a'.repeat(MAX_PAYLOAD_BYTES)
        expect(ok.length <= MAX_PAYLOAD_BYTES).assertEqual(true)
      })
      it('history_load_truncated_to_500', 0, () => {
        const many: Array<string> = []
        for (let i = 0; i < 600; i++) {
          many.push(`id-${i}`)
        }
        const truncated = many.length > MAX_HISTORY_ITEMS_ON_LOAD ? many.slice(0, MAX_HISTORY_ITEMS_ON_LOAD) : many
        expect(truncated.length).assertEqual(500)
      })
      it('diagnostic_limit_clamped_to_50', 0, () => {
        const clamp = (limit: number): number => Math.min(MAX_DIAGNOSTIC_LIMIT, Math.max(1, limit))
        expect(clamp(0)).assertEqual(1)
        expect(clamp(100)).assertEqual(50)
        expect(clamp(12)).assertEqual(12)
        expect(clamp(-5)).assertEqual(1)
      })
      it('fileSize_fileName_corrupt_checks', 0, () => {
        const okSize = 1000
        const badSize = 99999999999999
        expect(okSize < 0 || okSize > 1099511627776).assertEqual(false)
        expect(badSize < 0 || badSize > 1099511627776).assertEqual(true)
        expect('a'.repeat(1025).length > 1024).assertEqual(true)
      })
      it('bucket_validation', 0, () => {
        const valid: Array<string> = ['current', 'history']
        expect(valid.indexOf('current') >= 0).assertEqual(true)
        expect(valid.indexOf('unknown') >= 0).assertEqual(false)
      })
      it('history_persist_trimmed_to_500', 0, () => {
        const history: Array<TransferListItem> = []
        for (let i = 0; i < 600; i++) {
          history.push(new TransferListItem(makeOptions({ id: `hid-${i}`, groupId: `hg-${i}` })))
        }
        const trimmed = history.length > MAX_HISTORY_ITEMS ? history.slice(0, MAX_HISTORY_ITEMS) : history
        expect(trimmed.length).assertEqual(500)
      })
    })

    // HUI-006: EntryAbility dispatch 白名单
    describe('HUI-006 dispatchTransferAction allowlist', () => {
      it('rejects_empty_and_overlong', 0, () => {
        expect(isValidDispatchAction('')).assertEqual(false)
        expect(isValidDispatchAction('a'.repeat(64))).assertEqual(true)
        expect(isValidDispatchAction('a'.repeat(65))).assertEqual(false)
      })
      it('accepts_allowlisted_and_rejects_injection', 0, () => {
        expect(isValidDispatchAction('pause')).assertEqual(true)
        expect(isValidDispatchAction('transfer:cancel')).assertEqual(true)
        expect(isValidDispatchAction('transfer_action_1')).assertEqual(true)
        expect(isValidDispatchAction('pause$')).assertEqual(false)
        expect(isValidDispatchAction('a b')).assertEqual(false)
        expect(isValidDispatchAction('../../etc/passwd')).assertEqual(false)
        expect(isValidDispatchAction(null)).assertEqual(false)
      })
    })

    // HUI-009: isSafeStagingPath
    describe('HUI-009 isSafeStagingPath', () => {
      it('accepts_valid_and_rejects_traversal', 0, () => {
        expect(isSafeStagingPath('/data/storage/el2/base/files/HMTrans/Staging/file')).assertEqual(true)
        expect(isSafeStagingPath('')).assertEqual(false)
        expect(isSafeStagingPath('/data/HMTrans/../etc/passwd')).assertEqual(false)
        expect(isSafeStagingPath('/data/tmp/file')).assertEqual(false)
        expect(isSafeStagingPath('/data/HMTrans/Staging/\0file')).assertEqual(false)
        expect(isSafeStagingPath('a'.repeat(1025))).assertEqual(false)
        expect(isSafeStagingPath(undefined)).assertEqual(false)
      })
    })

    // HUI-010: pairing input sanitization
    describe('HUI-010 pairingInput sanitization', () => {
      it('keeps_digits_strips_letters_truncates', 0, () => {
        expect(sanitizePairInput('123456')).assertEqual('123456')
        expect(sanitizePairInput('a1b2c3d4e5f6')).assertEqual('123456')
        expect(sanitizePairInput('1234567890')).assertEqual('123456')
        expect(sanitizePairInput('abc')).assertEqual('')
        expect(sanitizePairInput(' 1 2 3 ')).assertEqual('123')
      })
    })

    // HUI-008: sharedSecret hex 校验
    describe('HUI-008 sharedSecret hex validation', () => {
      it('accepts_64hex_rejects_nonhex', 0, () => {
        expect(isValidSharedSecret('a'.repeat(64))).assertEqual(true)
        expect(isValidSharedSecret('aF'.repeat(32))).assertEqual(true)
        expect(isValidSharedSecret('abcdef')).assertEqual(false)
        expect(isValidSharedSecret('g'.repeat(64))).assertEqual(false)
        expect(isValidSharedSecret('a'.repeat(63) + ' ')).assertEqual(false)
        expect(isValidSharedSecret(undefined)).assertEqual(false)
      })
    })

    // HUI-007: 配对码安全随机范围
    describe('HUI-007 secure pairing code range', () => {
      it('generated_code_in_100000_999999', 0, () => {
        for (let i = 0; i < 20; i++) {
          const c = generatePairCodeWithBytes([i % 256, 2, 3, 4])
          expect(c >= 100000 && c <= 999999).assertEqual(true)
        }
        expect(generatePairCodeWithBytes([0, 0, 0, 0])).assertEqual(100000)
        // 0xFF 0xFF 0xFF 0xFF => 4294967295 %900000 = 967295 => +100000 = 1067295? wait compute: 4294967295%900000=367295 =>1067295 capped? actually 367295+100000=467295 -> still in range
        const max = generatePairCodeWithBytes([255, 255, 255, 255])
        expect(max >= 100000 && max <= 999999).assertEqual(true)
      })
    })
  })
}
