## Mouse handling shared by the owner-drawn controls that hold several clickable parts.

import ./toolkit

const NoSpot* = -1

type
  HotspotControl* = ref object of Control
    ## A control whose parts ("spots", numbered by the descendant) are clicked one by one. A
    ## click counts when the button goes down and up on the same spot, as on a real button.
    fHotSpot: int
    fPressedSpot: int

proc initHotspotControl*(h: HotspotControl, owner: Component = nil) =
  h.initControl(owner)
  h.fHotSpot = NoSpot
  h.fPressedSpot = NoSpot

func hotSpot*(h: HotspotControl): int = h.fHotSpot
  ## The spot under the pointer, or `NoSpot`.

method spotAt*(h: HotspotControl, x, y: float32): int {.base.} = NoSpot
  ## The spot at a point, or `NoSpot`.

method spotUsable*(h: HotspotControl, spot: int): bool {.base.} = true
  ## Whether the pointer shows a hand over `spot`.

method pressSpot*(h: HotspotControl, spot: int) {.base.} = discard
  ## `spot` was clicked.

proc setHotSpot(h: HotspotControl, spot: int) =
  h.cursor = if spot != NoSpot and h.spotUsable(spot): crHand else: crDefault
  if spot != h.fHotSpot:
    h.fHotSpot = spot
    h.invalidate()

method doMouseMove*(h: HotspotControl, shift: ShiftState, x, y: float32) =
  h.setHotSpot(h.spotAt(x, y))
  procCall doMouseMove(Control(h), shift, x, y)

method doMouseLeave*(h: HotspotControl) =
  h.setHotSpot(NoSpot)
  procCall doMouseLeave(Control(h))

method doMouseDown*(h: HotspotControl, button: MouseButton, shift: ShiftState, x, y: float32) =
  if button == mbLeft: h.fPressedSpot = h.spotAt(x, y)
  procCall doMouseDown(Control(h), button, shift, x, y)

method doMouseUp*(h: HotspotControl, button: MouseButton, shift: ShiftState, x, y: float32) =
  if button == mbLeft:
    let pressed = h.fPressedSpot
    h.fPressedSpot = NoSpot
    if pressed != NoSpot and h.isEnabled and h.spotAt(x, y) == pressed:
      h.pressSpot(pressed)
  procCall doMouseUp(Control(h), button, shift, x, y)

method captureLost*(h: HotspotControl) =
  h.fPressedSpot = NoSpot
  procCall captureLost(Control(h))
