# A connection: one TCP or Unix-domain stream, its read buffer, its deadline and its stop
# token. The shape follows `std/socket`, so code written against one reads
# like code written against the other.
#
#   var c = connect("example.com", 80, afterMs(5_000))
#   c.write "GET / HTTP/1.0\r\n\r\n"
#   while c.fill() > 0: discard
#   echo c.buffered, " bytes"
#
# The read side has two halves. `fill` puts bytes into the buffer; `peek` and
# `consume` take them out. A parser gets `peek`, a view into the buffer, and
# says how much of it it used. `read` skips the buffer when it is empty and
# reads straight into the caller's bytes.
#
# A `Conn` is a value that owns its descriptor. It cannot be copied, moving it
# moves the descriptor, and it closes when it goes out of scope. One task uses
# a `Conn` at a time, and that is why no operation here takes a lock. To move
# bytes between two connections use `zal_net/engine`'s relay; to interrupt a
# connection from another task, cancel its token.
#
# A failure is never in the return value. `fill` and `read` answer how many
# bytes arrived, and 0 means the peer finished, which is an end and not an
# error. Everything else raises an `ErrorCode`: `TimeoutError` when the
# deadline came first, `AbortedOperation` when the token was cancelled.
#
# ## Why the parking operations are templates
#
# `fill`, `read`, `write`, `flush`, `readLine` and `accept` are templates, and
# in `std/socket` they are procedures. A passive procedure gets its own frame,
# and with several workers the runtime hands a chain back to the pool after
# two steps, so a frame per read costs a trip through the pool per read. On a
# loopback echo with four workers that made the procedure form 2.7 times
# slower than this one (880 ms against 330 ms for 20000 round trips). Raising
# the two-step limit fixes the echo and breaks fairness at 1000 connections,
# where runs then collapse to half their rate. So the wait happens in the
# caller's frame: `fill`, `read`, `write`, `flush` and `readLine` are each one
# loop with no procedure under it that can park. `accept` is the exception.
# It calls the passive `acceptInto` (`acceptUnixInto` for a Unix listener), so
# each accepted connection costs one frame, which is small next to setting
# up the connection.

import std/assertions
import zal_net/rt
import zal_net/rt/[cancel, time]
import zal_net/raw/fdops
import zal_net/raw/tcp as rawtcp
import zal_net/raw/unix as rawunix
import zal_net/net/[address, failure]
import zal_net/buffers
import zal_net/unsafe/streamview
import zal_net/errors

export time, cancel.CancelToken, cancel.newCancelToken, cancel.cancel, cancel.cancelled
export address.SocketAddress, streamview.StreamOps, streamview.StreamOpsPtr

const
  ReadChunk* = 8 * 1024
    ## What one `fill` asks the kernel for. Larger than most request heads and
    ## small enough that an idle connection holds little.
  MaxBuffered* = 64 * 1024
    ## The most a `Conn` holds unread. A peer that sends more of something
    ## than this before the parser consumes any of it gets `FullError`: the
    ## alternative is letting the peer choose our memory use.

  SetupLimitMs = 1 shl 30
    ## The raw connect wants an idle limit in milliseconds next to its
    ## deadline. Here the deadline alone decides, so this is twelve days.

type
  LayerRelease* = proc (context: pointer) {.nimcall.}
    ## How a `Conn` lets go of what sits between it and its descriptor: TLS,
    ## for one. A layer is a context pointer, a `StreamOps` table that takes
    ## it, and this proc. The layer owns the descriptor from the moment it is
    ## installed, and `release` is where it closes it and frees itself.
    ##
    ## This is a proc and not a destructor on a base object because the
    ## compiler does not run a derived object's destructor through a base
    ## `ref` (3cc83e2f): a layer released that way kept its socket open.

  Conn* = object
    slot: cint           ## the descriptor plus one, so a zeroed value owns nothing
    deadline: Deadline   ## the standing budget; an operation can only tighten it
    stop: nil CancelToken
    rbuf: seq[byte]
    rlen: int            ## bytes held
    rpos: int            ## bytes already consumed from the front
    wbuf: seq[byte]
    layer: nil pointer     ## the layer's context; nil reads the descriptor
    ops: nil StreamOpsPtr  ## the layer's operations
    release: LayerRelease  ## called once, when `layer` is not nil

  Listener* = object
    raw: rawtcp.TcpListener
    local: rawunix.UnixListener   ## the one in use when `isLocal`
    isLocal: bool
    stop: nil CancelToken    ## ends `accept`
    drain: nil CancelToken   ## parent of every accepted connection's token
    noDelay: bool

