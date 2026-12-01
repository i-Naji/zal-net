## A retained single-assignment result. Values obey the shared plain-data
## restriction. `producer` returns an OwnedProducer, which releases its native
## reference when it goes out of scope. To hand the producer to another
## thread, as an `offload` argument, take the plain SlotProducer out with
## takeProducer; whoever ends up holding it releases it once. The Slot Ref
## owns the consumer side.
import zal_net/rt/[sync, cancel], zal_net/[plain, rt]

type
  SlotObj[T] = object
    result: Promise[T]
    initialized: bool
  Slot*[T] = ref SlotObj[T]
  SlotProducer*[T] = object
    ## Plain data, so it can be copied to another thread. Released by hand.
    raw: nil Oneshot
  OwnedProducer*[T] = object
    ## Releases the producer it holds when it is destroyed.
    held: SlotProducer[T]

proc `=destroy`[T](slot: var SlotObj[T]) =
  if slot.initialized:
    abandon(slot.result)
    release(slot.result)

proc `=wasMoved`[T](slot: var SlotObj[T]) {.nodestroy, inline.} =
  zeroMem(addr slot, sizeof(slot))

proc newSlot*[T](): Slot[T] =
  requirePlainData(T)
  result = Slot[T]()
  result.result = newPromise[T]()
  release(result.result)             # no initial external producer
  result.initialized = true

proc takeProducer*[T](producer: var SlotProducer[T]): SlotProducer[T] =
  result = producer
  producer.raw = nil

proc release*[T](producer: var SlotProducer[T]) =
  let raw = producer.raw
  producer.raw = nil
  if raw != nil: release(raw)

proc `=destroy`*[T](owner: var OwnedProducer[T]) =
  release(owner.held)

proc `=wasMoved`*[T](owner: var OwnedProducer[T]) {.nodestroy, inline.} =
  owner.held.raw = nil

proc `=dup`*[T](owner: OwnedProducer[T]): OwnedProducer[T] {.error.}

proc `=copy`*[T](dest: var OwnedProducer[T]; src: OwnedProducer[T]) {.error.}
  ## Two owners of one reference would release it twice.

proc producer*[T](slot: Slot[T]): OwnedProducer[T] =
  requirePlainData(T)
  if not slot.initialized: return default(OwnedProducer[T])
  retain(slot.result.raw)
  OwnedProducer[T](held: SlotProducer[T](raw: slot.result.raw))

proc takeProducer*[T](owner: var OwnedProducer[T]): SlotProducer[T] =
  ## The plain producer, for a hand-off to another thread. The owner holds
  ## nothing afterwards; the receiver releases what it got.
  takeProducer(owner.held)

proc release*[T](owner: var OwnedProducer[T]) =
  ## Release now instead of at scope end; the owner then holds nothing.
  release(owner.held)

proc fulfil*[T](producer: SlotProducer[T]; value: T): bool =
  requirePlainData(T)
  let raw = producer.raw
  if raw == nil: return false
  var copied = value
  result = publish(raw, addr copied, sizeof(T))

proc fulfil*[T](owner: OwnedProducer[T]; value: T): bool =
  fulfil(owner.held, value)

proc fulfil*[T](slot: Slot[T]; value: T): bool =
  requirePlainData(T)
  if not slot.initialized: return false
  fulfil(slot.result, value)

proc close*[T](slot: Slot[T]) =
  if slot.initialized: abandon(slot.result)

proc initialized[T](slot: Slot[T]): bool = slot.initialized

proc rawPromise[T](slot: Slot[T]): Promise[T] {.inline.} = slot.result

template wait*[T: HasDefault](slot: Slot[T]; deadline: Deadline = never;
                  stop: nil CancelToken = nil): Received[T] =
  block:
    requirePlainData(T)
    let held = slot
    var received = default(Received[T])
    if not initialized(held): received.res = wrClosed
    else: received = wait(rawPromise(held), deadline, stop)
    received
