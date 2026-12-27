## The toolbar's refresh button with its drawn arrow.

import std/math
import ./toolkit

type
  RefreshButton* = ref object of Button

proc initRefreshButton*(b: RefreshButton, owner: Component = nil) =
  b.initButton(owner)
  b.setBounds(0, 0, 36, 34)

proc newRefreshButton*(parent: Container = nil, left = 0'f32, top = 0'f32,
                       width = -1'f32, height = -1'f32): RefreshButton {.discardable.} =
  new result
  result.initRefreshButton(parent)
  result.placeControl(parent, left, top, width, height)

method paint*(b: RefreshButton, c: Canvas) =
  procCall paint(Button(b), c)
  let t = b.theme
  let col = if b.isEnabled: t.text else: t.textDisabled
  let cx = b.width / 2
  let cy = b.height / 2
  let rad = 6.5'f32
  const steps = 16
  let startAng = -0.35'f32
  let endAng = 4.55'f32
  for i in 0 ..< steps:
    let a0 = startAng + (endAng - startAng) * float32(i) / float32(steps)
    let a1 = startAng + (endAng - startAng) * float32(i + 1) / float32(steps)
    c.line(cx + cos(a0) * rad, cy + sin(a0) * rad,
           cx + cos(a1) * rad, cy + sin(a1) * rad, col, 1.7'f32)
  let ax = cx + cos(startAng) * rad
  let ay = cy + sin(startAng) * rad
  c.fillPolygon([
    pointF(ax + 1.5, ay + 2.5),
    pointF(ax + 2.5, ay - 3.5),
    pointF(ax - 3.5, ay - 0.5),
  ], col)