func fd(c: Conn): cint {.inline.} = c.slot - 1

proc `=destroy`*(c: var Conn) =
  ## The descriptor goes when the value does, so the error path that nobody
  ## wrote cannot leak it. A hand-written destructor replaces the field-wise
  ## one, so the buffers are freed here too.
  if c.fd >= 0:
    releaseFd(c.stop, c.fd)
  let layer = c.layer
  if layer != nil: c.release(layer)     # a layer closes the descriptor it took over
  elif c.fd >= 0: closeFd(c.fd)
  release(c.stop)
  `=destroy`(c.rbuf)
  `=destroy`(c.wbuf)

proc `=wasMoved`*(c: var Conn) {.nodestroy, inline.} =
  ## The slot holds the descriptor plus one. With the plain descriptor a
  ## zeroed or moved-from value would own 0, which is stdin, and close it.
  c.slot = 0
  c.stop = nil
  c.ops = nil
  c.layer = nil
  `=wasMoved`(c.rbuf)
  `=wasMoved`(c.wbuf)

proc `=dup`*(c: Conn): Conn {.error.}

proc `=copy`*(dest: var Conn; src: Conn) {.error.}
  ## Two values over one descriptor are two owners, and whichever dies first
  ## closes it under the other.

proc releaseDescriptor*(c: var Conn): cint =
  ## Give the descriptor to a layer that is about to be installed: the
  ## connection keeps its number for `nativeHandle` and for cancellation, and
  ## stops being the one that closes it. Call `install` next.
  result = c.fd

proc noRelease(context: pointer) {.nimcall.} = discard

proc initConn*(fd: cint; deadline: Deadline; stop: nil CancelToken = nil): Conn =
  ## Take ownership of a connected, non-blocking stream socket. `stop` is the
  ## token of whoever may end this connection (a server, a scope); the `Conn`
  ## gets a child of it, so cancelling the parent ends the connection and
  ## cancelling the connection leaves the parent alone.
  ##
  ## The buffers start empty. The first `fill` or `scratch` allocates one, so
  ## a connection that never speaks costs a descriptor and a token.
  result = Conn(slot: fd + 1, deadline: deadline, stop: newCancelToken(stop),
                rbuf: @[], rlen: 0, rpos: 0, wbuf: @[], layer: nil, ops: nil,
                release: noRelease)
  adoptFd(result.stop, fd)

func isOpen*(c: Conn): bool {.inline.} = c.fd >= 0

func nativeHandle*(c: Conn): cint {.inline.} = c.fd
  ## The descriptor, for socket options and for `zal_net/engine`. The `Conn`
  ## still owns it.

func cancelToken*(c: Conn): nil CancelToken {.inline.} = c.stop
  ## Cancel it from any task to end this connection's waits; the socket is
  ## shut down, so the peer sees the end too.

proc budget*(c: Conn; deadline: Deadline): Deadline {.inline.} =
  ## The deadline an operation runs under: the connection's, or a tighter one
  ## from the caller. A caller cannot widen it.
  earlier(c.deadline, deadline)

proc renew*(c: var Conn; deadline: Deadline) {.inline.} =
  ## Start a fresh budget. A kept-alive connection serves many exchanges, and
  ## each needs its own or the first spends the allowance of all of them.
  c.deadline = deadline

proc close*(c: var Conn) =
  ## Close now and not at the end of the scope. Calling it twice is fine.
  if c.fd >= 0:
    releaseFd(c.stop, c.fd)
    if c.layer == nil: closeFd(c.fd)
    c.slot = 0
  let layer = c.layer
  c.ops = nil
  c.layer = nil
  if layer != nil: c.release(layer)

proc shutdownWrite*(c: Conn) =
  ## Send FIN and keep reading: the half-close a request/response protocol
  ## uses to say "that was everything".
  if c.fd >= 0:
    let table = c.ops
    let layer = c.layer
    if table != nil and layer != nil: table.shutdownWrite(layer)
    else: fdShutdown(c.fd, 1)

proc buffered*(c: Conn): int {.inline.}

