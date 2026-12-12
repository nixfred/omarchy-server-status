pragma ComponentBehavior: Bound
import QtQuick
import qs.Commons
import qs.Commons as Commons

// Pulse-series glowing Tailscale mesh & server die.
//
// In compact mode (bar widget), renders a crisp server/mesh silicon package
// with three live blade LEDs, hardware pins, and a soft radial aura driven by
// the fleet's worst unmuted status color. In full mode (header / About view),
// adds orbital tailnet arcs, live CPU/RAM/Disk blade meters, and signal pulses
// traveling along the pins while telemetry refreshes.
//
// No shadowBlur (keeps software & GUI-thread rendering fast); no named
// "transparent" stops in Canvas gradients (Qt 6.12 compliant).
Item {
  id: root

  property real bladeA: 0.45       // 0..1 (e.g. CPU / online ratio)
  property real bladeB: 0.55       // 0..1 (e.g. RAM / healthy ratio)
  property real bladeC: 0.35       // 0..1 (e.g. Disk / workload fill)
  property real activity: 0        // 0..1 transient pulse during refresh
  property int alertCount: 0       // unmuted warn/fail host count for bar badge
  property bool animate: true
  property bool compact: false
  property color tint: Commons.Color.accent
  property color accentTint: Commons.Color.accent
  property color body: Commons.Color.background
  property color glint: Commons.Color.foreground
  property real phase: 0

  implicitWidth: compact ? Style.space(28) : Style.space(120)
  implicitHeight: compact ? Style.space(24) : Style.space(120)

  readonly property bool animationActive: root.animate && Style.reduceMotion !== true && root.visible
  // Keep compact bar chip at zero idle CPU: animate only during active refresh
  // pulses in compact mode, while full hero/About chips keep smooth orbital motion.
  readonly property bool tickRunning: root.animationActive && (!root.compact || root.activity > 0.01)
  readonly property real phaseStep: tick.interval / 5600

  function clamp01(value) {
    var n = Number(value)
    if (!isFinite(n)) return 0
    return Math.max(0, Math.min(1, n))
  }

  function repaint() {
    if (root.visible) canvas.requestPaint()
  }

  Timer {
    id: tick
    interval: 100
    repeat: true
    running: root.tickRunning
    onTriggered: {
      root.phase = (root.phase + root.phaseStep) % 1
      canvas.requestPaint()
    }
  }

  onTintChanged: repaint()
  onAccentTintChanged: repaint()
  onBodyChanged: repaint()
  onGlintChanged: repaint()
  onBladeAChanged: repaint()
  onBladeBChanged: repaint()
  onBladeCChanged: repaint()
  onActivityChanged: repaint()
  onAlertCountChanged: repaint()
  onAnimateChanged: repaint()
  onCompactChanged: repaint()
  onTickRunningChanged: repaint()
  onVisibleChanged: repaint()

  Canvas {
    id: canvas
    anchors.fill: parent
    onWidthChanged: root.repaint()
    onHeightChanged: root.repaint()

    onPaint: {
      var c = getContext("2d")
      var w = width
      var h = height
      c.reset()
      c.clearRect(0, 0, w, h)
      var size = Math.min(w, h)
      if (size <= 2) return

      var cx = w / 2
      var cy = h / 2
      var t = root.phase * Math.PI * 2
      var act = root.clamp01(root.activity)
      var bA = root.clamp01(root.bladeA)
      var bB = root.clamp01(root.bladeB)
      var bC = root.clamp01(root.bladeC)
      var breath = root.tickRunning ? Math.sin(t) : 0

      var bodyW = size * (root.compact ? 0.56 : 0.44)
      var bodyH = size * (root.compact ? 0.62 : 0.48)
      var x = cx - bodyW / 2
      var y = cy - bodyH / 2

      // Soft radial aura tinted by fleet/host status
      var aura = c.createRadialGradient(cx, cy, bodyW * 0.12, cx, cy, size * 0.5)
      aura.addColorStop(0, Util.alpha(root.tint, 0.26 + 0.16 * act + 0.05 * breath))
      aura.addColorStop(0.6, Util.alpha(root.tint, 0.12 + 0.08 * act))
      aura.addColorStop(1, Qt.rgba(0, 0, 0, 0))
      c.fillStyle = aura
      c.fillRect(0, 0, w, h)

      // Orbital tailnet mesh rings in full/hero size
      if (!root.compact) {
        for (var ring = 0; ring < 3; ring += 1) {
          var rad = bodyH * (0.76 + ring * 0.12)
          c.beginPath()
          c.strokeStyle = Util.alpha(root.tint, 0.11 + ring * 0.04)
          c.lineWidth = 1
          c.arc(cx, cy, rad, 0, Math.PI * 2)
          c.stroke()

          c.beginPath()
          c.strokeStyle = Util.alpha(ring === 1 ? root.accentTint : root.tint, 0.72)
          c.lineWidth = ring === 0 ? 2.2 : 1.6
          var ang = t * (1 + act * 2.2) * (ring % 2 === 0 ? 1 : -1) + ring * 2.09
          c.arc(cx, cy, rad, ang, ang + 0.52)
          c.stroke()
        }
      }

      // Silicon die pins (left, right, bottom — Pulse hardware family)
      var strokeW = root.compact ? 1.25 : 2.0
      var pinLen = bodyW * 0.19
      c.strokeStyle = Util.alpha(root.tint, 0.85)
      c.lineWidth = root.compact ? 1.0 : 1.7
      for (var pin = 0; pin < 3; pin += 1) {
        var py = y + bodyH * (pin + 1) / 4
        var px = x + bodyW * (pin + 1) / 4
        c.beginPath()
        c.moveTo(x - pinLen, py)
        c.lineTo(x, py)
        c.moveTo(x + bodyW, py)
        c.lineTo(x + bodyW + pinLen, py)
        c.moveTo(px, y + bodyH)
        c.lineTo(px, y + bodyH + pinLen)
        c.moveTo(px, y - pinLen)
        c.lineTo(px, y)
        c.stroke()

        if (!root.compact && root.animationActive) {
          var prog = ((root.phase * (1 + act * 2.5)) + pin / 3) % 1
          c.fillStyle = Util.alpha(root.tint, 1 - prog * 0.6)
          c.beginPath()
          c.arc(x + bodyW + pinLen + prog * bodyW * 0.28, py, 1.8, 0, Math.PI * 2)
          c.fill()
          c.beginPath()
          c.arc(x - pinLen - prog * bodyW * 0.28, py, 1.5, 0, Math.PI * 2)
          c.fill()
        }
      }

      // Die chassis with multi-stroke halo glow
      c.fillStyle = root.body
      c.fillRect(x, y, bodyW, bodyH)

      c.save()
      c.strokeStyle = root.tint
      var halos = root.compact ? 2 : 4
      for (var halo = halos; halo > 0; halo -= 1) {
        c.globalAlpha = 0.085
        c.lineWidth = strokeW + halo * (root.compact ? 1.0 : 2.2)
        c.strokeRect(x, y, bodyW, bodyH)
      }
      c.restore()

      c.strokeStyle = root.tint
      c.lineWidth = strokeW
      c.strokeRect(x, y, bodyW, bodyH)

      // Three interior server rack blades (live fill proportional to CPU/RAM/Disk)
      var padX = bodyW * 0.16
      var padY = bodyH * 0.16
      var innerW = bodyW - padX * 2
      var innerH = bodyH - padY * 2
      var gap = innerH * 0.14
      var bladeH = (innerH - gap * 2) / 3
      var levels = [bA, bB, bC]

      for (var i = 0; i < 3; i += 1) {
        var by = y + padY + i * (bladeH + gap)
        // Track
        c.fillStyle = Util.alpha(root.glint, 0.13)
        c.fillRect(x + padX, by, innerW, bladeH)
        // Lit bar
        var fillW = Math.max(innerW * 0.22, innerW * levels[i])
        c.fillStyle = Util.alpha(root.tint, i === 0 ? 0.95 : (i === 1 ? 0.80 : 0.68))
        c.fillRect(x + padX, by, fillW, bladeH)
        // Glint LED dot on trailing edge
        if (!root.compact) {
          c.fillStyle = Util.alpha(root.glint, 0.88)
          c.fillRect(x + padX + fillW - Math.min(2, fillW), by, Math.min(2, fillW), bladeH)
        }
      }

      // Subtle scan sweep line during active refresh or animation
      if (root.animationActive && (!root.compact || act > 0.1)) {
        var sweepY = y + padY + ((root.phase * (1 + act * 2)) % 1) * innerH
        c.fillStyle = Util.alpha(root.glint, root.compact ? 0.28 : 0.22)
        c.fillRect(x + 1, sweepY, bodyW - 2, root.compact ? 1 : 1.5)
      }

      // Corner alert beacon dot in compact bar mode when issues exist
      if (root.compact && root.alertCount > 0) {
        var dotR = Math.max(2.2, size * 0.12)
        var dx = x + bodyW
        var dy = y
        c.fillStyle = root.body
        c.beginPath()
        c.arc(dx, dy, dotR + 1.2, 0, Math.PI * 2)
        c.fill()
        c.fillStyle = root.tint
        c.beginPath()
        c.arc(dx, dy, dotR, 0, Math.PI * 2)
        c.fill()
      }
    }
  }
}
