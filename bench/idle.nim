## What idle connections cost: `Connections` accepted sockets sit in a read
## that never gets a byte, and the process CPU time over `Seconds` is
## printed. With -d:rawIdle the readers park through the raw TCP owner.
import std/[assertions, syncio]
import zal_net
when defined(rawIdle):
  import zal_net/raw/tcp as rawtcp
  const Reader = "raw"
else:
  const Reader = "conn"

const
  Connections {.intdefine.} = 1000
  Seconds {.intdefine.} = 10

type
  TimeVal {.importc: "struct timeval", header: "<sys/time.h>".} = object
    tv_sec, tv_usec: clong
  Usage {.importc: "struct rusage", header: "<sys/resource.h>".} = object
    ru_utime, ru_stime: TimeVal
    ru_nvcsw, ru_nivcsw: clong

proc getrusage(who: cint; usage: ptr Usage): cint {.importc, header: "<sys/resource.h>".}

proc used(): tuple[cpuUs, switches: int64] =
  var u = default(Usage)
  discard getrusage(0, addr u)
  result = (int64(u.ru_utime.tv_sec + u.ru_stime.tv_sec) * 1_000_000 +
              int64(u.ru_utime.tv_usec + u.ru_stime.tv_usec),
            int64(u.ru_nvcsw + u.ru_nivcsw))

type Shared = ref object
  accepted, never: Event
  error: ErrorCode

proc hold(accepted: sink Conn) {.passive.} =
  var c = accepted
  var buffer = newSeq[byte](64)
  when defined(rawIdle):
    var s = default(rawtcp.TcpStream)
    var fd = releaseDescriptor(c)
    assert adoptTcp(addr s, fd, 0), "cannot adopt an accepted socket"
    discard recvInto(addr s, buffer, never)
  else:
    try: discard c.read(buffer)
    except ErrorCode: discard

proc acceptAll(listener: ptr Listener; shared: Shared) {.passive.} =
  try:
    for i in 0..<Connections:
      var c = accept(listener[], afterMs(30000))
      assert trySpawnTask(hold(c)), "accept " & $i & ": cannot start a reader"
  except ErrorCode as error: shared.error = error
  setEvent(addr shared.accepted)

proc main() {.passive.} =
  try:
    var listener = listen(0, "127.0.0.1")
    let shared = Shared()
    assert trySpawnTask(acceptAll(addr listener, shared)), "cannot start the accept task"
    var clients: seq[Conn] = @[]
    for i in 0..<Connections:
      clients.add connect("127.0.0.1", listener.port, afterMs(30000))
    assert wait(addr shared.accepted, afterMs(30000)) == wrReady, "accept: not done after 30 s"
    assert shared.error == Success, "accept: " & $shared.error
    discard wait(addr shared.never, afterMs(1000))
    let before = used()
    discard wait(addr shared.never, afterMs(Seconds * 1000))
    let after = used()
    echo "reader=", Reader, " workers=", runtimeWorkers(), " connections=", Connections,
         " seconds=", Seconds, " cpu_ms=", (after.cpuUs - before.cpuUs) div 1000,
         " switches_per_second=", (after.switches - before.switches) div Seconds
    quit 0
  except ErrorCode as error:
    echo error
    assert false

assert runMain(main())
