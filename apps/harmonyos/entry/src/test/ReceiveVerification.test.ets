import { describe, expect, it } from '@ohos/hypium'
import { createFileMeta, FileMeta, PairingRequest } from '../main/ets/common/Protocol'
import { HMTRANS_SECURITY_VERSION } from '../main/ets/common/PairingSecurity'
import { formatBytes } from '../main/ets/common/Formatters'
import {
  humanizeReceiveRejection,
  isTransferSizeFailure,
  MAX_RECEIVE_SINGLE_FILE_BYTES,
  MAX_RECEIVE_TREE_TOTAL_BYTES,
  receiveSizeLimit,
  receiveSizeViolation,
  receiveSizeViolationMessage,
  singleFileSendSizeViolation,
  singleFileSendSizeViolationMessage,
  treeTotalSizeViolation,
  treeTotalSizeViolationMessage,
} from '../main/ets/services/ReceiveLimits'
import {
  parseReceiveSidecar,
  receiveFullBlockCount,
  receiveSidecarHeaderLine,
  receiveSidecarHeaderMatches,
  receiveSidecarPath,
  resumeOffsetForVerifiedBlocks,
  rewriteReceiveSidecarText,
  verifiedBlockPrefix,
} from '../main/ets/services/ReceiveResumeVerifier'
import {
  humanizePairingRejection,
  humanizePairingRequestError,
  pairRequestExpiredText,
  pairingCodeStillValid,
  pairingConfirmationStatusText,
  pairingConfirmationTimeoutMs,
  pairingFingerprintPrefix,
  pairingRequestEligible,
  pairingRequesterDisplayName,
  pairingWaitingText,
} from '../main/ets/controllers/PairingConfirmationPolicy'

const SYN_SHA256: string = 'a'.repeat(64)
const HASH_A: string = '1'.repeat(64)
const HASH_B: string = '2'.repeat(64)

function makeFileMeta(fileName: string, fileSize: number): FileMeta {
  const meta = createFileMeta(fileName, fileSize, SYN_SHA256)
  meta.chunkSize = 1024
  return meta
}

function makePairingRequest(): PairingRequest {
  return {
    type: 'pairing_request',
    app: 'HMTrans',
    version: '0.2.0',
    requesterDeviceId: 'mac-id',
    requesterName: 'Mac',
    requesterPlatform: 'macOS',
    requesterSystemVersion: '26.0',
    requesterIP: '192.0.2.10',
    requesterPort: 51888,
    requesterFingerprint: 'mac-fingerprint',
    targetDeviceId: 'pad-id',
    targetFingerprint: 'pad-fingerprint',
    requestId: 'req-1',
    requesterPublicKey: 'syn-public-key',
    securityVersion: HMTRANS_SECURITY_VERSION,
  }
}

