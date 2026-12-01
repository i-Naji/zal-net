## Standard-pool adapter. Nonblocking native I/O borrows caller buffers;
## only readiness and timers enter std/ioring. No std reactor state is changed.
when not defined(gcAtomicArc):
  {.error: "Standard runtime handles require --mm:atomicArc".}

import std/[syncio, assertions]
import std/atomics
import std/ticketlocks
import std/stripes
from std/rawthreads import getThreadId
from zal_net/private/os import sleepUs, PollFd, PollIn, PollOut, sockPoll
from zal_net/private/os import wakePair, wakeSignal, wakeDrain
from zal_net/private/os import fdLimits
from zal_net/private/sys/env import tasksFromEnv, MaxTasks
import std/threadpool
import std/ioring
import zal_net/rt/time
import zal_net/private/core/waitq
import zal_net/private/backend/efdpool
import zal_net/private/core/parked
import zal_net/private/services

proc closeFd*(fd: cint) =
  ## Final native release after borrowers drain. Cancellation is requested
  ## separately; this operation does not retire another lane's pending waits.
  ioring.closeFdRaw(fd)

proc closeFdRaw*(fd: cint) =
  ## Close a descriptor with no pending operations.
  ioring.closeFdRaw(fd)

const ExternalCapacity = 8192
# Admitted tasks; ZAL_TASKS, else the descriptor limit. Most tasks hold a socket.
var gTaskLimit = ExternalCapacity
var external: FifoStripe[Continuation]
external.init(ExternalCapacity)
let entryThread = getThreadId()

proc enqueueExternal(queue: var FifoStripe[Continuation]; c: Continuation): bool {.sync.} =
  # FifoStripe serializes its storage internally.
  {.cast(assumeSync).}:
    result = queue.tryEnqueue(c)

proc dequeueExternal(queue: var FifoStripe[Continuation]; incoming: var openArray[Continuation]): int {.sync.} =
  {.cast(assumeSync).}:
    result = queue.tryBulkDequeue(incoming.len, incoming)

proc prepareRoot(root: var CoroutineBase; completion: Continuation) {.sync.} =
  # The process entry winner initializes this before publishing its first task.
  {.cast(assumeSync).}:
    root.caller = completion

const ResumeSteps = 128
const HandoffSteps {.intdefine: "zalHandoffSteps".} = 2
const SliceMs = 10
const SliceMaxMs = 200
const HangMaxMs = 50
# A wrapper may still have completion work after its child releases admission.
var gResuming: int
var gResumed: int   # chains finished so far: the runner's sign of a busy pool
var resumeAnchor = default(CoroutineBase)

proc finishedResume(frame: ptr CoroutineBase): Continuation {.nimcall.} =
  discard atomicFetchSub(gResuming, 1, moAcquireRelease)
  discard atomicFetchAdd(gResumed, 1, moRelaxed)
  result = default(Continuation)

proc resumeChain(c: Continuation) {.passive.} =
  # Preserve the child's completion caller. Bound immediate steps to return
  # control to the pool and limit stack growth in generated passive loops.
  var pending = c
  var steps = 0
  # Handing a chain back lets an idle worker take it. Where idle workers
  # sleep in the reactor that is cheap and spreads the load; where they nap
  # and poll, every handoff is stolen at once and the chain ping-pongs.
  let limit = if workerCount == 1 or not gReactorWaits: ResumeSteps else: HandoffSteps
  while pending.fn != nil:
    pending = advance(pending)
    inc steps
    if pending.fn != nil and steps == limit:
      let resume = delay()
      if isPoolWorker(): submit(resume)
      else: discard submitNop(never, resume)
      suspend()
      steps = 0

proc grouped(c: Continuation): Continuation =
  discard atomicFetchAdd(gResuming, 1, moAcquireRelease)
  result = delay(resumeChain(c))
  result.env[].caller = Continuation(fn: finishedResume, env: addr resumeAnchor)

var spawnTurn: int

# The process runner sleeps in its I/O lane. A read end parked there wakes it
# for a foreign thread's handoff or a stop request; writing the other end is
# all a signal handler has to do.
const RunnerIdleMs = 100
const RunnerQuietTurns = 10
var runnerEnds = [-1, -1]   # read, write
var runnerArmed, runnerNudged: int
var runnerAnchor = default(CoroutineBase)

