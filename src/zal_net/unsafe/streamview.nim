## A borrowed byte-stream adapter for runtime composition. The context and
## operation table must outlive every pending operation. Copying this small view
## does not copy or retain its owner. Views never close or dispose resources.
## Callbacks run on the caller's loop; they must honor the supplied deadline and
## cancellation token without terminal interruption of their owner. Callbacks
## borrow the token; StreamView retains it until the operation returns.
import zal_net/rt/time
import zal_net/errors
import zal_net/rt/cancel
export time, errors

type
  StreamOps* = object
    recv*: proc (ctx: pointer; buf: var openArray[byte]; deadline: Deadline;
                 stop: nil CancelToken): int {.nimcall, passive.}
    send*: proc (ctx: pointer; data: openArray[byte]; deadline: Deadline;
                 stop: nil CancelToken): int {.nimcall, passive.}
    shutdownWrite*: proc (ctx: pointer) {.nimcall.}
    interrupt*: proc (ctx: pointer) {.nimcall.}

  StreamOpsPtr* = ptr StreamOps
  StreamView* = object
    context: nil pointer
    ops: nil StreamOpsPtr

proc unsafeBorrowStream*(context: pointer; ops: StreamOpsPtr): StreamView =
  StreamView(context: context, ops: ops)

func isOpen*(s: StreamView): bool {.inline.} = s.ops != nil and s.context != nil

proc recvInto*(s: StreamView; buf: var openArray[byte]; deadline = never;
               stop: nil CancelToken = nil): int {.passive.} =
  ## Up to `buf.len` bytes: how many, 0 at the end of the stream, <0 on an
  ## error or timeout.
  if buf.len == 0: return 0
  retain(stop)
  defer: release(stop)
  let table = s.ops
  let context = s.context
  if table == nil or context == nil: return ResourceClosed
  if cancelled(stop): return ECancelled
  result = table.recv(context, buf, deadline, stop)

proc sendFrom*(s: StreamView; data: openArray[byte]; deadline = never;
               stop: nil CancelToken = nil): int {.passive.} =
  ## Some of `data`, at least one byte: how many, <0 on an error or timeout.
  if data.len == 0: return 0
  retain(stop)
  defer: release(stop)
  let table = s.ops
  let context = s.context
  if table == nil or context == nil: return ResourceClosed
  if cancelled(stop): return ECancelled
  result = table.send(context, data, deadline, stop)

proc shutdownWrite*(s: StreamView) =
  let table = s.ops
  let context = s.context
  if table != nil and context != nil: table.shutdownWrite(context)

proc interrupt*(s: StreamView) =
  let table = s.ops
  let context = s.context
  if table != nil and context != nil: table.interrupt(context)