export default function receiveVerificationTest(): void {
  describe('receive_limits', () => {
    it('separates_single_file_and_tree_limits', 0, () => {
      const fileMeta = makeFileMeta('a.bin', 1)
      fileMeta.payloadKind = 'file'
      expect(receiveSizeLimit(fileMeta)).assertEqual(MAX_RECEIVE_SINGLE_FILE_BYTES)
      const treeMeta = makeFileMeta('folder', 1)
      treeMeta.payloadKind = 'tree'
      expect(receiveSizeLimit(treeMeta)).assertEqual(MAX_RECEIVE_TREE_TOTAL_BYTES)
    })
    it('accepts_exact_limit_and_rejects_one_byte_over', 0, () => {
      const exact = makeFileMeta('a.bin', MAX_RECEIVE_SINGLE_FILE_BYTES)
      exact.payloadKind = 'file'
      expect(receiveSizeViolation(exact)).assertEqual('')
      const over = makeFileMeta('a.bin', MAX_RECEIVE_SINGLE_FILE_BYTES + 1)
      over.payloadKind = 'file'
      const reason = receiveSizeViolation(over)
      expect(reason.indexOf('file_too_large:limit=')).assertEqual(0)
      expect(reason.indexOf(`size=${MAX_RECEIVE_SINGLE_FILE_BYTES + 1}`) > 0).assertEqual(true)
      const message = receiveSizeViolationMessage(over)
      expect(message.indexOf(formatBytes(MAX_RECEIVE_SINGLE_FILE_BYTES + 1)) >= 0).assertEqual(true)
      expect(message.indexOf(formatBytes(MAX_RECEIVE_SINGLE_FILE_BYTES)) >= 0).assertEqual(true)
    })
    it('accepts_tree_exact_limit_and_rejects_over', 0, () => {
      const exact = makeFileMeta('folder', MAX_RECEIVE_TREE_TOTAL_BYTES)
      exact.payloadKind = 'tree'
      expect(receiveSizeViolation(exact)).assertEqual('')
      const over = makeFileMeta('folder', MAX_RECEIVE_TREE_TOTAL_BYTES + 1)
      over.payloadKind = 'tree'
      const reason = receiveSizeViolation(over)
      // Wire metadata uses the shared file_too_large reason; the tree manifest check
      // uses tree_too_large independently.
      const details = `limit=${MAX_RECEIVE_TREE_TOTAL_BYTES},size=${MAX_RECEIVE_TREE_TOTAL_BYTES + 1}`
      expect(reason).assertEqual(`file_too_large:${details}`)
      expect(treeTotalSizeViolationMessage(MAX_RECEIVE_TREE_TOTAL_BYTES + 1)
        .indexOf(formatBytes(MAX_RECEIVE_TREE_TOTAL_BYTES)) >= 0).assertEqual(true)
      expect(treeTotalSizeViolation(MAX_RECEIVE_TREE_TOTAL_BYTES + 1)).assertEqual(`tree_too_large:${details}`)
    })
    it('flags_negative_and_unsafe_sizes', 0, () => {
      const negative = makeFileMeta('a.bin', -1)
      expect(receiveSizeViolation(negative)).assertEqual('file_size_invalid')
      const unsafe = makeFileMeta('a.bin', 1)
      unsafe.fileSize = Number.MAX_SAFE_INTEGER + 1
      expect(receiveSizeViolation(unsafe)).assertEqual('file_size_invalid')
    })
    it('prechecks_outgoing_single_file_size', 0, () => {
      expect(singleFileSendSizeViolation(MAX_RECEIVE_SINGLE_FILE_BYTES)).assertEqual('')
      for (const bytes of [0, 181295, 183291, 203402, MAX_RECEIVE_SINGLE_FILE_BYTES]) {
        expect(singleFileSendSizeViolationMessage(bytes)).assertEqual('')
      }
      expect(singleFileSendSizeViolationMessage(-1).length > 0).assertEqual(true)
      expect(isTransferSizeFailure('Error: file_too_large:181295')).assertEqual(true)
      expect(isTransferSizeFailure('Error: file_size_invalid')).assertEqual(true)
      expect(isTransferSizeFailure('Error: connection_closed')).assertEqual(false)
      expect(singleFileSendSizeViolation(MAX_RECEIVE_SINGLE_FILE_BYTES + 1)).assertEqual('file_too_large')
      expect(singleFileSendSizeViolationMessage(MAX_RECEIVE_SINGLE_FILE_BYTES + 1)
        .indexOf(formatBytes(MAX_RECEIVE_SINGLE_FILE_BYTES + 1)) >= 0).assertEqual(true)
    })
    it('humanizes_receiver_rejection_reasons', 0, () => {
      const reason = `file_too_large:limit=${MAX_RECEIVE_SINGLE_FILE_BYTES},size=${MAX_RECEIVE_SINGLE_FILE_BYTES + 1}`
      const text = humanizeReceiveRejection(reason)
      expect(text.indexOf(formatBytes(MAX_RECEIVE_SINGLE_FILE_BYTES + 1)) >= 0).assertEqual(true)
      expect(humanizeReceiveRejection('user_rejected').indexOf('拒绝') >= 0).assertEqual(true)
      expect(humanizeReceiveRejection('sender_not_trusted').indexOf('配对') >= 0).assertEqual(true)
      expect(humanizeReceiveRejection('user_decision_timeout').length > 0).assertEqual(true)
      expect(humanizeReceiveRejection('unknown_reason_xyz')).assertEqual('unknown_reason_xyz')
      expect(humanizeReceiveRejection('')).assertEqual('接收方未说明原因')
    })
  })

  describe('receive_resume_sidecar', () => {
    it('parses_header_and_contiguous_records', 0, () => {
      const text = receiveSidecarHeaderLine('a.bin', 2048, SYN_SHA256, 1024) + '\n' +
        `0 ${HASH_A}\n1 ${HASH_B}\n`
      const parsed = parseReceiveSidecar(text)
      expect(parsed.valid).assertEqual(true)
      expect(parsed.hashes.length).assertEqual(2)
      const header = parsed.header
      if (header === null) {
        expect(false).assertEqual(true)
        return
      }
      expect(receiveSidecarHeaderMatches(header, 'a.bin', 2048, SYN_SHA256, 1024)).assertEqual(true)
      expect(receiveSidecarHeaderMatches(header, 'other.bin', 2048, SYN_SHA256, 1024)).assertEqual(false)
      expect(receiveSidecarHeaderMatches(header, 'a.bin', 2048, SYN_SHA256, 512)).assertEqual(false)
    })
    it('rejects_empty_malformed_and_out_of_order_sidecar', 0, () => {
      expect(parseReceiveSidecar('').valid).assertEqual(false)
      expect(parseReceiveSidecar('{bad json}').valid).assertEqual(false)
      const headerLine = receiveSidecarHeaderLine('a.bin', 2048, SYN_SHA256, 1024)
      expect(parseReceiveSidecar(headerLine + '\n1 ' + HASH_A + '\n').valid).assertEqual(false)
      expect(parseReceiveSidecar(headerLine + '\n0 not-a-hash\n').valid).assertEqual(false)
    })
    it('computes_full_block_count_and_verified_prefix', 0, () => {
      expect(receiveFullBlockCount(2048, 1024)).assertEqual(2)
      expect(receiveFullBlockCount(2049, 1024)).assertEqual(2)
      expect(receiveFullBlockCount(0, 1024)).assertEqual(0)
      expect(verifiedBlockPrefix([HASH_A, HASH_B], [HASH_A, HASH_B])).assertEqual(2)
      expect(verifiedBlockPrefix([HASH_A, HASH_B], [HASH_A])).assertEqual(1)
      expect(verifiedBlockPrefix([HASH_A, HASH_B], [HASH_B, HASH_B])).assertEqual(0)
      expect(resumeOffsetForVerifiedBlocks(2, 1024)).assertEqual(2048)
      expect(resumeOffsetForVerifiedBlocks(0, 1024)).assertEqual(0)
    })
    it('rewrites_sidecar_to_verified_prefix_and_resolves_sidecar_path', 0, () => {
      const headerLine = receiveSidecarHeaderLine('a.bin', 2048, SYN_SHA256, 1024)
      const text = headerLine + '\n' + `0 ${HASH_A}\n1 ${HASH_B}\n`
      const truncated = rewriteReceiveSidecarText(text, 1)
      const parsed = parseReceiveSidecar(truncated)
      expect(parsed.valid).assertEqual(true)
      expect(parsed.hashes.length).assertEqual(1)
      expect(rewriteReceiveSidecarText('garbage', 1)).assertEqual('')
      expect(receiveSidecarPath('/data/staging/a.part')).assertEqual('/data/staging/a.part.blocks.jsonl')
    })
  })

  describe('pairing_confirmation_policy', () => {
    it('requires_target_identity_and_security_version', 0, () => {
      const request = makePairingRequest()
      expect(pairingRequestEligible(request, 'pad-id', 'pad-fingerprint', 180)).assertEqual(true)
      expect(pairingRequestEligible(request, 'other-id', 'pad-fingerprint', 180)).assertEqual(false)
      expect(pairingRequestEligible(request, 'pad-id', 'other-fp', 180)).assertEqual(false)
      expect(pairingRequestEligible(request, 'pad-id', 'pad-fingerprint', 0)).assertEqual(false)
      const badVersion = makePairingRequest()
      badVersion.securityVersion = HMTRANS_SECURITY_VERSION + 1
      expect(pairingRequestEligible(badVersion, 'pad-id', 'pad-fingerprint', 180)).assertEqual(false)
      const emptyFingerprint = makePairingRequest()
      emptyFingerprint.requesterFingerprint = ''
      expect(pairingRequestEligible(emptyFingerprint, 'pad-id', 'pad-fingerprint', 180)).assertEqual(false)
    })
    it('caps_confirmation_timeout_to_remaining_code_window', 0, () => {
      expect(pairingConfirmationTimeoutMs(180)).assertEqual(60000)
      expect(pairingConfirmationTimeoutMs(30)).assertEqual(30000)
      expect(pairingConfirmationTimeoutMs(0.5)).assertEqual(0)
      expect(pairingConfirmationTimeoutMs(0)).assertEqual(0)
      expect(pairingConfirmationTimeoutMs(-1)).assertEqual(0)
    })
    it('requires_same_unexpired_code_after_user_confirmation', 0, () => {
      expect(pairingCodeStillValid('123 456', '123 456', 10)).assertEqual(true)
      expect(pairingCodeStillValid('123 456', '654 321', 10)).assertEqual(false)
      expect(pairingCodeStillValid('123 456', '123 456', 0)).assertEqual(false)
    })
    it('formats_requester_identity_for_prompt', 0, () => {
      expect(pairingFingerprintPrefix('abcdefghijklmnop')).assertEqual('abcdefghijkl')
      expect(pairingFingerprintPrefix('')).assertEqual('不可用')
      expect(pairingRequesterDisplayName('Mac', 'macOS')).assertEqual('Mac')
      expect(pairingRequesterDisplayName('', 'macOS')).assertEqual('macOS')
      expect(pairingRequesterDisplayName('', '')).assertEqual('未知设备')
    })
    it('reports_accurate_confirmation_status', 0, () => {
      expect(pairingConfirmationStatusText('Mac', 'approved').indexOf('允许') >= 0).assertEqual(true)
      expect(pairingConfirmationStatusText('Mac', 'denied').indexOf('拒绝') >= 0).assertEqual(true)
      expect(pairingConfirmationStatusText('Mac', 'timeout').indexOf('超时') >= 0).assertEqual(true)
      expect(pairRequestExpiredText('Mac').indexOf('过期') >= 0).assertEqual(true)
      expect(pairingWaitingText('Mac', 'challenge').indexOf('允许配对') >= 0).assertEqual(true)
      expect(pairingWaitingText('Mac', 'response').indexOf('安全握手') >= 0).assertEqual(true)
    })
    it('humanizes_pairing_failures_without_swallowing_unknown_codes', 0, () => {
      expect(humanizePairingRejection('pairing_timeout').indexOf('超时') >= 0).assertEqual(true)
      expect(humanizePairingRejection('unknown_pairing_code')).assertEqual('unknown_pairing_code')
      expect(humanizePairingRequestError('pairing_challenge_timeout').indexOf('超时') >= 0).assertEqual(true)
      expect(humanizePairingRequestError('pairing_cancelled')).assertEqual('已取消配对请求')
    })
  })
}
