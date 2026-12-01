## Which resolved addresses a dial keeps: families alternate from the first
## one before the list is cut, so a long run of one family cannot hide the
## other.
import std/assertions
import std/syncio
import zal_net/net/sockaddr
import zal_net/net/address

proc sa(host: string): SockAddrBuf =
  result = default(SockAddrBuf)
  assert parseNumeric(host, 80, 0.cint, result)

proc order(hosts: openArray[string]; room: int): string =
  var src: seq[SockAddrBuf] = @[]
  for h in hosts: src.add sa(h)
  var outp = default(array[8, SockAddrBuf])
  let n = interleaveFamilies(src.toOpenArray(0, src.len - 1), outp.toOpenArray(0, room - 1))
  result = ""
  for i in 0 ..< n:
    if result.len > 0: result.add ' '
    result.add $ip(SocketAddress(raw: outp[i]))

proc main() =
  # Six AAAA records ahead of two A records: both families survive the cut.
  assert order(["::1", "::2", "::3", "::4", "::5", "::6", "10.0.0.1", "10.0.0.2"], MaxAddrs) ==
    "::1 10.0.0.1 ::2 10.0.0.2"
  # IPv4 first stays first; the other family fills what IPv4 cannot.
  assert order(["10.0.0.1", "::1", "::2", "::3", "::4"], MaxAddrs) == "10.0.0.1 ::1 ::2 ::3"
  # Mixed input keeps each family's own order.
  assert order(["::1", "10.0.0.1", "10.0.0.2", "::2", "10.0.0.3"], MaxAddrs) ==
    "::1 10.0.0.1 ::2 10.0.0.2"
  # One family: the first ones, in order.
  assert order(["::1", "::2", "::3", "::4", "::5"], MaxAddrs) == "::1 ::2 ::3 ::4"
  # Fewer than there is room for, and nothing at all.
  assert order(["::1", "10.0.0.1"], 8) == "::1 10.0.0.1"
  let none: seq[string] = @[]
  assert order(none, MaxAddrs) == ""
  echo "PASS address order: families interleaved before the cut"

main()