proc install*(c: var Conn; context: pointer; ops: StreamOpsPtr; release: LayerRelease) =
  ## Put a layer between this connection and its descriptor. From here on
  ## every read and write goes through `ops`, and `release(context)` runs
  ## when the connection closes or dies. Install before the first read: bytes
  ## already buffered were read below the layer.
  ##
  ## A connection holds one layer. To put a second on top, `takeLayer` first
  ## and let the new layer keep and release the old one.
  assert c.buffered == 0, "install a layer before reading through the connection"
  assert c.layer == nil, "take the layer in place before installing another"
  c.layer = context
  c.ops = ops
  c.release = release

proc layerOps*(c: Conn): nil StreamOpsPtr {.inline.} = c.ops
proc layerContext*(c: Conn): nil pointer {.inline.} = c.layer
  ## The context the layer's operations take, nil on a plain connection.

proc takeLayer*(c: var Conn; ops: var nil StreamOpsPtr; release: var LayerRelease): nil pointer =
  ## Hand the layer in place to a new one that goes on top of it. The caller
  ## now owes the `release` call, and must `install` before the connection is
  ## used again. Returns nil, and changes nothing, on a plain connection.
  result = c.layer
  if result != nil:
    ops = c.ops
    release = c.release
    c.layer = nil
    c.ops = nil


proc localAddress*(c: Conn): SocketAddress = fdLocal(c.fd)
proc remoteAddress*(c: Conn): SocketAddress = fdRemote(c.fd)

# --------------------------------------------------------- the read side ---

proc buffered*(c: Conn): int {.inline.} =
  ## Bytes read and not yet consumed.
  c.rlen - c.rpos

proc peek*(c: Conn): openArray[byte] =
  ## The unconsumed bytes as a view into the buffer. The parser neither copies
  ## nor owns them, and what it leaves stays for the next `fill` to extend.
  toOpenArray(c.rbuf, c.rpos, c.rlen - 1)

proc consume*(c: var Conn; n: int) {.inline.} =
  ## Drop the first `n` bytes of `peek`.
  assert n >= 0 and n <= c.buffered, "consume past what is buffered"
  c.rpos += n
  if c.rpos == c.rlen:
    # Empty: the next fill starts at the front without moving anything.
    c.rpos = 0
    c.rlen = 0

proc fillRoom*(c: var Conn): int {.raises.} =
  ## Make room for one `fill` and say how much. Moves the unconsumed tail to
  ## the front first, then grows up to `MaxBuffered`. Exported for `fill`.
  if c.rpos > 0:
    let n = c.rlen - c.rpos
    if n > 0: moveMem(addr c.rbuf[0], addr c.rbuf[c.rpos], n)
    c.rlen = n
    c.rpos = 0
  if c.rbuf.len - c.rlen < ReadChunk and c.rbuf.len < MaxBuffered:
    c.rbuf.setLen(min(MaxBuffered, max(c.rbuf.len * 2, ReadChunk)))
  result = c.rbuf.len - c.rlen
  if result == 0: raise FullError

proc fillTarget*(c: var Conn): pointer {.inline.} = addr c.rbuf[c.rlen]
proc fillWindow*(c: var Conn): var openArray[byte] {.inline.} =
  ## The free end of the read buffer, for a layer's `recv`.
  result = toOpenArray(c.rbuf, c.rlen, c.rbuf.len - 1)
proc filled*(c: var Conn; n: int) {.inline.} = c.rlen += n

template fill*(c: var Conn; deadline: Deadline = never): int =
  ## One read into the buffer: the bytes added, or 0 when the peer finished.
  ## Raises `FullError` when `MaxBuffered` bytes sit unconsumed.
  block:
    let room = fillRoom(c)
    var got = 0
    let table = layerOps(c)
    let context = layerContext(c)
    if table == nil or context == nil:
      fdRecvInline(c.nativeHandle, 0, fillTarget(c), room, budget(c, deadline), got, nil, cancelToken(c))
    else:
      got = table.recv(context, fillWindow(c), budget(c, deadline), cancelToken(c))
    checkIo(got)
    filled(c, got)
    got

proc take*(c: var Conn; dest: var openArray[byte]): int =
  ## Copy buffered bytes out, as many as fit. No I/O.
  result = min(dest.len, c.buffered)
  if result > 0:
    copyMem(addr dest[0], addr c.rbuf[c.rpos], result)
    consume(c, result)

