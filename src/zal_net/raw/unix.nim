## Unix-domain sockets: streams (the same operations as `TcpStream`),
## listeners, and datagrams. Paths are at most 103 bytes; a listener
## replaces a stale socket file and removes its file on close. On Linux,
## a path "@name" is in the abstract namespace (no file at all).

import zal_net/private/socketowner
import std/oserrors
import zal_net/rt
import zal_net/rt/cancel
import zal_net/errors
import zal_net/private/core/iocancel
import zal_net/raw/io
import zal_net/private/os
import zal_net/private/core/waitq
import zal_net/net/sockaddr
import zal_net/raw/socket
import zal_net/net/address
import zal_net/raw/fdops

export Shutdown, DefaultTimeoutMs


type
  UnixStream* = object
    socket: SocketOwner
    timeoutMs*: int

  UnixListener* = object
    socket: SocketOwner
    path*: string
    error*: string

  UnixDatagram* = object
    socket: SocketOwner
    timeoutMs*: int
    path*: string                ## bound path (removed on close), or ""
    error*: string

  UnixStreamPtr* = ptr UnixStream
  UnixListenerPtr* = ptr UnixListener
  UnixDatagramPtr* = ptr UnixDatagram

  UnixHandler* = proc (s: UnixStreamPtr): int {.nimcall, passive.}

when defined(windows):
  proc cUnlink(path: cstring): cint {.importc: "_unlink", header: "<io.h>".}
else:
  proc cUnlink(path: cstring): cint {.importc: "unlink", header: "<unistd.h>".}

const AfUnix = 1.cint

func fd(s: UnixStream): cint {.inline.} = handle(s.socket)
func fd(s: UnixStreamPtr): cint {.inline.} = handle(s.socket)
func fd(l: UnixListener): cint {.inline.} = handle(l.socket)
func fd(u: UnixDatagram): cint {.inline.} = handle(u.socket)

proc takeUnix*(s: UnixStreamPtr): UnixStream =
  ## Transfer only while no operation borrows this stream.
  result = s[]
  s.socket = default(SocketOwner)

proc adoptUnix*(s: UnixStreamPtr; descriptor: var cint; timeoutMs = DefaultTimeoutMs): bool =
  if fd(s) >= 0 or descriptor < 0: return false
  s.socket = ownedSocket(descriptor)
  s.timeoutMs = timeoutMs
  descriptor = -1
  result = true

proc takeNativeHandle*(s: UnixStreamPtr): cint = takeHandle(s.socket)

func isOpen*(s: UnixStream): bool {.inline.} = s.fd >= 0
func nativeHandle*(s: UnixStream): cint {.inline.} = s.fd
func nativeHandle*(s: UnixStreamPtr): cint {.inline.} = s.fd
func isOpen*(l: UnixListener): bool {.inline.} = l.fd >= 0
func isOpen*(u: UnixDatagram): bool {.inline.} = u.fd >= 0
func nativeHandle*(l: UnixListener): cint {.inline.} = l.fd
func nativeHandle*(u: UnixDatagram): cint {.inline.} = u.fd

proc unlinkPath(path: string) =
  if path.len > 0 and path[0] != '@':   # abstract names have no file
    var p = path
    discard cUnlink(p.toCString)

# ------------------------------------------------------------------ streams

