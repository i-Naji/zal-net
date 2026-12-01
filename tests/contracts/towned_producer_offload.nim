import zal_net/rt, zal_net/net/concurrency
type Publish = object
  producer: OwnedProducer[int]
proc publish(argument: Publish): bool {.nimcall.} = fulfil(argument.producer, 1)
proc main() {.passive.} =
  let slot = newSlot[int]()
  discard offload(publish, Publish(producer: producer(slot)))
discard runMain(main())