template read*(c: var Conn; dest: var openArray[byte]; deadline: Deadline = never): int =
  ## Up to `dest.len` bytes: buffered ones first, otherwise one read straight
  ## into `dest`. 0 when the peer finished.
  block:
    var got = take(c, dest)
    if got == 0 and dest.len > 0:
      let table = layerOps(c)
      let context = layerContext(c)
      if table == nil or context == nil:
        fdRecvInline(c.nativeHandle, 0, addr dest[0], dest.len, budget(c, deadline), got, nil, cancelToken(c))
      else:
        got = table.recv(context, dest, budget(c, deadline), cancelToken(c))
      checkIo(got)
    got

proc takeLine*(c: var Conn; line: var string; final: bool): bool =
  ## Move one line out of the buffer, without its LF or CRLF. False when no
  ## line end is buffered yet; with `final`, whatever is left is the line.
  result = false
  var i = c.rpos
  while i < c.rlen and c.rbuf[i] != byte('\n'): inc i
  if i < c.rlen or (final and c.buffered > 0):
    var last = i
    if last > c.rpos and i < c.rlen and c.rbuf[last - 1] == byte('\r'): dec last
    for k in c.rpos ..< last: line.add char(c.rbuf[k])
    consume(c, min(i + 1, c.rlen) - c.rpos)
    result = true

template readLine*(c: var Conn; deadline: Deadline = never): string =
  ## The next line without its line end. "" at the end of the stream, and also
  ## for an empty line: check `buffered` or use `fill` where that matters.
  ## Raises `FullError` for a line longer than `MaxBuffered`.
  block:
    var line = ""
    while not takeLine(c, line, false):
      if fill(c, deadline) == 0:
        discard takeLine(c, line, true)
        break
    line

# -------------------------------------------------------- the write side ---

template writeBytes*(c: var Conn; start: pointer; count: int; deadline: Deadline) =
  ## `count` bytes at `start`, all of them or a raise. The loop every write
  ## shares; `start` must stay valid until it returns.
  block:
    let first = start
    let total = count
    let until = budget(c, deadline)
    let table = layerOps(c)
    let context = layerContext(c)
    var sent = 0
    while sent < total:
      var k = 0
      if table == nil or context == nil:
        fdSendInline(c.nativeHandle, 0, cast[pointer](cast[uint](first) + uint(sent)),
                     total - sent, until, k, nil, cancelToken(c))
      else:
        k = table.send(context, readable(offset(bytesPtr(first), sent), total - sent),
                       until, cancelToken(c))
      if k == 0: k = NoProgress
      checkIo(k)
      sent += k

template write*(c: var Conn; data: openArray[byte]; deadline: Deadline = never) =
  ## All of `data`, or a raise. A short write is the peer's window and not the
  ## caller's business, so this loops.
  block:
    let bytes: openArray[byte] = data
    writeBytes(c, dataPtr(bytes), bytes.len, deadline)

template write*(c: var Conn; text: string; deadline: Deadline = never) =
  block:
    var held: string = text      # one evaluation, alive across the wait
    writeBytes(c, cast[pointer](held.toCString), held.len, deadline)

proc scratch*(c: var Conn; n: int): var openArray[byte] =
  ## `n` bytes of staging the connection keeps between calls. Spell a frame or
  ## a response head into it, then `flush` what was used: one write, no
  ## allocation per message.
  if c.wbuf.len < n: c.wbuf.setLen(n)
  result = toOpenArray(c.wbuf, 0, n - 1)

proc staged*(c: var Conn; n: int): openArray[byte] {.inline.} =
  toOpenArray(c.wbuf, 0, n - 1)

template flush*(c: var Conn; n: int; deadline: Deadline = never) =
  ## Send the first `n` bytes of `scratch`.
  block:
    let count = n
    if count > 0: write(c, staged(c, count), deadline)

# ------------------------------------------------------ connect and listen ---

proc connect*(host: string; port: uint16; deadline: Deadline = never;
              stop: nil CancelToken = nil; noDelay = true): Conn {.passive, raises.} =
  ## Resolve `host` and connect, trying IPv6 and IPv4 addresses in turn the
  ## way Happy Eyeballs describes. `deadline` bounds the setup only; the
  ## connection starts with no deadline of its own, so `renew` it before the
  ## first exchange that should be bounded.
  var s = default(rawtcp.TcpStream)
  checkIo(connectInto(addr s, host, port, SetupLimitMs, noDelay, 0, deadline, stop))
  result = initConn(rawtcp.takeNativeHandle(addr s), never, stop)

