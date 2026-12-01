## An OwnedProducer releases its reference when it is dropped, once, and the
## plain producer taken out of it still publishes from an offload worker.
import std/[assertions, syncio]
import zal_net/rt, zal_net/rt/sync
import zal_net/net/concurrency

type Publish = object
  producer: SlotProducer[int]       ## handed over; the worker releases it
  value: int

proc publishValue(argument: Publish): bool {.nimcall.} =
  var held = argument.producer
  result = fulfil(held, argument.value)
  release(held)

proc main() {.passive.} =
  let baseline = liveOneshots()
  block:
    let slot = newSlot[int]()
    block:
      let owner = producer(slot)
      assert fulfil(owner, 5)
    discard producer(slot)
    let got = wait(slot, afterMs(2000))
    assert got.res == wrReady and got.value == 5
  assert liveOneshots() == baseline, "dropped owners release their references"

  block:
    let slot = newSlot[int]()
    block:
      var owner = producer(slot)
      release(owner)
      assert not fulfil(owner, 1), "a released owner holds nothing"
      release(owner)
      var moved = producer(slot)
      var target = move(moved)
      assert not fulfil(moved, 1), "a moved-from owner holds nothing"
      release(target)
    assert liveOneshots() == baseline + 1, "released owners do not release again at scope end"
    assert fulfil(slot, 3)
    let got = wait(slot, afterMs(2000))
    assert got.res == wrReady and got.value == 3
  assert liveOneshots() == baseline

  block:
    let slot = newSlot[int]()
    var owner = producer(slot)
    let outcome = offload(publishValue, Publish(producer: takeProducer(owner), value: 11))
    assert outcome.code == 0 and outcome.value
    assert not fulfil(owner, 12), "the owner holds nothing after takeProducer"
    let got = wait(slot, afterMs(2000))
    assert got.res == wrReady and got.value == 11
  assert liveOneshots() == baseline, "the worker released the taken producer"
  echo "PASS owned slot producers"

assert runMain(main())
