## Name resolution off the I/O threads: getaddrinfo runs as a job on the
## blocking pool, a 60-second cache is shared by all loops, and numeric hosts
## never reach the resolver. `resolveAsync` parks a passive caller;
## `submitResolve` delivers to a `JobInbox` for threads with their own
## poller. The resolver writes only into its job, never into a caller's
## frame, so a caller may give up (deadline, cancel) at any time.

import std/locks
import std/atomics
import zal_net/rt
import zal_net/rt/sync
import zal_net/rt/blocking
import zal_net/net/sockaddr
import zal_net/raw/socket
import zal_net/errors
import zal_net/private/sys/resolvererror

type ResolveAddrsPtr* = ptr UncheckedArray[SockAddrBuf]

proc describe*(code: int): string =
  ## Resolver-specific diagnostics; all other codes use net's fixed ranges.
  if code != DnsErrorBase and code > DnsErrorBase - DnsErrorRadius and
      code < DnsErrorBase + DnsErrorRadius:
    result = "getaddrinfo: " & fromCString(gai_strerror(cint(DnsErrorBase - code)))
  else:
    result = errors.describe(code)

proc resolveBuffer*(addrs: var array[MaxAddrs, SockAddrBuf]): ResolveAddrsPtr {.inline.} =
  ## Borrow the fixed-capacity, aligned output of resolveAsync. The array
  ## must remain address-stable until the resolving operation returns.
  cast[ResolveAddrsPtr](addr addrs[0])

proc validHost(host: openArray[char]): bool =
  if host.len == 0 or host.len > 255: return false
  for ch in host:
    if ch == '\0': return false
  result = true

proc resolveC(host: cstring; port: uint16; sockType, family: cint;
              outp: var array[MaxAddrs, SockAddrBuf]): int =
  ## Blocking getaddrinfo into plain storage; no Nim allocation, so the
  ## resolver threads never touch the Nim heap.
  result = 0
  var hints {.noinit.}: AddrInfo
  zeroMem(addr hints, sizeof(hints))
  hints.ai_socktype = sockType
  hints.ai_family = family
  # IPv6 sockets reach IPv4 through mapped addresses: ask for both kinds.
  if family == AF_INET6: hints.ai_flags = AI_V4MAPPED or AI_ALL
  var res: AddrInfoList = nil
  let code = getaddrinfo(host, nil, addr hints, addr res)
  if code != 0: return resolverFailure(code)
  let found = res
  if found == nil: return DnsNoAddresses
  # Keep up to MaxAddrs of the first family and of the other, in resolver
  # order, then alternate them: a name with many AAAA records ahead of its
  # A records still gets its IPv4 addresses tried.
  var kept {.noinit.}: array[2 * MaxAddrs, SockAddrBuf]
  var count = 0
  var firstFamily = 0'u16
  var firsts = 0
  var others = 0
  var next: AddrInfoList = found
  while firsts < MaxAddrs or others < MaxAddrs:
    let ai = next
    if ai == nil: break
    next = ai.ai_next
    let n = int(ai.ai_addrlen)
    let sa = ai.ai_addr
    if sa != nil and n > 0 and n <= sizeof(SockaddrStorage):
      zeroMem(addr kept[count].ss, sizeof(SockaddrStorage))
      copyMem(addr kept[count].ss, sa, n)
      let fam = kept[count].ss.ss_family
      if count == 0: firstFamily = fam
      var keep = false
      if fam == firstFamily:
        keep = firsts < MaxAddrs
        if keep: firsts = firsts + 1
      else:
        keep = others < MaxAddrs
        if keep: others = others + 1
      if keep:
        kept[count].len = cuint(n)
        setPort(kept[count], port)
        count = count + 1
  freeaddrinfo(found)
  result = interleaveFamilies(kept.toOpenArray(0, count - 1), outp)
  if result == 0: result = DnsNoAddresses