proc connect*(address: SocketAddress; deadline: Deadline = never;
              stop: nil CancelToken = nil; noDelay = true): Conn {.passive, raises.} =
  var s = default(rawtcp.TcpStream)
  checkIo(connectInto(addr s, address, SetupLimitMs, noDelay, 0, deadline, stop))
  result = initConn(rawtcp.takeNativeHandle(addr s), never, stop)

proc listen*(port: uint16; host = ""; backlog = DefaultBacklog; stop: nil CancelToken = nil;
             noDelay = true; reusePort = false): Listener {.raises.} =
  ## Listen on `host`, or on every address when it is empty. Port 0 asks the
  ## kernel for one; `port` says which. Cancelling `stop` ends `accept` and
  ## leaves the connections already accepted alone, so a server can stop
  ## taking work and still finish what it has. `endConnectionsWith` names the
  ## token that ends those.
  result = Listener(raw: default(rawtcp.TcpListener), local: default(rawunix.UnixListener),
                    isLocal: false, stop: stop, drain: nil, noDelay: noDelay)
  checkIo(listenInto(addr result.raw, port, host, backlog, noDelay, reusePort))
  retain(stop)

proc connectUnix*(path: string; deadline: Deadline = never;
                  stop: nil CancelToken = nil): Conn {.passive, raises.} =
  ## Connect to the Unix-domain stream socket at `path`. On Linux a path that
  ## starts with `@` names an abstract socket.
  var s = default(rawunix.UnixStream)
  checkIo(connectUnixInto(addr s, path, SetupLimitMs, 0, deadline, stop))
  result = initConn(rawunix.takeNativeHandle(addr s), never, stop)

proc listenUnix*(path: string; backlog = DefaultBacklog; stop: nil CancelToken = nil): Listener {.raises.} =
  ## Listen on a Unix-domain stream socket. A stale socket file at `path` is
  ## replaced, a live one is refused, and `close` removes the file.
  result = Listener(raw: default(rawtcp.TcpListener), local: default(rawunix.UnixListener),
                    isLocal: true, stop: stop, drain: nil, noDelay: false)
  checkIo(listenUnixInto(addr result.local, path, backlog))
  retain(stop)

proc port*(l: Listener): uint16 {.inline.} = rawtcp.port(l.raw)

proc rawListener*(l: var Listener): rawtcp.TcpListenerPtr {.inline.} = addr l.raw
proc localListener*(l: var Listener): rawunix.UnixListenerPtr {.inline.} = addr l.local
proc isLocal*(l: Listener): bool {.inline.} = l.isLocal
  ## True for a Unix-domain listener.
proc stopToken*(l: Listener): nil CancelToken {.inline.} = l.stop
proc drainToken*(l: Listener): nil CancelToken {.inline.} = l.drain

proc endConnectionsWith*(l: var Listener; token: nil CancelToken) =
  ## Connections accepted from now on get a child of `token`: cancelling it
  ## shuts each of them down. Without one, a connection ends when its handler
  ## does or when the runtime stops.
  retain(token)
  release(l.drain)
  l.drain = token
proc tunesNoDelay*(l: Listener): bool {.inline.} = l.noDelay

template accept*(l: var Listener; deadline: Deadline = never): Conn =
  ## The next connection. Raises `TimeoutError` at `deadline` and
  ## `AbortedOperation` when the listener's token was cancelled.
  block:
    var accepted: cint = -1
    if isLocal(l):
      var s = default(rawunix.UnixStream)
      checkIo(acceptUnixInto(addr s, localListener(l), 0, deadline, stopToken(l)))
      accepted = rawunix.takeNativeHandle(addr s)
    else:
      var s = default(rawtcp.TcpStream)
      checkIo(acceptInto(addr s, rawListener(l), 0, tunesNoDelay(l), deadline, stopToken(l)))
      accepted = rawtcp.takeNativeHandle(addr s)
    initConn(accepted, never, drainToken(l))

proc close*(l: var Listener) =
  ## Stop listening. The owner calls this while no task waits in `accept`,
  ## which holds because `accept` needs the same `var Listener`.
  if l.isLocal: rawunix.closeNow(l.local)
  else: rawtcp.closeNow(l.raw)
  release(l.stop)
  l.stop = nil
  release(l.drain)
  l.drain = nil
