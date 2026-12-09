/**
 * 目录树接收用的字节队列。
 * 现有接收链路通过 messageTail 串行消费消息，目录树接收需要「按声明长度精确读取」，
 * 若在同一条链里 await 后续分片会死锁；因此树模式下的分片同步入队，由独立协程消费。
 */
export class TreeByteQueue {
  private remainder?: ArrayBuffer
  private remainderOffset: number = 0
  private chunks: Array<ArrayBuffer> = []
  private waiters: Array<(chunk: ArrayBuffer | undefined) => void> = []
  private failure?: Error
  private finished: boolean = false

  push(chunk: ArrayBuffer): void {
    if (this.finished) return
    // socket 层的接收缓冲会被后续消息原地复用：无论立刻交给等待者还是排队，
    // 都必须持有拷贝。旧实现在有等待者时直接传原 buffer，消费者异步落盘时
    // 内容可能已被下一帧覆盖——表现就是随机的「目录树条目校验失败」。
    const copy = chunk.slice(0)
    const waiter = this.waiters.shift()
    if (waiter) {
      waiter(copy)
      return
    }
    this.chunks.push(copy)
  }

  fail(error: Error): void {
    if (this.finished) return
    this.failure = error
    this.finished = true
    const pending = this.waiters
    this.waiters = []
    pending.forEach((resolve: (chunk: ArrayBuffer | undefined) => void) => resolve(undefined))
  }

  close(): void {
    if (this.finished) return
    this.finished = true
    const pending = this.waiters
    this.waiters = []
    pending.forEach((resolve: (chunk: ArrayBuffer | undefined) => void) => resolve(undefined))
  }

  /** 先消费当前分片的余量，再读后续分片，不能把余量重新排到队尾。 */
  async next(limit: number): Promise<ArrayBuffer | undefined> {
    const chunk = this.remainder ?? await this.nextChunk()
    if (chunk === undefined) return undefined
    const start = this.remainderOffset
    const end = Math.min(start + limit, chunk.byteLength)
    if (end < chunk.byteLength) {
      this.remainder = chunk
      this.remainderOffset = end
    } else {
      this.remainder = undefined
      this.remainderOffset = 0
    }
    return start === 0 && end === chunk.byteLength ? chunk : chunk.slice(start, end)
  }

  private async nextChunk(): Promise<ArrayBuffer | undefined> {
    if (this.chunks.length > 0) return this.chunks.shift()
    if (this.finished) {
      if (this.failure) throw this.failure
      return undefined
    }
    return await new Promise<ArrayBuffer | undefined>((resolve) => {
      this.waiters.push(resolve)
    })
  }
}
