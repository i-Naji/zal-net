{.feature: "assumeSync".}
## Deterministic final-release/cancel interleaving: the parent is cancelled
## after its last child dropped its final reference, before the parent is
## released. Built with -d:zalCancelRaceProbe (tcancelrelease.args).
import std/[assertions, syncio]
import zal_net/private/core/cancelstate

proc cancelParent(parent: CancelToken) {.nimcall.} =
  {.cast(assumeSync).}:
    onFinalChildRelease = nil
  cancel(parent)

let before = liveCancelTokens()
let parent = newCancelToken()
let child = newCancelToken(parent)
{.cast(assumeSync).}:
  onFinalChildRelease = cancelParent
release(child)
assert cancelled(parent)
release(parent)
assert liveCancelTokens() == before
echo "PASS final child release interleaved with parent cancellation"
