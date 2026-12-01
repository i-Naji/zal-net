import zal_net/net/concurrency
proc twice(slot: Slot[int]) =
  let first = producer(slot)
  let second = first
  discard fulfil(second, 1)
  discard fulfil(first, 2)
twice(newSlot[int]())
