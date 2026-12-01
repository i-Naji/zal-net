## Unix connects to a listener whose backlog is full: each one either
## connects for real (a write goes through) or fails, never a success on a
## socket that is not connected. Linux answers a full backlog with EAGAIN,
## macOS refuses.
import std/[assertions, syncio]
import zal_net/rt
import zal_net/raw/[io, unix]
import zal_net/private/os

proc main() {.passive.} =
  let path = "/tmp/nn-unixbacklog-" & $getPid() & ".sock"
  var listener = listenUnix(path, backlog = 1)
  assert listener.isOpen
  var streams = default(array[6, UnixStream])
  var connected = 0
  var failed = 0
  for i in 0 ..< streams.len:
    let code = connectUnixInto(addr streams[i], path, timeoutMs = 200)
    if code == 0:
      var b = [byte i]
      assert sendFrom(addr streams[i], b, afterMs(1000)) == 1, "connect " & $i & " reported success unconnected"
      connected += 1
    else:
      assert code < 0 and not streams[i].isOpen
      failed += 1
  assert connected >= 1 and failed >= 1, $connected & " connected, " & $failed & " failed"
  for i in 0 ..< streams.len:
    if streams[i].isOpen: close(addr streams[i])
  closeNow(listener)
  echo "PASS Unix connect to a full backlog: connected or failed, never half"

assert runMain(main())
