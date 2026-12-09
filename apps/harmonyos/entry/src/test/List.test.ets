import protocolAndStateTest from './ProtocolAndState.test'
import defensiveAuditTest from './DefensiveAudit.test'
import defensiveUiAuditTest from './DefensiveUiAudit.test'
import treeByteQueueTest from './TreeByteQueue.test'

export default function testsuite(): void {
  protocolAndStateTest()
  defensiveAuditTest()
  defensiveUiAuditTest()
  treeByteQueueTest()
}