proc runnerWoke(frame: ptr CoroutineBase): Continuation {.nimcall.} =
  atomicStore(runnerArmed, 0, moRelease)
  result = default(Continuation)

proc nudgeRunner() =
  let w = cint(atomicLoad(runnerEnds[1], moAcquire))
  if w >= 0 and atomicExchange(runnerNudged, 1, moAcquireRelease) == 0: wakeSignal(w)

proc schedule(c: Continuation) =
  if isPoolWorker() or getThreadId() == entryThread:
    # A task parks on the lane of the worker that runs it and stays there, so
    # where it starts decides where it lives: deal new tasks round the workers.
    if workerCount > 1:
      submit(grouped(c), atomicFetchAdd(spawnTurn, 1, moRelaxed) and 0x7FFF_FFFF)
    else:
      submit(grouped(c))
  else:
    # Message handoff to the process runner. A foreign thread never polls a
    # standard lane or runs a passive I/O continuation through caller-runs.
    while not enqueueExternal(external, c): sleepUs(1000)
    nudgeRunner()

var gStopReq, gFinished, gActive: int
var gWorkers: int

proc poolWorkers(): int {.inline.} =
  # The pool forgets its size when it shuts down.
  result = workerCount
  if result == 0: result = atomicLoad(gWorkers, moAcquire)
var gAdmission: TicketLock
var taskAnchor = default(CoroutineBase)
var rootAnchor = default(CoroutineBase)

proc beStopping*(): bool {.inline.} = atomicLoad(gStopReq, moSequentiallyConsistent) != 0

proc admitTask(): bool =
  gAdmission.acquire()
  result = not beStopping() and atomicLoad(gActive, moAcquire) < atomicLoad(gTaskLimit, moRelaxed)
  if result: discard atomicFetchAdd(gActive, 1, moAcquireRelease)
  gAdmission.release()

proc admitCleanupTask(): bool =
  ## Existing resources may need cleanup after stop admission closes. The
  ## runner and this check share the lock, so cleanup cannot enter after drain.
  gAdmission.acquire()
  result = atomicLoad(gFinished, moAcquire) == 0 and
    (not beStopping() or atomicLoad(gActive, moAcquire) > 0 or
      atomicLoad(gResuming, moAcquire) > 0)
  if result: discard atomicFetchAdd(gActive, 1, moAcquireRelease)
  gAdmission.release()

proc finishedTask(frame: ptr CoroutineBase): Continuation {.nimcall.} =
  discard atomicFetchSub(gActive, 1, moAcquireRelease)
  result = default(Continuation)

proc finishedRoot(frame: ptr CoroutineBase): Continuation {.nimcall.} =
  discard atomicFetchSub(gActive, 1, moAcquireRelease)
  result = frame.caller

proc tracked(c: Continuation): Continuation =
  result = c
  result.env[].caller = Continuation(fn: finishedTask, env: addr taskAnchor)

proc beInit*() =
  initIoRing()
  initParked()
  initWakes()
  when not defined(windows):
    if atomicLoad(runnerEnds[0], moAcquire) < 0:
      var r, w = cint(-1)
      if wakePair(r, w):
        atomicStore(runnerEnds[0], int(r), moRelease)
        atomicStore(runnerEnds[1], int(w), moRelease)
    atomicStore(runnerArmed, 0, moRelease)
  var limit = tasksFromEnv("ZAL_TASKS")
  if limit == 0:
    var soft = 0
    var hard = 0
    if fdLimits(soft, hard): limit = min(max(soft, ExternalCapacity), MaxTasks)
    else: limit = ExternalCapacity
  atomicStore(gTaskLimit, limit, moRelaxed)

proc beStop*() =
  ## Signal-safe request. The process runner performs joining after tasks drain.
  closeServiceAdmission()
  atomicStore(gStopReq, 1, moSequentiallyConsistent)
  nudgeRunner()

