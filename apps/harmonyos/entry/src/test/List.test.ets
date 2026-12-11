import protocolAndStateTest from './ProtocolAndState.test'
import defensiveAuditTest from './DefensiveAudit.test'
import defensiveUiAuditTest from './DefensiveUiAudit.test'
import treeByteQueueTest from './TreeByteQueue.test'
import receiveVerificationTest from './ReceiveVerification.test'

export default function testsuite(): void {
  protocolAndStateTest()
  defensiveAuditTest()
  defensiveUiAuditTest()
  treeByteQueueTest()
  receiveVerificationTest()
}
