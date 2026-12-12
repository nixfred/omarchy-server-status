pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Layouts
import qs.Commons
import qs.Commons as Commons
import qs.Ui

// Pulse-series About & Diagnostics view: glowing full-scale HostChip, version
// and repository links, four live diagnostic stat cards (including ThemePalette
// guard status), and a complete two-column keyboard/mouse shortcut reference.
// Strictly single-screen with zero page scrolling.
Item {
  id: root

  required property var host
  width: parent ? parent.width : 0
  implicitHeight: col.implicitHeight

  readonly property var rollup: {
    var _r = host.alertPolicyRevision
    var _s = host.snapshotsByHost
    return host.fleetRollup()
  }

  component StatCard: Rectangle {
    id: sc
    property string label: ""
    property string value: ""
    property string hint: ""
    property color tint: Commons.Color.accent

    height: Style.space(74)
    radius: Style.space(10)
    color: root.host.card
    border.width: 1
    border.color: root.host.cardEdge

    Column {
      anchors.fill: parent
      anchors.margins: Style.space(10)
      spacing: Style.space(3)

      Text {
        textFormat: Text.PlainText
        width: parent.width
        text: sc.label
        color: sc.tint
        font.family: root.host.fontFamily
        font.pixelSize: Style.font.caption
        font.bold: true
        font.letterSpacing: 1.0
        elide: Text.ElideRight
      }

      Text {
        textFormat: Text.PlainText
        width: parent.width
        text: sc.value
        color: root.host.ink
        font.family: root.host.fontFamily
        font.pixelSize: Style.font.heading
        font.bold: true
        elide: Text.ElideRight
      }

      Text {
        textFormat: Text.PlainText
        width: parent.width
        text: sc.hint
        color: root.host.inkDim
        font.family: root.host.fontFamily
        font.pixelSize: Style.font.caption
        elide: Text.ElideRight
      }
    }

    MouseArea {
      id: scHover
      anchors.fill: parent
      hoverEnabled: true
      acceptedButtons: Qt.NoButton

      PanelToolTip {
        visible: scHover.containsMouse && sc.hint !== ""
        text: sc.label + ": " + sc.value + "\n" + sc.hint
      }
    }
  }

  component KeyRow: RowLayout {
    id: kr
    property string keys: ""
    property string desc: ""
    Layout.fillWidth: true
    spacing: Style.space(8)

    Rectangle {
      Layout.preferredWidth: Style.space(88)
      Layout.preferredHeight: Style.space(22)
      radius: Style.space(5)
      color: Util.alpha(root.host.ink, 0.08)
      border.width: 1
      border.color: root.host.cardEdge

      Text {
        anchors.centerIn: parent
        textFormat: Text.PlainText
        text: kr.keys
        color: root.host.ink
        font.family: root.host.fontFamily
        font.pixelSize: Style.font.caption
        font.bold: true
      }
    }

    Text {
      textFormat: Text.PlainText
      Layout.fillWidth: true
      text: kr.desc
      color: root.host.inkDim
      font.family: root.host.fontFamily
      font.pixelSize: Style.font.bodySmall
      elide: Text.ElideRight
    }
  }

  component LinkPill: Rectangle {
    id: lp
    required property string label
    required property string url

    implicitWidth: lpTxt.implicitWidth + Style.space(18)
    implicitHeight: Style.space(28)
    radius: Style.space(7)
    color: lpArea.containsMouse ? Util.alpha(Commons.Color.accent, 0.22) : root.host.card
    border.width: 1
    border.color: lpArea.containsMouse ? Commons.Color.accent : root.host.cardEdge

    Text {
      id: lpTxt
      anchors.centerIn: parent
      textFormat: Text.PlainText
      text: lp.label
      color: lpArea.containsMouse ? Commons.Color.accent : root.host.ink
      font.family: root.host.fontFamily
      font.pixelSize: Style.font.bodySmall
      font.bold: true
    }

    MouseArea {
      id: lpArea
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onClicked: root.host.openUrl(lp.url)

      PanelToolTip {
        visible: lpArea.containsMouse
        text: lp.url
      }
    }
  }

  Column {
    id: col
    width: parent.width
    spacing: Style.space(12)

    // Hero identity card
    Rectangle {
      width: parent.width
      height: Style.space(116)
      radius: Style.space(12)
      color: root.host.card
      border.width: 1
      border.color: Util.alpha(root.host.stateColor(root.host.barState), 0.40)

      RowLayout {
        anchors.fill: parent
        anchors.margins: Style.space(12)
        spacing: Style.space(14)

        HostChip {
          Layout.preferredWidth: Style.space(92)
          Layout.preferredHeight: Style.space(92)
          compact: false
          animate: root.host.animateChip
          tint: root.host.stateColor(root.host.barState)
          accentTint: Commons.Color.accent
          body: Commons.Color.popups.background
          glint: root.host.ink
          bladeA: root.rollup.total > 0 ? root.rollup.online / root.rollup.total : 0.4
          bladeB: root.rollup.total > 0 ? root.rollup.healthy / root.rollup.total : 0.5
          bladeC: Math.min(1, (root.rollup.containers + root.rollup.vms) / 20)
          activity: root.host.refreshing || root.host.tailnetRefreshing ? 0.9 : 0.15
        }

        ColumnLayout {
          Layout.fillWidth: true
          spacing: Style.space(4)

          RowLayout {
            Layout.fillWidth: true
            spacing: Style.space(8)

            Text {
              textFormat: Text.PlainText
              text: `${root.host.pluginName} v${root.host.pluginVersion}`
              color: root.host.ink
              font.family: root.host.fontFamily
              font.pixelSize: Style.font.heading
              font.bold: true
            }

            Rectangle {
              Layout.preferredWidth: agentTxt.implicitWidth + Style.space(12)
              Layout.preferredHeight: Style.space(20)
              radius: height / 2
              color: Util.alpha(root.host.stateColor("pass"), 0.18)
              border.width: 1
              border.color: Util.alpha(root.host.stateColor("pass"), 0.50)

              Text {
                id: agentTxt
                anchors.centerIn: parent
                textFormat: Text.PlainText
                text: "AGENTLESS · READ-ONLY SSH"
                color: root.host.stateColor("pass")
                font.family: root.host.fontFamily
                font.pixelSize: Math.max(8, Style.font.caption - 1)
                font.bold: true
              }
            }
          }

          Text {
            textFormat: Text.PlainText
            Layout.fillWidth: true
            text: "Pulse-series Tailscale fleet telemetry for Omarchy. Collects Linux host vitals, ZFS/btrfs storage pools, Docker, Podman, KVM/libvirt, and Proxmox VE VMs/LXCs in one read-only SSH round trip."
            color: root.host.inkDim
            font.family: root.host.fontFamily
            font.pixelSize: Style.font.bodySmall
            wrapMode: Text.WordWrap
          }

          Row {
            spacing: Style.space(8)
            topPadding: Style.space(2)
            LinkPill { label: "GitHub Repository"; url: root.host.repoUrl }
            LinkPill { label: "nixfred.com"; url: root.host.authorUrl }
          }
        }
      }
    }

    // 4 Diagnostic stat cards
    RowLayout {
      width: parent.width
      spacing: Style.space(8)

      StatCard {
        Layout.fillWidth: true
        label: "TAILSCALE DAEMON"
        value: `${root.host.tailnetDevices.length} nodes`
        hint: {
          var parts = [root.host.tailnetBackendState]
          if (root.host.tailnetVersion !== "") parts.push("v" + root.host.tailnetVersion.split("-")[0])
          if (root.host.tailnetUpdateAvailable && root.host.tailnetLatestVersion !== "") {
            parts.push((root.host.tailnetUrgentUpdate ? "URGENT " : "update ") + "v" + root.host.tailnetLatestVersion.split("-")[0])
          }
          if (root.host.tailnetHealth && root.host.tailnetHealth.length > 0) {
            var n = root.host.tailnetHealth.length
            parts.push(n + " health warning" + (n === 1 ? "" : "s"))
          }
          return parts.join(" · ")
        }
        tint: root.host.tailnetError !== ""
          ? root.host.stateColor("fail")
          : ((root.host.tailnetHealth && root.host.tailnetHealth.length > 0) || root.host.tailnetUrgentUpdate
              ? root.host.stateColor("warn")
              : root.host.stateColor("pass"))
      }

      StatCard {
        Layout.fillWidth: true
        label: "MONITORED FLEET"
        value: `${root.rollup.online}/${root.rollup.total} online`
        hint: `${root.rollup.containers} containers · ${root.rollup.vms} VMs`
        tint: root.host.stateColor(root.host.barState)
      }

      StatCard {
        Layout.fillWidth: true
        label: "THEME GUARD"
        value: root.host.statusColors.themed ? "Theme active" : "Safe fallback"
        hint: String(root.host.statusColors.reason || "measured")
        tint: Commons.Color.accent
      }

      StatCard {
        Layout.fillWidth: true
        label: "SCAN CADENCE"
        value: `${root.host.cadenceText(root.host.hostScanIntervalSec)} / ${root.host.cadenceText(root.host.allHostsScanIntervalSec)}`
        hint: `Tailscale every ${root.host.cadenceText(root.host.tailnetScanIntervalSec)}`
        tint: root.host.inkDim
      }
    }

    // Shortcuts matrix
    Rectangle {
      width: parent.width
      height: keyGrid.implicitHeight + Style.space(20)
      radius: Style.space(10)
      color: root.host.card
      border.width: 1
      border.color: root.host.cardEdge

      Column {
        id: keyGrid
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        anchors.margins: Style.space(10)
        spacing: Style.space(8)

        Text {
          textFormat: Text.PlainText
          text: "KEYBOARD & MOUSE CONTROLS"
          color: root.host.inkMuted
          font.family: root.host.fontFamily
          font.pixelSize: Style.font.caption
          font.bold: true
          font.letterSpacing: 1.0
        }

        RowLayout {
          width: parent.width
          spacing: Style.space(16)

          ColumnLayout {
            Layout.fillWidth: true
            spacing: Style.space(5)
            KeyRow { keys: "1-9"; desc: "Switch directly to monitored host" }
            KeyRow { keys: "← / →"; desc: "Cycle Host · Fleet · Nodes · About" }
            KeyRow { keys: "r / R"; desc: "Refresh active host / Refresh entire fleet" }
            KeyRow { keys: "T / B"; desc: "Open SSH terminal / btop on active host" }
          }

          ColumnLayout {
            Layout.fillWidth: true
            spacing: Style.space(5)
            KeyRow { keys: "P · /"; desc: "Toggle privacy mask / Search nodes" }
            KeyRow { keys: "E / Esc"; desc: "Edit selection JSON / Close panel" }
            KeyRow { keys: "Right-click"; desc: "SSH into any host chip or bar widget" }
            KeyRow { keys: "Drag chip"; desc: "Reorder monitored hosts persistently" }
          }
        }
      }
    }
  }
}