proc beRun*() =
  ## The main thread alone services the standard foreign lane. Library-owned
  ## tasks retain an admission until their complete passive body has returned.
  var completions = default(array[16, IoCompletion])
  var swept = false
  var quiet = 0
  var seenResumed = 0
  while true:
    if not swept and beStopping():
      swept = true
      interruptParked()
      wakeLeased()
    gAdmission.acquire()
    let drained = beStopping() and atomicLoad(gActive, moAcquire) == 0 and
      atomicLoad(gResuming, moAcquire) == 0
    gAdmission.release()
    if drained and joinProcessServices(): break
    if beStopping(): discard joinProcessServices()
    # Arm before looking at the queue: a handoff that lands after the look
    # finds the flag clear and writes the wake.
    let wakeFd = cint(atomicLoad(runnerEnds[0], moAcquire))
    let parks = not defined(windows) and gReactorWaits and wakeFd >= 0
    if parks and atomicLoad(runnerArmed, moAcquire) == 0:
      atomicStore(runnerNudged, 0, moRelease)
      wakeDrain(wakeFd)
      atomicStore(runnerArmed, 1, moRelease)
      discard submitPollAdd(wakeFd, never, {evRead},
                            Continuation(fn: runnerWoke, env: addr runnerAnchor))
    var incoming = default(array[64, Continuation])
    let count = dequeueExternal(external, incoming)
    for i in 0..<count: submit(grouped(incoming[i]))
    # Under load the runner keeps its millisecond turn; it sleeps in the lane
    # only after the pool has been quiet for a while.
    let resumed = atomicLoad(gResumed, moRelaxed)
    if count > 0 or resumed != seenResumed: quiet = 0
    else: inc quiet
    seenResumed = resumed
    if parks and quiet >= RunnerQuietTurns and not beStopping():
      discard reactorPoll(RunnerIdleMs)
      discard pollCompletions(completions)
    else:
      discard pollCompletions(completions)
      sleepUs(1000)
  atomicStore(gWorkers, workerCount, moRelease)
  shutdown()
  closeWakePool()
  atomicStore(gFinished, 1, moRelease)

proc runtimeWorkers*(): int = poolWorkers()
  ## Pool workers. A service starts one accept loop per worker; which
  ## worker runs each one is the pool's choice.

proc onLoop*(): bool {.inline.} = isPoolWorker()

proc pollSees(fd: cint; write: bool): bool =
  var p = PollFd(fd: fd, events: PollIn)
  if write: p.events = PollOut
  result = sockPoll(addr p, 1, 0) != 0

template beParkFd*(fd: cint; write, listener: bool; deadline: Deadline; res: var int; sliced = true) =
  block:
    res = -1
    var dir = {evRead}
    if write: dir = {evWrite}
    let until = deadline
    var slice = SliceMs
    var hangMs = 1
    while true:
      let cont = delay()
      let step = if not sliced or until <= afterMs(SliceMaxMs): until else: earlier(until, afterMs(slice))
      discard submitPollAdd(fd, step, dir, grouped(cont), addr res)
      suspend()
      if beStopping():
        res = ECancelled
        break
      if res == time.IoTimedOut and not expired(until):
        # A polling slice is not readiness. Keep the original deadline so
        # callers with relative idle timeouts cannot restart it every slice.
        slice = min(slice * 2, SliceMaxMs)
        continue
      if res == 0:
        # io_uring reports the hang-up bits too (a peer's half-close fires a
        # write poll), and std/ioring maps a poll fired only for those to 0.
        # Report what poll(2) sees something on; a socket merely full behind
        # a half-closed peer waits on, backing off.
        if pollSees(fd, write):
          res = toEventMask(dir)
          break
        let pause = delay()
        discard submitTimeout(earlier(until, afterMs(hangMs)), grouped(pause))
        suspend()
        if expired(until):
          res = time.IoTimedOut
          break
        hangMs = min(hangMs * 2, HangMaxMs)
        continue
      break

template beParkUntil*(deadline: Deadline) =
  block:
    let until = deadline
    var slice = SliceMs
    while not beStopping() and not expired(until):
      let cont = delay()
      discard submitTimeout(earlier(until, afterMs(slice)), grouped(cont))
      suspend()
      slice = min(slice * 2, SliceMaxMs)

template beYield*() =
  ## On a worker the continuation is staged on the private ring, flushed only
  ## after this step returns, so it cannot race the suspending frame.
  block:
    let cont = delay()
    if isPoolWorker(): submit(grouped(cont))
    else: discard submitNop(never, grouped(cont))
    suspend()

