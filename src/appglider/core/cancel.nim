## Cancellation shared by downloads, checks and installs. A `CancelToken` is
## set from any thread; long operations call `checkCancel` between steps.

import std/atomics

type
  Cancelled* = object of CatchableError
    ## The user cancelled an operation before activation.

  CancelFlag* = object
    flag: Atomic[bool]
  CancelToken* = ptr CancelFlag
    ## Shared between threads; allocate with `newCancelToken`, free with `free`.

const cancelledMessage* = "Operation cancelled. Your installed version was kept."

proc newCancelToken*(): CancelToken =
  result = cast[CancelToken](allocShared0(sizeof(CancelFlag)))

proc free*(t: CancelToken) =
  if t != nil: deallocShared(t)

proc cancel*(t: CancelToken) =
  if t != nil: t.flag.store(true)

proc isCancelled*(t: CancelToken): bool =
  t != nil and t.flag.load()

proc checkCancel*(t: CancelToken) =
  ## Raises `Cancelled` when `t` is set. A nil token never cancels.
  if t.isCancelled:
    raise newException(Cancelled, cancelledMessage)
