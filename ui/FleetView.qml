pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Layouts
import qs.Commons
import qs.Commons as Commons
import qs.Ui

// Pulse-series Fleet Matrix: every monitored host on one screen with live
// status LEDs, Tailscale link type (Direct / DERP / Self), collection time, CPU /
// Memory / worst Disk mini meters, workload counts, and direct SSH / Mute
// controls. Uses a bounded in-place Flickable so the panel never page-scrolls.
Item {
  id: root

  required property var host
  property real maxBodyHeight: Style.space(420)
  property string sortBy: "order"   // "order" | "alerts" | "cpu" | "mem" | "disk"

  width: parent ? parent.width : 0
  implicitHeight: contentCol.implicitHeight

  readonly property var rollup: {
    var _rev = host.alertPolicyRevision
    var _snaps = host.snapshotsByHost
    var _devs = host.monitoredDevices
    var _failed = host.hostFetchFailedByHost
    return host.fleetRollup()
  }

  readonly property var fleetIssues: host.fleetIssues

  readonly property var sortedDevices: {
    var _rev = host.alertPolicyRevision
    var _snaps = host.snapshotsByHost
    var list = (host.monitoredDevices || []).slice()
    if (root.sortBy === "order") return list

    var rankMap = { fail: 0, warn: 1, unknown: 2, pass: 3 }
    list.sort(function(a, b) {
      var ta = host.configuredTarget(a)
      var tb = host.configuredTarget(b)
      if (root.sortBy === "alerts") {
        var sa = rankMap[host.hostIndicatorState(ta)]
        var sb = rankMap[host.hostIndicatorState(tb)]
        if (sa === undefined) sa = 4
        if (sb === undefined) sb = 4
        if (sa !== sb) return sa - sb
        return String(a.name || "").localeCompare(String(b.name || ""))
      }
      var ma = host.hostMetricsSummary(ta)
      var mb = host.hostMetricsSummary(tb)
      var va = root.sortBy === "cpu" ? ma.cpuFrac : (root.sortBy === "mem" ? ma.memFrac : ma.diskFrac)
      var vb = root.sortBy === "cpu" ? mb.cpuFrac : (root.sortBy === "mem" ? mb.memFrac : mb.diskFrac)
      if (vb !== va) return vb - va
      return String(a.name || "").localeCompare(String(b.name || ""))
    })
    return list
  }

  readonly property int rowHeight: Style.space(46)
  readonly property int rowGap: Style.space(5)
  readonly property real listNaturalHeight: sortedDevices.length > 0
    ? sortedDevices.length * rowHeight + Math.max(0, sortedDevices.length - 1) * rowGap
    : Style.space(96)
  readonly property real headerOverhead: Style.space(62)
  readonly property real listMaxHeight: Math.max(Style.space(120), root.maxBodyHeight - headerOverhead)
  readonly property real listHeight: Math.min(listNaturalHeight, listMaxHeight)
  readonly property bool compactCols: width > 0 && width < Style.space(720)
  readonly property int colSpacing: compactCols ? Style.space(6) : Style.space(10)
  readonly property int colHostMin: compactCols ? Style.space(96) : Style.space(150)
  readonly property int colLinkW: compactCols ? Style.space(72) : Style.space(92)
  readonly property int colMeterW: compactCols ? Style.space(64) : Style.space(86)
  readonly property int colWorkW: compactCols ? Style.space(68) : Style.space(90)
  readonly property int colActionsW: compactCols ? Style.space(58) : Style.space(70)

  component MiniBar: Item {
    id: mb
    property real value: 0
    property string label: "--"
    property color barColor: root.host.inkDim
    property bool hasValue: false

    implicitHeight: Style.space(26)

    Column {
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      spacing: Style.space(3)

      Text {
        textFormat: Text.PlainText
        width: parent.width
        text: mb.label
        color: mb.hasValue ? root.host.ink : root.host.inkMuted
        font.family: root.host.fontFamily
        font.pixelSize: Style.font.caption
        font.bold: mb.hasValue
        elide: Text.ElideRight
      }

      Rectangle {
        width: parent.width
        height: Style.space(4)
        radius: height / 2
        color: Util.alpha(root.host.ink, 0.09)

        Rectangle {
          visible: mb.hasValue && mb.value > 0
          anchors.left: parent.left
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          width: parent.width * Math.max(0.03, Math.min(1, mb.value))
          radius: parent.radius
          color: mb.barColor
        }
      }
    }
  }

  component SortPill: Rectangle {
    id: sp
    required property string key
    required property string label
    readonly property bool active: root.sortBy === key

    implicitWidth: spText.implicitWidth + Style.space(14)
    implicitHeight: Style.space(24)
    radius: Style.space(6)
    color: active ? Util.alpha(Commons.Color.accent, 0.20) : (spArea.containsMouse ? root.host.cardHover : root.host.card)
    border.width: 1
    border.color: active ? Commons.Color.accent : root.host.cardEdge

    Text {
      id: spText
      anchors.centerIn: parent
      textFormat: Text.PlainText
      text: sp.label
      color: sp.active ? root.host.ink : root.host.inkDim
      font.family: root.host.fontFamily
      font.pixelSize: Style.font.caption
      font.bold: sp.active
    }

    MouseArea {
      id: spArea
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onClicked: root.sortBy = sp.key
    }
  }

  Column {
    id: contentCol
    width: parent.width
    spacing: Style.space(8)

    // Summary bar + sort pills
    Item {
      width: parent.width
      height: Style.space(26)

      Row {
        anchors.left: parent.left
        anchors.verticalCenter: parent.verticalCenter
        spacing: Style.space(12)

        Row {
          spacing: Style.space(5)
          Rectangle {
            anchors.verticalCenter: parent.verticalCenter
            width: Style.space(7); height: width; radius: width / 2
            color: root.host.stateColor("pass")
          }
          Text {
            textFormat: Text.PlainText
            anchors.verticalCenter: parent.verticalCenter
            text: `${root.rollup.online}/${root.rollup.total} online`
            color: root.host.ink
            font.family: root.host.fontFamily
            font.pixelSize: Style.font.bodySmall
            font.bold: true
          }
        }

        Text {
          visible: root.rollup.critical > 0
          textFormat: Text.PlainText
          anchors.verticalCenter: parent.verticalCenter
          text: `${root.rollup.critical} critical`
          color: root.host.stateColor("fail")
          font.family: root.host.fontFamily
          font.pixelSize: Style.font.bodySmall
          font.bold: true
        }

        Text {
          visible: root.rollup.warning > 0
          textFormat: Text.PlainText
          anchors.verticalCenter: parent.verticalCenter
          text: `${root.rollup.warning} warn`
          color: root.host.stateColor("warn")
          font.family: root.host.fontFamily
          font.pixelSize: Style.font.bodySmall
          font.bold: true
        }

        Text {
          visible: (root.rollup.unknown || 0) > 0
          textFormat: Text.PlainText
          anchors.verticalCenter: parent.verticalCenter
          text: `${root.rollup.unknown} waiting`
          color: root.host.stateColor("warn")
          font.family: root.host.fontFamily
          font.pixelSize: Style.font.bodySmall
          font.bold: true
        }

        Rectangle {
          visible: root.fleetIssues.length > 0
          anchors.verticalCenter: parent.verticalCenter
          width: muteAllTxt.implicitWidth + Style.space(14)
          height: Style.space(22)
          radius: Style.space(6)
          color: muteAllMouse.containsMouse
            ? Util.alpha(root.host.stateColor(root.host.barState), 0.28)
            : Util.alpha(root.host.stateColor(root.host.barState), 0.14)
          border.width: 1
          border.color: Util.alpha(root.host.stateColor(root.host.barState), 0.55)

          Text {
            id: muteAllTxt
            anchors.centerIn: parent
            textFormat: Text.PlainText
            text: `Mute all (${root.fleetIssues.length})`
            color: root.host.stateColor(root.host.barState)
            font.family: root.host.fontFamily
            font.pixelSize: Style.font.caption
            font.bold: true
          }

          MouseArea {
            id: muteAllMouse
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: root.host.muteIssues(root.fleetIssues)

            PanelToolTip {
              visible: muteAllMouse.containsMouse
              text: "Mute all " + root.fleetIssues.length + " active unmuted issue" + (root.fleetIssues.length === 1 ? "" : "s") + " across the fleet:\n" + root.host.formatIssueList(root.fleetIssues, 8)
            }
          }
        }

        Text {
          visible: root.rollup.containers > 0 || root.rollup.vms > 0
          textFormat: Text.PlainText
          anchors.verticalCenter: parent.verticalCenter
          text: `${root.rollup.containers}c · ${root.rollup.vms}vm`
          color: root.host.inkDim
          font.family: root.host.fontFamily
          font.pixelSize: Style.font.bodySmall
        }
      }

      Row {
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        spacing: Style.space(4)

        Text {
          anchors.verticalCenter: parent.verticalCenter
          textFormat: Text.PlainText
          text: "SORT"
          color: root.host.inkMuted
          font.family: root.host.fontFamily
          font.pixelSize: Style.font.caption
          font.bold: true
          font.letterSpacing: 0.8
          rightPadding: Style.space(4)
        }

        SortPill { key: "order"; label: "Order" }
        SortPill { key: "alerts"; label: "Alerts" }
        SortPill { key: "cpu"; label: "CPU" }
        SortPill { key: "mem"; label: "RAM" }
        SortPill { key: "disk"; label: "Disk" }
      }
    }

    // Column headers (exact margins and column widths match rowCard below)
    Item {
      width: parent.width
      height: Style.space(16)
      visible: root.sortedDevices.length > 0

      RowLayout {
        anchors.fill: parent
        anchors.leftMargin: Style.space(10)
        anchors.rightMargin: Style.space(8) + (fleetFlick.contentHeight > fleetFlick.height ? Style.space(8) : 0)
        spacing: root.colSpacing

        Text {
          textFormat: Text.PlainText
          Layout.fillWidth: true
          Layout.minimumWidth: root.colHostMin
          text: "HOST"
          color: root.host.inkMuted
          font.family: root.host.fontFamily
          font.pixelSize: Style.font.caption
          font.bold: true
          font.letterSpacing: 0.8
        }

        Text {
          textFormat: Text.PlainText
          Layout.minimumWidth: root.colLinkW
          Layout.preferredWidth: root.colLinkW
          Layout.maximumWidth: root.colLinkW
          text: root.compactCols ? "LINK" : "LINK · RTT"
          color: root.host.inkMuted
          font.family: root.host.fontFamily
          font.pixelSize: Style.font.caption
          font.bold: true
          font.letterSpacing: 0.8
        }

        Text {
          textFormat: Text.PlainText
          Layout.minimumWidth: root.colMeterW
          Layout.preferredWidth: root.colMeterW
          Layout.maximumWidth: root.colMeterW
          text: "CPU"
          color: root.host.inkMuted
          font.family: root.host.fontFamily
          font.pixelSize: Style.font.caption
          font.bold: true
          font.letterSpacing: 0.8
        }

        Text {
          textFormat: Text.PlainText
          Layout.minimumWidth: root.colMeterW
          Layout.preferredWidth: root.colMeterW
          Layout.maximumWidth: root.colMeterW
          text: root.compactCols ? "MEM" : "MEMORY"
          color: root.host.inkMuted
          font.family: root.host.fontFamily
          font.pixelSize: Style.font.caption
          font.bold: true
          font.letterSpacing: 0.8
        }

        Text {
          textFormat: Text.PlainText
          Layout.minimumWidth: root.colMeterW
          Layout.preferredWidth: root.colMeterW
          Layout.maximumWidth: root.colMeterW
          text: root.compactCols ? "DISK" : "MAX DISK"
          color: root.host.inkMuted
          font.family: root.host.fontFamily
          font.pixelSize: Style.font.caption
          font.bold: true
          font.letterSpacing: 0.8
        }

        Text {
          textFormat: Text.PlainText
          Layout.minimumWidth: root.colWorkW
          Layout.preferredWidth: root.colWorkW
          Layout.maximumWidth: root.colWorkW
          text: root.compactCols ? "WORK" : "WORKLOADS"
          color: root.host.inkMuted
          font.family: root.host.fontFamily
          font.pixelSize: Style.font.caption
          font.bold: true
          font.letterSpacing: 0.8
        }

        Text {
          textFormat: Text.PlainText
          Layout.minimumWidth: root.colActionsW
          Layout.preferredWidth: root.colActionsW
          Layout.maximumWidth: root.colActionsW
          horizontalAlignment: Text.AlignRight
          text: root.compactCols ? "" : "ACTIONS"
          color: root.host.inkMuted
          font.family: root.host.fontFamily
          font.pixelSize: Style.font.caption
          font.bold: true
          font.letterSpacing: 0.8
        }
      }
    }

    // Bounded in-place scrollable host matrix
    Item {
      width: parent.width
      height: root.listHeight
      clip: true

      Flickable {
        id: fleetFlick
        anchors.fill: parent
        contentWidth: width
        contentHeight: fleetList.implicitHeight + Style.space(3)
        boundsBehavior: Flickable.StopAtBounds
        interactive: contentHeight > height + 1

        WheelHandler {
          onWheel: function(event) {
            if (fleetFlick.contentHeight > fleetFlick.height + 1)
              root.host.scrollFlickable(fleetFlick, event, Style.space(48))
            else
              event.accepted = false
          }
        }

        Column {
          id: fleetList
          width: fleetFlick.width - (fleetFlick.contentHeight > fleetFlick.height ? Style.space(8) : 0)
          spacing: root.rowGap

          Repeater {
            model: root.sortedDevices

            Rectangle {
              id: rowCard
              required property var modelData
              readonly property string target: root.host.configuredTarget(modelData)
              readonly property string state: root.host.hostIndicatorState(target)
              readonly property bool selected: target === root.host.activeHost
              readonly property bool muted: root.host.alertPolicyRevision >= 0 && root.host.isHostMuted(target)
              readonly property var issues: {
                var _r = root.host.alertPolicyRevision
                var _s = root.host.snapshotsByHost
                var _f = root.host.hostFetchFailedByHost
                return root.host.startupSweepComplete ? root.host.activeIssuesFor(target) : []
              }
              readonly property var metrics: {
                var _s = root.host.snapshotsByHost
                var _r = root.host.alertPolicyRevision
                return root.host.hostMetricsSummary(target)
              }

              width: fleetList.width
              height: root.rowHeight
              radius: Style.space(8)
              color: selected
                ? Util.alpha(root.host.stateColor(state), 0.14)
                : (rowMouse.containsMouse ? root.host.cardHover : root.host.card)
              border.width: 1
              border.color: selected
                ? Util.alpha(root.host.stateColor(state), 0.72)
                : (state === "fail" || state === "warn" ? Util.alpha(root.host.stateColor(state), 0.40) : root.host.cardEdge)

              MouseArea {
                id: rowMouse
                anchors.fill: parent
                hoverEnabled: true
                acceptedButtons: Qt.LeftButton | Qt.RightButton
                cursorShape: Qt.PointingHandCursor
                onClicked: function(mouse) {
                  if (mouse.button === Qt.RightButton)
                    root.host.openTerminalFor(rowCard.target, rowCard.modelData)
                  else
                    root.host.selectHostAndView(rowCard.target, "host")
                }

                PanelToolTip {
                  visible: rowMouse.containsMouse && (rowCard.issues.length > 0 || rowCard.muted)
                  text: root.host.hostAlertPolicyTooltip(rowCard.target)
                }
              }

              RowLayout {
                anchors.fill: parent
                anchors.leftMargin: Style.space(10)
                anchors.rightMargin: Style.space(8)
                spacing: root.colSpacing

                // Host identity
                RowLayout {
                  Layout.fillWidth: true
                  Layout.minimumWidth: root.colHostMin
                  spacing: Style.space(8)

                  Rectangle {
                    Layout.preferredWidth: Style.space(8)
                    Layout.preferredHeight: Style.space(8)
                    radius: width / 2
                    color: root.host.stateColor(rowCard.state)
                  }

                  Text {
                    textFormat: Text.PlainText
                    text: root.host.osIcon(rowCard.modelData.os)
                    color: rowCard.modelData.online ? root.host.inkDim : root.host.inkMuted
                    font.family: root.host.fontFamily
                    font.pixelSize: Style.font.body
                  }

                  ColumnLayout {
                    Layout.fillWidth: true
                    spacing: 1

                    RowLayout {
                      Layout.fillWidth: true
                      spacing: Style.space(5)

                      Text {
                        textFormat: Text.PlainText
                        Layout.fillWidth: true
                        text: root.host.displayHostName(rowCard.target, rowCard.modelData.name, rowCard.modelData)
                        color: root.host.ink
                        font.family: root.host.fontFamily
                        font.pixelSize: Style.font.bodySmall
                        font.bold: true
                        elide: Text.ElideRight
                      }

                      Rectangle {
                        visible: rowCard.modelData.self === true
                        Layout.preferredWidth: selfLbl.implicitWidth + Style.space(8)
                        Layout.preferredHeight: Style.space(14)
                        radius: Style.space(3)
                        color: Util.alpha(Commons.Color.accent, 0.22)
                        Text {
                          id: selfLbl
                          anchors.centerIn: parent
                          textFormat: Text.PlainText
                          text: "SELF"
                          color: Commons.Color.accent
                          font.family: root.host.fontFamily
                          font.pixelSize: Math.max(8, Style.font.caption - 1)
                          font.bold: true
                        }
                      }

                      Rectangle {
                        visible: rowCard.muted
                        Layout.preferredWidth: muteLbl.implicitWidth + Style.space(8)
                        Layout.preferredHeight: Style.space(14)
                        radius: Style.space(3)
                        color: Util.alpha(root.host.ink, 0.10)
                        Text {
                          id: muteLbl
                          anchors.centerIn: parent
                          textFormat: Text.PlainText
                          text: "MUTED"
                          color: root.host.inkDim
                          font.family: root.host.fontFamily
                          font.pixelSize: Math.max(8, Style.font.caption - 1)
                          font.bold: true
                        }
                      }
                    }

                    Item {
                      Layout.fillWidth: true
                      Layout.preferredHeight: issueSubTxt.implicitHeight

                      Text {
                        id: issueSubTxt
                        anchors.fill: parent
                        textFormat: Text.PlainText
                        text: rowCard.issues.length > 0
                          ? rowCard.issues.map(function(item) { return item.label }).slice(0, 2).join(" · ") + (rowCard.issues.length > 2 ? ` +${rowCard.issues.length - 2}` : "")
                          : (rowCard.modelData.missing === true
                              ? "Not on this tailnet"
                              : (rowCard.metrics.uptimeText !== ""
                                  ? `${root.host.displayIp(root.host.primaryIp(rowCard.modelData))} · up ${rowCard.metrics.uptimeText}`
                                  : `${root.host.displayIp(root.host.primaryIp(rowCard.modelData)) || rowCard.modelData.kind}`))
                        color: rowCard.issues.length > 0
                          ? root.host.stateColor(rowCard.state)
                          : (rowCard.modelData.missing === true ? root.host.stateColor("fail") : root.host.inkDim)
                        font.family: root.host.fontFamily
                        font.pixelSize: Style.font.caption
                        font.bold: rowCard.issues.length > 0
                        font.underline: issueSubMouse.containsMouse && rowCard.issues.length > 0
                        elide: Text.ElideRight
                      }

                      MouseArea {
                        id: issueSubMouse
                        anchors.fill: parent
                        visible: rowCard.issues.length > 0
                        hoverEnabled: true
                        acceptedButtons: Qt.LeftButton
                        cursorShape: Qt.PointingHandCursor
                        onClicked: {
                          if (rowCard.issues.length > 0)
                            root.host.toggleWarningMute(rowCard.target, rowCard.issues[0].id)
                        }

                        PanelToolTip {
                          visible: issueSubMouse.containsMouse && rowCard.issues.length > 0
                          text: rowCard.issues.length > 0
                            ? ("Click to mute: " + rowCard.issues[0].label
                                + (rowCard.issues.length > 1 ? ("\n+" + (rowCard.issues.length - 1) + " more active issue" + (rowCard.issues.length === 2 ? "" : "s")) : ""))
                            : ""
                        }
                      }
                    }
                  }
                }

                // Tailscale link and collection time
                ColumnLayout {
                  Layout.minimumWidth: root.colLinkW
                  Layout.preferredWidth: root.colLinkW
                  Layout.maximumWidth: root.colLinkW
                  spacing: 1

                  Text {
                    textFormat: Text.PlainText
                    Layout.fillWidth: true
                    text: root.host.linkLabel(rowCard.modelData)
                    color: rowCard.modelData.online
                      ? (rowCard.modelData.connectionType === "relay" ? root.host.stateColor("warn") : root.host.stateColor("pass"))
                      : root.host.stateColor("fail")
                    font.family: root.host.fontFamily
                    font.pixelSize: Style.font.caption
                    font.bold: true
                    elide: Text.ElideRight
                  }

                  Text {
                    textFormat: Text.PlainText
                    Layout.fillWidth: true
                    text: rowCard.metrics.rttMs > 0 ? `${rowCard.metrics.rttMs} ms` : (rowCard.modelData.supportsMetrics ? "--" : "presence")
                    color: root.host.inkDim
                    font.family: root.host.fontFamily
                    font.pixelSize: Style.font.caption
                    elide: Text.ElideRight
                  }
                }

                // CPU
                MiniBar {
                  Layout.minimumWidth: root.colMeterW
                  Layout.preferredWidth: root.colMeterW
                  Layout.maximumWidth: root.colMeterW
                  hasValue: rowCard.metrics.hasData
                  value: rowCard.metrics.cpuFrac
                  label: rowCard.metrics.cpuLabel
                  barColor: root.host.stateColor(rowCard.metrics.cpuState)
                }

                // Memory
                MiniBar {
                  Layout.minimumWidth: root.colMeterW
                  Layout.preferredWidth: root.colMeterW
                  Layout.maximumWidth: root.colMeterW
                  hasValue: rowCard.metrics.hasData
                  value: rowCard.metrics.memFrac
                  label: rowCard.metrics.memLabel
                  barColor: root.host.stateColor(rowCard.metrics.memState)
                }

                // Worst Disk
                MiniBar {
                  Layout.minimumWidth: root.colMeterW
                  Layout.preferredWidth: root.colMeterW
                  Layout.maximumWidth: root.colMeterW
                  hasValue: rowCard.metrics.hasData && rowCard.metrics.diskLabel !== "--"
                  value: rowCard.metrics.diskFrac
                  label: rowCard.metrics.diskLabel
                  barColor: root.host.stateColor(rowCard.metrics.diskState)
                }

                // Workloads summary
                ColumnLayout {
                  Layout.minimumWidth: root.colWorkW
                  Layout.preferredWidth: root.colWorkW
                  Layout.maximumWidth: root.colWorkW
                  spacing: 1

                  Text {
                    textFormat: Text.PlainText
                    Layout.fillWidth: true
                    text: (rowCard.metrics.containersCount + rowCard.metrics.vmsCount) > 0
                      ? `${rowCard.metrics.containersCount}c · ${rowCard.metrics.vmsCount}vm`
                      : (rowCard.metrics.hasData ? "host only" : "--")
                    color: rowCard.metrics.workloadAlerts > 0
                      ? root.host.stateColor("warn")
                      : ((rowCard.metrics.containersCount + rowCard.metrics.vmsCount) > 0 ? root.host.ink : root.host.inkMuted)
                    font.family: root.host.fontFamily
                    font.pixelSize: Style.font.caption
                    font.bold: (rowCard.metrics.containersCount + rowCard.metrics.vmsCount) > 0
                    elide: Text.ElideRight
                  }

                  Text {
                    textFormat: Text.PlainText
                    Layout.fillWidth: true
                    text: rowCard.metrics.workloadAlerts > 0
                      ? `${rowCard.metrics.workloadAlerts} alert${rowCard.metrics.workloadAlerts === 1 ? "" : "s"}`
                      : (rowCard.metrics.hasData ? (root.host.sourceFor(rowCard.target) === "grafana" ? "Grafana" : "clean") : "")
                    color: rowCard.metrics.workloadAlerts > 0 ? root.host.stateColor("fail") : root.host.inkDim
                    font.family: root.host.fontFamily
                    font.pixelSize: Style.font.caption
                    elide: Text.ElideRight
                  }
                }

                // Quick action icons (SSH + Mute)
                Row {
                  Layout.minimumWidth: root.colActionsW
                  Layout.preferredWidth: root.colActionsW
                  Layout.maximumWidth: root.colActionsW
                  layoutDirection: Qt.RightToLeft
                  spacing: Style.space(4)

                  PanelActionButton {
                    iconText: rowCard.muted ? "󰂛" : "󰂚"
                    tooltipText: rowCard.muted ? "Unmute host alerts" : "Mute host alerts"
                    foreground: rowCard.muted ? root.host.inkMuted : root.host.ink
                    onClicked: root.host.toggleHostMute(rowCard.target)
                  }

                  PanelActionButton {
                    iconText: "󰆍"
                    tooltipText: "Open SSH terminal"
                    foreground: root.host.ink
                    enabled: rowCard.modelData.online === true
                    onClicked: root.host.openTerminalFor(rowCard.target, rowCard.modelData)
                  }
                }
              }
            }
          }

          // Empty state
          Rectangle {
            visible: root.sortedDevices.length === 0
            width: fleetList.width
            height: Style.space(86)
            radius: Style.space(10)
            color: root.host.card
            border.width: 1
            border.color: root.host.cardEdge

            Column {
              anchors.centerIn: parent
              spacing: Style.space(6)

              Text {
                anchors.horizontalCenter: parent.horizontalCenter
                textFormat: Text.PlainText
                text: "No monitored nodes selected yet"
                color: root.host.ink
                font.family: root.host.fontFamily
                font.pixelSize: Style.font.body
                font.bold: true
              }

              Text {
                anchors.horizontalCenter: parent.horizontalCenter
                textFormat: Text.PlainText
                text: "Open the Nodes tab to pick machines from your Tailscale network."
                color: root.host.inkDim
                font.family: root.host.fontFamily
                font.pixelSize: Style.font.caption
              }
            }
          }
        }
      }

      // Subtle in-place scrollbar indicator
      Rectangle {
        visible: fleetFlick.contentHeight > fleetFlick.height + 1
        anchors.right: parent.right
        width: Style.space(4)
        radius: width / 2
        y: (fleetFlick.contentY / Math.max(1, fleetFlick.contentHeight)) * parent.height
        height: Math.max(Style.space(22), (fleetFlick.height / Math.max(1, fleetFlick.contentHeight)) * parent.height)
        color: Util.alpha(root.host.ink, 0.36)
      }
    }
  }
}
