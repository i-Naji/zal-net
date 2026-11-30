## Byte helpers for protocol code: big-endian integers over open arrays and
## raw pointers, and a comparison whose time does not depend on the data.
import std/endians

proc u16be*(buf: openArray[byte]; i: int): uint16 {.inline.} =
  result = (uint16(buf[i]) shl 8) or uint16(buf[i + 1])

proc u64be*(buf: openArray[byte]; i: int): uint64 {.inline.} =
  discard buf[i + 7]                # the bounds check for all eight
  result = 0
  bigEndian64(addr result, unsafeAddr buf[i])

proc putU16be*(buf: var openArray[byte]; i: int; n: uint16) {.inline.} =
  buf[i] = byte(n shr 8)
  buf[i + 1] = byte(n and 0xff)

proc putU64be*(buf: var openArray[byte]; i: int; n: uint64) {.inline.} =
  var x = n
  buf[i + 7] = 0                    # the bounds check for all eight
  bigEndian64(addr buf[i], addr x)

proc beU16*(p: ptr UncheckedArray[byte]; i: int): uint16 {.inline.} =
  result = (uint16(p[i]) shl 8) or uint16(p[i + 1])

proc beU64*(p: ptr UncheckedArray[byte]; i: int): uint64 {.inline.} =
  result = 0
  bigEndian64(addr result, addr p[i])

proc putBeU16*(p: ptr UncheckedArray[byte]; i: int; v: uint16) {.inline.} =
  p[i] = byte(v shr 8)
  p[i + 1] = byte(v and 0xff)

proc putBeU64*(p: ptr UncheckedArray[byte]; i: int; v: uint64) {.inline.} =
  var x = v
  bigEndian64(addr p[i], addr x)

proc sameBytes*(a, b: openArray[byte]): bool =
  ## Equal, compared in time that depends only on the length (secrets,
  ## tokens). Views of different lengths are never equal.
  if a.len != b.len: return false
  var acc = 0'u8
  for i in 0 ..< a.len:
    acc = acc or (a[i] xor b[i])
  result = acc == 0

proc b64Val(c: char): int {.inline.} =
  if c >= 'A' and c <= 'Z': ord(c) - ord('A')
  elif c >= 'a' and c <= 'z': ord(c) - ord('a') + 26
  elif c >= '0' and c <= '9': ord(c) - ord('0') + 52
  elif c == '+' or c == '-': 62
  elif c == '/' or c == '_': 63
  else: -1

proc b64DecodeStrict*(s: openArray[char]; outp: var seq[byte]): bool =
  ## Standard or URL-safe base64, padded or not. Any other character, or a
  ## misplaced '=', fails (std/base64 skips junk silently).
  outp.setLen(0)
  var n = s.len
  while n > 0 and s[n - 1] == '=': n = n - 1
  if s.len - n > 2 or n mod 4 == 1: return false
  var acc = 0
  var bits = 0
  for i in 0 ..< n:
    let v = b64Val(s[i])
    if v < 0: return false
    acc = (acc shl 6) or v
    bits = bits + 6
    if bits >= 8:
      bits = bits - 8
      outp.add byte((acc shr bits) and 0xff)
  # Leftover bits must be zero (canonical encoding).
  result = (acc and ((1 shl bits) - 1)) == 0
