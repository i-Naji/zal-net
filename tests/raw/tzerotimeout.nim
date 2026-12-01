## A zero timeout is no limit: connecting, dialing, reading and a relay's
## sends wait for the peer instead of failing at once.
import std/[assertions, syncio, atomics]
import zal_net/engine
import zal_net/raw/[tcp, unix]
import zal_net/net/dial as netdial
import zal_net/private/os

var written: int
var drained: int

proc writeLater(fd: cint) {.passive.} =
  parkUntil(afterMs(50))
  var bytes = [byte 5, 6, 7]
  assert writeSome(fd, addr bytes[0], bytes.len) == bytes.len
  discard atomicFetchAdd(written, 1, moRelease)

proc drainLater(fd: cint; total: int) {.passive.} =
  parkUntil(afterMs(50))
  var buf = default(array[65536, byte])
  var got = 0
  while got < total:
    let n = waitRead(fd, addr buf[0], buf.len, 2000)
    assert n > 0
    got += n
  atomicStore(drained, got, moRelease)

proc endpoint(host: string; port: uint16): Endpoint =
  result = default(Endpoint)
  assert parseHost(host, port, result)

proc main() {.passive.} =
  var listener = listenTcp(0, "127.0.0.1")
  assert listener.isOpen
  let port = listener.port
  let destination = initSocketAddress(loopback4(), port)

  var raw = default(TcpStream)
  assert connectInto(addr raw, destination, timeoutMs=0) == 0, "address connect"
  close(addr raw)
  assert connectInto(addr raw, "127.0.0.1", port, timeoutMs=0) == 0, "host connect"
  close(addr raw)

  let hostFd = netdial.dialHost("127.0.0.1", port, timeoutMs=0)
  assert hostFd >= 0, "dialHost"
  closeFd(hostFd)
  let endpointFd = dialEndpoint(endpoint("127.0.0.1", port), timeoutMs=0)
  assert endpointFd >= 0, "dialEndpoint"
  closeFd(endpointFd)
  var direct = DirectDialer(noDelay: true, timeoutMs: 0, device: "", mark: 0)
  let dialed = dialStream(dialer(addr direct), endpoint("127.0.0.1", port), afterMs(2000))
  assert dialed.fd >= 0 and dialed.code == 0, "zeroed DirectDialer " & $dialed.code
  closeFd(dialed.fd)
  closeNow(listener)

  let path = "/tmp/nn-zerotimeout-" & $getPid() & ".sock"
  var local = listenUnix(path)
  assert local.isOpen
  var unixRaw = default(UnixStream)
  assert connectUnixInto(addr unixRaw, path, timeoutMs=0) == 0, "Unix connect"
  close(addr unixRaw)
  closeNow(local)

  # Reads with no idle limit outlast a quiet peer.
  let (near, far) = openPair()
  var got = default(array[3, byte])
  assert trySpawnTask(writeLater(far))
  assert waitRead(near, addr got[0], got.len, 0) == 3, "waitRead"
  var stamp = 0'i64
  touchIo(addr stamp)
  assert trySpawnTask(writeLater(far))
  assert waitRead(near, addr got[0], got.len, 0, addr stamp) == 3, "waitRead with activity"
  assert trySpawnTask(writeLater(far))
  assert readExact(near, addr got[0], got.len, 0), "readExact"

  # A relay without a timeout: a send that waits for room, with a token.
  let r = newRelay(0)
  assert r != nil
  if r == nil: quit "no relay"
  r.fd = near
  var fill = default(array[65536, byte])
  var queued = 0
  while true:
    let n = writeSome(near, addr fill[0], fill.len)
    if n <= 0: break
    queued += n
  let live = newCancelToken()
  var reply = [byte 9, 8, 7, 6]
  assert trySpawnTask(drainLater(far, queued + reply.len))
  var res = 0
  var ok = false
  sendAll(r, near, addr reply[0], reply.len, res, ok, live)
  assert ok, "relay sendAll " & $res
  release live
  let by = afterMs(2000)
  while atomicLoad(drained, moAcquire) == 0 and monoNow() < by: parkUntil(afterMs(1))
  assert atomicLoad(drained, moAcquire) == queued + reply.len
  closeRelay(r)
  closeFd(far)
  assert atomicLoad(written, moAcquire) == 3
  echo "PASS zero timeouts: connect, dial, read and relay send wait"

assert runMain(main())