proc connectUnixInto*(stream: UnixStreamPtr; path: string; timeoutMs = 10_000;
                      streamTimeoutMs = DefaultTimeoutMs;
                      deadline = never; stop: nil CancelToken = nil): int {.passive.} =
  ## Open a closed stable owner; failure preserves it and its timeout setting.
  ## `timeoutMs` bounds the connect within `deadline` (0: no limit). A
  ## listener whose backlog is full (EAGAIN on Linux) is asked again until
  ## then.
  if isOpen(stream[]): return ResourceBusy
  retain(stop)
  defer: release(stop)
  if cancelled(stop): return ECancelled
  if stopping(): return ResourceClosed
  let a = unixAddress(path)
  if not isValid(a): return InvalidInput
  let endAt = limit(timeoutMs, deadline)
  if expired(endAt): return IoTimedOut
  let fd = sockSocket(AfUnix, SOCK_STREAM, 0)
  if fd < 0: return -int(osLastError())
  setNonblock(fd)
  var backoffMs = 1
  while sockConnect(fd, unsafeAddr a.raw.ss, a.raw.len) != 0:
    let err = int(osLastError())
    if err == EAgain:
      # Linux: the listener's backlog is full and this socket is not
      # connecting. Ask again shortly, until the deadline.
      let gaveUp = if cancelled(stop): ECancelled
                   elif stopping(): ResourceClosed
                   elif expired(endAt): IoTimedOut
                   else: 0
      if gaveUp != 0:
        discard closeRaw(fd)
        return gaveUp
      parkUntil(earlier(endAt, afterMs(backoffMs)))
      backoffMs = min(backoffMs * 2, 50)
      continue
    if err != EInProgress:
      discard closeRaw(fd)
      return -err
    var code = 0
    parkConnectOutcome(fd, endAt, stop, code)
    if code != 0:
      closeFd(fd)
      return code
    break
  if cancelled(stop) or stopping():
    closeFd(fd)
    return (if cancelled(stop): ECancelled else: ResourceClosed)
  stream.socket = ownedSocket(fd)
  stream.timeoutMs = streamTimeoutMs
  result = 0

template connectUnix*(path: string; timeoutMs = 10_000;
                      streamTimeoutMs = DefaultTimeoutMs;
                      deadline: Deadline = never; stop: nil CancelToken = nil): UnixStream =
  block:
    let name = path
    var owner = default(UnixStream)
    discard connectUnixInto(addr owner, name, timeoutMs, streamTimeoutMs, deadline, stop)
    owner

proc takeUnixListener*(listener: UnixListenerPtr): UnixListener =
  ## Transfer only with no raw accept/serve operation borrowing this listener.
  result = listener[]
  listener.socket = default(SocketOwner)
  listener.path = ""
  listener.error = ""

proc listenUnixInto*(owner: UnixListenerPtr; path: string; backlog = 1024): int =
  ## Open a closed stable owner. Failure preserves its fields and native errors.
  ## The existing path policy replaces stale files and removes owned paths on close.
  if owner[].isOpen: return ResourceBusy
  if stopping(): return ResourceClosed
  if backlog <= 0 or backlog > int(high(cint)): return InvalidInput
  let a = unixAddress(path)
  if not isValid(a): return InvalidInput
  let probe = sockSocket(AfUnix, SOCK_STREAM, 0)
  if probe < 0: return -int(osLastError())
  if not sockNonblock(probe):
    let code = -int(osLastError())
    discard closeRaw(probe)
    return code
  let connected = sockConnect(probe, unsafeAddr a.raw.ss, a.raw.len)
  let probeError = if connected == 0: 0 else: int(osLastError())
  discard closeRaw(probe)
  if connected == 0 or probeError == EInProgress or probeError == EAgain:
    return ResourceBusy
  if probeError != ENoEntry and probeError != EConnRefused and probeError != ENotSocket:
    return -probeError
  unlinkPath(path)
  let fd = sockSocket(AfUnix, SOCK_STREAM, 0)
  if fd < 0: return -int(osLastError())
  if sockBind(fd, unsafeAddr a.raw.ss, a.raw.len) != 0:
    let code = -int(osLastError())
    discard closeRaw(fd)
    return code
  if sockListen(fd, cint(backlog)) != 0 or not sockNonblock(fd):
    let code = -int(osLastError())
    discard closeRaw(fd)
    unlinkPath(path)
    return code
  installStopHandlers()
  if not registerListener(fd):
    discard closeRaw(fd)
    unlinkPath(path)
    return QueueFull
  owner.socket = ownedSocket(fd)
  owner.path = path
  owner.error = ""
  result = 0

