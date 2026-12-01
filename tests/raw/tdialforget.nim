## A direct dial and `dialEndpoint` forget a cached name only when its
## addresses failed: a dial ended by its deadline or by a cancel keeps it.
import std/[assertions, syncio]
import zal_net/engine
import zal_net/raw/tcp

proc endpoint(host: string; port: uint16): Endpoint =
  result = default(Endpoint)
  assert parseHost(host, port, result)

proc cancelSoon(t: CancelToken) {.passive.} =
  parkUntil(afterMs(50))
  cancel t

proc cached(): bool {.passive.} =
  ## With the blocking pool stopped only the cache answers.
  var addrs = default(array[MaxAddrs, SockAddrBuf])
  result = resolveAsync("localhost", 80, SOCK_STREAM, 0.cint, resolveBuffer(addrs)) > 0

proc main() {.passive.} =
  var open = listenTcp(0, "127.0.0.1")
  assert open.isOpen
  var direct = DirectDialer(noDelay: true, timeoutMs: 2000, device: "", mark: 0)
  let d = dialer(addr direct)
  let first = dialStream(d, endpoint("localhost", open.port), afterMs(2000))
  assert first.fd >= 0, "localhost dial"
  closeFd(first.fd)
  var accepted = accept(open, deadline=afterMs(2000))
  close(addr accepted)
  closeNow(open)

  # A listener that never accepts, its backlog filled: connects hang.
  var full = listenTcp(0, "127.0.0.1", backlog = 1)
  assert full.isOpen
  let port = full.port
  var fillers = default(array[8, TcpStream])
  for i in 0 ..< fillers.len:
    discard connectInto(addr fillers[i], initSocketAddress(loopback4(), port), deadline=afterMs(100))

  let late = dialStream(d, endpoint("localhost", port), afterMs(150))
  assert late.fd < 0 and late.code == IoTimedOut, "deadline dial " & $late.code
  let stop = newCancelToken()
  assert trySpawnTask(cancelSoon(stop))
  let stopped = dialStream(d, endpoint("localhost", port), afterMs(2000), stop)
  assert stopped.fd < 0 and stopped.code == ECancelled, "cancelled dial " & $stopped.code
  release stop
  assert dialEndpoint(endpoint("localhost", port), deadline=afterMs(150)) < 0
  let again = newCancelToken()
  assert trySpawnTask(cancelSoon(again))
  assert dialEndpoint(endpoint("localhost", port), stop=again) < 0
  release again

  stopBlockingPool()
  while not joinBlockingPool(): parkUntil(afterMs(1))
  assert cached(), "a dial ended by its deadline or a cancel forgot the name"

  # Every address refused: the name goes, and nothing can look it up again.
  for i in 0 ..< fillers.len:
    if fillers[i].isOpen: close(addr fillers[i])
  closeNow(full)
  # Windows takes about two seconds to refuse a loopback address, which is
  # the first dialer's own limit: a dial that ran into it keeps the name.
  var patient = DirectDialer(noDelay: true, timeoutMs: 15000, device: "", mark: 0)
  let refused = dialStream(dialer(addr patient), endpoint("localhost", port), afterMs(30000))
  assert refused.fd < 0 and refused.code < 0
  assert not cached(), "refused addresses kept the name"
  echo "PASS dial forgets a name only when its addresses fail"

assert runMain(main())
