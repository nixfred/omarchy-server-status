pragma ComponentBehavior: Bound
import QtQuick
import qs.Commons
import qs.Commons as Commons
import qs.Ui

// Pulse-series 240-degree telemetry arc gauge.
//
// Draws a crisp instrument ring with warn/fail threshold ticks, double-stroke
// progress arc, centered tabular percentage, label, and sub-readout. Redraws
// strictly when inputs or theme colors change (zero idle CPU).
Item {
  id: root

  property real value: 0             // 0..1 normalized fill
  property string centerText: ""     // e.g. "34%" or "0.42"
  property string label: ""          // e.g. "CPU"
  property string subText: ""        // e.g. "5m 0.42 · 4c"
  property real warnAt: 0.70
  property real failAt: 1.00
  property color stateColor: Commons.Color.accent
  property color warnColor: Commons.Color.accent
  property color failColor: Commons.Color.urgent
  property color ink: Commons.Color.popups.text
  property color inkDim: Util.alpha(Commons.Color.popups.text, 0.66)
  property string fontFamily: Style.font.family
  property bool muted: false

  readonly property real clampedValue: {
    var n = Number(value)
    if (!isFinite(n)) return 0
    return Math.max(0, Math.min(1, n))
  }

  implicitWidth: Style.space(86)
  implicitHeight: Style.space(84)

  function repaint() {
    if (root.visible) dial.requestPaint()
  }

  onClampedValueChanged: repaint()
  onStateColorChanged: repaint()
  onWarnColorChanged: repaint()
  onFailColorChanged: repaint()
  onInkChanged: repaint()
  onVisibleChanged: repaint()

  Canvas {
    id: dial
    anchors.top: parent.top
    anchors.horizontalCenter: parent.horizontalCenter
    width: Math.min(parent.width, Math.max(Style.space(52), parent.height - (root.subText !== "" ? Style.space(10) : 0)))
    height: width
    onWidthChanged: root.repaint()
    onHeightChanged: root.repaint()

    onPaint: {
      var c = getContext("2d")
      var w = width
      var h = height
      c.reset()
      c.clearRect(0, 0, w, h)
      var r = Math.min(w, h) / 2 - Style.space(7)
      if (r <= 4) return

      var cx = w / 2
      var cy = h / 2 + Style.space(2)
      var startAng = Math.PI * 0.75
      var sweep = Math.PI * 1.5
      var strokeW = Math.max(4, Style.space(5))

      // Base track
      c.lineCap = "round"
      c.lineWidth = strokeW
      c.strokeStyle = Util.alpha(root.ink, 0.11)
      c.beginPath()
      c.arc(cx, cy, r, startAng, startAng + sweep)
      c.stroke()

      // Subtle danger zone band along outer rim
      var wStart = Math.max(0, Math.min(1, root.warnAt))
      var fStart = Math.max(wStart, Math.min(1, root.failAt))
      if (wStart < 1) {
        c.lineWidth = 1.5
        c.strokeStyle = Util.alpha(root.warnColor, 0.35)
        c.beginPath()
        c.arc(cx, cy, r + strokeW * 0.72, startAng + sweep * wStart, startAng + sweep * fStart)
        c.stroke()
      }
      if (fStart < 1) {
        c.lineWidth = 1.5
        c.strokeStyle = Util.alpha(root.failColor, 0.48)
        c.beginPath()
        c.arc(cx, cy, r + strokeW * 0.72, startAng + sweep * fStart, startAng + sweep)
        c.stroke()
      } else {
        // When failAt sits at the 100% cap (e.g. CPU load >= 1.0), draw a crisp
        // radial critical tick at the end of the sweep so pegged load reads clearly.
        var capAng = startAng + sweep
        var innerR = r + strokeW * 0.35
        var outerR = r + strokeW * 0.95
        c.lineWidth = 2.0
        c.strokeStyle = Util.alpha(root.failColor, 0.72)
        c.beginPath()
        c.moveTo(cx + Math.cos(capAng) * innerR, cy + Math.sin(capAng) * innerR)
        c.lineTo(cx + Math.cos(capAng) * outerR, cy + Math.sin(capAng) * outerR)
        c.stroke()
      }

      // Active value arc (soft outer halo + crisp inner stroke)
      if (root.clampedValue > 0.005) {
        var endAng = startAng + sweep * root.clampedValue

        c.lineWidth = strokeW + Style.space(4)
        c.strokeStyle = Util.alpha(root.stateColor, 0.16)
        c.beginPath()
        c.arc(cx, cy, r, startAng, endAng)
        c.stroke()

        c.lineWidth = strokeW
        c.strokeStyle = root.stateColor
        c.beginPath()
        c.arc(cx, cy, r, startAng, endAng)
        c.stroke()

        // Bright tip dot
        var tx = cx + Math.cos(endAng) * r
        var ty = cy + Math.sin(endAng) * r
        c.fillStyle = root.ink
        c.beginPath()
        c.arc(tx, ty, Math.max(1.5, strokeW * 0.32), 0, Math.PI * 2)
        c.fill()
      }

      // Subtle graduation ticks inside the ring
      for (var i = 0; i <= 12; i += 1) {
        var a = startAng + sweep * (i / 12)
        var major = i % 3 === 0
        var r1 = r - strokeW * 0.75 - (major ? Style.space(4) : Style.space(2))
        var r2 = r - strokeW * 0.75
        c.strokeStyle = Util.alpha(root.ink, major ? 0.28 : 0.12)
        c.lineWidth = major ? 1.2 : 0.8
        c.beginPath()
        c.moveTo(cx + Math.cos(a) * r1, cy + Math.sin(a) * r1)
        c.lineTo(cx + Math.cos(a) * r2, cy + Math.sin(a) * r2)
        c.stroke()
      }
    }
  }

  Column {
    anchors.centerIn: dial
    anchors.verticalCenterOffset: Style.space(2)
    spacing: 1

    Text {
      anchors.horizontalCenter: parent.horizontalCenter
      textFormat: Text.PlainText
      text: root.centerText
      color: root.ink
      font.family: root.fontFamily
      font.pixelSize: Style.font.title
      font.bold: true
    }

    Text {
      anchors.horizontalCenter: parent.horizontalCenter
      textFormat: Text.PlainText
      text: root.label
      color: root.stateColor
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      font.bold: true
      font.letterSpacing: 0.9
    }
  }

  Text {
    visible: root.subText !== ""
    anchors.bottom: parent.bottom
    anchors.left: parent.left
    anchors.right: parent.right
    horizontalAlignment: Text.AlignHCenter
    textFormat: Text.PlainText
    text: root.subText
    color: root.inkDim
    font.family: root.fontFamily
    font.pixelSize: Style.font.caption
    elide: Text.ElideRight
  }
}