proc listenUnix*(path: string; backlog = 1024): UnixListener =
  ## Value convenience; use listenUnixInto for the exact numeric error.
  result = default(UnixListener)
  let code = listenUnixInto(addr result, path, backlog)
  if code != 0: result.error = errors.describe(code)

proc acceptUnixInto*(stream: UnixStreamPtr; listener: UnixListenerPtr;
                     streamTimeoutMs = DefaultTimeoutMs;
                     deadline: Deadline = never; stop: nil CancelToken = nil): int {.passive.} =
  ## A cancelled wait preserves the listener. Failure preserves the output owner.
  ## Both owners stay stable until completion; one accept per listener per loop.
  if isOpen(stream[]): return ResourceBusy
  if not listener[].isOpen: return ResourceClosed
  retain(stop)
  defer: release(stop)
  var fd = 0
  acceptCancellable(listener[].fd, deadline, stop, fd)
  if fd < 0: return fd
  stream.socket = ownedSocket(cint(fd))
  stream.timeoutMs = streamTimeoutMs
  result = 0

template accept*(l: UnixListener; streamTimeoutMs = DefaultTimeoutMs;
                 deadline: Deadline = never; stop: nil CancelToken = nil): UnixStream =
  block:
    var listener = l                # borrowed descriptor; not a second owner
    var stream = default(UnixStream)
    discard acceptUnixInto(addr stream, addr listener, streamTimeoutMs, deadline, stop)
    stream

proc runHandler(fd: cint; h: UnixHandler; timeoutMs: int) {.passive.} =
  var s = UnixStream(socket: ownedSocket(fd), timeoutMs: timeoutMs)
  discard h(addr s)
  if s.fd >= 0: closeFd(s.fd)

proc acceptLoop(fd: cint; h: UnixHandler; timeoutMs: int) {.passive.} =
  while true:
    let c = waitAccept(fd)
    if c < 0: break
    if not tryStartConn(runHandler(cint(c), h, timeoutMs)):
      closeFd(cint(c))
      break

proc serve*(l: UnixListener; h: UnixHandler; streamTimeoutMs = DefaultTimeoutMs) =
  if l.fd >= 0: spawnTask acceptLoop(l.fd, h, streamTimeoutMs)

proc close*(l: var UnixListener): bool {.passive.} =
  ## Stop the accept loops, close, remove the socket file.
  if l.fd < 0: return true
  result = closeListener(l.fd) == wrReady
  if result:
    discard takeHandle(l.socket)
    unlinkPath(l.path)
    l.path = ""

proc closeNow*(l: var UnixListener) =
  ## Quiescent only, with no accept loops or pending accepts. Does not bypass
  ## an already-started asynchronous close acknowledgement protocol.
  if l.fd >= 0 and unregisterIdleListener(l.fd):
    closeFd(takeHandle(l.socket))
    unlinkPath(l.path)
    l.path = ""

proc recvInto*(s: UnixStreamPtr; buf: var openArray[byte]; deadline = never; stop: nil CancelToken = nil): int {.passive.} =
  ## Up to `buf.len` bytes: how many, 0 at EOF, <0 on an error or timeout.
  result = fdRecv(s.fd, s.timeoutMs, dataPtr(buf), buf.len, deadline, stop)
proc sendFrom*(s: UnixStreamPtr; data: openArray[byte]; deadline = never; stop: nil CancelToken = nil): int {.passive.} =
  ## Some of `data`, at least one byte: how many, <0 on an error or timeout.
  result = fdSend(s.fd, s.timeoutMs, dataPtr(data), data.len, deadline, stop)
proc recvVectored*(s: UnixStreamPtr; iov: ptr IoVec; count: int; deadline = never; stop: nil CancelToken = nil): int {.passive.} =
  result = fdRecvv(s.fd, s.timeoutMs, iov, count, deadline, stop)
