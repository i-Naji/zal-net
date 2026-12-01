## Cancellation ownership and descriptor registration. Wait-node bookkeeping is private.
import zal_net/private/core/cancelstate
# Qualify cancel: its name also names this module, and the unqualified
# export still crashes the compiler's symbol lookup on 3cc83e2f ("getOrQuit:
# missing key"). Export only the supported operations.
export CancelToken, retain, release, cancelled, newCancelToken, cancelstate.cancel, adoptFd, releaseFd
export liveCancelTokens
