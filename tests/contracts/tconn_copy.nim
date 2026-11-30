import zal_net
proc twice(first: var Conn) =
  var second = first
  discard second.isOpen
  discard first.isOpen
