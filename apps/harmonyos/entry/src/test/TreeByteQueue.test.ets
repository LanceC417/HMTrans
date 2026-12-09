import { describe, expect, it } from '@ohos/hypium'
import { TreeByteQueue } from '../main/ets/services/TreeByteQueue'

function bytes(buffer: ArrayBuffer | undefined): string {
  return buffer === undefined ? 'EOF' : new Uint8Array(buffer).join(',')
}

export default function treeByteQueueTest(): void {
  describe('TreeByteQueue', () => {
    it('keeps cross-entry bytes in front of packets already queued', 0, async () => {
      const queue = new TreeByteQueue()
      // 清单或前一个小文件的尾部，与后续多个条目共用 TCP 分片。
      queue.push(new Uint8Array([1, 2, 3, 4, 5, 6]).buffer as ArrayBuffer)
      queue.push(new Uint8Array([7, 8, 9]).buffer as ArrayBuffer)
      queue.close()
      expect(bytes(await queue.next(2))).assertEqual('1,2')
      expect(bytes(await queue.next(1))).assertEqual('3')
      expect(bytes(await queue.next(5))).assertEqual('4,5,6')
      expect(bytes(await queue.next(2))).assertEqual('7,8')
      expect(bytes(await queue.next(1))).assertEqual('9')
      expect(bytes(await queue.next(1))).assertEqual('EOF')
    })

    it('preserves bytes when the socket reuses a buffer and the consumer is waiting', 0, async () => {
      const queue = new TreeByteQueue()
      const pending = queue.next(1)
      const socketBuffer = new Uint8Array([1, 2])
      queue.push(socketBuffer.buffer as ArrayBuffer)
      socketBuffer.fill(9)
      queue.push(socketBuffer.buffer as ArrayBuffer)
      expect(bytes(await pending)).assertEqual('1')
      expect(bytes(await queue.next(1))).assertEqual('2')
      expect(bytes(await queue.next(2))).assertEqual('9,9')
    })
  })
}