proc sendVectored*(s: UnixStreamPtr; iov: ptr IoVec; count: int; deadline = never; stop: nil CancelToken = nil): int {.passive.} =
  result = fdSendv(s.fd, s.timeoutMs, iov, count, deadline, stop)
proc readExactly*(s: UnixStreamPtr; buf: var openArray[byte]; deadline = never; stop: nil CancelToken = nil): bool {.passive.} =
  ## All of `buf` and never more: what follows stays in the socket.
  result = fdReadExactly(s.fd, s.timeoutMs, dataPtr(buf), buf.len, deadline, stop)
proc writeAll*(s: UnixStreamPtr; data: openArray[byte]; deadline = never; stop: nil CancelToken = nil): bool {.passive.} =
  result = fdWriteAll(s.fd, s.timeoutMs, dataPtr(data), data.len, deadline, stop)
proc write*(s: UnixStreamPtr; data: string; deadline = never; stop: nil CancelToken = nil): bool {.passive.} =
  var bytes = data
  result = bytes.len == 0 or fdWriteAll(s.fd, s.timeoutMs, cast[pointer](bytes.toCString), bytes.len, deadline, stop)
proc shutdown*(s: UnixStreamPtr; how = shutWrite) = fdShutdown(s.fd, ord(how))
proc shutdownWrite*(s: UnixStreamPtr) = fdShutdown(s.fd, 1)
proc interrupt*(s: UnixStreamPtr) =
  ## Wake whatever is parked on the stream and fail what follows.
  fdShutdown(s.fd, 2)
proc localAddress*(s: UnixStream): SocketAddress = fdLocal(s.fd)
proc remoteAddress*(s: UnixStream): SocketAddress = fdRemote(s.fd)
proc close*(s: UnixStreamPtr) =
  if s.fd >= 0:
    closeFd(takeHandle(s.socket))

template recv*(s: UnixStreamPtr; buf: var openArray[byte]; deadline: Deadline =
  never; stop: nil CancelToken = nil): int = recvInto(s, buf, deadline, stop)

template send*(s: UnixStreamPtr; buf: openArray[byte]; deadline: Deadline =
  never; stop: nil CancelToken = nil): int = sendFrom(s, buf, deadline, stop)


# ---------------------------------------------------------------- datagrams

proc bindUnixDatagram*(path: string; timeoutMs = DefaultTimeoutMs): UnixDatagram =
  ## A datagram socket bound to `path` (an existing file is replaced).
  result = UnixDatagram(socket: ownedSocket(-1), timeoutMs: timeoutMs, path: path)
  let a = unixAddress(path)
  if not isValid(a):
    result.error = "socket path empty or longer than 103 bytes"
    return
  unlinkPath(path)
  let fd = sockSocket(AfUnix, SOCK_DGRAM, 0)
  if fd < 0 or sockBind(fd, unsafeAddr a.raw.ss, a.raw.len) != 0:
    result.error = path & ": bind failed (errno " & $int(osLastError()) & ")"
    if fd >= 0: discard closeRaw(fd)
    return
  setNonblock(fd)
  result.socket = ownedSocket(fd)

proc sendTo*(u: UnixDatagram; data: openArray[byte]; to: SocketAddress; deadline = never; stop: nil CancelToken = nil): int {.passive.} =
  result = fdSendTo(u.fd, AfUnix, u.timeoutMs, dataPtr(data), data.len, to, deadline, stop)

proc recvFrom*(u: UnixDatagram; buf: var openArray[byte]; src: var SocketAddress; deadline = never; stop: nil CancelToken = nil): int {.passive.} =
  result = fdRecvFrom(u.fd, u.timeoutMs, dataPtr(buf), buf.len, addr src, deadline, stop)

proc close*(u: var UnixDatagram) =
  if u.fd >= 0:
    closeFd(takeHandle(u.socket))
  unlinkPath(u.path)
  u.path = ""