proc resolve*(host: string; port: uint16; sockType, family: cint;
              outp: var array[MaxAddrs, SockAddrBuf]): int =
  ## Up to MaxAddrs addresses for `host`, families alternating (see
  ## `interleaveFamilies`), blocking the calling thread for names. I/O paths
  ## use `resolveAsync` or a `ResolveInbox` instead.
  if not validHost(host): return InvalidInput
  if parseNumeric(host, port, family, outp[0]): return 1
  var node = host
  result = resolveC(node.toCString, port, sockType, family, outp)

# ----------------------------------------------------------------- resolver

type
  ResolveJob* = object
    ## A lookup on the blocking pool. `job` must stay the first field.
    job*: Job
    host: array[256, char]
    hostLen: int
    port: uint16
    sockType, family: cint
    n: int
    addrs: array[MaxAddrs, SockAddrBuf]

proc runResolve(j: ptr Job) {.nimcall.} =
  let r = cast[ptr ResolveJob](j)
  r.n = resolveC(cast[cstring](addr r.host[0]), r.port, r.sockType, r.family, r.addrs)

proc newResolveJob(host: openArray[char]; port: uint16; sockType, family: cint): nil ptr ResolveJob =
  ## nil for an empty, oversized or NUL-containing name.
  result = nil
  if not validHost(host): return
  let r = cast[ptr ResolveJob](newJob(sizeof(ResolveJob), runResolve))
  for i in 0 ..< host.len:
    r.host[i] = host[i]
  r.host[host.len] = '\0'
  r.hostLen = host.len
  r.port = port
  r.sockType = sockType
  r.family = family
  result = r

const
  DnsSlots = 128                          # power of two
  DnsProbe = 8
  DnsTtlNs = 60'i64 * 1_000_000_000

type
  DnsEntry = object
    ## Addresses are stored with the port of the lookup that filled the
    ## entry; `cacheLookup` rewrites it.
    expires: int64                        # monotonic ns; 0 = empty
    sockType, family: cint
    hostLen: int
    n: int
    host: array[256, char]
    addrs: array[MaxAddrs, SockAddrBuf]

var dnsCacheLock: Lock
var dnsCache: array[DnsSlots, DnsEntry]
initLock(dnsCacheLock)

proc lowerAscii(c: char): char {.inline.} =
  if c >= 'A' and c <= 'Z': char(ord(c) + 32) else: c

proc hostSlot(host: openArray[char]): int =
  var h = 2166136261'u32                  # FNV-1a over the lowercased name
  for c in host:
    h = (h xor uint32(ord(lowerAscii(c)))) * 16777619'u32
  result = int(h and uint32(DnsSlots - 1))

proc sameHost(e: ptr DnsEntry; host: openArray[char]; sockType, family: cint): bool =
  if e.hostLen != host.len or e.sockType != sockType or e.family != family: return false
  for i in 0 ..< host.len:
    if lowerAscii(e.host[i]) != lowerAscii(host[i]): return false
  result = true

proc cacheLookup(host: openArray[char]; port: uint16; sockType, family: cint;
                 outp: ptr UncheckedArray[SockAddrBuf]): int =
  {.cast(assumeSync).}:
    result = 0
    if host.len == 0 or host.len > 255: return 0
    let now = int64(monoNow())
    let s = hostSlot(host)
    acquire(dnsCacheLock)
    for i in 0 ..< DnsProbe:
      let e = addr dnsCache[(s + i) and (DnsSlots - 1)]
      if e.expires > now and sameHost(e, host, sockType, family):
        for k in 0 ..< e.n:
          outp[k] = e.addrs[k]
          setPort(outp[k], port)
        result = e.n
        break
    release(dnsCacheLock)

