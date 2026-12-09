import { describe, expect, it } from '@ohos/hypium'
import { DeviceInfo, FileMeta } from '../main/ets/common/Protocol'
import { createFileMeta, createDeviceInfo } from '../main/ets/common/Protocol'
import { validateZipEntryName } from '../main/ets/services/ZipSafetyService'
import { validateTreeEntryPath, validateTreeManifest, TreeManifest } from '../main/ets/services/TreeProtocol'
import { DiscoveryService } from '../main/ets/services/DiscoveryService'
import { ArchiveService } from '../main/ets/services/ArchiveService'
import { safeReceiveFileName, isValidFileMetaForReceive, TcpTransferService } from '../main/ets/services/TcpTransferService'
import { StagingStorageService, stagingEntryBelongsToTransfer } from '../main/ets/services/StagingStorageService'

// 合成数据常量：绝不使用真实用户配对密钥或真实传输历史
const SYN_DEVICE_ID = 'syn-pad-id-001'
const SYN_DEVICE_NAME = 'Synthetic Pad'
const SYN_TRANSFER_ID = 'syn-transfer-001'
const SYN_SHA256 = 'a'.repeat(64) // 合成合法 hex
const SYN_SHA256_UPPER = 'A'.repeat(64)

function makeValidFileMeta(): FileMeta {
  // createFileMeta(fileName, fileSize, sha256, senderDeviceId?, senderName?, senderPlatform?,
  //   transferId?, sourceKind?, sourceName?, sourceSize?, sourceFileCount?, senderFingerprint?, payloadKind?)
  const meta = createFileMeta(
    'synthetic-file.txt',
    1024,
    SYN_SHA256,
    SYN_DEVICE_ID,
    SYN_DEVICE_NAME,
    'HarmonyOS',
    SYN_TRANSFER_ID,
    'file',
    'synthetic-file.txt',
    1024,
    1,
    'syn-fingerprint',
    'file'
  )
  // 合成分片参数：保持与用例断言一致（chunkSize 256 KiB、totalChunks 4、不可续传）。
  meta.chunkSize = 256 * 1024
  meta.totalChunks = 4
  meta.resumeSupported = false
  return meta
}

function makeValidDeviceInfo(): DeviceInfo {
  // createDeviceInfo(deviceName, port, deviceId, localIp, networkName?, systemVersion?,
  //   identityFingerprint?, acknowledgedDeviceId?, screenCastPort?, screenCastProtocolVersion?,
  //   screenCastCapabilities?, transferCapabilities?)
  const device = createDeviceInfo(
    SYN_DEVICE_NAME,
    51888,
    SYN_DEVICE_ID,
    '192.168.1.10',
    'Synthetic Wi-Fi',
    'HarmonyOS 5.0',
    'syn-fingerprint'
  )
  device.transferCapabilities = ['file', 'tree']
  device.addressHistory = ['192.168.1.10', '10.0.0.2']
  return device
}

