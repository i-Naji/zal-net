## Handshake helpers, inline in the caller's passive frame: buffer exactly
## what a header needs, and send a reply.
import zal_net/rt
import zal_net/raw/io
import zal_net/rt/cancel
import zal_net/private/core/iocancel
import zal_net/relay/conn

template fillTo*(r: Relay; d: DirectionPtr; want: int; deadline: Deadline; res: var int; ok: var bool;
                 stop: nil CancelToken = nil) =
  ## Buffer at least `want` bytes after d.off. Extra bytes stay buffered.
  ## Progress does not extend `deadline`. Cancelling `stop` ends the wait with
  ## `res` = ECancelled; the caller keeps `stop` alive until this returns. The
  ## arguments are evaluated once (a template would otherwise re-evaluate
  ## `want` on every pass).
  let ftWant = want
  let ftDeadline = deadline
  let ftToken = stop
  ok = ensurePayload(d)
  while ok and d.fill - d.off < ftWant:
    let room = BufCap - d.fill
    let n = readSome(d.src, bufAt(d, d.fill), room)
    if n > 0:
      touchIo(addr r.lastIo)
      d.fill = d.fill + n
    elif n == IoAgain:
      parkCancellable(d.src, {evRead}, ftDeadline, ftToken, res)
      if res <= 0:
        ok = false
        break
    else:
      ok = false
      break

template sendAll*(r: Relay; fd: cint; p0: pointer; n0: int; res: var int; ok: var bool;
                  stop: nil CancelToken = nil) =
  ## All `n0` bytes at `p0`, waiting up to the relay's idle limit for each
  ## bit of room (no limit when it is 0). Cancelling `stop` ends a wait with
  ## `res` = ECancelled.
  block:
    let saToken = stop
    let saBase = cast[int](p0)
    let saLen = n0
    var sentOff = 0
    ok = true
    while sentOff < saLen:
      let p = cast[pointer](saBase + sentOff)
      let n = writeSome(fd, p, saLen - sentOff)
      if n > 0:
        sentOff = sentOff + n
      elif n == IoAgain:
        if saToken == nil: parkReady(fd, {evWrite}, addr r.lastIo, r.timeoutMs, res)
        else: parkCancellable(fd, {evWrite}, limit(r.timeoutMs, never), saToken, res)
        if res <= 0:
          ok = false
          break
      else:
        ok = false
        break
