## An accept that keeps failing with an error acceptNow does not classify
## (here on a datagram socket, so accept(2) answers EOPNOTSUPP every time)
## backs the accept loop off instead of spinning it, and closeListener
## still ends the loop.
import std/[assertions, syncio, atomics]
import zal_net/rt
import zal_net/raw/[io, socket]
import zal_net/private/core/waitq
import zal_net/net/sockaddr
import zal_net/relay
import zal_net/private/os

proc cpuClock(): clong {.importc: "clock", header: "<time.h>".}
const ClocksPerMs = 1000   # CLOCKS_PER_SEC is a million on Linux and macOS

var accepts, ended: int

proc loop(fd: cint) {.passive.} =
  acceptEach(fd):
    closeFd(accepted)
    discard atomicFetchAdd(accepts, 1, moRelaxed)
  atomicStore(ended, 1, moRelease)

proc cpuMsOver(ms: int): int {.passive.} =
  let before = cpuClock()
  parkUntil(afterMs(ms))
  result = int(cpuClock() - before) div ClocksPerMs

proc main() {.passive.} =
  let quiet = cpuMsOver(200)
  let fd = sockSocket(AF_INET, SOCK_DGRAM, 0)
  assert fd >= 0
  setNonblock(fd)
  assert registerListener(fd)
  assert trySpawnTask(loop(fd))
  let failing = cpuMsOver(200)
  assert failing - quiet < 100, "failing accept spun: " & $failing & " ms of CPU, " & $quiet & " idle"
  assert closeListener(fd, deadline = afterMs(2000)) == wrReady, "accept loop did not close"
  let by = afterMs(2000)
  while atomicLoad(ended, moAcquire) == 0 and monoNow() < by: parkUntil(afterMs(1))
  assert atomicLoad(ended, moAcquire) == 1 and atomicLoad(accepts, moRelaxed) == 0
  echo "PASS a failing accept backs off and the loop still closes"

assert runMain(main())