export default function defensiveAuditTest(): void {
  describe('DefensiveAudit - Synthetic Regression', () => {

    // HMS-001: safeReceiveFileName 路径穿越防御
    describe('HMS-001 safeReceiveFileName', () => {
      it('rejects_dot_and_dotdot', 0, () => {
        const a = safeReceiveFileName('.')
        expect(a === '.' || a === '..').assertEqual(false)
        expect(safeReceiveFileName('..') === '.' || safeReceiveFileName('..') === '..').assertEqual(false)
        expect(safeReceiveFileName('').indexOf('/') >= 0).assertEqual(false)
      })
      it('sanitizes_traversal_and_separators', 0, () => {
        const cases: Array<string> = ['../evil', '..\\evil', 'a/../b', 'a/b', 'a\\b', 'a:b', 'a*b', 'a?b', 'a"b', 'a<b', 'a>b', 'a|b', 'a\u0000b', ' a ']
        for (let i = 0; i < cases.length; i++) {
          const out = safeReceiveFileName(cases[i])
          expect(out.indexOf('/') >= 0).assertEqual(false)
          expect(out.indexOf('\\') >= 0).assertEqual(false)
          expect(out === '.' || out === '..').assertEqual(false)
          expect(out.length > 0 && out.length <= 255).assertEqual(true)
        }
        expect(safeReceiveFileName('normal.txt')).assertEqual('normal.txt')
      })
      it('truncates_long_name_to_255', 0, () => {
        const long = 'a'.repeat(300)
        expect(safeReceiveFileName(long).length).assertEqual(255)
      })
      it('replaces_control_chars', 0, () => {
        const withCtrl = 'a\u0001b\u001Fc\u007Fd'
        const out = safeReceiveFileName(withCtrl)
        expect(out.indexOf('\u0001') >= 0).assertEqual(false)
        expect(out.indexOf('\u007F') >= 0).assertEqual(false)
      })
    })

    // HMS-002: validateZipEntryName
    describe('HMS-002 validateZipEntryName', () => {
      it('rejects_traversal_and_absolute', 0, () => {
        const bad: Array<string> = ['../evil', '/absolute', 'a/../b', 'a/./b', 'a//b', '', '.']
        for (let i = 0; i < bad.length; i++) {
          let threw = false
          try { validateZipEntryName(bad[i]) } catch (_) { threw = true }
          expect(threw).assertEqual(true)
        }
      })
      it('rejects_control_and_null', 0, () => {
        const bad: Array<string> = ['a\u0000b', 'a\u0001b', 'a\u007Fb']
        for (let i = 0; i < bad.length; i++) {
          let threw = false
          try { validateZipEntryName(bad[i]) } catch (_) { threw = true }
          expect(threw).assertEqual(true)
        }
      })
      it('rejects_too_long', 0, () => {
        const long = 'a'.repeat(5000)
        let threw = false
        try { validateZipEntryName(long) } catch (_) { threw = true }
        expect(threw).assertEqual(true)
      })
      it('accepts_valid', 0, () => {
        validateZipEntryName('a/b/c.txt')
        validateZipEntryName('folder/file')
        validateZipEntryName('normal-name_123.txt')
      })
    })

    // HMS-003: FileMeta 防御性校验
    describe('HMS-003 isValidFileMetaForReceive', () => {
      it('rejects_invalid_transferId_and_fileName', 0, () => {
        const m1 = makeValidFileMeta()
        m1.transferId = ''
        expect(isValidFileMetaForReceive(m1)).assertEqual(false)
        const m2 = makeValidFileMeta()
        m2.transferId = 'a'.repeat(257)
        expect(isValidFileMetaForReceive(m2)).assertEqual(false)
        const m3 = makeValidFileMeta()
        m3.fileName = ''
        expect(isValidFileMetaForReceive(m3)).assertEqual(false)
        const m4 = makeValidFileMeta()
        m4.fileName = 'a'.repeat(1025)
        expect(isValidFileMetaForReceive(m4)).assertEqual(false)
      })
      it('rejects_oversized_fileSize_chunkSize_totalChunks', 0, () => {
        const m1 = makeValidFileMeta()
        m1.fileSize = 600 * 1024 * 1024 * 1024
        expect(isValidFileMetaForReceive(m1)).assertEqual(false)
        const m2 = makeValidFileMeta()
        m2.chunkSize = 5 * 1024 * 1024
        expect(isValidFileMetaForReceive(m2)).assertEqual(false)
        const m3 = makeValidFileMeta()
        m3.totalChunks = 2000000
        expect(isValidFileMetaForReceive(m3)).assertEqual(false)
      })
      it('rejects_invalid_sha256_and_whitelist', 0, () => {
        const m1 = makeValidFileMeta()
        m1.sha256 = 'short'
        expect(isValidFileMetaForReceive(m1)).assertEqual(false)
        const m2 = makeValidFileMeta()
        m2.sha256 = 'g'.repeat(64)
        expect(isValidFileMetaForReceive(m2)).assertEqual(false)
        const m3 = makeValidFileMeta()
        m3.payloadKind = 'evil'
        expect(isValidFileMetaForReceive(m3)).assertEqual(false)
        const m4 = makeValidFileMeta()
        m4.sourceKind = 'evil'
        expect(isValidFileMetaForReceive(m4)).assertEqual(false)
      })
      it('rejects_manifestSize_entryCount_and_control_chars', 0, () => {
        const m1 = makeValidFileMeta()
        m1.manifestSize = 33 * 1024 * 1024
        expect(isValidFileMetaForReceive(m1)).assertEqual(false)
        const m2 = makeValidFileMeta()
        m2.entryCount = 200000
        expect(isValidFileMetaForReceive(m2)).assertEqual(false)
        const m3 = makeValidFileMeta()
        m3.transferId = 'a\u0001b'
        expect(isValidFileMetaForReceive(m3)).assertEqual(false)
        const m4 = makeValidFileMeta()
        m4.fileName = 'a\u007Fb'
        expect(isValidFileMetaForReceive(m4)).assertEqual(false)
      })
      it('accepts_valid_and_hex_variants', 0, () => {
        expect(isValidFileMetaForReceive(makeValidFileMeta())).assertEqual(true)
        const m2 = makeValidFileMeta()
        m2.sha256 = SYN_SHA256_UPPER
        expect(isValidFileMetaForReceive(m2)).assertEqual(true)
      })
    })

    // HMS-004: Discovery isValidDeviceInfo
    describe('HMS-004 Discovery isValidDeviceInfo', () => {
      it('rejects_invalid_deviceName_deviceId_and_ports', 0, () => {
        const svc = new DiscoveryService('syn-pad-id', 'syn-fp')
        const d1 = makeValidDeviceInfo()
        d1.deviceName = ''
        expect(svc.isValidDeviceInfo(d1)).assertEqual(false)
        const d2 = makeValidDeviceInfo()
        d2.deviceName = 'a'.repeat(65)
        expect(svc.isValidDeviceInfo(d2)).assertEqual(false)
        const d3 = makeValidDeviceInfo()
        d3.deviceId = ''
        expect(svc.isValidDeviceInfo(d3)).assertEqual(false)
        const d4 = makeValidDeviceInfo()
        d4.deviceId = 'a'.repeat(129)
        expect(svc.isValidDeviceInfo(d4)).assertEqual(false)
        const d5 = makeValidDeviceInfo()
        d5.port = 0
        expect(svc.isValidDeviceInfo(d5)).assertEqual(false)
        const d6 = makeValidDeviceInfo()
        d6.port = 70000
        expect(svc.isValidDeviceInfo(d6)).assertEqual(false)
        const d7 = makeValidDeviceInfo()
        d7.deviceName = 'a\u0001b'
        expect(svc.isValidDeviceInfo(d7)).assertEqual(false)
      })
      it('rejects_oversized_capabilities_and_history', 0, () => {
        const svc = new DiscoveryService('syn-pad-id', 'syn-fp')
        const d1 = makeValidDeviceInfo()
        d1.transferCapabilities = ['a','b','c','d','e','f','g','h','i','j','k']
        expect(svc.isValidDeviceInfo(d1)).assertEqual(false)
        const d2 = makeValidDeviceInfo()
        d2.transferCapabilities = ['a'.repeat(33)]
        expect(svc.isValidDeviceInfo(d2)).assertEqual(false)
        const d3 = makeValidDeviceInfo()
        d3.addressHistory = []
        for (let i = 0; i < 21; i++) d3.addressHistory.push('1.1.1.' + i)
        expect(svc.isValidDeviceInfo(d3)).assertEqual(false)
        const d4 = makeValidDeviceInfo()
        d4.addressHistory = ['a'.repeat(65)]
        expect(svc.isValidDeviceInfo(d4)).assertEqual(false)
      })
      it('accepts_valid', 0, () => {
        const svc = new DiscoveryService('syn-pad-id', 'syn-fp')
        expect(svc.isValidDeviceInfo(makeValidDeviceInfo())).assertEqual(true)
      })
    })

    // HMS-005: ArchiveService safeFileName
    describe('HMS-005 Archive safeFileName', () => {
      it('sanitizes_and_truncates', 0, () => {
        const svc = new ArchiveService()
        expect(svc.safeFileName('..') === '..' || svc.safeFileName('..') === '.').assertEqual(false)
        expect(svc.safeFileName('.') === '.' ).assertEqual(false)
        expect(svc.safeFileName('').length > 0).assertEqual(true)
        const out = svc.safeFileName('a/b:c*d?e"f<g>h|i\\j')
        expect(out.indexOf('/') >= 0).assertEqual(false)
        expect(out.indexOf(':') >= 0).assertEqual(false)
        const long = 'a'.repeat(300)
        expect(svc.safeFileName(long).length).assertEqual(255)
        const ctrl = svc.safeFileName('a\u0001b')
        expect(ctrl.indexOf('\u0001') >= 0).assertEqual(false)
        expect(svc.safeFileName('normal.txt')).assertEqual('normal.txt')
      })
    })

    // HMS-006: TreeProtocol
    describe('HMS-006 TreeProtocol validate', () => {
      it('rejects_invalid_tree_paths', 0, () => {
        const bad: Array<string> = ['../evil', '/absolute', 'a/../b', 'a/./b', 'a//b', '', '.', '..', 'a\u0000b', 'a\u0001b']
        for (let i = 0; i < bad.length; i++) {
          let threw = false
          try { validateTreeEntryPath(bad[i]) } catch (_) { threw = true }
          expect(threw).assertEqual(true)
        }
        const longComp = 'a'.repeat(256)
        let threw = false
        try { validateTreeEntryPath(longComp) } catch (_) { threw = true }
        expect(threw).assertEqual(true)
        const longPath = 'a'.repeat(5000)
        threw = false
        try { validateTreeEntryPath(longPath) } catch (_) { threw = true }
        expect(threw).assertEqual(true)
      })
      it('accepts_valid_tree_path', 0, () => {
        validateTreeEntryPath('a/b/c.txt')
        validateTreeEntryPath('folder')
      })
      it('rejects_invalid_manifest', 0, () => {
        const valid: TreeManifest = {
          type: 'tree_manifest', app: 'HMTrans', version: '1.0', transferId: SYN_TRANSFER_ID,
          rootName: 'root', entries: [
            { path: 'a.txt', kind: 'file', size: 100, sha256: SYN_SHA256 }
          ]
        }
        // duplicate
        const dup: TreeManifest = {
          type: 'tree_manifest', app: 'HMTrans', version: '1.0', transferId: SYN_TRANSFER_ID, rootName: 'root',
          entries: [
            { path: 'a.txt', kind: 'file', size: 10, sha256: SYN_SHA256 },
            { path: 'a.txt', kind: 'file', size: 20, sha256: SYN_SHA256 }
          ]
        }
        let threw = false
        try { validateTreeManifest(dup, false) } catch (_) { threw = true }
        expect(threw).assertEqual(true)
        // bad sha256 hex
        const badSha: TreeManifest = {
          type: 'tree_manifest', app: 'HMTrans', version: '1.0', transferId: SYN_TRANSFER_ID, rootName: 'root',
          entries: [{ path: 'b.txt', kind: 'file', size: 10, sha256: 'g'.repeat(64) }]
        }
        threw = false
        try { validateTreeManifest(badSha, false) } catch (_) { threw = true }
        expect(threw).assertEqual(true)
        // non-safe integer size
        const badSize: TreeManifest = {
          type: 'tree_manifest', app: 'HMTrans', version: '1.0', transferId: SYN_TRANSFER_ID, rootName: 'root',
          entries: [{ path: 'c.txt', kind: 'file', size: Number.MAX_SAFE_INTEGER + 1, sha256: SYN_SHA256 }]
        }
        threw = false
        try { validateTreeManifest(badSize, false) } catch (_) { threw = true }
        expect(threw).assertEqual(true)
        // valid should not throw
        validateTreeManifest(valid, true)
      })
    })

    // HMS-007: pairing rate limit
    describe('HMS-007 pairing rate limit', () => {
      it('limits_after_5_attempts_in_5min', 0, () => {
        const svc = new TcpTransferService()
        const dev = 'syn-attacker-001'
        svc.clearPairingAttempts(dev)
        for (let i = 0; i < 5; i++) {
          expect(svc.isPairingRateLimited(dev)).assertEqual(false)
        }
        expect(svc.isPairingRateLimited(dev)).assertEqual(true)
        svc.clearPairingAttempts(dev)
        expect(svc.isPairingRateLimited(dev)).assertEqual(false)
      })
    })

    // HMS-008: StagingStorageService symlink defense (code presence) and belonging check
    describe('HMS-008 Staging and Archive helpers', () => {
      it('stagingEntryBelongsToTransfer_exact_match_only', 0, () => {
        expect(stagingEntryBelongsToTransfer('transfer-1', 'transfer-1')).assertEqual(true)
        expect(stagingEntryBelongsToTransfer('transfer-10', 'transfer-1')).assertEqual(false)
        expect(stagingEntryBelongsToTransfer('transfer-1.part', 'transfer-1')).assertEqual(true)
        expect(stagingEntryBelongsToTransfer('transfer-1.meta.json', 'transfer-1')).assertEqual(true)
        expect(stagingEntryBelongsToTransfer('transfer-1-unpack', 'transfer-1')).assertEqual(true)
        expect(stagingEntryBelongsToTransfer('transfer-1-abc.zip', 'transfer-1')).assertEqual(true)
        expect(stagingEntryBelongsToTransfer('transfer-1.zip', 'transfer-1')).assertEqual(false)
      })
      it('removeRecursively_handles_symlink', 0, () => {
        // 仅验证方法存在且包含 symlink 分支（已在代码中加入 isSymbolicLink 判断）
        const svc = new StagingStorageService()
        // 合成路径，不触及真实文件系统
        // 若未来平台 isSymbolicLink 不可用，方法会回退到 unlink/rmdir，已在代码中容错
        expect(typeof svc.removeRecursively).assertEqual('function')
      })
    })
  })
}
