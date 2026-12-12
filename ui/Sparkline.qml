pragma ComponentBehavior: Bound
import QtQuick
import qs.Commons
import qs.Commons as Commons
import qs.Ui

// Rolling telemetry sparkline (Canvas).
//
// Supports single-series (CPU / Memory) or dual-series (Network RX + TX).
// Uses Qt.rgba(0, 0, 0, 0) instead of "transparent" for Qt 6.12 safety and
// repaints only when data or geometry changes.
Item {
  id: root

  property var values: []
  property var secondaryValues: []
  property real minVal: 0
  property real maxVal: 1
  property bool autoScale: false
  property color strokeColor: Commons.Color.accent
  property color secondaryColor: Commons.Color.foreground
  property color gridColor: Util.alpha(Commons.Color.popups.text, 0.12)
  property color mutedColor: Util.alpha(Commons.Color.popups.text, 0.44)
  property string fontFamily: Style.font.family
  property string emptyLabel: ""
  property string tooltipText: ""

  implicitWidth: Style.space(120)
  implicitHeight: Style.space(28)

  function repaint() {
    if (root.visible) canvas.requestPaint()
  }

  onValuesChanged: repaint()
  onSecondaryValuesChanged: repaint()
  onStrokeColorChanged: repaint()
  onSecondaryColorChanged: repaint()
  onGridColorChanged: repaint()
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
      if (w <= 4 || h <= 4) return

      var primary = root.values instanceof Array ? root.values : []
      var secondary = root.secondaryValues instanceof Array ? root.secondaryValues : []
      var padY = 3
      var plotH = Math.max(2, h - padY * 2)

      // Midline and baseline guides
      c.strokeStyle = root.gridColor
      c.lineWidth = 1
      c.beginPath()
      c.moveTo(0, h - 1)
      c.lineTo(w, h - 1)
      c.moveTo(0, Math.round(h / 2) + 0.5)
      c.lineTo(w, Math.round(h / 2) + 0.5)
      c.stroke()

      if (primary.length === 0 && secondary.length === 0) return

      var lo = root.minVal
      var hi = root.maxVal
      if (root.autoScale) {
        lo = 0
        hi = 1
        for (var k = 0; k < primary.length; k += 1)
          if (isFinite(primary[k]) && primary[k] > hi) hi = primary[k]
        for (var j = 0; j < secondary.length; j += 1)
          if (isFinite(secondary[j]) && secondary[j] > hi) hi = secondary[j]
      }
      if (hi <= lo) hi = lo + 1

      function drawSeries(arr, color, fillArea) {
        if (arr.length === 0) return
        if (arr.length === 1) {
          var norm0 = Math.max(0, Math.min(1, (Number(arr[0]) - lo) / (hi - lo)))
          var y0 = padY + plotH * (1 - norm0)
          c.strokeStyle = Util.alpha(color, 0.5)
          c.lineWidth = 1.2
          c.beginPath()
          c.moveTo(0, y0)
          c.lineTo(w - 3, y0)
          c.stroke()
          c.fillStyle = color
          c.beginPath()
          c.arc(w - 3, y0, 2.3, 0, Math.PI * 2)
          c.fill()
          return
        }

        var step = (w - 4) / (arr.length - 1)
        c.beginPath()
        var lastX = 0
        var lastY = padY + plotH
        for (var i = 0; i < arr.length; i += 1) {
          var v = Number(arr[i])
          if (!isFinite(v)) v = lo
          var norm = Math.max(0, Math.min(1, (v - lo) / (hi - lo)))
          var px = i * step + 1
          var py = padY + plotH * (1 - norm)
          if (i === 0) c.moveTo(px, py)
          else c.lineTo(px, py)
          lastX = px
          lastY = py
        }
        c.strokeStyle = color
        c.lineWidth = fillArea ? 1.6 : 1.3
        c.stroke()

        if (fillArea) {
          c.lineTo(lastX, h - 1)
          c.lineTo(1, h - 1)
          c.closePath()
          var grad = c.createLinearGradient(0, padY, 0, h)
          grad.addColorStop(0, Util.alpha(color, 0.24))
          grad.addColorStop(1, Qt.rgba(0, 0, 0, 0))
          c.fillStyle = grad
          c.fill()
        }

        // Live endpoint dot
        c.fillStyle = color
        c.beginPath()
        c.arc(lastX, lastY, 2.2, 0, Math.PI * 2)
        c.fill()
      }

      if (secondary.length > 0) drawSeries(secondary, root.secondaryColor, false)
      if (primary.length > 0) drawSeries(primary, root.strokeColor, true)
    }
  }

  Text {
    visible: root.emptyLabel !== "" && (!(root.values instanceof Array) || root.values.length === 0) && (!(root.secondaryValues instanceof Array) || root.secondaryValues.length === 0)
    anchors.centerIn: parent
    textFormat: Text.PlainText
    text: root.emptyLabel
    color: root.mutedColor
    font.family: root.fontFamily
    font.pixelSize: Style.font.caption
  }

  MouseArea {
    id: sparkHover
    anchors.fill: parent
    hoverEnabled: root.tooltipText !== ""
    acceptedButtons: Qt.NoButton

    PanelToolTip {
      visible: sparkHover.containsMouse && root.tooltipText !== ""
      text: root.tooltipText
    }
  }
}