proc cacheStore(req: ptr ResolveJob) =
  {.cast(assumeSync).}:
    ## Replaces the same name, else the first free or oldest slot in the
    ## probe window. Failed lookups are not cached.
    if req.n <= 0: return
    let hostLen = req.hostLen
    let now = int64(monoNow())
    let s = hostSlot(req.host.toOpenArray(0, hostLen - 1))
    acquire(dnsCacheLock)
    var victim = addr dnsCache[s]
    for i in 0 ..< DnsProbe:
      let e = addr dnsCache[(s + i) and (DnsSlots - 1)]
      if sameHost(e, req.host.toOpenArray(0, hostLen - 1), req.sockType, req.family):
        victim = e
        break
      if e.expires < victim.expires: victim = e
    victim.expires = now + DnsTtlNs
    victim.sockType = req.sockType
    victim.family = req.family
    victim.hostLen = hostLen
    copyMem(addr victim.host[0], addr req.host[0], hostLen)
    victim.n = req.n
    for k in 0 ..< req.n:
      victim.addrs[k] = req.addrs[k]
    release(dnsCacheLock)

proc forgetHost*(host: string; sockType, family: cint) =
  {.cast(assumeSync).}:
    ## Drop a cached name, e.g. after none of its addresses accepted a dial.
    if host.len == 0 or host.len > 255: return
    let s = hostSlot(host.toOpenArray(0, host.len - 1))
    acquire(dnsCacheLock)
    for i in 0 ..< DnsProbe:
      let e = addr dnsCache[(s + i) and (DnsSlots - 1)]
      if sameHost(e, host.toOpenArray(0, host.len - 1), sockType, family): e.expires = 0
    release(dnsCacheLock)

proc resolveAsync*(host: string; port: uint16; sockType, family: cint;
                   outp: ptr UncheckedArray[SockAddrBuf]; deadline = never;
                   stop: nil CancelToken = nil): int {.passive.} =
  ## Up to MaxAddrs addresses for `host`, families alternating;
  ## negative failure/cancellation/timeout.
  ## Failure leaves the caller's output unchanged. Numeric hosts resolve inline and
  ## cached names from the cache; others run on the blocking pool while
  ## this passive proc stays parked.
  result = 0
  retain(stop)
  defer: release(stop)
  if cancelled(stop): return ECancelled
  if stopping(): return ResourceClosed
  if expired(deadline): return IoTimedOut
  if not validHost(host): return InvalidInput
  var sa = default(SockAddrBuf)
  if parseNumeric(host, port, family, sa):
    outp[0] = sa
    return 1
  let cached = cacheLookup(host.toOpenArray(0, host.len - 1), port, sockType, family, outp)
  if cached > 0: return cached
  let r = newResolveJob(host.toOpenArray(0, host.len - 1), port, sockType, family)
  if r == nil: return InvalidInput
  result = ResourceClosed
  if spawnBlocking(addr r.job):
    let outcome = awaitJob(addr r.job, deadline, stop)
    if outcome == wrReady:
      cacheStore(r)
      for i in 0 ..< r.n:
        outp[i] = r.addrs[i]
      result = r.n
    elif outcome == wrCancelled:
      result = ECancelled
    elif outcome == wrTimedOut:
      result = IoTimedOut
  releaseJob(addr r.job)

proc submitResolve*(host: openArray[char]; port: uint16; sockType, family: cint;
                    inbox: ptr JobInbox; tag, tag2: uint64): nil ptr ResolveJob =
  ## Resolve on the blocking pool and deliver the finished job to `inbox`.
  ## Returns the job, with the caller's reference, or nil when it could not
  ## be queued. The inbox consumer releases the delivered job once, and the
  ## caller releases its own reference when it stops referring to it.
  let r = newResolveJob(host, port, sockType, family)
  if r == nil: return nil
  r.job.tag = tag
  r.job.tag2 = tag2
  if not spawnBlocking(addr r.job, inbox):
    releaseJob(addr r.job)
    return nil
  result = r

proc resolveResult*(r: ptr ResolveJob; outp: ptr UncheckedArray[SockAddrBuf]): int =
  ## Delivered addresses (also cached), or a negative resolver failure.
  if r.n > 0: cacheStore(r)
  for i in 0 ..< r.n:
    outp[i] = r.addrs[i]
  result = r.n
