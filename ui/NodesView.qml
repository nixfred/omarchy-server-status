pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Layouts
import qs.Commons
import qs.Commons as Commons
import qs.Ui

// Searchable, filterable Tailscale Node Manager.
//
// Replaces the cramped 7-column inline drawer with an in-place bounded
// scrollable grid, instant search by hostname/DNS/IP/tag, category filter
// pills, and a clean stale-target cleanup strip for nodes no longer on the
// tailnet.
Item {
  id: root

  required property var host
  property real maxBodyHeight: Style.space(420)
  property string filterCategory: "all"   // "all" | "monitored" | "online" | "linux" | "other"
  property alias searchQuery: searchInput.text
  readonly property bool searchFocused: searchInput.activeFocus

  width: parent ? parent.width : 0
  implicitHeight: contentCol.implicitHeight

  function focusSearch() {
    searchInput.forceActiveFocus()
  }

  function clearSearch() {
    searchInput.text = ""
  }

  readonly property var missingTargets: {
    var out = []
    var list = host.monitoredDevices || []
    for (var i = 0; i < list.length; i += 1) {
      if (list[i] && list[i].missing === true) out.push(list[i])
    }
    return out
  }

  readonly property var filteredDevices: {
    var all = host.tailnetDevices || []
    var q = String(root.searchQuery || "").trim().toLowerCase()
    var cat = root.filterCategory
    var out = []
    for (var i = 0; i < all.length; i += 1) {
      var d = all[i]
      if (!d) continue
      if (cat === "monitored" && !host.isMonitored(d)) continue
      if (cat === "online" && !d.online) continue
      if (cat === "linux" && String(d.os).toLowerCase() !== "linux") continue
      if (cat === "other" && String(d.os).toLowerCase() === "linux") continue
      if (q !== "") {
        var hay = host.privacyMode
          ? [
              String(host.displayHostName(d.sshHost, d.name, d) || ""),
              (d.ips instanceof Array && d.ips.length > 0 ? "100.x.x.x" : ""),
              String(d.kind || ""),
              String(d.os || "")
            ].join(" ").toLowerCase()
          : [
              String(d.name || ""),
              String(d.hostName || ""),
              String(d.dnsName || ""),
              String(d.kind || ""),
              String(d.os || ""),
              String(d.relay || ""),
              (d.ips instanceof Array ? d.ips.join(" ") : ""),
              (d.tags instanceof Array ? d.tags.join(" ") : "")
            ].join(" ").toLowerCase()
        if (hay.indexOf(q) < 0) continue
      }
      out.push(d)
    }
    return out
  }

  readonly property int columns: width >= Style.space(860) ? 4 : (width >= Style.space(580) ? 3 : 2)
  readonly property int tileHeight: Style.space(52)
  readonly property int tileGap: Style.space(6)
  readonly property int maxVisibleMissing: 4
  readonly property real chromeHeight: searchBarRow.height + contentCol.spacing
    + (missingBanner.visible ? (missingBanner.height + contentCol.spacing) : 0)
  readonly property real listMaxHeight: Math.max(Style.space(110), root.maxBodyHeight - chromeHeight)
  readonly property real listHeight: Math.min(Math.max(Style.space(90), nodeGrid.implicitHeight), listMaxHeight)

  component FilterPill: Rectangle {
    id: fp
    required property string key
    required property string label
    property int count: -1
    readonly property bool active: root.filterCategory === key

    implicitWidth: fpRow.implicitWidth + Style.space(16)
    implicitHeight: Style.space(26)
    radius: Style.space(7)
    color: active ? Util.alpha(Commons.Color.accent, 0.20) : (fpMouse.containsMouse ? root.host.cardHover : root.host.card)
    border.width: 1
    border.color: active ? Commons.Color.accent : root.host.cardEdge

    Row {
      id: fpRow
      anchors.centerIn: parent
      spacing: Style.space(5)

      Text {
        textFormat: Text.PlainText
        text: fp.label
        color: fp.active ? root.host.ink : root.host.inkDim
        font.family: root.host.fontFamily
        font.pixelSize: Style.font.caption
        font.bold: fp.active
      }

      Text {
        visible: fp.count >= 0
        textFormat: Text.PlainText
        text: String(fp.count)
        color: fp.active ? Commons.Color.accent : root.host.inkMuted
        font.family: root.host.fontFamily
        font.pixelSize: Style.font.caption
        font.bold: true
      }
    }

    MouseArea {
      id: fpMouse
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onClicked: root.filterCategory = fp.key
    }
  }

  Column {
    id: contentCol
    width: parent.width
    spacing: Style.space(8)

    // Search + Filter row
    RowLayout {
      id: searchBarRow
      width: parent.width
      spacing: Style.space(8)

      Rectangle {
        Layout.fillWidth: true
        Layout.preferredHeight: Style.space(30)
        radius: Style.space(7)
        color: root.host.wellBg
        border.width: 1
        border.color: searchInput.activeFocus ? Commons.Color.accent : root.host.cardEdge

        RowLayout {
          anchors.fill: parent
          anchors.leftMargin: Style.space(10)
          anchors.rightMargin: Style.space(8)
          spacing: Style.space(6)

          Text {
            textFormat: Text.PlainText
            text: "󰍉"
            color: searchInput.activeFocus ? Commons.Color.accent : root.host.inkMuted
            font.family: root.host.fontFamily
            font.pixelSize: Style.font.body
          }

          Item {
            Layout.fillWidth: true
            Layout.fillHeight: true

            Text {
              anchors.verticalCenter: parent.verticalCenter
              visible: searchInput.text === ""
              textFormat: Text.PlainText
              text: root.host.privacyMode
                ? `Filter ${root.host.tailnetDevices.length} nodes…  (/ to search)`
                : `Filter ${root.host.tailnetDevices.length} Tailscale nodes by name, IP, OS, or tag…  (/ to search)`
              color: root.host.inkMuted
              font.family: root.host.fontFamily
              font.pixelSize: Style.font.bodySmall
              elide: Text.ElideRight
              width: parent.width
            }

            TextInput {
              id: searchInput
              anchors.fill: parent
              verticalAlignment: TextInput.AlignVCenter
              color: root.host.ink
              selectionColor: Util.alpha(Commons.Color.accent, 0.35)
              selectedTextColor: root.host.ink
              font.family: root.host.fontFamily
              font.pixelSize: Style.font.bodySmall
              clip: true
              Keys.onEscapePressed: function(event) {
                if (searchInput.text !== "") {
                  searchInput.text = ""
                } else {
                  searchInput.focus = false
                }
                event.accepted = true
              }
            }
          }

          Text {
            visible: searchInput.text !== ""
            textFormat: Text.PlainText
            text: "×"
            color: root.host.inkDim
            font.family: root.host.fontFamily
            font.pixelSize: Style.font.body
            font.bold: true

            MouseArea {
              anchors.fill: parent
              cursorShape: Qt.PointingHandCursor
              onClicked: searchInput.text = ""
            }
          }
        }
      }

      Row {
        spacing: Style.space(5)
        FilterPill { key: "all"; label: "All"; count: root.host.tailnetDevices.length }
        FilterPill { key: "monitored"; label: "Selected"; count: root.host.hostList.length }
        FilterPill { key: "online"; label: "Online" }
        FilterPill { key: "linux"; label: "Linux" }
        FilterPill { key: "other"; label: "Other" }
      }
    }

    // Stale targets no longer on the tailnet (capped to one clean strip so it
    // never pushes the bounded node grid into page scroll).
    Rectangle {
      id: missingBanner
      visible: root.missingTargets.length > 0
      width: parent.width
      height: missingRow.implicitHeight + Style.space(12)
      radius: Style.space(7)
      color: Util.alpha(root.host.stateColor("fail"), 0.12)
      border.width: 1
      border.color: Util.alpha(root.host.stateColor("fail"), 0.45)

      Flow {
        id: missingRow
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        anchors.margins: Style.space(8)
        spacing: Style.space(6)

        Text {
          textFormat: Text.PlainText
          text: "NOT ON TAILNET · CLICK TO REMOVE:"
          color: root.host.stateColor("fail")
          font.family: root.host.fontFamily
          font.pixelSize: Style.font.caption
          font.bold: true
          topPadding: Style.space(4)
        }

        Repeater {
          model: root.missingTargets.slice(0, root.maxVisibleMissing)

          Rectangle {
            id: missingPill
            required property var modelData
            width: Math.min(Style.space(160), missTxt.implicitWidth + Style.space(14))
            height: Style.space(22)
            radius: height / 2
            color: Util.alpha(root.host.stateColor("fail"), 0.22)
            border.width: 1
            border.color: root.host.stateColor("fail")

            Text {
              id: missTxt
              anchors.centerIn: parent
              width: Math.min(implicitWidth, parent.width - Style.space(12))
              textFormat: Text.PlainText
              text: `${root.host.displayHostName(modelData.sshHost, modelData.name, modelData)} ×`
              color: root.host.ink
              font.family: root.host.fontFamily
              font.pixelSize: Style.font.caption
              font.bold: true
              elide: Text.ElideRight
            }

            MouseArea {
              anchors.fill: parent
              cursorShape: Qt.PointingHandCursor
              onClicked: root.host.toggleMonitored(missingPill.modelData)
            }
          }
        }

        Rectangle {
          visible: root.missingTargets.length > root.maxVisibleMissing
          width: moreMissTxt.implicitWidth + Style.space(12)
          height: Style.space(22)
          radius: height / 2
          color: Util.alpha(root.host.stateColor("fail"), 0.14)
          border.width: 1
          border.color: Util.alpha(root.host.stateColor("fail"), 0.50)

          Text {
            id: moreMissTxt
            anchors.centerIn: parent
            textFormat: Text.PlainText
            text: `+${root.missingTargets.length - root.maxVisibleMissing} more`
            color: root.host.stateColor("fail")
            font.family: root.host.fontFamily
            font.pixelSize: Style.font.caption
            font.bold: true
          }
        }
      }
    }

    // Bounded in-place scrollable node grid
    Item {
      width: parent.width
      height: root.listHeight
      clip: true

      Flickable {
        id: nodeFlick
        anchors.fill: parent
        contentWidth: width
        contentHeight: nodeGrid.implicitHeight + Style.space(3)
        boundsBehavior: Flickable.StopAtBounds
        interactive: contentHeight > height + 1

        WheelHandler {
          onWheel: function(event) {
            if (nodeFlick.contentHeight > nodeFlick.height + 1)
              root.host.scrollFlickable(nodeFlick, event, Style.space(58))
            else
              event.accepted = false
          }
        }

        Flow {
          id: nodeGrid
          width: nodeFlick.width - (nodeFlick.contentHeight > nodeFlick.height ? Style.space(8) : 0)
          spacing: root.tileGap

          Repeater {
            model: root.filteredDevices

            Rectangle {
              id: nodeCard
              required property var modelData
              readonly property bool selected: root.host.isMonitored(modelData)
              readonly property string target: root.host.configuredTarget(modelData)

              width: Math.floor((nodeGrid.width - root.tileGap * (root.columns - 1)) / root.columns)
              height: root.tileHeight
              radius: Style.space(8)
              color: selected
                ? Util.alpha(Commons.Color.accent, 0.16)
                : (nodeMouse.containsMouse ? root.host.cardHover : root.host.card)
              border.width: 1
              border.color: selected
                ? Commons.Color.accent
                : (nodeMouse.containsMouse ? Style.hoverBorderColor : root.host.cardEdge)
              opacity: modelData.online ? 1.0 : 0.68

              RowLayout {
                anchors.fill: parent
                anchors.leftMargin: Style.space(9)
                anchors.rightMargin: Style.space(9)
                spacing: Style.space(7)

                Text {
                  textFormat: Text.PlainText
                  text: root.host.osIcon(nodeCard.modelData.os)
                  color: nodeCard.modelData.online ? root.host.stateColor("pass") : root.host.inkMuted
                  font.family: root.host.fontFamily
                  font.pixelSize: Style.font.title
                }

                ColumnLayout {
                  Layout.fillWidth: true
                  spacing: 1

                  RowLayout {
                    Layout.fillWidth: true
                    spacing: Style.space(4)

                    Text {
                      textFormat: Text.PlainText
                      Layout.fillWidth: true
                      text: root.host.displayHostName(nodeCard.target, nodeCard.modelData.name, nodeCard.modelData)
                      color: root.host.ink
                      font.family: root.host.fontFamily
                      font.pixelSize: Style.font.bodySmall
                      font.bold: nodeCard.selected
                      elide: Text.ElideRight
                    }

                    Text {
                      visible: nodeCard.modelData.self === true
                      textFormat: Text.PlainText
                      text: "SELF"
                      color: Commons.Color.accent
                      font.family: root.host.fontFamily
                      font.pixelSize: Math.max(8, Style.font.caption - 1)
                      font.bold: true
                    }
                  }

                  Text {
                    textFormat: Text.PlainText
                    Layout.fillWidth: true
                    text: `${nodeCard.modelData.kind} · ${root.host.displayIp(root.host.primaryIp(nodeCard.modelData)) || (nodeCard.modelData.online ? "online" : "offline")}`
                    color: root.host.inkDim
                    font.family: root.host.fontFamily
                    font.pixelSize: Style.font.caption
                    elide: Text.ElideRight
                  }
                }

                Rectangle {
                  Layout.preferredWidth: Style.space(22)
                  Layout.preferredHeight: Style.space(22)
                  radius: width / 2
                  color: nodeCard.selected ? Util.alpha(Commons.Color.accent, 0.28) : Util.alpha(root.host.ink, 0.08)

                  Text {
                    anchors.centerIn: parent
                    textFormat: Text.PlainText
                    text: nodeCard.selected ? "✓" : "+"
                    color: nodeCard.selected ? Commons.Color.accent : root.host.ink
                    font.family: root.host.fontFamily
                    font.pixelSize: Style.font.bodySmall
                    font.bold: true
                  }
                }
              }

              MouseArea {
                id: nodeMouse
                anchors.fill: parent
                hoverEnabled: true
                acceptedButtons: Qt.LeftButton
                cursorShape: Qt.PointingHandCursor
                onClicked: root.host.toggleMonitored(nodeCard.modelData)
              }
            }
          }

          Text {
            visible: root.filteredDevices.length === 0
            width: nodeGrid.width
            height: Style.space(64)
            horizontalAlignment: Text.AlignHCenter
            verticalAlignment: Text.AlignVCenter
            textFormat: Text.PlainText
            text: root.host.tailnetDevices.length === 0
              ? (root.host.tailnetError !== "" ? "Tailscale discovery failed: check the error message." : "No Tailscale nodes discovered yet.")
              : "No nodes match that filter."
            color: root.host.inkDim
            font.family: root.host.fontFamily
            font.pixelSize: Style.font.bodySmall
          }
        }
      }

      Rectangle {
        visible: nodeFlick.contentHeight > nodeFlick.height + 1
        anchors.right: parent.right
        width: Style.space(4)
        radius: width / 2
        y: (nodeFlick.contentY / Math.max(1, nodeFlick.contentHeight)) * parent.height
        height: Math.max(Style.space(22), (nodeFlick.height / Math.max(1, nodeFlick.contentHeight)) * parent.height)
        color: Util.alpha(root.host.ink, 0.36)
      }
    }
  }
}
