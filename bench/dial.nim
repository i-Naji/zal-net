## Connections per second: connect, one byte each way, close, one after
## another. With -d:benchTls every connection also runs a handshake, and
## with -d:benchResume the client keeps sessions so all but the first resume.
import std/[assertions, syncio, algorithm]
import zal_net
when defined(benchTls):
  # Build with --path:../zal-tls/src and the AWS-LC flags, and run from the
  # zal-tls checkout: the certificates come from its tests/data.
  import zal_tls as tls
  import zal_tls/secure
  type
    ClientSetup = tls.ClientConfig
    ServerSetup = tls.ServerConfig
  const Protocol = (when defined(benchResume): "tls-resumed" else: "tls")
else:
  type
    ClientSetup = bool
    ServerSetup = bool
  const Protocol = "tcp"

const Dials {.intdefine.} = 2000

type Server = ref object
  done: Event
  error: ErrorCode

proc answer(listener: ptr Listener; setup: ServerSetup; server: Server) {.passive.} =
  try:
    var one = newSeq[byte](1)
    for i in 0..<Dials:
      var c = accept(listener[], afterMs(30000))
      when defined(benchTls):
        c.secure(setup, afterMs(30000))
      if c.read(one, afterMs(30000)) == 1:
        c.write(one, afterMs(30000))
        c.shutdownWrite()
        discard c.read(one, afterMs(30000))
      close c
  except ErrorCode as error: server.error = error
  setEvent(addr server.done)

when defined(benchTls):
  proc text(path: string): string =
    try: result = readFile(path)
    except: quit "missing TLS fixture: " & path

proc main() {.passive.} =
  try:
    when defined(benchTls):
      var clientSetup = tls.newClientConfig(tls.pemTrust(text("tests/data/root.pem")))
      var serverSetup = tls.newServerConfig(text("tests/data/leaf.pem") & text("tests/data/inter.pem"),
                                            text("tests/data/leaf.key"))
      when defined(benchResume):
        tls.keepSessions(clientSetup)
        assert tls.issueTickets(serverSetup), "server: cannot issue session tickets"
    else:
      let clientSetup = false
      let serverSetup = false
    var listener = listen(0, "127.0.0.1")
    let server = Server()
    assert trySpawnTask(answer(addr listener, serverSetup, server)), "cannot start the server task"
    var samples = newSeq[int64](Dials)
    var one = newSeq[byte](1)
    let started = monoNow()
    for i in 0..<Dials:
      let before = monoNow()
      var c = connect("127.0.0.1", listener.port, afterMs(30000))
      when defined(benchTls):
        c.secure(clientSetup, "test.example", afterMs(30000))
      c.write(one, afterMs(30000))
      assert c.read(one, afterMs(30000)) == 1, "dial " & $i & ": no reply"
      samples[i] = int64(monoNow()) - int64(before)
      c.shutdownWrite()
      discard c.read(one, afterMs(30000))
      close c
    let elapsed = int64(monoNow()) - int64(started)
    assert wait(addr server.done, afterMs(30000)) == wrReady, "server: not done after 30 s"
    assert server.error == Success, "server: " & $server.error
    close listener
    samples.sort()
    echo "protocol=", Protocol, " workers=", runtimeWorkers(), " dials=", Dials,
         " per_second=", int64(Dials) * 1_000_000_000 div elapsed,
         " p50_ns=", samples[Dials div 2], " p99_ns=", samples[(Dials * 99) div 100]
  except ErrorCode as error:
    echo error
    assert false

assert runMain(main())