template beTrySpawn*(call: untyped): bool =
  block:
    let accepted = admitTask()
    if accepted: schedule(tracked(delay(call)))
    accepted

template beTryCleanup*(call: untyped): bool =
  block:
    let accepted = admitCleanupTask()
    if accepted: schedule(tracked(delay(call)))
    accepted

template beSpawn*(call: untyped) =
  discard beTrySpawn(call)

template beTryRoot*(call: untyped; completion: Continuation): bool =
  block:
    let accepted = admitTask()
    if accepted:
      prepareRoot(rootAnchor, completion)
      let rootContinuation: Continuation = delay(call)
      rootContinuation.env[].caller = Continuation(fn: finishedRoot, env: addr rootAnchor)
      schedule(rootContinuation)
    accepted

proc beStartInline*(c: Continuation) =
  # complete now owns a Join; advance preserves our existing completion caller.
  var pending = grouped(c)
  while pending.fn != nil:
    pending = advance(pending)

template beStartConn*(call: untyped) =
  ## Inline until the first park; the pool places the rest.
  if admitTask():
    if isPoolWorker() or getThreadId() == entryThread: beStartInline(tracked(delay(call)))
    else: schedule(tracked(delay(call)))

# ------------------------------------------------------------ wait nodes

proc stageResume(c: Continuation) =
  ## A resume must become visible only after its current passive step returns.
  ## Workers stage on their private ring. The process runner stages through its
  ## own I/O lane, which only that thread polls after returning from this step.
  if isPoolWorker(): submit(grouped(c))
  else:
    assert getThreadId() == entryThread, "passive waits require a pool worker or the process runner"
    discard submitNop(never, grouped(c))

proc beSchedule*(c: Continuation) =
  stageResume(c)

proc bePrepareNode*(n: ptr WaitNode): bool =
  n.ringRes = 0
  result = leaseWake(n.efd, n.efdW)

proc observeNode(n: ptr WaitNode; deadline: Deadline; sliced: bool) {.passive.} =
  # Stop is checked before each poll: the lease was recorded first, so
  # either this sees it or the runner's stop signal reaches the poll.
  var slice = SliceMs
  while atomicLoad(n.state, moAcquire) == nsParked:
    if beStopping():
      if tryClaim(n, wrClosed): atomicStore(n.state, nsFired, moRelease)
    elif expired(deadline):
      if tryClaim(n, wrTimedOut): atomicStore(n.state, nsFired, moRelease)
    else:
      let wake = delay()
      let until = if sliced: earlier(deadline, afterMs(slice)) else: deadline
      discard submitPollAdd(n.efd, until, {evRead}, grouped(wake), addr n.ringRes)
      suspend()
      slice = min(slice * 2, SliceMaxMs)
  # A remote winner may still be publishing its result and wake byte.
  while atomicLoad(n.state, moAcquire) != nsFired: cpuRelax()

proc beArmNode*(n: ptr WaitNode; deadline: Deadline) =
  let watcher = delay(observeNode(n, deadline, not wakeTracked(n.efd)))
  watcher.env[].caller = n.cont
  stageResume(watcher)

proc beSettleNode*(n: ptr WaitNode; armed: bool) =
  ## The watcher returned only after its final readiness completion and claim.
  if armed: drainWake(n.efd)
  returnWake(n.efd, n.efdW)

proc beResumeNode*(n: ptr WaitNode) =
  ## Called once, by the claim winner, from any thread. The waiter may run
  ## as soon as the write lands; it spins until nsFired before touching the
  ## node, and the node is not touched after that store.
  signalWake(n.efdW)
  atomicStore(n.state, nsFired, moRelease)

# ------------------------------------------------------------------ shards

proc beShardCount*(): int = poolWorkers() + 1
  ## One shard per pool worker, plus one shared by every other thread.

proc beShardId*(): int {.inline.} =
  if isPoolWorker(): result = threadIdx
  else: result = poolWorkers()

proc beFinished*(): bool = atomicLoad(gFinished, moAcquire) != 0

template beTryStartConn*(call: untyped): bool =
  block:
    let accepted = admitTask()
    if accepted:
      if isPoolWorker() or getThreadId() == entryThread: beStartInline(tracked(delay(call)))
      else: schedule(tracked(delay(call)))
    accepted
