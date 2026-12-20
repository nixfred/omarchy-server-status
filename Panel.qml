import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "ThemePalette.js" as ThemePalette
import "ui"

Panel {
  id: root

  moduleName: "io.github.nixfred.tailscale-host-monitor"
  ipcTarget: "io.github.nixfred.tailscale-host-monitor"
  manageIpc: false

  // Kept in step with manifest.json by a test, rather than read from disk at
  // runtime: the panel should not gain a file read and a failure mode just to
  // print its own version.
  readonly property string pluginVersion: "1.2.0"
  readonly property string pluginName: "Tailscale Host Monitor"
  readonly property string repoUrl: "https://github.com/nixfred/omarchy-server-status"
  readonly property string authorUrl: "https://nixfred.com"

  // Active cockpit view: "host" | "fleet" | "nodes" | "about"
  property string activeTab: "host"
  property string workloadFilter: "all"   // "all" | "alerts" | "docker" | "podman" | "lxc" | "kvm" | "pve"
  property bool sessionPrivacy: false

  readonly property var cockpitTabs: [
    { key: "host",  label: "Host" },
    { key: "fleet", label: "Fleet" },
    { key: "nodes", label: "Nodes" },
    { key: "about", label: "About" }
  ]

  property bool refreshing: false
  property string processOutput: ""
  property string processError: ""
  property string lastError: ""
  property string selectionSaveError: ""
  // The backend needs the bun runtime. PATH inside the shell process is the
  // systemd user session's, not the interactive shell's, so a bare "bun"
  // command can fail to start even when bun works in a terminal. Resolve the
  // binary once before any backend spawn; on failure the panel reports a
  // named, actionable error instead of a silent dead widget.
  property bool runtimeResolved: false
  property bool runtimeMissing: false
  property string runtimePath: ""
  property string runtimeProbeOutput: ""
  property string fetchHost: ""
  property int sourceGeneration: 0
  property int fetchGeneration: 0
  property var pendingHosts: []
  property var snapshotsByHost: ({})
  property var previousByHost: ({})
  // Rolling in-memory sparkline history per host (max 24 samples, never persisted).
  property var historyByHost: ({})
  property var notifiedKeyByHost: ({})
  property string activeHost: ""
  property bool tailnetRefreshing: false
  property double lastTailnetScanAtMs: 0
  property string tailnetOutput: ""
  property string tailnetProcessError: ""
  property string tailnetError: ""
  property string tailnetBackendState: "Unknown"
  property string tailnetVersion: ""
  property var tailnetHealth: []
  property string tailnetLatestVersion: ""
  property bool tailnetUpdateAvailable: false
  property bool tailnetUrgentUpdate: false
  property var discoveredDevices: []
  readonly property var tailnetDevices: discoveredDevices.map(function(device) {
    if (/^(macos|darwin)$/i.test(device.os) && root.sourceFor(root.configuredTarget(device)) === "grafana")
      return Object.assign({}, device, { supportsMetrics: true })
    return device
  })
  property bool selectionReady: false
  property var selectedHosts: []
  property var mutedWarningsByHost: ({})
  property var mutedHostAlerts: []
  // QML cannot reliably observe reads nested inside plain JS maps. Bump this
  // whenever alert policy changes so bar/host-state bindings repaint now,
  // rather than waiting for the next telemetry snapshot.
  property int alertPolicyRevision: 0
  property var hostFetchFailedByHost: ({})
  property string copiedValue: ""
  property string draggedHost: ""
  property string draggedHostName: ""
  property string dragTargetHost: ""
  property bool dragAfterTarget: false
  property real dragPointerX: 0
  property real dragPointerY: 0
  property real dragGhostWidth: 0
  property real dragGhostHeight: 0
  property bool snapshotCacheReady: false
  property bool startupSelectionCaptured: false
  property var startupSelectedHosts: []
  property bool tailnetInitialScanComplete: false
  property bool startupSweepStarted: false
  property bool startupSweepComplete: false
  property var startupAwaitingHosts: []
  property int startupSweepTotal: 0
  property int startupSweepFinished: 0

  readonly property string sshHosts: String(setting("sshHosts", ""))
  property string sourceChoice: ""
  property var sshOverrides: []
  readonly property string metricsSource: (sourceChoice || String(setting("metricsSource", "SSH"))).toLowerCase()
  readonly property string sourceKey: JSON.stringify([metricsSource, sshOverrides])
  readonly property string activeSource: sourceFor(activeHost)
  readonly property int legacyRefreshIntervalSec: boundedInt(setting("refreshIntervalSec", 30), 10, 3600)
  readonly property string hostScanPreset: String(setting("hostScanPreset", "30 seconds"))
  readonly property int customHostScanSec: boundedInt(setting("customHostScanSec", legacyRefreshIntervalSec), 10, 3600)
  readonly property string tailnetScanPreset: String(setting("tailnetScanPreset", "5 minutes"))
  readonly property int customTailnetScanSec: boundedInt(setting("customTailnetScanSec", 300), 30, 3600)
  readonly property string allHostsScanPreset: String(setting("allHostsScanPreset", "5 minutes"))
  readonly property int customAllHostsScanSec: boundedInt(setting("customAllHostsScanSec", 300), 60, 86400)
  readonly property int hostScanIntervalSec: cadenceSeconds(hostScanPreset, customHostScanSec, legacyRefreshIntervalSec)
  readonly property int tailnetScanIntervalSec: cadenceSeconds(tailnetScanPreset, customTailnetScanSec, 300)
  readonly property int allHostsScanIntervalSec: cadenceSeconds(allHostsScanPreset, customAllHostsScanSec, 300)
  readonly property int panelWidth: boundedInt(setting("panelWidth", 1040), 320, 1400)
  readonly property bool settingPrivacyMode: String(setting("privacyMode", false)).toLowerCase() === "true"
  readonly property bool privacyMode: settingPrivacyMode || sessionPrivacy
  readonly property string barStyle: String(setting("barStyle", "chip")) === "icon" ? "icon" : "chip"
  readonly property bool animateChip: String(setting("animateChip", true)).toLowerCase() !== "false"

  // Backend output is byte-capped at the producer (backend/collect.ts and
  // backend/tailnet.ts); these budgets are defense in depth so no
  // whole-stream collector remains in the shell process.
  readonly property int maxBackendOutputChars: 2097152
  readonly property int maxBackendErrorChars: 16384
  readonly property string backendPath: decodeURIComponent(
    String(Qt.resolvedUrl("backend/server-status.ts")).replace(/^file:\/\//, ""))
  readonly property string selectionPath: Quickshell.env("HOME") + "/.config/omarchy/server-status.json"
  readonly property string themeColorsPath:
    Quickshell.env("HOME") + "/.local/state/omarchy/current/theme/colors.toml"

  // Raw colors.toml contents, reloaded on theme change and on panel open.
  property var themeColorValues: ({})

  // Built-in traffic lights, used when a theme's own palette cannot carry the
  // meaning. See ThemePalette.js for what disqualifies one.
  readonly property var fallbackStatusColors: ({
    pass: "#69c58a",
    warn: "#e5b45d",
    fail: "#e66a6a"
  })

  readonly property var statusColors: ThemePalette.statusPalette(
    themeColorValues, fallbackStatusColors, String(Commons.Color.background))

  // Pulse-series theme-adapted surface vocabulary (matches Pulse & Pastey).
  readonly property color foreground: bar ? bar.foreground : Commons.Color.foreground
  readonly property color urgent: bar ? bar.urgent : Commons.Color.urgent
  readonly property color dim: Qt.darker(foreground, 1.55)
  readonly property color ink: Commons.Color.popups.text
  readonly property color inkDim: Util.alpha(ink, 0.68)
  readonly property color inkMuted: Util.alpha(ink, 0.44)
  readonly property color card: Util.alpha(ink, 0.045)
  readonly property color cardHover: Util.alpha(ink, 0.085)
  readonly property color cardEdge: Util.alpha(ink, 0.14)
  readonly property color rule: Util.alpha(ink, 0.12)
  readonly property color wellBg: {
    var bg = Commons.Color.popups.background
    var luma = 0.299 * bg.r + 0.587 * bg.g + 0.114 * bg.b
    var t = luma > 0.5 ? 0.08 : 0.26
    return Qt.rgba(bg.r * (1 - t), bg.g * (1 - t), bg.b * (1 - t), Math.min(1, Math.max(0.85, bg.a)))
  }
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family

  readonly property string snapshotCachePath: {
    var configured = String(Quickshell.env("XDG_CACHE_HOME") || "").trim()
    var directory = configured !== "" ? configured : Quickshell.env("HOME") + "/.cache"
    return directory + "/omarchy-server-status-snapshots.json"
  }

  readonly property var legacyHostList: sshHosts.split(":").map(function(entry) {
    return entry.trim()
  }).filter(function(entry) { return entry !== "" })
  readonly property var hostList: selectionReady ? selectedHosts : legacyHostList

  // The bar icon judges EVERY saved target (summaryFor), so a saved target that
  // matches no tailnet device must be drawn too. Only mark missing once a clean
  // tailnet scan completed (never when tailscale itself errored out).
  readonly property var monitoredDevices: hostList.map(function(host) {
    var device = root.deviceForTarget(host)
    if (device !== null) return device
    return (root.tailnetInitialScanComplete && root.tailnetError === "") ? root.missingDeviceFor(host) : null
  }).filter(function(device) { return device !== null })

  readonly property var activeDevice: root.deviceForTarget(activeHost)
    || ((root.tailnetInitialScanComplete && root.tailnetError === "" && activeHost !== "" && hostList.indexOf(activeHost) >= 0)
      ? root.missingDeviceFor(activeHost) : null)

  readonly property var snapshot: snapshotsByHost[activeHost] || ({ host: null, containers: [], error: "", rttMs: null })
  readonly property var hostInfo: snapshot.host || null
  readonly property var containers: snapshot.containers instanceof Array ? snapshot.containers : []
  readonly property var appContainers: containers.filter(function(item) {
    var rt = String(item && item.runtime || "")
    return rt !== "kvm" && rt !== "pve"
  })
  readonly property var virtualMachines: containers.filter(function(item) {
    var rt = String(item && item.runtime || "")
    return rt === "kvm" || rt === "pve"
  })
  readonly property var activeHistory: historyByHost[activeHost] || ({ cpu: [], mem: [], rx: [], tx: [] })

  readonly property var filteredAppContainers: {
    var _rev = alertPolicyRevision
    return filterWorkloads(appContainers, workloadFilter, activeHost)
  }
  readonly property var filteredVirtualMachines: {
    var _rev = alertPolicyRevision
    return filterWorkloads(virtualMachines, workloadFilter, activeHost)
  }

  readonly property var currentHostRows: hostRows(hostInfo, previousByHost[activeHost], elapsedSince(activeHost))
  readonly property var diskRows: currentHostRows.filter(function(row) {
    var id = String(row && row.id || "")
    return id.indexOf("disk-") === 0 || id.indexOf("pool-") === 0
  })
  readonly property var cpuMetric: findRow(currentHostRows, "cpu")
  readonly property var memMetric: findRow(currentHostRows, "mem")
  readonly property var netMetric: findRow(currentHostRows, "net")
  readonly property var systemdMetric: findRow(currentHostRows, "systemd-failed")
  readonly property var rebootMetric: findRow(currentHostRows, "reboot-required")
  readonly property var psiMetric: findRow(currentHostRows, "psi-pressure")

  readonly property var fleetSummary: {
    var _rev = alertPolicyRevision
    var _snaps = snapshotsByHost
    var _devs = monitoredDevices
    var _failed = hostFetchFailedByHost
    var _tErr = tailnetError
    var _tDone = tailnetInitialScanComplete
    return fleetRollup()
  }

  readonly property var activeHostIssues: {
    var _rev = alertPolicyRevision
    var _snaps = snapshotsByHost
    var _devs = monitoredDevices
    var _failed = hostFetchFailedByHost
    var _tErr = tailnetError
    var _tDone = tailnetInitialScanComplete
    if (!startupSweepComplete || activeHost === "") return []
    return activeIssuesFor(activeHost)
  }

  readonly property var fleetIssues: {
    var _rev = alertPolicyRevision
    var _snaps = snapshotsByHost
    var _devs = monitoredDevices
    var _failed = hostFetchFailedByHost
    var _tErr = tailnetError
    var _tHealth = tailnetHealth
    var _tUrgent = tailnetUrgentUpdate
    var _tDone = tailnetInitialScanComplete
    if (!startupSweepComplete) return []
    return fleetActiveIssues()
  }

  readonly property string barState: {
    var observedAlertPolicyRevision = alertPolicyRevision
    var _snaps = snapshotsByHost
    var _devs = monitoredDevices
    var _failed = hostFetchFailedByHost
    var _tErr = tailnetError
    var _tHealth = tailnetHealth
    var _tUrgent = tailnetUrgentUpdate
    var _tDone = tailnetInitialScanComplete
    if (!startupSweepComplete) return "pass"
    var state = worstState()
    if (state === "fail") return "fail"
    if (state === "pass") return "pass"
    return "warn"
  }

  // Dynamic viewport headroom (Law 17: zero page scrolling and zero clipping
  // on 1600x1000 logical gus and 1920x1080 vic; leaves a 4px rounding buffer).
  readonly property real availableViewportHeight: panel.availableCardHeight > 0
    ? Math.max(240, panel.availableCardHeight - panel.verticalContentInset - 4)
    : Style.space(840)

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  Component.onCompleted: {
    activeHost = hostList.length > 0 ? hostList[0] : ""
    resolveBackendRuntime()
  }

  function findRow(rows, id) {
    for (var i = 0; i < rows.length; i += 1) {
      if (rows[i] && rows[i].id === id) return rows[i]
    }
    return null
  }

  function backendReady() {
    return runtimeResolved && runtimePath !== ""
  }

  function resolveBackendRuntime() {
    if (runtimeResolved || runtimeProbe.running) return
    runtimeProbeOutput = ""
    runtimeProbe.command = ["timeout", "-k", "2", "1", "/bin/sh", "-c",
      "for candidate in bun \"$HOME/.bun/bin/bun\" /usr/bin/bun /usr/local/bin/bun; do" +
      " case \"$candidate\" in" +
      " /*) if [ -x \"$candidate\" ]; then printf '%s\\n' \"$candidate\"; exit 0; fi;;" +
      " *) p=$(command -v -- \"$candidate\") && case \"$p\" in /*) printf '%s\\n' \"$p\"; exit 0;; esac;;" +
      " esac; done; exit 1"]
    runtimeProbe.running = true
    runtimeProbeKillTimer.start()
  }

  function storeRuntimeProbe(raw) {
    var candidate = String(raw || "").trim().split("\n")[0].trim()
    runtimeResolved = true
    if (candidate !== "" && candidate.indexOf("/") === 0) {
      runtimePath = candidate
      runtimeMissing = false
      refresh()
    } else {
      runtimePath = ""
      runtimeMissing = true
      tailnetRefreshing = false
      refreshing = false
      lastError = runtimeMissingError()
      // Nothing can be scanned without the runtime: close the startup
      // bookkeeping so the header stops reading "Preparing startup scan".
      tailnetInitialScanComplete = true
      startupSweepStarted = true
      startupSweepComplete = true
    }
  }

  function isIpAddress(value) {
    var s = String(value || "")
    return /^\d{1,3}(\.\d{1,3}){3}$/.test(s) || s.indexOf(":") >= 0
  }

  function normalizedHost(value) {
    var host = String(value || "").trim().toLowerCase()
    var at = host.lastIndexOf("@")
    if (at >= 0) host = host.substring(at + 1)
    return host.replace(/\.+$/, "")
  }

  function deviceAliases(device) {
    if (!device) return []
    var values = [device.name, device.hostName, device.dnsName, device.sshHost]
    if (device.ips instanceof Array) {
      for (var i = 0; i < device.ips.length; i += 1) values.push(device.ips[i])
    }
    var normDns = normalizedHost(device.dnsName)
    if (normDns !== "" && !isIpAddress(normDns)) {
      var dnsShort = normDns.split(".")[0]
      if (dnsShort !== "") values.push(dnsShort)
    }
    return values.map(normalizedHost).filter(function(value, index, all) {
      return value !== "" && all.indexOf(value) === index
    })
  }

  function deviceMatchesHost(device, host) {
    var normalized = normalizedHost(host)
    if (normalized === "") return false
    var aliases = deviceAliases(device)
    if (aliases.indexOf(normalized) >= 0) return true
    // Never take the first dot-segment of an IP address ("100.64.0.1" -> "100"),
    // or unrelated IP targets would collide on their first octet.
    if (isIpAddress(normalized)) return false
    var shortName = normalized.split(".")[0]
    return shortName !== "" && aliases.indexOf(shortName) >= 0
  }

  function deviceForTarget(host) {
    for (var index = 0; index < tailnetDevices.length; index += 1) {
      if (deviceMatchesHost(tailnetDevices[index], host)) return tailnetDevices[index]
    }
    return null
  }

  function missingDeviceFor(host) {
    var normalized = normalizedHost(host)
    var shortName = isIpAddress(normalized) ? normalized : normalized.split(".")[0]
    return {
      id: "missing|" + String(host), name: shortName, hostName: shortName, dnsName: normalized, os: "",
      kind: "Not on tailnet", online: false, ips: [], tags: [], lastSeen: "", active: false, self: false,
      sshHost: String(host), supportsMetrics: false, missing: true, connectionType: "offline", relay: ""
    }
  }

  function monitoredTarget(device) {
    for (var index = 0; index < hostList.length; index += 1) {
      if (deviceMatchesHost(device, hostList[index])) return hostList[index]
    }
    return ""
  }

  function configuredTarget(device) {
    var monitored = monitoredTarget(device)
    if (monitored !== "") return monitored
    return device ? String(device.sshHost || device.name || "") : ""
  }

  function isMonitored(device) {
    return monitoredTarget(device) !== ""
  }

  function saveSelection(hosts) {
    var clean = hosts.map(function(host) { return String(host || "").trim() })
      .filter(function(host, index, all) { return host !== "" && all.indexOf(host) === index })
    selectedHosts = clean
    selectionReady = true
    writeSelection()
  }

  function sourceFor(hostAlias) {
    return sshOverrides.indexOf(hostAlias) >= 0 ? "ssh" : metricsSource
  }

  function sourceName(source) {
    return source === "grafana" ? "Grafana" : (source === "ssh" ? "SSH" : "Unknown")
  }

  function chooseSource(source) {
    if (!selectionReady || (source !== "ssh" && source !== "grafana")) return
    sourceChoice = source
    writeSelection()
  }

  function toggleSshOverride() {
    if (!selectionReady || metricsSource !== "grafana" || !activeDevice || String(activeDevice.os).toLowerCase() !== "linux") return
    sshOverrides = activeSource === "ssh" ? sshOverrides.filter(function(h) { return h !== activeHost }) : sshOverrides.concat([activeHost])
    writeSelection()
  }

  // A pending SSH response must not populate a newly selected Grafana view
  // (or vice versa). Let the old child exit and discard its generation.
  onSourceKeyChanged: {
    if (!selectionReady) return
    sourceGeneration += 1
    pendingHosts = []
    startupPaceTimer.stop()
    startupSweepStarted = false
    startupSweepComplete = false
    snapshotsByHost = ({})
    previousByHost = ({})
    historyByHost = ({})
    hostFetchFailedByHost = ({})
    notifiedKeyByHost = ({})
    lastError = ""
    startupSelectedHosts = hostList.slice()
    maybeStartStartupSweep()
  }

  function sameHostList(left, right) {
    if (!(left instanceof Array) || !(right instanceof Array) || left.length !== right.length) return false
    for (var index = 0; index < left.length; index += 1)
      if (String(left[index]) !== String(right[index])) return false
    return true
  }

  function writeSelection() {
    if (!selectionReady) return
    selectionFile.setText(JSON.stringify({
      version: 1,
      metricsSource: sourceChoice || undefined,
      sshOverrides: sshOverrides.length ? sshOverrides : undefined,
      monitoredHosts: selectedHosts,
      activeHost: activeHost,
      mutedHosts: mutedHostAlerts,
      mutedWarnings: mutedWarningsByHost
    }, null, 2) + "\n")
  }

  function loadSelection(raw) {
    try {
      var parsed = JSON.parse(String(raw || ""))
      if (!parsed || parsed.version !== 1 || !(parsed.monitoredHosts instanceof Array))
        throw new Error("Unsupported selection file")
      var loadedHosts = parsed.monitoredHosts.map(String).filter(function(host) { return host.trim() !== "" })
      sourceChoice = String(parsed.metricsSource || "").toLowerCase()
      sshOverrides = parsed.sshOverrides instanceof Array ? parsed.sshOverrides.map(String) : []
      if (!startupSelectionCaptured) {
        startupSelectedHosts = loadedHosts.slice()
        startupSelectionCaptured = true
      }
      if (!sameHostList(selectedHosts, loadedHosts)) selectedHosts = loadedHosts
      var loadedMutes = ({})
      if (parsed.mutedWarnings && typeof parsed.mutedWarnings === "object") {
        var muteHosts = Object.keys(parsed.mutedWarnings)
        for (var muteIndex = 0; muteIndex < muteHosts.length; muteIndex += 1) {
          var muteHost = String(muteHosts[muteIndex])
          var muteIds = parsed.mutedWarnings[muteHost]
          if (muteIds instanceof Array)
            loadedMutes[muteHost] = muteIds.map(String).filter(function(id, index, all) {
              return id !== "" && all.indexOf(id) === index
            })
        }
      }
      mutedWarningsByHost = loadedMutes
      mutedHostAlerts = parsed.mutedHosts instanceof Array
        ? parsed.mutedHosts.map(String).filter(function(host, index, all) {
            return host !== "" && all.indexOf(host) === index
          })
        : []
      alertPolicyRevision += 1
      var savedActive = String(parsed.activeHost || "")
      activeHost = loadedHosts.indexOf(savedActive) >= 0
        ? savedActive
        : (loadedHosts.length > 0 ? loadedHosts[0] : "")
    } catch (error) {
      selectedHosts = legacyHostList.slice()
      mutedHostAlerts = []
      alertPolicyRevision += 1
      if (!startupSelectionCaptured) {
        startupSelectedHosts = selectedHosts.slice()
        startupSelectionCaptured = true
      }
      activeHost = selectedHosts.length > 0 ? selectedHosts[0] : ""
    }
    selectionReady = true
    maybeStartStartupSweep()
    if (opened) Qt.callLater(function() {
      if (typeof root === "undefined" || !root || typeof root.refreshSelectedHost !== "function") return
      root.refreshSelectedHost(false)
    })
  }

  function loadSnapshotCache(raw) {
    try {
      var parsed = JSON.parse(String(raw || ""))
      if (!parsed || parsed.version !== 1 || !parsed.snapshots || typeof parsed.snapshots !== "object")
        throw new Error("Unsupported snapshot cache")
      var loaded = ({})
      var hosts = Object.keys(parsed.snapshots)
      for (var index = 0; index < hosts.length; index += 1) {
        var hostAlias = String(hosts[index])
        var snapshotValue = parsed.snapshots[hostAlias]
        if (snapshotValue && snapshotValue.schemaVersion === 1 &&
            (snapshotValue.source || "ssh") === sourceFor(hostAlias))
          loaded[hostAlias] = snapshotValue
      }
      // A live response can beat the disk read during shell startup. Current
      // in-memory values win so an older cache never rolls fresh data back.
      snapshotsByHost = Object.assign({}, loaded, snapshotsByHost)
    } catch (error) {
      // Cache corruption is non-fatal. The next successful host response
      // replaces the file with a clean cache.
    }
    snapshotCacheReady = true
    if (Object.keys(snapshotsByHost).length > 0) {
      seedHistoryFromCache()
      snapshotCacheWriteTimer.restart()
    }
  }

  function writeSnapshotCache() {
    if (!snapshotCacheReady) return
    var kept = ({})
    var hosts = Object.keys(snapshotsByHost)
    for (var index = 0; index < hosts.length; index += 1) {
      var hostAlias = String(hosts[index])
      var value = snapshotsByHost[hostAlias]
      if (value && value.schemaVersion === 1) kept[hostAlias] = value
    }
    snapshotCacheFile.setText(JSON.stringify({
      version: 1,
      savedAt: new Date().toISOString(),
      snapshots: kept
    }, null, 2) + "\n")
    snapshotCachePermissionsTimer.restart()
  }

  function scheduleSnapshotCacheWrite() {
    if (snapshotCacheReady) snapshotCacheWriteTimer.restart()
  }

  function snapshotIsFresh(hostAlias, maxAgeSec) {
    var value = snapshotsByHost[String(hostAlias || "")]
    if (!value || !value.generatedAt) return false
    var generatedAtMs = new Date(value.generatedAt).getTime()
    if (!isFinite(generatedAtMs)) return false
    return Date.now() - generatedAtMs < Math.max(1, Number(maxAgeSec) || 1) * 1000
  }

  function toggleMonitored(device) {
    if (!device) return
    var next = hostList.filter(function(host) { return !deviceMatchesHost(device, host) })
    if (next.length === hostList.length) next.push(String(device.sshHost || device.name))
    saveSelection(next)
    if (isMonitored(device)) {
      selectHost(configuredTarget(device))
    } else if (deviceMatchesHost(device, activeHost)) {
      selectHost(next.length > 0 ? next[0] : "")
    }
  }

  function moveHostRelative(sourceHost, targetHost, afterTarget) {
    var source = String(sourceHost || "")
    var target = String(targetHost || "")
    if (source === "" || target === "" || source === target) return
    var next = hostList.slice()
    var sourceIndex = next.indexOf(source)
    if (sourceIndex < 0 || next.indexOf(target) < 0) return
    var moved = next.splice(sourceIndex, 1)[0]
    var targetIndex = next.indexOf(target)
    next.splice(targetIndex + (afterTarget ? 1 : 0), 0, moved)
    if (!sameHostList(next, hostList)) saveSelection(next)
  }

  function updateHostDrag(sourceHost, flowX, flowY) {
    draggedHost = String(sourceHost || "")
    dragPointerX = flowX
    dragPointerY = flowY
    if (flowX < -Style.space(16) || flowY < -Style.space(16)
        || flowX > monitoredFlow.width + Style.space(16)
        || flowY > monitoredFlow.height + Style.space(16)) {
      dragTargetHost = ""
      return
    }
    var nearestHost = ""
    var nearestAfter = false
    var nearestDistance = Number.POSITIVE_INFINITY
    for (var index = 0; index < monitoredRepeater.count; index += 1) {
      var item = monitoredRepeater.itemAt(index)
      if (!item || item.target === draggedHost) continue
      var origin = item.mapToItem(monitoredFlow, 0, 0)
      var centerX = origin.x + item.width / 2
      var centerY = origin.y + item.height / 2
      var dx = flowX - centerX
      var dy = flowY - centerY
      var distance = dx * dx + dy * dy
      if (distance < nearestDistance) {
        nearestDistance = distance
        nearestHost = item.target
        nearestAfter = Math.abs(dy) <= item.height ? flowX >= centerX : flowY >= centerY
      }
    }
    dragTargetHost = nearestHost
    dragAfterTarget = nearestAfter
  }

  function finishHostDrag() {
    var source = draggedHost
    var target = dragTargetHost
    var after = dragAfterTarget
    draggedHost = ""
    draggedHostName = ""
    dragTargetHost = ""
    dragAfterTarget = false
    if (source !== "" && target !== "") moveHostRelative(source, target, after)
  }

  function cancelHostDrag() {
    draggedHost = ""
    draggedHostName = ""
    dragTargetHost = ""
    dragAfterTarget = false
  }

  function warningIds(hostAlias) {
    var ids = mutedWarningsByHost[String(hostAlias || "")]
    return ids instanceof Array ? ids : []
  }

  function isWarningMuted(hostAlias, warningId) {
    var ids = warningIds(hostAlias)
    var id = String(warningId || "")
    if (ids.indexOf(id) >= 0) return true
    // Container warning ids gained a runtime segment when Docker and Podman
    // became collectable together ("container-docker-web-1" rather than
    // "container-web-1"). Mutes recorded before that still name the old id, and
    // a mute silently reverting is worse than a stale entry: someone muted that
    // card on purpose. Accept the legacy form for docker, which is what every
    // pre-existing mute was.
    var legacy = legacyWarningId(id)
    if (legacy !== "" && ids.indexOf(legacy) >= 0) return true
    return matchesMutePattern(ids, id)
  }

  // A recorded mute id ending in "*" is a prefix pattern: "container-kvm-test-drive-*"
  // silences every VM whose name starts "test-drive-", including ones created later.
  // Hand-written in the selection file (the card buttons only record exact ids). A bare
  // "*" is ignored on purpose: it would mute every warning on the host, disk-full included.
  function matchesMutePattern(ids, id) {
    for (var index = 0; index < ids.length; index += 1) {
      var entry = String(ids[index])
      if (entry.length > 1 && entry.charAt(entry.length - 1) === "*"
          && id.indexOf(entry.slice(0, entry.length - 1)) === 0) return true
    }
    return false
  }

  function legacyWarningId(warningId) {
    var id = String(warningId || "")
    return id.indexOf("container-docker-") === 0
      ? "container-" + id.slice("container-docker-".length)
      : ""
  }

  function isHostMuted(hostAlias) {
    return mutedHostAlerts.indexOf(String(hostAlias || "")) >= 0
  }

  function toggleHostMute(hostAlias) {
    var host = String(hostAlias || "")
    if (host === "") return
    var next = mutedHostAlerts.slice()
    var index = next.indexOf(host)
    if (index >= 0) next.splice(index, 1)
    else next.push(host)
    mutedHostAlerts = next
    alertPolicyRevision += 1
    writeSelection()
  }

  function setHostFetchFailed(hostAlias, failed) {
    var host = String(hostAlias || "")
    if (host === "") return
    var next = Object.assign({}, hostFetchFailedByHost)
    if (failed) next[host] = true
    else delete next[host]
    hostFetchFailedByHost = next
  }

  function toggleWarningMute(hostAlias, warningId) {
    var host = String(hostAlias || "")
    var id = String(warningId || "")
    if (host === "" || id === "") return
    var nextMap = Object.assign({}, mutedWarningsByHost)
    var nextIds = warningIds(host).slice()
    var index = nextIds.indexOf(id)
    // Unmuting must also clear a legacy entry, or the card would re-mute itself
    // on the next read through the compatibility path above.
    var legacy = legacyWarningId(id)
    var legacyIndex = legacy !== "" ? nextIds.indexOf(legacy) : -1
    if (index >= 0 || legacyIndex >= 0) {
      if (index >= 0) nextIds.splice(index, 1)
      legacyIndex = legacy !== "" ? nextIds.indexOf(legacy) : -1
      if (legacyIndex >= 0) nextIds.splice(legacyIndex, 1)
    } else if (isWarningMuted(host, id)) {
      // Muted by a "*" pattern. Recording the exact id as well would leave the card
      // muted with no way to unmute it here; the pattern is edited in the selection file.
      return
    } else nextIds.push(id)
    if (nextIds.length > 0) nextMap[host] = nextIds
    else delete nextMap[host]
    mutedWarningsByHost = nextMap
    alertPolicyRevision += 1
    writeSelection()
  }

  function isPatternMuted(hostAlias, warningId) {
    var ids = warningIds(hostAlias)
    var id = String(warningId || "")
    if (id === "" || ids.indexOf(id) >= 0) return false
    var legacy = legacyWarningId(id)
    if (legacy !== "" && ids.indexOf(legacy) >= 0) return false
    return matchesMutePattern(ids, id)
  }

  function muteIssues(issues) {
    if (!(issues instanceof Array) || issues.length === 0) return
    var nextMap = Object.assign({}, mutedWarningsByHost)
    var changed = false
    for (var i = 0; i < issues.length; i += 1) {
      var item = issues[i]
      var host = String(item && item.host || "")
      var id = String(item && item.id || "")
      if (host === "" || id === "") continue
      if (isWarningMuted(host, id)) continue
      var current = nextMap[host] instanceof Array ? nextMap[host].slice() : []
      if (current.indexOf(id) < 0) {
        current.push(id)
        nextMap[host] = current
        changed = true
      }
    }
    if (!changed) return
    mutedWarningsByHost = nextMap
    alertPolicyRevision += 1
    writeSelection()
  }

  function containerWarningId(container) {
    var runtime = String(container && container.runtime || "docker")
    return "container-" + runtime + "-" + String(container && container.name || "")
  }

  function copyText(value) {
    var text = String(value || "")
    if (text === "") return
    Quickshell.execDetached(["wl-copy", "--", text])
    copiedValue = text
    copyReset.restart()
  }

  // Tooltips, PanelHero and notifications are rendered by the shell with
  // Text.AutoText; this plugin cannot pin the format there. Remote-derived
  // strings (hostnames, DNS names, container names) must lose markup and
  // control characters and get a length cap before crossing that boundary.
  function plain(value) {
    return String(value || "")
      .replace(/[<>&]/g, " ")
      .replace(/[\u0000-\u001f\u007f-\u009f\u200e\u200f\u202a-\u202e\u2066-\u2069]/g, "")
      .slice(0, 200)
  }

  function osIcon(os) {
    var value = String(os || "").toLowerCase()
    if (value === "linux") return "󰌽"
    if (value === "windows") return "󰖳"
    if (value === "macos" || value === "darwin" || value === "ios") return "󰀵"
    if (value === "android") return "󰀲"
    return "󰟀"
  }

  function linkLabel(device) {
    if (!device) return "Unknown"
    if (device.missing === true) return "Not on tailnet"
    if (device.self === true) return "This host"
    if (!device.online) return "Offline"
    if (device.connectionType === "relay" && device.relay) {
      return privacyMode ? "DERP" : ("DERP " + String(device.relay).toUpperCase())
    }
    if (device.connectionType === "unknown") {
      return device.exitNode === true ? "Connected · Exit" : "Connected"
    }
    if (device.exitNode === true) return "Direct · Exit"
    return "Direct"
  }

  function keyExpiryInfo(device) {
    if (!device) return { state: "pass", text: "" }
    if (device.keyExpired === true) return { state: "fail", text: "Key expired" }
    if (!device.keyExpiry) return { state: "pass", text: "" }
    var expMs = new Date(device.keyExpiry).getTime()
    if (!isFinite(expMs)) return { state: "pass", text: "" }
    var days = Math.ceil((expMs - Date.now()) / 86400000)
    if (days <= 0) return { state: "fail", text: "Key expired" }
    if (days <= 14) return { state: "warn", text: "Key expires in " + days + "d" }
    return { state: "pass", text: "Expires in " + days + "d" }
  }

  function privateHostNumber(hostAlias, device) {
    var index = hostList.indexOf(String(hostAlias || ""))
    if (index < 0 && device) index = tailnetDevices.indexOf(device)
    return String(Math.max(0, index) + 1).padStart(2, "0")
  }

  function displayHostName(hostAlias, actual, device) {
    if (!privacyMode) return String(actual || hostAlias || "Unknown")
    return "Host " + privateHostNumber(hostAlias, device)
  }

  function displayDns(hostAlias, actual, device) {
    if (!privacyMode) return String(actual || "")
    return "host-" + privateHostNumber(hostAlias, device) + ".tailnet.example"
  }

  function displayIp(actual) {
    return privacyMode && String(actual || "") !== "" ? "100.x.x.x" : String(actual || "")
  }

  function displayMetricLabel(metric) {
    var label = String(metric && metric.label || "")
    var id = String(metric && metric.id || "")
    if (privacyMode && id.indexOf("disk-") === 0) {
      var grouped = label.match(/ \+\d+$/)
      return "Disk volume" + (grouped ? grouped[0] : "")
    }
    if (privacyMode && id.indexOf("pool-") === 0) return "Storage pool"
    return label
  }

  function displayMetricDetail(metric) {
    var detail = String(metric && metric.detail || "")
    if (!privacyMode) return detail
    var id = String(metric && metric.id || "")
    if (id === "uptime") return detail.split(" · ")[0]
    if (id === "tailscale-ip") return "100.x.x.x"
    if (id === "magic-dns") return "host.tailnet.example"
    if (id === "saved-target") return displayDns(activeHost, detail, activeDevice)
    if (id === "tailscale-tags") return "Private tags"
    if (id === "tailscale-routes") {
      var count = detail !== "" ? detail.split(", ").length : 0
      return count + " subnet route" + (count === 1 ? "" : "s")
    }
    if (id === "systemd-failed") return detail.split(" · ")[0]
    return detail
  }

  function displayContainerName(container, sourceContainers) {
    if (!privacyMode) return String(container && container.name || "")
    var list = sourceContainers instanceof Array ? sourceContainers : containers
    var index = list.indexOf(container)
    var rt = String(container && container.runtime || "")
    var prefix = (rt === "kvm" || rt === "pve") ? "VM " : "Container "
    return prefix + String(Math.max(0, index) + 1).padStart(2, "0")
  }

  // A backend spawn can never work without the runtime; this is the single
  // actionable message shown in the error row. Ordinary non-zero backend
  // exits are quoted as before via stderr/exitCode.
  function runtimeMissingError() {
    return "Backend runtime not found: install bun (e.g. pacman -S bun), or symlink your bun binary into ~/.local/bin, then restart the shell."
  }

  function displayError(value) {
    if (!privacyMode) return String(value || "")
    return String(value || "") !== "" ? "Host telemetry is currently unavailable." : ""
  }

  function primaryIp(device) {
    if (!device || !(device.ips instanceof Array)) return ""
    for (var index = 0; index < device.ips.length; index += 1)
      if (String(device.ips[index]).indexOf(":") < 0) return String(device.ips[index])
    return device.ips.length > 0 ? String(device.ips[0]) : ""
  }

  function lastSeenText(device) {
    if (!device) return ""
    if (device.missing === true) return "Not on this tailnet"
    if (device.online) return "Online now"
    if (!device.lastSeen) return "Offline"
    return "Last seen " + new Date(device.lastSeen).toLocaleString()
  }

  function boundedInt(value, minimum, maximum) {
    var parsed = parseInt(String(value), 10)
    if (!isFinite(parsed)) parsed = minimum
    return Math.max(minimum, Math.min(maximum, parsed))
  }

  function cadenceSeconds(preset, customSeconds, fallback) {
    var value = String(preset || "")
    if (value === "15 seconds") return 15
    if (value === "30 seconds") return 30
    if (value === "1 minute") return 60
    if (value === "5 minutes") return 300
    if (value === "15 minutes") return 900
    if (value === "30 minutes") return 1800
    if (value === "1 hour") return 3600
    if (value === "Custom") return Number(customSeconds) || fallback
    return fallback
  }

  function cadenceText(seconds) {
    var value = Number(seconds) || 0
    if (value >= 3600 && value % 3600 === 0) return (value / 3600) + "h"
    if (value >= 60 && value % 60 === 0) return (value / 60) + "m"
    return value + "s"
  }

  function stateColor(state) {
    if (state === "pass") return statusColors.pass
    if (state === "running") return Commons.Color.accent
    if (state === "warn") return statusColors.warn
    if (state === "fail") return statusColors.fail
    if (state === "muted") return root.dim
    return root.dim
  }

  function barStateText() {
    if (!startupSweepComplete) return startupProgressText()
    if (hostList.length === 0) return "No hosts selected"
    if (barState === "fail") return "Critical"
    if (barState === "warn") return "Warning"
    return "Healthy"
  }

  function formatIssueList(issues, maxItems) {
    if (!(issues instanceof Array) || issues.length === 0) return ""
    var limit = Math.max(1, Number(maxItems) || 6)
    var lines = []
    for (var i = 0; i < issues.length && i < limit; i += 1) {
      var item = issues[i]
      var prefix = ""
      if (item.host && item.host !== "__tailnet__") {
        var dev = deviceForTarget(item.host)
        prefix = plain(displayHostName(item.host, dev ? dev.name : item.host, dev)) + ": "
      }
      lines.push(prefix + plain(String(item.label || item.id || "Issue")))
    }
    if (issues.length > limit) lines.push("+" + (issues.length - limit) + " more")
    return lines.join("\n")
  }

  function barTooltipSuffix() {
    if (!startupSweepComplete) return ""
    var issues = fleetIssues
    if (issues.length > 0) {
      var parts = []
      for (var i = 0; i < issues.length && i < 3; i += 1) {
        var item = issues[i]
        var label = String(item.label || item.id || "issue")
        if (item.host && item.host !== "__tailnet__") {
          var dev = deviceForTarget(item.host)
          parts.push(displayHostName(item.host, dev ? dev.name : item.host, dev) + " (" + label + ")")
        } else {
          parts.push(label)
        }
      }
      if (issues.length > 3) parts.push("+" + (issues.length - 3) + " more")
      return " · " + parts.join(", ")
    }
    return ""
  }

  function hostAlertPolicyTooltip(hostAlias) {
    var host = String(hostAlias || "")
    if (host === "") return ""
    var lines = []
    if (isHostMuted(host)) {
      lines.push("All alerts muted for this host · click to unmute")
    } else {
      var active = activeIssuesFor(host)
      if (active.length > 0) {
        lines.push("Active unmuted issues (" + active.length + "):")
        for (var i = 0; i < active.length && i < 6; i += 1) lines.push("· " + plain(active[i].label))
        if (active.length > 6) lines.push("· +" + (active.length - 6) + " more")
      } else {
        lines.push("No active unmuted alerts on this host")
      }
    }
    var muted = warningIds(host)
    if (muted.length > 0) {
      lines.push("Muted rules: " + muted.length + " (click cards to toggle, E to edit)")
    } else {
      lines.push("Click to mute/unmute entire host")
    }
    return lines.join("\n")
  }

  function stateGlyph(state) {
    if (state === "pass") return "✓"
    if (state === "running") return "↻"
    if (state === "warn") return "!"
    if (state === "fail") return "×"
    if (state === "idle") return "·"
    if (state === "muted") return "-"
    return "?"
  }

  function formatBytes(bytes) {
    var value = Number(bytes) || 0
    var units = ["B", "KiB", "MiB", "GiB", "TiB"]
    var unit = 0
    while (value >= 1024 && unit < units.length - 1) { value /= 1024; unit += 1 }
    return (value >= 10 ? Math.round(value) : Math.round(value * 10) / 10) + " " + units[unit]
  }

  function formatUptime(seconds) {
    var total = Number(seconds) || 0
    var days = Math.floor(total / 86400)
    var hours = Math.floor((total % 86400) / 3600)
    return days > 0 ? days + "d " + hours + "h" : hours + "h " + Math.floor((total % 3600) / 60) + "m"
  }

  // Thresholds from the capacity plan: warn at mem>75% / disk>70% /
  // load-per-core>0.7, red at mem>85% / disk>80% / load-per-core>1.0.
  function levelFor(fraction, warnAt, failAt) {
    if (!isFinite(fraction)) return "unknown"
    if (fraction >= failAt) return "fail"
    if (fraction >= warnAt) return "warn"
    return "pass"
  }

  function liveCpuUtilization(info, previous) {
    if (info && typeof info.cpuUtilization === "number") return info.cpuUtilization
    if (!info || !previous || !previous.host) return null
    var curTotal = Number(info.cpuTicksTotal)
    var curIdle = Number(info.cpuTicksIdle)
    var prevTotal = Number(previous.host.cpuTicksTotal)
    var prevIdle = Number(previous.host.cpuTicksIdle)
    if (!isFinite(curTotal) || !isFinite(prevTotal) || !isFinite(curIdle) || !isFinite(prevIdle)) return null
    var dt = curTotal - prevTotal
    var di = curIdle - prevIdle
    if (dt <= 0 || di < 0 || di > dt) return null
    return Math.max(0, Math.min(1, 1 - (di / dt)))
  }

  function sharedMountsOf(disk) {
    return disk && disk.sharedMounts instanceof Array ? disk.sharedMounts : []
  }

  // The backend reports one card per filesystem/pool, not per mount point,
  // because btrfs subvolumes, ZFS datasets, and bind mounts share one
  // allocation pool and would otherwise raise the same warning several times.
  //
  // The count goes in the LABEL, not the detail, so "Disk / +3" survives
  // tile elision.
  function diskShareSuffix(disk) {
    var fstype = String(disk && disk.fstype || "")
    return sharedMountsOf(disk).length > 0 && fstype !== "" ? " · " + fstype : ""
  }

  function poolHealthState(pool) {
    if (!pool) return "pass"
    if (pool.kind === "zfs") {
      var h = String(pool.health || "").toUpperCase()
      if (h === "ONLINE") return "pass"
      if (h === "DEGRADED") return "warn"
      return "fail"
    }
    if (pool.kind === "btrfs") {
      return Number(pool.errors || 0) > 0 ? "warn" : "pass"
    }
    return "pass"
  }

  function poolHealthForDisk(disk, pools) {
    if (!disk || !(pools instanceof Array) || pools.length === 0) return null
    var fs = String(disk.fstype || "").toLowerCase()
    var shared = sharedMountsOf(disk)
    for (var i = 0; i < pools.length; i += 1) {
      var p = pools[i]
      if (!p) continue
      if (fs === "zfs" && p.kind === "zfs") {
        var rootPool = String(disk.source || "").split("/")[0]
        if (rootPool !== "" && rootPool === p.name) return p
      } else if (fs === "btrfs" && p.kind === "btrfs") {
        if (disk.mount === p.name || shared.indexOf(p.name) >= 0) return p
      }
    }
    return null
  }

  function psiSummary(psi) {
    if (!psi || typeof psi !== "object") return { state: "pass", detail: "", tooltip: "" }
    var c = typeof psi.cpuAvg60 === "number" && isFinite(psi.cpuAvg60) ? psi.cpuAvg60 : null
    var m = typeof psi.memAvg60 === "number" && isFinite(psi.memAvg60) ? psi.memAvg60 : null
    var io = typeof psi.ioAvg60 === "number" && isFinite(psi.ioAvg60) ? psi.ioAvg60 : null
    if (c === null && m === null && io === null) return { state: "pass", detail: "", tooltip: "" }
    var parts = []
    if (c !== null) parts.push("cpu " + c.toFixed(1) + "%")
    if (m !== null) parts.push("mem " + m.toFixed(1) + "%")
    if (io !== null) parts.push("io " + io.toFixed(1) + "%")
    var state = "pass"
    if ((io !== null && io >= 60) || (m !== null && m >= 40) || (c !== null && c >= 80)) state = "fail"
    else if ((io !== null && io >= 25) || (m !== null && m >= 15) || (c !== null && c >= 40)) state = "warn"
    var detail = parts.join(" · ")
    return {
      state: state,
      detail: detail,
      tooltip: "Linux PSI 60s stall (" + detail + ")"
    }
  }

  function routesSummary(device) {
    if (!device || !(device.primaryRoutes instanceof Array) || device.primaryRoutes.length === 0) return ""
    var n = device.primaryRoutes.length
    return n + (n === 1 ? " route" : " routes")
  }

  function routesTooltip(device) {
    if (!device || !(device.primaryRoutes instanceof Array) || device.primaryRoutes.length === 0) return ""
    if (privacyMode) return "Advertised subnet routes: " + routesSummary(device) + " (masked)"
    return "Advertised subnet routes:\n" + device.primaryRoutes.map(plain).join("\n")
  }

  function sparklineTooltip(kind, primary, secondary, psi) {
    var a = primary instanceof Array ? primary : []
    var b = secondary instanceof Array ? secondary : []
    var lines = []
    if (kind === "net") {
      if (a.length > 0 || b.length > 0) {
        var rxLast = a.length > 0 ? Number(a[a.length - 1]) || 0 : 0
        var txLast = b.length > 0 ? Number(b[b.length - 1]) || 0 : 0
        var rxPeak = 0
        var txPeak = 0
        for (var i = 0; i < a.length; i += 1) if (Number(a[i]) > rxPeak) rxPeak = Number(a[i])
        for (var j = 0; j < b.length; j += 1) if (Number(b[j]) > txPeak) txPeak = Number(b[j])
        var n = Math.max(a.length, b.length)
        lines.push("Network history (" + n + " sample" + (n === 1 ? "" : "s") + ")")
        lines.push("Latest: ↓ " + formatBytes(rxLast) + "/s · ↑ " + formatBytes(txLast) + "/s")
        lines.push("Peak: ↓ " + formatBytes(rxPeak) + "/s · ↑ " + formatBytes(txPeak) + "/s")
      }
      return lines.join("\n")
    }
    var title = kind === "mem" ? "Memory" : "CPU"
    if (a.length > 0) {
      var latest = Number(a[a.length - 1]) || 0
      var peak = 0
      for (var k = 0; k < a.length; k += 1) if (Number(a[k]) > peak) peak = Number(a[k])
      lines.push(title + " history (" + a.length + " sample" + (a.length === 1 ? "" : "s") + ")")
      lines.push("Latest: " + Math.round(latest * 100) + "% · Peak: " + Math.round(peak * 100) + "%")
    }
    var pInfo = psiSummary(psi)
    if (pInfo.detail !== "") lines.push(pInfo.tooltip)
    return lines.join("\n")
  }

  // Full membership lives in the hover tooltip, where there is room for it.
  function diskTooltip(disk, pools) {
    var shared = sharedMountsOf(disk)
    var pool = poolHealthForDisk(disk, pools)
    var poolLine = ""
    if (pool) {
      if (pool.kind === "zfs") poolLine = "ZFS pool " + plain(pool.name) + ": " + plain(pool.health)
      else if (pool.kind === "btrfs") poolLine = "btrfs device errors: " + Number(pool.errors || 0)
    }
    if (shared.length < 1) return poolLine
    var fstype = String(disk && disk.fstype || "")
    var mounts = [String(disk.mount)].concat(shared)
    // Mount paths and the filesystem type come from the remote host and land in
    // PanelToolTip, a shell-owned component this plugin cannot pin to
    // PlainText. Sanitize each entry separately: plain() strips C0 controls,
    // newline included, so cleaning the joined string would flatten the list.
    var body = (fstype !== "" ? plain(fstype) + " · " : "") + mounts.length
      + " volumes on one filesystem\n" + mounts.map(plain).join("\n")
    return poolLine !== "" ? (body + "\n" + poolLine) : body
  }

  function displayMetricTooltip(metric) {
    var text = String(metric && metric.tooltip || "")
    if (text === "" || !privacyMode) return text
    // Mount paths, pool names, and systemd unit names reveal real host details.
    var id = String(metric && metric.id || "")
    if (id.indexOf("pool-") === 0) return "Storage pool health alert"
    return (id.indexOf("disk-") === 0 || id === "systemd-failed")
      ? text.split("\n")[0] : text
  }

  function hostRows(info, previous, elapsedSec) {
    if (!info) return []
    var rows = []
    // Judge the 5-minute average, not load1. Opening the SSH session for a
    // refresh briefly spikes the remote run queue itself (PAM session hooks
    // and /etc/update-motd.d scripts running concurrently with our queries).
    // Diagnosed by @kanthi with sar -q evidence from a 4-vCPU Azure VM.
    var loadPerCore = info.cpuCount > 0 ? info.load5 / info.cpuCount : 0
    var liveUtil = liveCpuUtilization(info, previous)
    rows.push({
      id: "cpu",
      label: "CPU load",
      state: levelFor(loadPerCore, 0.7, 1.0),
      detail: "1m " + info.load1.toFixed(2) + " · 5m " + info.load5.toFixed(2)
        + " · 15m " + info.load15.toFixed(2) + " · " + info.cpuCount + " cores",
      value: Math.min(1, loadPerCore),
      rawLoadFrac: loadPerCore,
      liveUtil: liveUtil
    })
    var memFrac = info.memTotalBytes > 0 ? (info.memTotalBytes - info.memAvailableBytes) / info.memTotalBytes : 0
    rows.push({
      id: "mem",
      label: "Memory",
      state: levelFor(memFrac, 0.75, 0.85),
      detail: formatBytes(info.memTotalBytes - info.memAvailableBytes) + " / " + formatBytes(info.memTotalBytes)
        + (info.swapUsedBytes > 0 ? " · swap " + formatBytes(info.swapUsedBytes) : ""),
      value: memFrac
    })
    var disks = info.disks instanceof Array ? info.disks : []
    var pools = info.storageHealth instanceof Array ? info.storageHealth : []
    for (var index = 0; index < disks.length; index += 1) {
      var disk = disks[index]
      var frac = disk.totalBytes > 0 ? disk.usedBytes / disk.totalBytes : 0
      var sharedCount = sharedMountsOf(disk).length
      rows.push({
        id: "disk-" + disk.mount,
        label: "Disk " + disk.mount + (sharedCount > 0 ? " +" + sharedCount : ""),
        state: levelFor(frac, 0.7, 0.8),
        detail: formatBytes(disk.usedBytes) + " / " + formatBytes(disk.totalBytes) + diskShareSuffix(disk),
        value: frac,
        tooltip: diskTooltip(disk, pools)
      })
    }
    for (var pi = 0; pi < pools.length; pi += 1) {
      var pool = pools[pi]
      var pState = poolHealthState(pool)
      if (pState === "warn" || pState === "fail") {
        var pDetail = pool.kind === "zfs"
          ? String(pool.health || "DEGRADED") + (typeof pool.capacityPercent === "number" ? " · " + pool.capacityPercent + "% cap" : "")
          : (Number(pool.errors || 0) + " device error" + (Number(pool.errors || 0) === 1 ? "" : "s"))
        rows.push({
          id: "pool-" + pool.kind + "-" + pool.name,
          label: (pool.kind === "zfs" ? "ZFS " : "btrfs ") + pool.name,
          state: pState,
          detail: pDetail,
          value: 0,
          tooltip: pool.kind === "zfs"
            ? "ZFS pool " + plain(pool.name) + " is " + plain(pool.health) + "\nRun zpool status on host to inspect."
            : "btrfs " + plain(pool.name) + " reports " + Number(pool.errors || 0) + " device errors\nRun btrfs device stats on host to inspect."
        })
      }
    }
    var hasNetwork = info.netRxBytes != null && info.netTxBytes != null
    var netDetail = hasNetwork ? "rx " + formatBytes(info.netRxBytes) + " · tx " + formatBytes(info.netTxBytes) + " total" : "No network counters"
    var rxRate = -1
    var txRate = -1
    if (hasNetwork && previous && previous.host && previous.host.netRxBytes != null && previous.host.netTxBytes != null && elapsedSec > 0) {
      var rx = (info.netRxBytes - previous.host.netRxBytes) / elapsedSec
      var tx = (info.netTxBytes - previous.host.netTxBytes) / elapsedSec
      if (rx >= 0 && tx >= 0) {
        rxRate = rx
        txRate = tx
        netDetail = "↓ " + formatBytes(rx) + "/s · ↑ " + formatBytes(tx) + "/s"
      }
    }
    rows.push({ id: "net", label: "Network", state: hasNetwork ? "pass" : "unknown", detail: netDetail, value: 0, rxRate: rxRate, txRate: txRate })
    rows.push({
      id: "uptime",
      label: "Uptime",
      state: "pass",
      detail: formatUptime(info.uptimeSeconds) + " · " + info.hostname,
      value: 0
    })
    if (info.failedUnits instanceof Array && info.failedUnits.length > 0) {
      var count = info.failedUnits.length
      rows.push({
        id: "systemd-failed",
        label: "Systemd",
        state: "warn",
        detail: count + " failed unit" + (count === 1 ? "" : "s") + " · " + info.failedUnits[0],
        value: 0,
        tooltip: count + " failed systemd unit" + (count === 1 ? "" : "s") + "\n" + info.failedUnits.map(plain).join("\n")
      })
    }
    var psiInfo = psiSummary(info.psi)
    if (psiInfo.state === "warn" || psiInfo.state === "fail") {
      rows.push({
        id: "psi-pressure",
        label: "PSI pressure",
        state: psiInfo.state,
        detail: psiInfo.detail,
        value: 0,
        tooltip: psiInfo.tooltip
      })
    }
    if (info.rebootRequired === true) {
      rows.push({
        id: "reboot-required",
        label: "Reboot required",
        state: "warn",
        detail: "Pending system reboot",
        value: 0,
        tooltip: "/run/reboot-required is present on this host."
      })
    }
    return rows
  }

  function tailnetRows(device) {
    if (!device) return []
    if (device.missing === true) return [{
      id: "not-on-tailnet", label: "Not on this tailnet", state: "fail",
      detail: "No tailnet device matches this target.", value: 0
    }, {
      id: "saved-target", label: "Saved target", state: "pass", detail: String(device.sshHost), value: 0
    }]
    var rows = [{
      id: "tailscale-status",
      label: "Tailscale",
      state: device.online ? "pass" : "fail",
      detail: lastSeenText(device),
      value: 0
    }, {
      id: "tailscale-link",
      label: "Connection",
      state: device.online ? (device.connectionType === "relay" ? "warn" : "pass") : "fail",
      detail: linkLabel(device) + (device.rxBytes > 0 || device.txBytes > 0 ? " · ↓ " + formatBytes(device.rxBytes) + " · ↑ " + formatBytes(device.txBytes) : ""),
      value: 0
    }, {
      id: "device-type",
      label: "Device type",
      state: "pass",
      detail: device.kind + " · " + String(device.os || "unknown"),
      value: 0
    }]
    var ip = primaryIp(device)
    if (ip !== "") rows.push({ id: "tailscale-ip", label: "Tailscale IP", state: "pass", detail: ip, value: 0 })
    if (device.dnsName) rows.push({ id: "magic-dns", label: "MagicDNS", state: "pass", detail: device.dnsName, value: 0 })
    var expiry = keyExpiryInfo(device)
    if (expiry.text !== "") {
      rows.push({ id: "tailscale-key-expiry", label: "Node key", state: expiry.state, detail: expiry.text, value: 0 })
    }
    if (device.primaryRoutes instanceof Array && device.primaryRoutes.length > 0)
      rows.push({ id: "tailscale-routes", label: "Subnet routes", state: "pass", detail: device.primaryRoutes.join(", "), value: 0 })
    if (device.tags instanceof Array && device.tags.length > 0)
      rows.push({ id: "tailscale-tags", label: "Tags", state: "pass", detail: device.tags.join(", "), value: 0 })
    return rows
  }

  function containerState(container) {
    if (!container) return "unknown"
    if (container.oomKilled) return "fail"
    if (container.state === "running") {
      if (container.health === "unhealthy") return "fail"
      if (container.health === "starting") return "running"
      return "pass"
    }
    if (container.state === "restarting") return "fail"
    if (container.state === "paused") return "warn"
    // Proxmox VE hosts normally hold stopped VMs, lab guests, and templates;
    // render cleanly stopped PVE/LXC guests as calm "idle" instead of spamming
    // warnings across the hypervisor. Docker, Podman, and KVM keep warning on exit.
    var rt = String(container.runtime || "")
    if ((rt === "pve" || rt === "lxc") && container.state === "exited") return "idle"
    if (container.state === "exited" || container.state === "dead") return "warn"
    return "unknown"
  }

  function runtimeBadgeLabel(container) {
    var rt = String(container && container.runtime || "docker").toLowerCase()
    if (rt === "podman") return "PODMAN"
    if (rt === "lxc") return "LXC"
    if (rt === "pve") return "PVE"
    if (rt === "kvm") return "KVM"
    return "DOCKER"
  }

  function containerDetail(container) {
    var parts = []
    if (container.runtime) parts.push(String(container.runtime))
    if (container.cpuPercent !== null && container.cpuPercent !== undefined) parts.push("cpu " + container.cpuPercent.toFixed(1) + "%")
    if (container.memPercent !== null && container.memPercent !== undefined && container.memUsageBytes !== null)
      parts.push("mem " + formatBytes(container.memUsageBytes) + " (" + container.memPercent.toFixed(0) + "%)")
    if (container.restarts > 0) parts.push(container.restarts + " restarts")
    if (container.health && container.health !== "none") parts.push(container.health)
    else parts.push(container.status || container.state)
    return parts.join(" · ")
  }

  function containerTooltip(container) {
    if (!container) return ""
    var lines = []
    lines.push(plain(displayContainerName(container)) + " (" + plain(runtimeBadgeLabel(container)) + ")")
    if (!privacyMode && container.image) lines.push("Image: " + plain(container.image))
    lines.push("Status: " + plain(container.status || container.state || "unknown")
      + (container.health && container.health !== "none" ? " · health " + plain(container.health) : ""))
    if (container.cpuPercent !== null && container.cpuPercent !== undefined)
      lines.push("CPU: " + container.cpuPercent.toFixed(1) + "%")
    if (container.memUsageBytes !== null && container.memLimitBytes !== null && container.memLimitBytes > 0)
      lines.push("Memory: " + formatBytes(container.memUsageBytes) + " / " + formatBytes(container.memLimitBytes)
        + (container.memPercent !== null && container.memPercent !== undefined ? " (" + container.memPercent.toFixed(1) + "%)" : ""))
    else if (container.memLimitBytes !== null && container.memLimitBytes > 0)
      lines.push("Allocated RAM: " + formatBytes(container.memLimitBytes))
    if (container.vcpus !== null && container.vcpus !== undefined && container.vcpus > 0)
      lines.push("vCPUs: " + container.vcpus)
    if (container.netIo) lines.push("Net I/O: " + plain(container.netIo))
    if (container.blockIo) lines.push("Block I/O: " + plain(container.blockIo))
    if (container.pids !== null && container.pids !== undefined) lines.push("PIDs: " + container.pids)
    if (container.restarts > 0) lines.push("Restarts: " + container.restarts)
    if (container.oomKilled) lines.push("OOM Killed: yes")
    return lines.join("\n")
  }

  function vmDetail(vm) {
    var parts = []
    if (vm.vcpus !== null && vm.vcpus !== undefined && vm.vcpus > 0) {
      parts.push(vm.vcpus + " vCPU")
    }
    if (vm.memLimitBytes !== null && vm.memLimitBytes !== undefined && vm.memLimitBytes > 0) {
      if (vm.state === "running" && vm.memUsageBytes !== null && vm.memUsageBytes !== undefined) {
        var pctText = (vm.memPercent !== null && vm.memPercent !== undefined && isFinite(vm.memPercent))
          ? " (" + vm.memPercent.toFixed(0) + "%)" : ""
        parts.push("mem " + formatBytes(vm.memUsageBytes) + pctText)
      } else {
        parts.push("alloc " + formatBytes(vm.memLimitBytes))
      }
    }
    if (vm.status) parts.push(String(vm.status))
    else parts.push(String(vm.state))
    return parts.join(" · ")
  }

  function filterWorkloads(list, filterKey, hostAlias) {
    if (!(list instanceof Array)) return []
    if (filterKey === "all") return list
    var filtered = list.filter(function(item) {
      if (!item) return false
      if (filterKey === "alerts") {
        var st = containerState(item)
        return st === "warn" || st === "fail"
      }
      return String(item.runtime || "docker") === filterKey
    })
    if (filterKey === "alerts" && hostAlias) {
      filtered = filtered.slice().sort(function(a, b) {
        var am = isWarningMuted(hostAlias, containerWarningId(a)) ? 1 : 0
        var bm = isWarningMuted(hostAlias, containerWarningId(b)) ? 1 : 0
        if (am !== bm) return am - bm
        var as = containerState(a) === "fail" ? 0 : 1
        var bs = containerState(b) === "fail" ? 0 : 1
        return as - bs
      })
    }
    return filtered
  }

  function availableWorkloadFilters() {
    var _rev = alertPolicyRevision
    var counts = { all: containers.length, alerts: 0, unmutedAlerts: 0, docker: 0, podman: 0, lxc: 0, kvm: 0, pve: 0 }
    for (var i = 0; i < containers.length; i += 1) {
      var c = containers[i]
      if (!c) continue
      var st = containerState(c)
      if (st === "warn" || st === "fail") {
        counts.alerts += 1
        if (!isWarningMuted(activeHost, containerWarningId(c))) counts.unmutedAlerts += 1
      }
      var rt = String(c.runtime || "docker")
      if (counts[rt] !== undefined) counts[rt] += 1
    }
    var out = [{ key: "all", label: "All", count: counts.all, attention: false }]
    if (counts.alerts > 0) out.push({ key: "alerts", label: "Alerts", count: counts.alerts, attention: counts.unmutedAlerts > 0 })
    var order = [
      { key: "docker", label: "Docker" },
      { key: "podman", label: "Podman" },
      { key: "lxc",    label: "LXC" },
      { key: "kvm",    label: "KVM" },
      { key: "pve",    label: "Proxmox" }
    ]
    for (var j = 0; j < order.length; j += 1) {
      if (counts[order[j].key] > 0)
        out.push({ key: order[j].key, label: order[j].label, count: counts[order[j].key], attention: false })
    }
    return out
  }

  function summaryFor(hostAlias) {
    if (isHostMuted(hostAlias)) return "pass"
    var device = deviceForTarget(hostAlias)
    if (!device) {
      if (isWarningMuted(hostAlias, "not-on-tailnet")) return "pass"
      if (tailnetError !== "" && isWarningMuted("__tailnet__", "tailnet-error")) return "pass"
      return (tailnetInitialScanComplete && tailnetError === "") ? "fail" : "unknown"
    }
    if (device && !device.online) return isWarningMuted(hostAlias, "tailscale-status") ? "pass" : "fail"
    var worst = "pass"
    var expiry = keyExpiryInfo(device)
    if (!isWarningMuted(hostAlias, "tailscale-key-expiry")) {
      if (expiry.state === "fail") return "fail"
      if (expiry.state === "warn") worst = "warn"
    }
    if (device && !device.supportsMetrics) return worst
    var snap = snapshotsByHost[hostAlias]
    if (hostFetchFailedByHost[hostAlias] === true || (snap && Boolean(snap.error))) {
      if (!isWarningMuted(hostAlias, sourceFor(hostAlias) + "-error")) return "fail"
      if (!snap || !snap.host) return worst
    }
    if (!snap) return isWarningMuted(hostAlias, "no-telemetry") ? worst : "unknown"
    var rows = hostRows(snap.host, null, 0)
    for (var index = 0; index < rows.length; index += 1) {
      if (isWarningMuted(hostAlias, rows[index].id)) continue
      if (rows[index].state === "fail") return "fail"
      if (rows[index].state === "warn") worst = "warn"
    }
    var list = snap.containers instanceof Array ? snap.containers : []
    for (var c = 0; c < list.length; c += 1) {
      if (isWarningMuted(hostAlias, containerWarningId(list[c]))) continue
      var state = containerState(list[c])
      if (state === "fail") return "fail"
      if (state === "warn") worst = "warn"
    }
    return worst
  }

  function activeIssuesFor(hostAlias) {
    var issues = []
    if (isHostMuted(hostAlias)) return issues
    var device = deviceForTarget(hostAlias)
    if (!device) {
      if (isWarningMuted(hostAlias, "not-on-tailnet")) return issues
      if (tailnetError !== "" && isWarningMuted("__tailnet__", "tailnet-error")) return issues
      if (tailnetInitialScanComplete && tailnetError === "")
        issues.push({ host: hostAlias, id: "not-on-tailnet", state: "fail", label: "Not on tailnet" })
      else
        issues.push({ host: hostAlias, id: "not-on-tailnet", state: "unknown", label: "Awaiting tailnet" })
      return issues
    }
    if (!device.online) {
      if (!isWarningMuted(hostAlias, "tailscale-status"))
        issues.push({ host: hostAlias, id: "tailscale-status", state: "fail", label: "Offline" })
      return issues
    }
    var expiry = keyExpiryInfo(device)
    if ((expiry.state === "warn" || expiry.state === "fail") && !isWarningMuted(hostAlias, "tailscale-key-expiry")) {
      issues.push({ host: hostAlias, id: "tailscale-key-expiry", state: expiry.state, label: expiry.text })
    }
    if (!device.supportsMetrics) return issues
    var snap = snapshotsByHost[hostAlias]
    if (hostFetchFailedByHost[hostAlias] === true || (snap && Boolean(snap.error))) {
      var source = sourceFor(hostAlias)
      if (!isWarningMuted(hostAlias, source + "-error"))
        issues.push({ host: hostAlias, id: source + "-error", state: "fail", label: sourceName(source) + " error" })
      if (!snap || !snap.host) return issues
    }
    if (!snap) {
      if (!isWarningMuted(hostAlias, "no-telemetry"))
        issues.push({ host: hostAlias, id: "no-telemetry", state: "unknown", label: "Awaiting telemetry" })
      return issues
    }
    var rows = hostRows(snap.host, null, 0)
    for (var index = 0; index < rows.length; index += 1) {
      if (isWarningMuted(hostAlias, rows[index].id)) continue
      if (rows[index].state === "fail" || rows[index].state === "warn") {
        var suffix = rows[index].value > 0
          ? (" " + Math.round(rows[index].value * 100) + "%")
          : (" · " + displayMetricDetail(rows[index]))
        issues.push({
          host: hostAlias,
          id: rows[index].id,
          state: rows[index].state,
          label: displayMetricLabel(rows[index]) + suffix
        })
      }
    }
    var list = snap.containers instanceof Array ? snap.containers : []
    for (var c = 0; c < list.length; c += 1) {
      var cid = containerWarningId(list[c])
      if (isWarningMuted(hostAlias, cid)) continue
      var state = containerState(list[c])
      if (state === "fail" || state === "warn") {
        issues.push({
          host: hostAlias,
          id: cid,
          state: state,
          label: displayContainerName(list[c], list) + " (" + (list[c].health && list[c].health !== "none" ? list[c].health : list[c].state) + ")"
        })
      }
    }
    return issues
  }

  function fleetActiveIssues() {
    var all = []
    if (tailnetError !== "" && !isWarningMuted("__tailnet__", "tailnet-error")) {
      all.push({ host: "__tailnet__", id: "tailnet-error", state: "fail", label: "Tailscale error" })
    }
    if (tailnetHealth instanceof Array && tailnetHealth.length > 0 && !isWarningMuted("__tailnet__", "tailnet-health")) {
      var hCount = tailnetHealth.length
      all.push({
        host: "__tailnet__",
        id: "tailnet-health",
        state: "warn",
        label: hCount === 1
          ? (privacyMode ? "Tailscale health warning" : plain(tailnetHealth[0]))
          : ("Tailscale health (" + hCount + ")")
      })
    }
    if (tailnetUrgentUpdate === true && !isWarningMuted("__tailnet__", "tailscale-update")) {
      all.push({ host: "__tailnet__", id: "tailscale-update", state: "warn", label: "Tailscale urgent update" })
    }
    for (var i = 0; i < hostList.length; i += 1) {
      var hostIssues = activeIssuesFor(hostList[i])
      for (var j = 0; j < hostIssues.length; j += 1) all.push(hostIssues[j])
    }
    return all
  }

  function hostMetricsSummary(hostAlias) {
    var snap = snapshotsByHost[hostAlias]
    if (!snap || !snap.host) {
      return {
        hasData: false, cpuFrac: 0, cpuLabel: "--", cpuState: "unknown",
        memFrac: 0, memLabel: "--", memState: "unknown",
        diskFrac: 0, diskLabel: "--", diskState: "unknown",
        containersCount: 0, vmsCount: 0, workloadAlerts: 0,
        rttMs: snap && snap.rttMs ? snap.rttMs : 0, uptimeText: ""
      }
    }
    var info = snap.host
    var loadPerCore = info.cpuCount > 0 ? info.load5 / info.cpuCount : 0
    var cpuState = levelFor(loadPerCore, 0.7, 1.0)
    var liveUtil = liveCpuUtilization(info, previousByHost[hostAlias])
    var cpuFrac = liveUtil !== null ? liveUtil : Math.min(1, loadPerCore)
    var cpuLabel = liveUtil !== null
      ? Math.round(liveUtil * 100) + "%"
      : info.load5.toFixed(2) + " / " + info.cpuCount + "c"

    var memFrac = info.memTotalBytes > 0 ? (info.memTotalBytes - info.memAvailableBytes) / info.memTotalBytes : 0
    var memState = levelFor(memFrac, 0.75, 0.85)
    var memLabel = Math.round(memFrac * 100) + "%"

    var worstDisk = 0
    var worstDiskState = "pass"
    var worstDiskLabel = "--"
    var disks = info.disks instanceof Array ? info.disks : []
    for (var i = 0; i < disks.length; i += 1) {
      var d = disks[i]
      var f = d.totalBytes > 0 ? d.usedBytes / d.totalBytes : 0
      if (f >= worstDisk || worstDiskLabel === "--") {
        worstDisk = f
        worstDiskState = levelFor(f, 0.7, 0.8)
        worstDiskLabel = Math.round(f * 100) + "%"
      }
    }

    var list = snap.containers instanceof Array ? snap.containers : []
    var cCount = 0
    var vmCount = 0
    var alerts = 0
    for (var j = 0; j < list.length; j += 1) {
      var rt = String(list[j].runtime || "docker")
      if (rt === "kvm" || rt === "pve") vmCount += 1
      else cCount += 1
      var st = containerState(list[j])
      if ((st === "warn" || st === "fail") && !isWarningMuted(hostAlias, containerWarningId(list[j])))
        alerts += 1
    }

    return {
      hasData: true,
      cpuFrac: cpuFrac, cpuLabel: cpuLabel, cpuState: cpuState,
      memFrac: memFrac, memLabel: memLabel, memState: memState,
      diskFrac: worstDisk, diskLabel: worstDiskLabel, diskState: worstDiskState,
      containersCount: cCount, vmsCount: vmCount, workloadAlerts: alerts,
      rttMs: snap.rttMs || 0,
      uptimeText: formatUptime(info.uptimeSeconds)
    }
  }

  function fleetRollup() {
    var total = hostList.length
    var online = 0
    var critical = 0
    var warning = 0
    var unknown = 0
    var healthy = 0
    var containersTotal = 0
    var vmsTotal = 0
    var mutedTotal = 0
    for (var i = 0; i < hostList.length; i += 1) {
      var target = hostList[i]
      var dev = deviceForTarget(target)
      if (dev && dev.online) online += 1
      if (isHostMuted(target)) mutedTotal += 1
      var st = hostIndicatorState(target)
      if (st === "fail") critical += 1
      else if (st === "warn") warning += 1
      else if (st === "pass") healthy += 1
      else unknown += 1
      var snap = snapshotsByHost[target]
      if (snap && snap.containers instanceof Array) {
        for (var j = 0; j < snap.containers.length; j += 1) {
          var rt = String(snap.containers[j].runtime || "docker")
          if (rt === "kvm" || rt === "pve") vmsTotal += 1
          else containersTotal += 1
        }
      }
    }
    return {
      total: total, online: online, critical: critical, warning: warning,
      unknown: unknown, healthy: healthy, containers: containersTotal, vms: vmsTotal, muted: mutedTotal
    }
  }

  function worstState() {
    if (tailnetError !== "" && !isWarningMuted("__tailnet__", "tailnet-error")) return "unknown"
    var order = ["fail", "warn", "unknown", "pass"]
    var worst = "unknown"
    var rank = order.length
    var sawAny = false
    var targets = hostList
    for (var index = 0; index < targets.length; index += 1) {
      sawAny = true
      var state = summaryFor(targets[index])
      var current = order.indexOf(state)
      if (current >= 0 && current < rank) { rank = current; worst = order[current] }
    }
    var hasTailnetWarn = (tailnetHealth instanceof Array && tailnetHealth.length > 0 && !isWarningMuted("__tailnet__", "tailnet-health"))
      || (tailnetUrgentUpdate === true && !isWarningMuted("__tailnet__", "tailscale-update"))
    if (hasTailnetWarn) {
      var warnRank = order.indexOf("warn")
      if (!sawAny || warnRank < rank) { rank = warnRank; worst = "warn"; sawAny = true }
    }
    return sawAny ? worst : "unknown"
  }

  function hostIndicatorState(hostAlias) {
    var observedAlertPolicyRevision = alertPolicyRevision
    return startupSweepComplete ? summaryFor(hostAlias) : "pass"
  }

  function maybeStartStartupSweep() {
    if (startupSweepStarted || !selectionReady || !tailnetInitialScanComplete) return
    startupSweepStarted = true
    startupSweepTotal = startupSelectedHosts.length
    var targets = []
    for (var index = 0; index < startupSelectedHosts.length; index += 1) {
      var hostAlias = String(startupSelectedHosts[index] || "")
      var device = deviceForTarget(hostAlias)
      if (device && device.online && device.supportsMetrics) targets.push(hostAlias)
    }
    startupAwaitingHosts = targets.slice()
    startupSweepFinished = Math.max(0, startupSweepTotal - targets.length)
    if (targets.length === 0) {
      startupSweepComplete = true
      return
    }
    enqueue(targets)
  }

  function finishStartupHost(hostAlias) {
    var waiting = startupAwaitingHosts.slice()
    var index = waiting.indexOf(String(hostAlias || ""))
    if (index < 0) return
    waiting.splice(index, 1)
    startupAwaitingHosts = waiting
    startupSweepFinished = Math.min(startupSweepTotal, startupSweepFinished + 1)
    if (waiting.length === 0) startupSweepComplete = true
  }

  function startupProgressText() {
    if (startupSweepComplete) return "Startup scan complete"
    if (!startupSweepStarted) return "Preparing startup scan"
    return `Startup scan ${startupSweepFinished}/${startupSweepTotal}`
  }

  function selectHost(hostAlias) {
    if (activeHost === hostAlias) return
    activeHost = hostAlias
    workloadFilter = "all"
    if (typeof diskFlick !== "undefined" && diskFlick) diskFlick.contentY = 0
    if (typeof workloadFlick !== "undefined" && workloadFlick) workloadFlick.contentY = 0
    if (typeof panelFlick !== "undefined" && panelFlick) panelFlick.contentY = 0
    lastError = (snapshotsByHost[hostAlias] && snapshotsByHost[hostAlias].error) ? snapshotsByHost[hostAlias].error : ""
    writeSelection()
    refreshSelectedHost(false)
  }

  function selectHostAndView(hostAlias, viewKey) {
    selectHost(hostAlias)
    if (viewKey) activeTab = String(viewKey)
  }

  function selectDevice(device) {
    if (!device || !isMonitored(device)) return
    selectHost(configuredTarget(device))
  }

  function setTab(tabKey) {
    var valid = ["host", "fleet", "nodes", "about"]
    if (valid.indexOf(tabKey) >= 0) activeTab = tabKey
  }

  function cycleTab(delta) {
    var keys = ["host", "fleet", "nodes", "about"]
    var idx = keys.indexOf(activeTab)
    if (idx < 0) idx = 0
    activeTab = keys[(idx + delta + keys.length) % keys.length]
  }

  function metricTargets() {
    if (tailnetDevices.length === 0) return []
    var targets = []
    for (var index = 0; index < monitoredDevices.length; index += 1) {
      var device = monitoredDevices[index]
      if (device.online && device.supportsMetrics) targets.push(configuredTarget(device))
    }
    return targets
  }

  function refresh() {
    refreshTailnet()
    refreshSelectedHost(true)
  }

  function refreshSelectedHost(force) {
    if (!startupSweepComplete) return
    var device = activeDevice
    if (!device || !device.online || !device.supportsMetrics) return
    if (!force && snapshotIsFresh(activeHost, hostScanIntervalSec)) return
    enqueue([activeHost])
  }

  function refreshAll() {
    refreshTailnet()
    refreshAllHosts()
  }

  function refreshAllHosts() {
    if (!startupSweepComplete) return
    enqueue(metricTargets())
  }

  function refreshTailnetIfStale() {
    if (Date.now() - lastTailnetScanAtMs >= tailnetScanIntervalSec * 1000)
      refreshTailnet()
  }

  function refreshTailnet() {
    if (!backendReady()) return
    if (tailnetProcess.running) return
    tailnetOutput = ""
    tailnetProcessError = ""
    tailnetRefreshing = true
    tailnetProcess.command = [runtimePath, "run", backendPath, "tailnet", "--compact"]
    tailnetProcess.running = true
  }

  function storeTailnet(raw) {
    try {
      var parsed = JSON.parse(String(raw || ""))
      if (!parsed || parsed.schemaVersion !== 1 || !(parsed.devices instanceof Array))
        throw new Error("Unsupported tailnet snapshot")
      tailnetBackendState = String(parsed.backendState || "Unknown")
      tailnetVersion = String(parsed.version || "")
      tailnetHealth = parsed.health instanceof Array ? parsed.health : []
      tailnetLatestVersion = String(parsed.latestVersion || "")
      tailnetUpdateAvailable = parsed.updateAvailable === true
      tailnetUrgentUpdate = parsed.urgentUpdate === true
      tailnetError = String(parsed.error || "")
      discoveredDevices = parsed.devices
      lastTailnetScanAtMs = Date.now()
      tailnetInitialScanComplete = true
      var selectionChanged = false
      if (!activeDevice || !isMonitored(activeDevice)) {
        var firstReal = monitoredDevices.filter(function(device) { return device.missing !== true })
        var nextHost = firstReal.length > 0 ? configuredTarget(firstReal[0]) : (monitoredDevices.length > 0 ? configuredTarget(monitoredDevices[0]) : "")
        if (nextHost !== activeHost) {
          selectionChanged = true
          selectHost(nextHost)
        }
      }
      if (!selectionChanged && opened && activeDevice && activeDevice.online && activeDevice.supportsMetrics)
        refreshSelectedHost(false)
      maybeStartStartupSweep()
    } catch (error) {
      tailnetError = "Could not read Tailscale network: " + String(error)
    }
  }

  function enqueue(hosts) {
    var queue = pendingHosts.slice()
    for (var index = 0; index < hosts.length; index += 1) {
      var hostAlias = String(hosts[index] || "")
      if (hostAlias !== "" && queue.indexOf(hostAlias) < 0 && (hostAlias !== fetchHost || fetchGeneration !== sourceGeneration))
        queue.push(hostAlias)
    }
    pendingHosts = queue
    pump()
  }

  function pump() {
    if (!backendReady()) return
    if (fetchHost !== "" || statusProcess.running || startupPaceTimer.running) return
    if (pendingHosts.length === 0) { refreshing = false; return }
    var queue = pendingHosts.slice()
    fetchHost = queue.shift()
    fetchGeneration = sourceGeneration
    pendingHosts = queue
    processOutput = ""
    processError = ""
    refreshing = true
    statusProcess.command = [runtimePath, "run", backendPath, "status", "--host", fetchHost, "--source", sourceFor(fetchHost), "--compact"]
    statusProcess.running = true
  }

  function seedHistoryFromCache() {
    var updated = Object.assign({}, historyByHost)
    var hosts = Object.keys(snapshotsByHost)
    for (var i = 0; i < hosts.length; i += 1) {
      var h = hosts[i]
      if (updated[h] && updated[h].cpu && updated[h].cpu.length > 0) continue
      var snap = snapshotsByHost[h]
      if (!snap || !snap.host) continue
      var info = snap.host
      var cpuSample = typeof info.cpuUtilization === "number" ? info.cpuUtilization : Math.min(1, info.cpuCount > 0 ? info.load5 / info.cpuCount : 0)
      var memSample = info.memTotalBytes > 0 ? Math.max(0, Math.min(1, (info.memTotalBytes - info.memAvailableBytes) / info.memTotalBytes)) : 0
      updated[h] = { cpu: [cpuSample], mem: [memSample], rx: [], tx: [] }
    }
    historyByHost = updated
  }

  function recordHistorySample(hostAlias, previous, next) {
    if (!next || !next.host) return
    var info = next.host
    var existing = historyByHost[hostAlias] || { cpu: [], mem: [], rx: [], tx: [] }
    var nextCpu = existing.cpu.slice(-23)
    var nextMem = existing.mem.slice(-23)
    var nextRx = existing.rx.slice(-23)
    var nextTx = existing.tx.slice(-23)

    var liveUtil = liveCpuUtilization(info, previous)
    var cpuSample = liveUtil !== null ? liveUtil : Math.min(1, info.cpuCount > 0 ? info.load5 / info.cpuCount : 0)
    var memSample = info.memTotalBytes > 0 ? Math.max(0, Math.min(1, (info.memTotalBytes - info.memAvailableBytes) / info.memTotalBytes)) : 0
    nextCpu.push(cpuSample)
    nextMem.push(memSample)

    if (previous && previous.host && previous.generatedAt && next.generatedAt &&
        info.netRxBytes != null && info.netTxBytes != null && previous.host.netRxBytes != null && previous.host.netTxBytes != null) {
      var elapsed = (new Date(next.generatedAt).getTime() - new Date(previous.generatedAt).getTime()) / 1000
      if (isFinite(elapsed) && elapsed > 0) {
        var rx = (info.netRxBytes - previous.host.netRxBytes) / elapsed
        var tx = (info.netTxBytes - previous.host.netTxBytes) / elapsed
        if (rx >= 0 && tx >= 0) {
          nextRx.push(rx)
          nextTx.push(tx)
        }
      }
    }

    var updated = Object.assign({}, historyByHost)
    updated[hostAlias] = { cpu: nextCpu, mem: nextMem, rx: nextRx, tx: nextTx }
    historyByHost = updated
  }

  function storeSnapshot(hostAlias, raw) {
    try {
      var parsed = JSON.parse(String(raw || ""))
      if (!parsed || parsed.schemaVersion !== 1) throw new Error("Unsupported snapshot")
      if ((parsed.source || "ssh") !== sourceFor(hostAlias) || parsed.sshHost !== hostAlias)
        throw new Error("Mismatched collector response")
      setHostFetchFailed(hostAlias, String(parsed.error || "") !== "")
      var previous = snapshotsByHost[hostAlias]
      maybeNotify(hostAlias, previous, parsed)
      // Polls can be faster than the exporter. Retain the last distinct
      // sample for the network delta and avoid repeating sparkline points.
      if (!previous || !parsed.host || !previous.host || previous.generatedAt !== parsed.generatedAt) {
        recordHistorySample(hostAlias, previous, parsed)
        if (previous) previousByHost = Object.assign({}, previousByHost, { [hostAlias]: previous })
      }
      var merged = Object.assign({}, snapshotsByHost)
      merged[hostAlias] = parsed
      snapshotsByHost = merged
      scheduleSnapshotCacheWrite()
      if (hostAlias === activeHost) lastError = parsed.error || ""
      return true
    } catch (error) {
      setHostFetchFailed(hostAlias, true)
      if (hostAlias === activeHost)
        lastError = "Could not read server status: " + String(error)
      return false
    }
  }

  function maybeNotify(hostAlias, previous, next) {
    if (!startupSweepComplete) return
    if (isHostMuted(hostAlias)) return
    if (!previous) return
    var prevSummary = summaryForSnapshot(previous, hostAlias)
    var nextSummary = summaryForSnapshot(next, hostAlias)
    if (prevSummary === nextSummary) return
    var device = deviceForTarget(hostAlias)
    var notificationHost = displayHostName(hostAlias, device ? device.name : hostAlias, device)
    var title = ""
    var urgency = "normal"
    if (nextSummary === "fail") {
      title = "Server alert · " + notificationHost
      urgency = "critical"
    } else if (nextSummary === "warn" && prevSummary === "pass") {
      title = "Server warning · " + notificationHost
    } else if (nextSummary === "pass" && (prevSummary === "fail" || prevSummary === "warn")) {
      title = "Server recovered · " + notificationHost
    } else if (nextSummary === "unknown" && prevSummary !== "unknown") {
      title = "Server unreachable · " + notificationHost
      urgency = "critical"
    } else {
      return
    }
    var body = describeProblems(next, hostAlias)
      || displayError(next.error)
      || "All metrics back within thresholds"
    var key = hostAlias + "|" + nextSummary + "|" + body
    if (notifiedKeyByHost[hostAlias] === key) return
    var keys = Object.assign({}, notifiedKeyByHost)
    keys[hostAlias] = key
    notifiedKeyByHost = keys
    Quickshell.execDetached(["notify-send", "-a", "Server Status", "-u", urgency, "--", plain(title), plain(body)])
  }

  function summaryForSnapshot(snap, hostAlias) {
    if (!snap) return isWarningMuted(hostAlias, "no-telemetry") ? "pass" : "unknown"
    if (snap.error) return isWarningMuted(hostAlias, sourceFor(hostAlias) + "-error") ? "pass" : "fail"
    var worst = "pass"
    var rows = hostRows(snap.host, null, 0)
    for (var index = 0; index < rows.length; index += 1) {
      if (isWarningMuted(hostAlias, rows[index].id)) continue
      if (rows[index].state === "fail") return "fail"
      if (rows[index].state === "warn") worst = "warn"
    }
    var list = snap.containers instanceof Array ? snap.containers : []
    for (var c = 0; c < list.length; c += 1) {
      if (isWarningMuted(hostAlias, containerWarningId(list[c]))) continue
      var state = containerState(list[c])
      if (state === "fail") return "fail"
      if (state === "warn") worst = "warn"
    }
    return worst
  }

  function describeProblems(snap, hostAlias) {
    if (!snap) return ""
    var problems = []
    var rows = hostRows(snap.host, null, 0)
    for (var index = 0; index < rows.length; index += 1) {
      if (isWarningMuted(hostAlias, rows[index].id)) continue
      if (rows[index].state === "fail" || rows[index].state === "warn") {
        var suffix = rows[index].value > 0 ? (" " + Math.round(rows[index].value * 100) + "%") : (" " + displayMetricDetail(rows[index]))
        problems.push(displayMetricLabel(rows[index]) + suffix)
      }
    }
    var list = snap.containers instanceof Array ? snap.containers : []
    for (var c = 0; c < list.length; c += 1) {
      if (isWarningMuted(hostAlias, containerWarningId(list[c]))) continue
      var state = containerState(list[c])
      if (state === "fail" || state === "warn")
        problems.push(displayContainerName(list[c], list) + ": "
          + (list[c].health !== "none" ? list[c].health : list[c].state))
    }
    return problems.slice(0, 4).join(", ")
  }

  function elapsedSince(hostAlias) {
    var previous = previousByHost[hostAlias]
    var current = snapshotsByHost[hostAlias]
    if (!previous || !current) return 0
    var elapsed = (new Date(current.generatedAt).getTime() - new Date(previous.generatedAt).getTime()) / 1000
    return isFinite(elapsed) && elapsed > 0 ? elapsed : 0
  }

  function terminalCommand(hostAlias, command) {
    var host = String(hostAlias || "").trim()
    if (host === "") return []
    var remoteCommand = command instanceof Array ? command : []
    return [
      "uwsm-app", "--", "xdg-terminal-exec", "--title=SSH · " + host,
      "--", "ssh", "-t", "--", host
    ].concat(remoteCommand)
  }

  function openTerminalFor(hostAlias, device) {
    var host = String(hostAlias || "").trim()
    if (host === "" || !device || !device.online) return
    root.close()
    Quickshell.execDetached(terminalCommand(host, []))
  }

  function openTerminal() {
    openTerminalFor(activeHost, activeDevice)
  }

  function openBtop() {
    if (activeHost === "" || !activeDevice || !activeDevice.online || !activeDevice.supportsMetrics) return
    root.close()
    Quickshell.execDetached(terminalCommand(activeHost, ["btop || htop || top"]))
  }

  function openUrl(url) {
    root.close()
    Quickshell.execDetached(["omarchy-launch-browser", String(url)])
  }

  function openSettings() {
    root.close()
    Quickshell.execDetached(["omarchy-launch-editor", selectionPath])
  }

  function animMs(ms) {
    return Style.reduceMotion === true ? 0 : ms
  }

  function scrollFlickable(flick, event, step) {
    if (!flick || !event) return
    var dy = event.pixelDelta && event.pixelDelta.y !== 0
      ? event.pixelDelta.y * 2.5
      : (event.angleDelta ? (event.angleDelta.y / 120) * step : 0)
    var bottom = flick.originY + Math.max(0, flick.contentHeight - flick.height)
    flick.contentY = Math.max(flick.originY, Math.min(bottom, flick.contentY - dy))
    event.accepted = true
  }

  function statusJson() {
    return JSON.stringify({
      version: root.pluginVersion,
      metricsSource: root.metricsSource,
      activeSource: root.activeSource,
      sampleSource: root.snapshot.source || "",
      startupComplete: root.startupSweepComplete,
      opened: root.opened,
      activeTab: root.activeTab,
      activeHost: root.activeHost,
      barState: root.barState,
      activeHostState: root.activeHost !== "" ? root.hostIndicatorState(root.activeHost) : "unknown",
      unmutedIssueCount: root.fleetIssues.length,
      monitoredCount: root.hostList.length,
      tailnetCount: root.tailnetDevices.length,
      panelWidth: panel.contentWidth,
      panelHeight: panel.contentHeight,
      contentNeeded: Math.round(contentColumn.implicitHeight),
      availableHeight: Math.round(panel.availableCardHeight),
      availableViewport: Math.round(root.availableViewportHeight),
      availableWidth: Math.round(panel.availableCardWidth),
      pageScrollActive: panelFlick.contentHeight > panelFlick.height + 1,
      diskScrollActive: diskFlick.contentHeight > diskFlick.height + 1,
      workloadScrollActive: workloadFlick.contentHeight > workloadFlick.height + 1,
      themeGuard: root.statusColors.themed ? "themed" : "fallback",
      themeReason: root.statusColors.reason
    })
  }

  onOpenedChanged: if (opened) {
    themeColorsFile.reload()
    refreshTailnetIfStale()
    refreshSelectedHost(false)
  }

  // Settings can land after component creation; whenever the derived host
  // list changes, repair the active selection and refetch.
  onHostListChanged: {
    var current = deviceForTarget(activeHost)
    if (hostList.indexOf(activeHost) < 0 && (!current || !isMonitored(current)))
      activeHost = hostList.length > 0 ? hostList[0] : ""
    Qt.callLater(function() {
      if (typeof root === "undefined" || !root || typeof root.refreshTailnetIfStale !== "function") return
      root.refreshTailnetIfStale()
    })
  }

  // Universal Quickshell.Io IpcHandler (works across all Omarchy 4.x builds)
  IpcHandler {
    enabled: root.ipcTarget !== ""
    target: root.ipcTarget
    function open(): void { root.open() }
    function close(): void { root.close() }
    function show(): void { root.open() }
    function hide(): void { root.close() }
    function toggle(): void { root.toggle() }
    function tab(name: string): void { root.setTab(String(name || "host")); root.open() }
    function status(): string { return root.statusJson() }
  }

  // Theme switches reach Color over IPC rather than through a file watch, so
  // Color changing is the signal to re-read colors.toml immediately.
  Connections {
    target: Commons.Color
    function onBackgroundChanged() { themeColorsFile.reload() }
    function onAccentChanged() { themeColorsFile.reload() }
    function onForegroundChanged() { themeColorsFile.reload() }
  }

  // ---- Bar Widget (Pulse-series glowing HostChip or classic glyph) --------
  WidgetButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    labelVisible: false
    hasVisualContent: true
    fixedWidth: vertical ? -1 : (root.barStyle === "chip" ? barChip.implicitWidth + Style.space(10) : Style.bar.iconSlot)
    fixedHeight: vertical ? (root.barStyle === "chip" ? barChip.implicitHeight + Style.space(8) : Style.bar.iconSlot) : -1
    tooltipText: root.plain(`Tailscale Host Monitor · ${root.barStateText()} · ${root.fleetSummary.online}/${root.fleetSummary.total} online · ${root.activeDevice ? root.displayHostName(root.activeHost, root.activeDevice.name, root.activeDevice) : (root.activeHost ? root.displayHostName(root.activeHost, root.activeHost, null) : "no nodes")}${root.barTooltipSuffix()}`)

    onPressed: function(buttonCode) {
      if (buttonCode === Qt.MiddleButton) root.refreshAll()
      // Qt 6.11+ synthesizes a context-menu event after delivering a right
      // click. Opening a terminal here can move focus and tear down panel
      // items while Qt is still walking the scene for that event, crashing
      // in QQuickItem::mapToScene(). Let delivery finish before launching.
      else if (buttonCode === Qt.RightButton) Qt.callLater(function() {
        if (typeof root === "undefined" || !root || typeof root.openTerminal !== "function") return
        root.openTerminal()
      })
      else root.toggle()
    }

    HostChip {
      id: barChip
      visible: root.barStyle === "chip"
      anchors.centerIn: parent
      scale: button.pressScale !== undefined ? button.pressScale : 1
      compact: true
      animate: root.animateChip
      tint: root.stateColor(root.barState)
      accentTint: Commons.Color.accent
      body: Commons.Color.bar.background
      glint: root.barForeground
      alertCount: root.barState === "pass" ? 0 : Math.max(1, root.fleetSummary.critical + root.fleetSummary.warning + root.fleetSummary.unknown)
      activity: root.refreshing || root.tailnetRefreshing ? 0.9 : 0.0
      bladeA: root.fleetSummary.total > 0 ? root.fleetSummary.online / root.fleetSummary.total : 0.45
      bladeB: root.fleetSummary.total > 0 ? root.fleetSummary.healthy / root.fleetSummary.total : 0.55
      bladeC: Math.min(1, (root.fleetSummary.containers + root.fleetSummary.vms) / 16)
    }

    Item {
      visible: root.barStyle === "icon"
      anchors.centerIn: parent
      width: Style.bar.iconCanvas
      height: Style.bar.iconCanvas
      scale: button.pressScale !== undefined ? button.pressScale : 1

      Text {
        textFormat: Text.PlainText
        anchors.centerIn: parent
        text: "󰒋"
        color: root.stateColor(root.barState)
        font.family: root.fontFamily
        font.pixelSize: Style.bar.iconFont
      }

      Rectangle {
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        width: Style.space(5)
        height: width
        radius: width / 2
        color: root.stateColor(root.barState)
        border.width: 1
        border.color: Util.alpha(root.foreground, 0.75)
      }
    }
  }

  // ---- Shared Pulse Cockpit Primitives ------------------------------------
  component CockpitTabPill: Rectangle {
    id: pill
    required property string tabKey
    required property string label
    property int badge: -1
    readonly property bool selected: root.activeTab === tabKey

    implicitWidth: pillRow.implicitWidth + Style.space(18)
    implicitHeight: Style.space(28)
    radius: Style.space(7)
    color: selected
      ? Util.alpha(Commons.Color.accent, 0.22)
      : (pillArea.containsMouse ? root.cardHover : root.card)
    border.width: 1
    border.color: selected
      ? Commons.Color.accent
      : (pillArea.containsMouse ? Style.hoverBorderColor : root.cardEdge)

    Behavior on color { ColorAnimation { duration: root.animMs(110) } }

    Row {
      id: pillRow
      anchors.centerIn: parent
      spacing: Style.space(5)

      Text {
        textFormat: Text.PlainText
        anchors.verticalCenter: parent.verticalCenter
        text: pill.label
        color: pill.selected ? root.ink : root.inkDim
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
        font.bold: pill.selected
      }

      Text {
        visible: pill.badge >= 0
        textFormat: Text.PlainText
        anchors.verticalCenter: parent.verticalCenter
        text: String(pill.badge)
        color: pill.selected ? Commons.Color.accent : root.inkMuted
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        font.bold: true
      }
    }

    MouseArea {
      id: pillArea
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onClicked: root.setTab(pill.tabKey)
    }
  }

  // ---- Popup Telemetry Cockpit (Law 17: Zero Page Scroll) -----------------
  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(root.panelWidth))
    contentHeight: panel.fittedContentHeight(contentColumn.implicitHeight)

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      blocked: root.activeTab === "nodes" && nodesView.searchFocused
      onCloseRequested: {
        if (root.activeTab !== "host") root.setTab("host")
        else root.close()
      }
      onTabRequested: function(direction) { root.switchPanel(direction) }
      onMoveRequested: function(dx, dy) {
        if (dx !== 0) root.cycleTab(dx > 0 ? 1 : -1)
      }
      onTextKey: function(text) {
        if (text === "r") root.refresh()
        else if (text === "R") root.refreshAll()
        else if (text === "t" || text === "T") root.openTerminal()
        else if (text === "b" || text === "B") root.openBtop()
        else if (text === "e" || text === "E") root.openSettings()
        else if (text === "p" || text === "P") root.sessionPrivacy = !root.sessionPrivacy
        else if (text === "/") {
          root.setTab("nodes")
          Qt.callLater(function() {
            if (typeof nodesView === "undefined" || !nodesView) return
            nodesView.focusSearch()
          })
        } else if (text >= "1" && text <= "9") {
          var index = parseInt(text, 10) - 1
          if (index < root.hostList.length) {
            root.selectHost(root.hostList[index])
            if (root.activeTab !== "host") root.setTab("host")
          }
        }
      }

      Flickable {
        id: panelFlick
        anchors.fill: parent
        contentWidth: width
        contentHeight: contentColumn.implicitHeight
        boundsBehavior: Flickable.StopAtBounds
        interactive: contentHeight > height + 1
        clip: true

        WheelHandler {
          onWheel: function(event) {
            if (panelFlick.contentHeight > panelFlick.height + 1)
              root.scrollFlickable(panelFlick, event, Style.space(64))
            else
              event.accepted = false
          }
        }

        Column {
          id: contentColumn
          width: panelFlick.width
          spacing: Style.space(6)

          // Exact measured height of non-list chrome on the Host tab so storage
          // and workload viewports fit inside availableViewportHeight with zero
          // clipping below the bottom of the popup.
          readonly property real tabBodyMaxHeight: Math.max(
            Style.space(180),
            root.availableViewportHeight
              - headerBar.height
              - headerSep.implicitHeight
              - (errorBanner.visible ? errorBanner.height + contentColumn.spacing : 0)
              - footerBar.height
              - contentColumn.spacing * 3
          )

          readonly property real hostFixedHeight: {
            var sp = contentColumn.spacing
            var hsp = hostTabBody.spacing
            var outerFixed = headerBar.height + headerSep.implicitHeight + footerBar.height
              + sp * (errorBanner.visible ? 4 : 3)
              + (errorBanner.visible ? errorBanner.height : 0)

            var sections = 1
            var innerFixed = monitoredFlow.implicitHeight
            if (statusRibbon.visible) { innerFixed += statusRibbon.height; sections += 1 }
            if (vitalsRow.visible) { innerFixed += vitalsRow.implicitHeight; sections += 1 }
            if (storageSection.visible) { innerFixed += storageHeader.implicitHeight + storageSection.spacing; sections += 1 }
            if (noTelemetryCard.visible) { innerFixed += noTelemetryCard.height; sections += 1 }
            if (workloadsSection.visible) { innerFixed += workloadsHeader.height + workloadsSection.spacing; sections += 1 }
            innerFixed += Math.max(0, sections - 1) * hsp

            return outerFixed + innerFixed
          }

          readonly property real hostListsBudget: Math.max(0, root.availableViewportHeight - hostFixedHeight)
          readonly property real diskNatural: storageSection.visible ? (diskFlow.implicitHeight + Style.space(3)) : 0
          readonly property real workloadNatural: workloadsSection.visible ? (workloadCol.implicitHeight + Style.space(3)) : 0

          readonly property real diskViewportHeight: {
            if (!storageSection.visible) return 0
            if (!workloadsSection.visible) return Math.min(diskNatural, Math.max(Style.space(46), hostListsBudget))
            if (diskNatural + workloadNatural <= hostListsBudget) return diskNatural
            var minWorkloadShare = Math.min(workloadNatural, Math.max(Style.space(84), Math.floor(hostListsBudget * 0.54)))
            var maxDiskShare = Math.max(Style.space(46), hostListsBudget - minWorkloadShare)
            return Math.min(diskNatural, maxDiskShare)
          }

          readonly property real workloadViewportHeight: {
            if (!workloadsSection.visible) return 0
            var remaining = hostListsBudget - diskViewportHeight
            if (workloadNatural <= remaining) return workloadNatural
            return Math.max(Style.space(84), remaining)
          }

        // ==== ROW 1: Pulse Command Header ====================================
        Item {
          id: headerBar
          width: parent.width
          height: Style.space(38)

          RowLayout {
            anchors.fill: parent
            spacing: Style.space(10)

            // Glowing emblem
            HostChip {
              Layout.preferredWidth: Style.space(34)
              Layout.preferredHeight: Style.space(34)
              compact: false
              animate: root.animateChip
              tint: root.activeHost === ""
                ? root.dim
                : root.stateColor(root.activeTab === "host" ? root.hostIndicatorState(root.activeHost) : root.barState)
              accentTint: Commons.Color.accent
              body: Commons.Color.popups.background
              glint: root.ink
              activity: root.refreshing || root.tailnetRefreshing ? 0.95 : 0.1
              bladeA: root.cpuMetric ? root.cpuMetric.value : 0.4
              bladeB: root.memMetric ? root.memMetric.value : 0.5
              bladeC: root.diskRows.length > 0 ? root.diskRows[0].value : 0.35
            }

            // Title + identity subtitle
            ColumnLayout {
              Layout.fillWidth: true
              spacing: Style.space(2)

              RowLayout {
                Layout.fillWidth: true
                spacing: Style.space(8)

                Text {
                  textFormat: Text.PlainText
                  Layout.maximumWidth: Style.space(260)
                  text: root.activeTab === "host"
                    ? root.plain(root.hostInfo
                        ? root.displayHostName(root.activeHost, root.hostInfo.hostname, root.activeDevice)
                        : (root.activeDevice ? root.displayHostName(root.activeHost, root.activeDevice.name, root.activeDevice) : "Tailscale Host Monitor"))
                    : (root.activeTab === "fleet"
                        ? "Fleet Telemetry Matrix"
                        : (root.activeTab === "nodes" ? "Tailscale Node Manager" : root.pluginName))
                  color: root.ink
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.heading
                  font.bold: true
                  elide: Text.ElideRight
                }

                // Live status badge (hover for exact unmuted issue breakdown)
                Rectangle {
                  id: headerStatusBadge
                  readonly property string badgeState: root.activeTab === "host" && root.activeHost !== ""
                    ? root.hostIndicatorState(root.activeHost)
                    : root.barState
                  readonly property bool activeMuted: root.alertPolicyRevision >= 0 && root.activeTab === "host" && root.isHostMuted(root.activeHost)
                  readonly property string badgeLabel: !root.startupSweepComplete
                    ? "SCANNING"
                    : (activeMuted
                        ? "MUTED"
                        : (badgeState === "fail" ? "CRITICAL" : (badgeState === "warn" ? "WARNING" : (badgeState === "pass" ? "HEALTHY" : "WAITING"))))
                  readonly property string badgeTip: root.activeTab === "host" && root.activeHost !== ""
                    ? root.hostAlertPolicyTooltip(root.activeHost)
                    : (root.fleetIssues.length > 0
                        ? "Active fleet issues (" + root.fleetIssues.length + "):\n" + root.formatIssueList(root.fleetIssues, 8)
                        : "All monitored nodes are healthy or muted")
                  Layout.preferredWidth: statusBadgeTxt.implicitWidth + Style.space(12)
                  Layout.preferredHeight: Style.space(19)
                  radius: height / 2
                  color: Util.alpha(root.stateColor(badgeState), 0.18)
                  border.width: 1
                  border.color: Util.alpha(root.stateColor(badgeState), 0.52)

                  Text {
                    id: statusBadgeTxt
                    anchors.centerIn: parent
                    textFormat: Text.PlainText
                    text: parent.badgeLabel
                    color: root.stateColor(parent.badgeState)
                    font.family: root.fontFamily
                    font.pixelSize: Math.max(8, Style.font.caption - 1)
                    font.bold: true
                    font.letterSpacing: 0.7
                  }

                  MouseArea {
                    id: statusBadgeHover
                    anchors.fill: parent
                    hoverEnabled: true
                    acceptedButtons: Qt.NoButton

                    PanelToolTip {
                      visible: statusBadgeHover.containsMouse && headerStatusBadge.badgeTip !== ""
                      text: headerStatusBadge.badgeTip
                    }
                  }
                }

                // One-click mute for active host issues (or jump/mute for other fleet alerts)
                Rectangle {
                  id: headerMuteAction
                  readonly property bool hasHostIssues: root.activeTab === "host" && root.activeHostIssues.length > 0
                  readonly property bool hasOtherFleetIssues: root.activeTab === "host" && root.activeHostIssues.length === 0 && root.fleetIssues.length > 0
                  readonly property bool hasGlobalIssues: root.activeTab !== "host" && root.fleetIssues.length > 0
                  readonly property string actionState: hasHostIssues
                    ? root.hostIndicatorState(root.activeHost)
                    : root.barState
                  visible: root.startupSweepComplete && (hasHostIssues || hasOtherFleetIssues || hasGlobalIssues)
                  Layout.preferredWidth: headerMuteTxt.implicitWidth + Style.space(12)
                  Layout.preferredHeight: Style.space(19)
                  radius: height / 2
                  color: headerMuteMouse.containsMouse
                    ? Util.alpha(root.stateColor(actionState), 0.28)
                    : Util.alpha(root.stateColor(actionState), 0.14)
                  border.width: 1
                  border.color: Util.alpha(root.stateColor(actionState), 0.55)

                  Text {
                    id: headerMuteTxt
                    anchors.centerIn: parent
                    textFormat: Text.PlainText
                    text: headerMuteAction.hasHostIssues
                      ? `MUTE ${root.activeHostIssues.length}`
                      : (headerMuteAction.hasOtherFleetIssues
                          ? `${root.fleetIssues.length} FLEET`
                          : `MUTE ALL ${root.fleetIssues.length}`)
                    color: root.stateColor(headerMuteAction.actionState)
                    font.family: root.fontFamily
                    font.pixelSize: Math.max(8, Style.font.caption - 1)
                    font.bold: true
                    font.letterSpacing: 0.5
                  }

                  MouseArea {
                    id: headerMuteMouse
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onClicked: {
                      if (headerMuteAction.hasHostIssues) {
                        root.muteIssues(root.activeHostIssues)
                      } else if (headerMuteAction.hasOtherFleetIssues) {
                        var first = root.fleetIssues[0]
                        if (first && first.host && first.host !== "__tailnet__")
                          root.selectHost(first.host)
                        else
                          root.setTab("fleet")
                      } else if (headerMuteAction.hasGlobalIssues) {
                        root.muteIssues(root.fleetIssues)
                      }
                    }

                    PanelToolTip {
                      visible: headerMuteMouse.containsMouse
                      text: headerMuteAction.hasHostIssues
                        ? "Click to mute " + root.activeHostIssues.length + " active issue" + (root.activeHostIssues.length === 1 ? "" : "s") + " on this host:\n" + root.formatIssueList(root.activeHostIssues, 6)
                        : (headerMuteAction.hasOtherFleetIssues
                            ? "Bar alert from other host(s) · click to inspect:\n" + root.formatIssueList(root.fleetIssues, 6)
                            : "Click to mute all " + root.fleetIssues.length + " active fleet issue" + (root.fleetIssues.length === 1 ? "" : "s") + ":\n" + root.formatIssueList(root.fleetIssues, 6))
                    }
                  }
                }

                Rectangle {
                  visible: root.privacyMode
                  Layout.preferredWidth: privBadgeTxt.implicitWidth + Style.space(10)
                  Layout.preferredHeight: Style.space(19)
                  radius: height / 2
                  color: Util.alpha(Commons.Color.accent, 0.20)
                  border.width: 1
                  border.color: Commons.Color.accent

                  Text {
                    id: privBadgeTxt
                    anchors.centerIn: parent
                    textFormat: Text.PlainText
                    text: "PRIVACY"
                    color: Commons.Color.accent
                    font.family: root.fontFamily
                    font.pixelSize: Math.max(8, Style.font.caption - 1)
                    font.bold: true
                  }
                }

                Item { Layout.fillWidth: true }
              }

              Text {
                textFormat: Text.PlainText
                Layout.fillWidth: true
                text: root.activeTab === "host" && root.activeDevice
                  ? root.plain(
                      (root.hostInfo && root.hostInfo.osName ? root.hostInfo.osName : root.activeDevice.kind)
                      + (root.hostInfo && root.hostInfo.kernel ? " · " + root.hostInfo.kernel : "")
                      + " · " + root.displayDns(root.activeHost, root.activeDevice.dnsName || root.activeHost, root.activeDevice)
                    )
                  : `${root.fleetSummary.online}/${root.fleetSummary.total} monitored online · ${root.tailnetDevices.length} tailnet nodes`
                color: root.inkDim
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
                elide: Text.ElideRight
              }
            }

            // Tab Switcher
            Row {
              spacing: Style.space(4)
              CockpitTabPill { tabKey: "host";  label: "Host" }
              CockpitTabPill { tabKey: "fleet"; label: "Fleet"; badge: root.hostList.length }
              CockpitTabPill { tabKey: "nodes"; label: "Nodes"; badge: root.tailnetDevices.length }
              CockpitTabPill { tabKey: "about"; label: "About" }
            }

            // Quick Actions
            Row {
              spacing: Style.space(4)

              PanelActionButton {
                iconText: root.refreshing || root.tailnetRefreshing ? "󰑓" : "󰑐"
                tooltipText: root.refreshing || root.tailnetRefreshing ? "Refreshing" : "Refresh selected host and Tailscale now (r)"
                foreground: root.ink
                enabled: !root.refreshing && !root.tailnetRefreshing
                onClicked: root.refresh()
              }

              PanelActionButton {
                iconText: "󰆍"
                tooltipText: "SSH terminal (T)"
                foreground: root.ink
                enabled: root.activeDevice && root.activeDevice.online
                onClicked: root.openTerminal()
              }

              PanelActionButton {
                iconText: "󰄨"
                tooltipText: "btop over SSH (B)"
                foreground: root.ink
                enabled: root.activeDevice && root.activeDevice.online && root.activeDevice.supportsMetrics
                onClicked: root.openBtop()
              }

              PanelActionButton {
                iconText: root.privacyMode ? "󰈉" : "󰈈"
                tooltipText: root.privacyMode ? "Privacy mask ON (P to toggle)" : "Mask hostnames & IPs for screen sharing (P)"
                foreground: root.privacyMode ? Commons.Color.accent : root.ink
                onClicked: root.sessionPrivacy = !root.sessionPrivacy
              }

              PanelActionButton {
                iconText: "󰒓"
                tooltipText: "Edit monitored-node selection (E)"
                foreground: root.ink
                onClicked: root.openSettings()
              }
            }
          }
        }

        PanelSeparator {
          id: headerSep
          width: parent.width
          foreground: root.ink
          strength: 0.14
        }

        // ==== ERROR / TAILSCALE HEALTH BANNER (visible on any tab when active) ====
        Rectangle {
          id: errorBanner
          readonly property string hostErr: root.lastError !== ""
            ? root.lastError
            : (root.activeHost !== "" && root.hostFetchFailedByHost[root.activeHost] === true
                ? root.sourceName(root.activeSource) + " telemetry collection failed for this host."
                : "")
          readonly property bool tailnetHealthMuted: root.alertPolicyRevision >= 0 && root.isWarningMuted("__tailnet__", "tailnet-health")
          readonly property bool tailnetUpdateMuted: root.alertPolicyRevision >= 0 && root.isWarningMuted("__tailnet__", "tailscale-update")
          readonly property bool showTailnetHealth: root.selectionSaveError === "" && root.tailnetError === "" && hostErr === ""
            && root.tailnetHealth instanceof Array && root.tailnetHealth.length > 0 && !tailnetHealthMuted
          readonly property bool showTailnetUpdate: root.selectionSaveError === "" && root.tailnetError === "" && hostErr === ""
            && !showTailnetHealth && root.tailnetUrgentUpdate === true && !tailnetUpdateMuted
          readonly property string rawErr: root.selectionSaveError !== ""
            ? root.selectionSaveError
            : (root.tailnetError !== ""
                ? root.tailnetError
                : (hostErr !== ""
                    ? hostErr
                    : (showTailnetHealth
                        ? (root.privacyMode
                            ? ("Tailscale daemon health warning (" + root.tailnetHealth.length + ")")
                            : ("Tailscale: " + root.tailnetHealth.join(" · ")))
                        : (showTailnetUpdate
                            ? ("Tailscale urgent security update available: v" + root.tailnetLatestVersion.split("-")[0])
                            : ""))))
          readonly property string errMsg: (showTailnetHealth || showTailnetUpdate) ? root.plain(rawErr) : root.displayError(rawErr)
          readonly property bool isTailnetErr: root.selectionSaveError === "" && root.tailnetError !== ""
          readonly property bool isHostErr: root.selectionSaveError === "" && root.tailnetError === "" && !root.runtimeMissing && root.activeHost !== "" && hostErr !== ""
          readonly property bool isWarnBanner: showTailnetHealth || showTailnetUpdate
          readonly property string muteTargetHost: (isTailnetErr || isWarnBanner) ? "__tailnet__" : root.activeHost
          readonly property string muteWarningId: isTailnetErr
            ? "tailnet-error"
            : (showTailnetHealth ? "tailnet-health" : (showTailnetUpdate ? "tailscale-update" : root.activeSource + "-error"))
          readonly property bool canMuteErr: isTailnetErr || isHostErr || isWarnBanner
          readonly property bool errMuted: canMuteErr && root.alertPolicyRevision >= 0 && root.isWarningMuted(muteTargetHost, muteWarningId)
          readonly property color bannerTint: isWarnBanner ? root.stateColor("warn") : root.urgent
          visible: errMsg !== ""
          width: parent.width
          height: Math.max(Style.space(32), errRow.implicitHeight + Style.space(12))
          radius: Style.space(7)
          color: Util.alpha(bannerTint, errMuted ? 0.08 : 0.14)
          border.width: 1
          border.color: errMuted ? root.cardEdge : Util.alpha(bannerTint, 0.50)

          RowLayout {
            id: errRow
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            anchors.leftMargin: Style.space(10)
            anchors.rightMargin: Style.space(10)
            spacing: Style.space(8)

            Text {
              id: errTxt
              textFormat: Text.PlainText
              Layout.fillWidth: true
              text: errorBanner.errMsg
              color: errorBanner.errMuted ? root.inkDim : errorBanner.bannerTint
              font.family: root.fontFamily
              font.pixelSize: Style.font.bodySmall
              wrapMode: Text.WordWrap
            }

            Rectangle {
              visible: errorBanner.canMuteErr
              Layout.preferredWidth: errMuteTxt.implicitWidth + Style.space(12)
              Layout.preferredHeight: Style.space(22)
              radius: Style.space(5)
              color: errMuteMouse.containsMouse
                ? Util.alpha(errorBanner.errMuted ? root.ink : errorBanner.bannerTint, 0.22)
                : Util.alpha(errorBanner.errMuted ? root.ink : errorBanner.bannerTint, 0.12)
              border.width: 1
              border.color: errorBanner.errMuted ? root.cardEdge : Util.alpha(errorBanner.bannerTint, 0.55)

              Text {
                id: errMuteTxt
                anchors.centerIn: parent
                textFormat: Text.PlainText
                text: errorBanner.errMuted ? "MUTED" : "MUTE"
                color: errorBanner.errMuted ? root.inkMuted : errorBanner.bannerTint
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
                font.bold: true
              }

              MouseArea {
                id: errMuteMouse
                anchors.fill: parent
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onClicked: root.toggleWarningMute(errorBanner.muteTargetHost, errorBanner.muteWarningId)

                PanelToolTip {
                  visible: errMuteMouse.containsMouse
                  text: errorBanner.errMuted ? "Error alert muted · click to unmute" : "Click to mute this error alert"
                }
              }
            }
          }
        }

        // ==== TAB 1: HOST COCKPIT ============================================
        Column {
          id: hostTabBody
          width: parent.width
          spacing: Style.space(6)
          visible: root.activeTab === "host"

          // Monitored Host Rail (chips with drag-to-reorder & right-click SSH)
          Flow {
            id: monitoredFlow
            width: parent.width
            spacing: Style.space(5)

            PanelSectionHeader {
              width: monitoredFlow.width
              text: "MACHINES · LEFT-CLICK TO INSPECT · RIGHT-CLICK TO SSH"
              foreground: root.ink
              fontFamily: root.fontFamily
            }

            Repeater {
              id: monitoredRepeater
              model: root.monitoredDevices

              Rectangle {
                required property var modelData
                required property int index
                readonly property string target: root.configuredTarget(modelData)
                readonly property bool active: target === root.activeHost
                readonly property string chipState: root.hostIndicatorState(target)
                width: monitoredChipContent.implicitWidth + Style.space(14)
                height: monitoredChipContent.implicitHeight + Style.space(6)
                radius: height / 2
                color: active
                  ? Util.alpha(root.stateColor(chipState), 0.22)
                  : (root.dragTargetHost === target
                    ? Util.alpha(Commons.Color.accent, 0.20)
                    : (monitoredMouse.containsMouse ? root.cardHover : root.card))
                border.width: 1
                border.color: root.dragTargetHost === target
                  ? Commons.Color.accent
                  : (active ? root.stateColor(chipState) : (chipState === "fail" || chipState === "warn" ? Util.alpha(root.stateColor(chipState), 0.45) : root.cardEdge))
                opacity: root.draggedHost === target ? 0.18 : (modelData.online ? 1 : 0.72)
                scale: root.dragTargetHost === target ? 1.05 : 1

                Behavior on scale { NumberAnimation { duration: root.animMs(90) } }

                Row {
                  id: monitoredChipContent
                  anchors.centerIn: parent
                  spacing: Style.space(5)

                  Text {
                    visible: parent.parent.index < 9
                    textFormat: Text.PlainText
                    anchors.verticalCenter: parent.verticalCenter
                    text: String(parent.parent.index + 1)
                    color: parent.parent.active ? Commons.Color.accent : root.inkMuted
                    font.family: root.fontFamily
                    font.pixelSize: Math.max(8, Style.font.caption - 1)
                    font.bold: parent.parent.active
                  }

                  Rectangle {
                    anchors.verticalCenter: parent.verticalCenter
                    width: Style.space(7)
                    height: width
                    radius: width / 2
                    color: root.stateColor(parent.parent.chipState)
                  }

                  Text {
                    textFormat: Text.PlainText
                    anchors.verticalCenter: parent.verticalCenter
                    text: root.displayHostName(parent.parent.target, parent.parent.modelData.name, parent.parent.modelData)
                    color: root.ink
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.bodySmall
                    font.bold: parent.parent.active
                  }

                  Text {
                    visible: parent.parent.modelData.missing === true
                    textFormat: Text.PlainText
                    anchors.verticalCenter: parent.verticalCenter
                    text: "· not on tailnet"
                    color: root.stateColor("fail")
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.caption
                  }

                  Text {
                    visible: root.alertPolicyRevision >= 0 && root.isHostMuted(parent.parent.target)
                    textFormat: Text.PlainText
                    anchors.verticalCenter: parent.verticalCenter
                    text: "󰂛"
                    color: root.inkMuted
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.caption
                  }

                  Text {
                    textFormat: Text.PlainText
                    anchors.verticalCenter: parent.verticalCenter
                    text: "󰆍"
                    color: parent.parent.modelData.online ? Commons.Color.accent : root.inkMuted
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.bodySmall
                  }
                }

                Rectangle {
                  visible: root.dragTargetHost === target
                  x: root.dragAfterTarget ? parent.width + Style.space(2) : -Style.space(5)
                  anchors.verticalCenter: parent.verticalCenter
                  width: Style.space(3)
                  height: parent.height + Style.space(6)
                  radius: width / 2
                  color: Commons.Color.accent
                  z: 4
                }

                MouseArea {
                  id: monitoredMouse
                  property bool dragging: false
                  property bool suppressClick: false
                  property real pressedX: 0
                  property real pressedY: 0
                  anchors.fill: parent
                  hoverEnabled: true
                  acceptedButtons: Qt.LeftButton | Qt.RightButton
                  cursorShape: dragging ? Qt.ClosedHandCursor : Qt.PointingHandCursor

                  onPressed: function(mouse) {
                    dragging = false
                    suppressClick = false
                    pressedX = mouse.x
                    pressedY = mouse.y
                  }

                  onPositionChanged: function(mouse) {
                    if (!(mouse.buttons & Qt.LeftButton)) return
                    var distance = Math.abs(mouse.x - pressedX) + Math.abs(mouse.y - pressedY)
                    if (!dragging && distance >= Style.space(5)) {
                      dragging = true
                      suppressClick = true
                      root.draggedHost = parent.target
                      root.draggedHostName = root.displayHostName(parent.target, parent.modelData.name, parent.modelData)
                      root.dragGhostWidth = parent.width
                      root.dragGhostHeight = parent.height
                    }
                    if (dragging) {
                      var point = parent.mapToItem(monitoredFlow, mouse.x, mouse.y)
                      root.updateHostDrag(parent.target, point.x, point.y)
                    }
                  }

                  onReleased: function(mouse) {
                    if (!dragging) return
                    dragging = false
                    root.finishHostDrag()
                    mouse.accepted = true
                  }

                  onCanceled: {
                    dragging = false
                    suppressClick = false
                    root.cancelHostDrag()
                  }

                  onClicked: function(mouse) {
                    if (suppressClick) {
                      suppressClick = false
                      mouse.accepted = true
                      return
                    }
                    if (mouse.button === Qt.LeftButton)
                      root.selectDevice(parent.modelData)
                    else
                      root.openTerminalFor(parent.target, parent.modelData)
                  }
                }
              }
            }

            Rectangle {
              id: manageNodesButton
              width: manageNodesLabel.implicitWidth + Style.space(14)
              height: Style.space(22)
              radius: height / 2
              color: manageNodesMouse.containsMouse ? Util.alpha(Commons.Color.accent, 0.22) : root.card
              border.width: 1
              border.color: manageNodesMouse.containsMouse ? Commons.Color.accent : root.cardEdge

              Text {
                id: manageNodesLabel
                textFormat: Text.PlainText
                anchors.centerIn: parent
                text: "+ Nodes"
                color: Commons.Color.accent
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
                font.bold: true
              }

              MouseArea {
                id: manageNodesMouse
                anchors.fill: parent
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onClicked: root.setTab("nodes")
              }
            }
          }

          // Selected Host Telemetry Ribbon
          Rectangle {
            id: statusRibbon
            width: parent.width
            height: Style.space(38)
            radius: Style.space(8)
            color: root.wellBg
            border.width: 1
            border.color: Util.alpha(root.stateColor(root.hostIndicatorState(root.activeHost)), 0.42)
            visible: root.activeDevice !== null

            RowLayout {
              anchors.fill: parent
              anchors.leftMargin: Style.space(12)
              anchors.rightMargin: Style.space(12)
              spacing: Style.space(12)

              InfoField {
                Layout.preferredWidth: Style.space(118)
                label: "STATUS"
                value: root.activeDevice && root.activeDevice.missing === true
                  ? "Not on tailnet"
                  : (root.activeDevice && root.activeDevice.online ? "Online" : "Offline")
                valueColor: root.activeDevice && root.activeDevice.online ? root.stateColor("pass") : root.urgent
              }

              InfoField {
                readonly property string routesHint: root.routesSummary(root.activeDevice)
                Layout.preferredWidth: Style.space(148)
                label: root.snapshot && root.snapshot.rttMs ? `${root.sourceName(root.activeSource).toUpperCase()} · ${root.snapshot.rttMs} ms` : "TAILSCALE LINK"
                value: root.linkLabel(root.activeDevice) + (routesHint !== "" ? ` · ${routesHint}` : "")
                valueColor: root.activeDevice && root.activeDevice.online
                  ? (root.activeDevice.connectionType === "relay" ? root.stateColor("warn") : root.stateColor("pass"))
                  : root.inkDim
                tooltipText: (root.snapshot.rttMs ? "Collection time via " + root.sourceName(root.activeSource) + ". Link type comes from Tailscale.\n" : "") + root.routesTooltip(root.activeDevice)
              }

              InfoField {
                Layout.fillWidth: true
                readonly property string address: root.primaryIp(root.activeDevice)
                label: address !== "" && root.copiedValue === address ? "TAILSCALE IP · COPIED" : "TAILSCALE IP · COPY"
                value: root.displayIp(root.primaryIp(root.activeDevice)) || "Unavailable"
                valueColor: address !== "" && root.copiedValue === address ? Commons.Color.accent : root.ink
                clickable: address !== ""
                onActivated: root.copyText(address)
              }

              InfoField {
                Layout.fillWidth: true
                label: root.hostInfo && typeof root.hostInfo.cpuTempC === "number" && isFinite(root.hostInfo.cpuTempC)
                  ? `DEVICE · ${root.hostInfo.cpuTempC.toFixed(0)}°C`
                  : "DEVICE"
                value: root.activeDevice ? root.activeDevice.kind : "Unknown"
              }

              InfoField {
                visible: root.activeDevice && root.activeDevice.missing === true
                Layout.preferredWidth: Style.space(140)
                label: "SAVED TARGET · CLICK"
                value: "Remove"
                valueColor: root.urgent
                clickable: true
                onActivated: root.toggleMonitored(root.activeDevice)
              }

              InfoField {
                readonly property int mutedItemCount: root.alertPolicyRevision >= 0 ? root.warningIds(root.activeHost).length : 0
                readonly property bool hostMuted: root.alertPolicyRevision >= 0 && root.isHostMuted(root.activeHost)
                Layout.preferredWidth: Style.space(134)
                label: mutedItemCount > 0 ? `ALERTS · ${mutedItemCount} MUTED` : "HOST ALERTS · CLICK"
                value: hostMuted ? "Muted" : "Active"
                valueColor: hostMuted ? root.inkMuted : root.stateColor("pass")
                clickable: root.activeHost !== ""
                tooltipText: root.alertPolicyRevision >= 0 ? root.hostAlertPolicyTooltip(root.activeHost) : ""
                onActivated: root.toggleHostMute(root.activeHost)
              }
            }
          }

          // ==== PULSE VITALS DECK (CPU Arc + RAM Arc + Net/System Spark) =====
          RowLayout {
            id: vitalsRow
            width: parent.width
            spacing: Style.space(8)
            visible: root.activeDevice && root.activeDevice.online && root.activeDevice.supportsMetrics && root.hostInfo

            // 1) CPU Telemetry Card
            Rectangle {
              id: cpuCard
              readonly property var m: root.cpuMetric
              readonly property string mState: m ? String(m.state) : "unknown"
              readonly property bool mMuted: m ? (root.alertPolicyRevision >= 0 && root.isWarningMuted(root.activeHost, "cpu")) : false
              readonly property bool canMute: mMuted || mState === "warn" || mState === "fail"
              readonly property real gaugeVal: m ? (m.liveUtil !== null && m.liveUtil !== undefined ? m.liveUtil : m.value) : 0
              readonly property string gaugeText: m
                ? (m.liveUtil !== null && m.liveUtil !== undefined
                    ? Math.round(m.liveUtil * 100) + "%"
                    : Math.round(((m.rawLoadFrac !== undefined && isFinite(m.rawLoadFrac)) ? m.rawLoadFrac : m.value) * 100) + "%")
                : "--"

              Layout.fillWidth: true
              Layout.preferredHeight: Style.space(86)
              radius: Style.space(9)
              color: cpuMouse.containsMouse && canMute ? root.cardHover : root.card
              border.width: 1
              border.color: !mMuted && (mState === "warn" || mState === "fail") ? Util.alpha(root.stateColor(mState), 0.62) : root.cardEdge

              RowLayout {
                anchors.fill: parent
                anchors.margins: Style.space(6)
                spacing: Style.space(8)

                ArcGauge {
                  Layout.preferredWidth: Style.space(66)
                  Layout.preferredHeight: Style.space(74)
                  value: cpuCard.gaugeVal
                  centerText: cpuCard.gaugeText
                  label: cpuCard.m && cpuCard.m.liveUtil !== null ? "CPU" : "LOAD"
                  subText: root.hostInfo ? `${root.hostInfo.cpuCount} cores` : ""
                  warnAt: 0.70
                  failAt: 1.00
                  stateColor: root.stateColor(cpuCard.mState)
                  warnColor: root.statusColors.warn
                  failColor: root.statusColors.fail
                  ink: root.ink
                  inkDim: root.inkDim
                  fontFamily: root.fontFamily
                }

                ColumnLayout {
                  Layout.fillWidth: true
                  Layout.fillHeight: true
                  spacing: Style.space(4)

                  RowLayout {
                    Layout.fillWidth: true
                    Text {
                      textFormat: Text.PlainText
                      text: "CPU LOAD"
                      color: root.inkMuted
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.caption
                      font.bold: true
                      font.letterSpacing: 0.8
                    }
                    Item { Layout.fillWidth: true }
                    Text {
                      visible: root.hostInfo && typeof root.hostInfo.cpuTempC === "number" && isFinite(root.hostInfo.cpuTempC)
                      textFormat: Text.PlainText
                      text: root.hostInfo && typeof root.hostInfo.cpuTempC === "number" && isFinite(root.hostInfo.cpuTempC) ? `${root.hostInfo.cpuTempC.toFixed(0)}°C` : ""
                      color: root.hostInfo && typeof root.hostInfo.cpuTempC === "number" && root.hostInfo.cpuTempC >= 85 ? root.stateColor("warn") : root.inkDim
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.caption
                      font.bold: true
                    }
                    Rectangle {
                      visible: cpuCard.canMute
                      Layout.preferredWidth: cpuMuteLbl.implicitWidth + Style.space(8)
                      Layout.preferredHeight: Style.space(16)
                      radius: Style.space(4)
                      color: cpuCard.mMuted ? Util.alpha(root.ink, 0.08) : Util.alpha(root.stateColor(cpuCard.mState), 0.18)
                      border.width: 1
                      border.color: cpuCard.mMuted ? root.cardEdge : Util.alpha(root.stateColor(cpuCard.mState), 0.50)
                      Text {
                        id: cpuMuteLbl
                        anchors.centerIn: parent
                        textFormat: Text.PlainText
                        text: cpuCard.mMuted ? "MUTED" : "MUTE"
                        color: cpuCard.mMuted ? root.inkMuted : root.stateColor(cpuCard.mState)
                        font.family: root.fontFamily
                        font.pixelSize: Math.max(8, Style.font.caption - 1)
                        font.bold: true
                      }
                    }
                  }

                  Text {
                    textFormat: Text.PlainText
                    Layout.fillWidth: true
                    text: root.hostInfo
                      ? `1m ${root.hostInfo.load1.toFixed(2)} · 5m ${root.hostInfo.load5.toFixed(2)} · 15m ${root.hostInfo.load15.toFixed(2)}`
                      : ""
                    color: root.ink
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.bodySmall
                    font.bold: true
                    elide: Text.ElideRight
                  }

                  Sparkline {
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    Layout.minimumHeight: Style.space(22)
                    values: root.activeHistory.cpu
                    minVal: 0
                    maxVal: 1
                    strokeColor: root.stateColor(cpuCard.mState)
                    gridColor: root.rule
                  }
                }
              }

              MouseArea {
                id: cpuMouse
                anchors.fill: parent
                hoverEnabled: true
                acceptedButtons: cpuCard.canMute ? Qt.LeftButton : Qt.NoButton
                cursorShape: cpuCard.canMute ? Qt.PointingHandCursor : Qt.ArrowCursor
                onClicked: root.toggleWarningMute(root.activeHost, "cpu")

                PanelToolTip {
                  readonly property string sparkTip: root.sparklineTooltip("cpu", root.activeHistory.cpu, null, root.hostInfo ? root.hostInfo.psi : null)
                  visible: cpuMouse.containsMouse && (cpuCard.canMute || sparkTip !== "")
                  text: {
                    var parts = []
                    if (sparkTip !== "") parts.push(sparkTip)
                    if (cpuCard.canMute) parts.push(cpuCard.mMuted ? "CPU alert muted · click to unmute" : "Click to mute CPU alert for this host")
                    return parts.join("\n")
                  }
                }
              }
            }

            // 2) Memory Telemetry Card
            Rectangle {
              id: memCard
              readonly property var m: root.memMetric
              readonly property string mState: m ? String(m.state) : "unknown"
              readonly property bool mMuted: m ? (root.alertPolicyRevision >= 0 && root.isWarningMuted(root.activeHost, "mem")) : false
              readonly property bool canMute: mMuted || mState === "warn" || mState === "fail"
              readonly property real memVal: m ? m.value : 0

              Layout.fillWidth: true
              Layout.preferredHeight: Style.space(86)
              radius: Style.space(9)
              color: memMouse.containsMouse && canMute ? root.cardHover : root.card
              border.width: 1
              border.color: !mMuted && (mState === "warn" || mState === "fail") ? Util.alpha(root.stateColor(mState), 0.62) : root.cardEdge

              RowLayout {
                anchors.fill: parent
                anchors.margins: Style.space(6)
                spacing: Style.space(8)

                ArcGauge {
                  Layout.preferredWidth: Style.space(66)
                  Layout.preferredHeight: Style.space(74)
                  value: memCard.memVal
                  centerText: Math.round(memCard.memVal * 100) + "%"
                  label: "RAM"
                  subText: root.hostInfo ? root.formatBytes(root.hostInfo.memTotalBytes) : ""
                  warnAt: 0.75
                  failAt: 0.85
                  stateColor: root.stateColor(memCard.mState)
                  warnColor: root.statusColors.warn
                  failColor: root.statusColors.fail
                  ink: root.ink
                  inkDim: root.inkDim
                  fontFamily: root.fontFamily
                }

                ColumnLayout {
                  Layout.fillWidth: true
                  Layout.fillHeight: true
                  spacing: Style.space(4)

                  RowLayout {
                    Layout.fillWidth: true
                    Text {
                      textFormat: Text.PlainText
                      text: "MEMORY"
                      color: root.inkMuted
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.caption
                      font.bold: true
                      font.letterSpacing: 0.8
                    }
                    Item { Layout.fillWidth: true }
                    Text {
                      visible: root.hostInfo && root.hostInfo.swapUsedBytes > 0
                      textFormat: Text.PlainText
                      text: root.hostInfo ? `swap ${root.formatBytes(root.hostInfo.swapUsedBytes)}` : ""
                      color: root.inkDim
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.caption
                    }
                    Rectangle {
                      visible: memCard.canMute
                      Layout.preferredWidth: memMuteLbl.implicitWidth + Style.space(8)
                      Layout.preferredHeight: Style.space(16)
                      radius: Style.space(4)
                      color: memCard.mMuted ? Util.alpha(root.ink, 0.08) : Util.alpha(root.stateColor(memCard.mState), 0.18)
                      border.width: 1
                      border.color: memCard.mMuted ? root.cardEdge : Util.alpha(root.stateColor(memCard.mState), 0.50)
                      Text {
                        id: memMuteLbl
                        anchors.centerIn: parent
                        textFormat: Text.PlainText
                        text: memCard.mMuted ? "MUTED" : "MUTE"
                        color: memCard.mMuted ? root.inkMuted : root.stateColor(memCard.mState)
                        font.family: root.fontFamily
                        font.pixelSize: Math.max(8, Style.font.caption - 1)
                        font.bold: true
                      }
                    }
                  }

                  Text {
                    textFormat: Text.PlainText
                    Layout.fillWidth: true
                    text: root.hostInfo
                      ? `${root.formatBytes(root.hostInfo.memTotalBytes - root.hostInfo.memAvailableBytes)} / ${root.formatBytes(root.hostInfo.memTotalBytes)}`
                      : ""
                    color: root.ink
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.bodySmall
                    font.bold: true
                    elide: Text.ElideRight
                  }

                  Sparkline {
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    Layout.minimumHeight: Style.space(22)
                    values: root.activeHistory.mem
                    minVal: 0
                    maxVal: 1
                    strokeColor: root.stateColor(memCard.mState)
                    gridColor: root.rule
                  }
                }
              }

              MouseArea {
                id: memMouse
                anchors.fill: parent
                hoverEnabled: true
                acceptedButtons: memCard.canMute ? Qt.LeftButton : Qt.NoButton
                cursorShape: memCard.canMute ? Qt.PointingHandCursor : Qt.ArrowCursor
                onClicked: root.toggleWarningMute(root.activeHost, "mem")

                PanelToolTip {
                  readonly property string sparkTip: root.sparklineTooltip("mem", root.activeHistory.mem, null, root.hostInfo ? root.hostInfo.psi : null)
                  visible: memMouse.containsMouse && (memCard.canMute || sparkTip !== "")
                  text: {
                    var parts = []
                    if (sparkTip !== "") parts.push(sparkTip)
                    if (memCard.canMute) parts.push(memCard.mMuted ? "Memory alert muted · click to unmute" : "Click to mute memory alert for this host")
                    return parts.join("\n")
                  }
                }
              }
            }

            // 3) Network & System Health Card
            Rectangle {
              id: netSysCard
              readonly property var sm: root.systemdMetric
              readonly property bool smMuted: root.alertPolicyRevision >= 0 && root.isWarningMuted(root.activeHost, "systemd-failed")
              readonly property bool showSystemdPill: sm !== null || smMuted
              readonly property var keyExp: root.keyExpiryInfo(root.activeDevice)
              readonly property bool keyAlert: keyExp.state === "warn" || keyExp.state === "fail"
              readonly property bool keyMuted: root.alertPolicyRevision >= 0 && root.isWarningMuted(root.activeHost, "tailscale-key-expiry")
              readonly property bool showKeyPill: keyAlert || keyMuted
              readonly property var rm: root.rebootMetric
              readonly property bool rmMuted: root.alertPolicyRevision >= 0 && root.isWarningMuted(root.activeHost, "reboot-required")
              readonly property bool showRebootPill: rm !== null || rmMuted
              readonly property var pm: root.psiMetric
              readonly property bool pmMuted: root.alertPolicyRevision >= 0 && root.isWarningMuted(root.activeHost, "psi-pressure")
              readonly property bool showPsiPill: pm !== null || pmMuted
              readonly property string netCardAlertState: ((keyAlert && !keyMuted && keyExp.state === "fail") || (pm !== null && !pmMuted && pm.state === "fail"))
                ? "fail"
                : ((sm !== null && !smMuted) || (keyAlert && !keyMuted) || (rm !== null && !rmMuted) || (pm !== null && !pmMuted) ? "warn" : "")

              Layout.fillWidth: true
              Layout.preferredHeight: Style.space(86)
              radius: Style.space(9)
              color: root.card
              border.width: 1
              border.color: netCardAlertState !== "" ? Util.alpha(root.stateColor(netCardAlertState), 0.58) : root.cardEdge

              ColumnLayout {
                anchors.fill: parent
                anchors.margins: Style.space(6)
                spacing: Style.space(2)

                RowLayout {
                  Layout.fillWidth: true
                  spacing: Style.space(6)

                  Text {
                    textFormat: Text.PlainText
                    text: "NETWORK · SYSTEM"
                    color: root.inkMuted
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.caption
                    font.bold: true
                    font.letterSpacing: 0.8
                  }

                  Item { Layout.fillWidth: true }

                  Text {
                    textFormat: Text.PlainText
                    text: root.hostInfo ? `up ${root.formatUptime(root.hostInfo.uptimeSeconds)}` : ""
                    color: root.stateColor("pass")
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.caption
                    font.bold: true
                  }
                }

                Text {
                  textFormat: Text.PlainText
                  Layout.fillWidth: true
                  text: root.netMetric ? root.netMetric.detail : ""
                  color: root.ink
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.bodySmall
                  font.bold: true
                  elide: Text.ElideRight
                }

                Sparkline {
                  Layout.fillWidth: true
                  Layout.fillHeight: true
                  Layout.minimumHeight: Style.space(22)
                  values: root.activeHistory.rx
                  secondaryValues: root.activeHistory.tx
                  autoScale: true
                  emptyLabel: "awaiting rate sample"
                  tooltipText: root.sparklineTooltip("net", root.activeHistory.rx, root.activeHistory.tx, null)
                  strokeColor: root.stateColor("pass")
                  secondaryColor: Commons.Color.accent
                  gridColor: root.rule
                  fontFamily: root.fontFamily
                  mutedColor: root.inkMuted
                }

                // Systemd status & Tailscale key expiry pills (both independently muteable)
                RowLayout {
                  Layout.fillWidth: true
                  spacing: Style.space(5)

                  Rectangle {
                    visible: netSysCard.showSystemdPill
                    Layout.fillWidth: true
                    Layout.preferredHeight: Style.space(20)
                    radius: Style.space(5)
                    color: systemdMouse.containsMouse
                      ? Util.alpha(netSysCard.sm !== null ? root.stateColor("warn") : root.ink, 0.22)
                      : Util.alpha(netSysCard.sm !== null ? root.stateColor("warn") : root.ink, netSysCard.smMuted ? 0.08 : 0.16)
                    border.width: 1
                    border.color: netSysCard.smMuted ? root.cardEdge : Util.alpha(root.stateColor("warn"), 0.50)

                    RowLayout {
                      anchors.fill: parent
                      anchors.leftMargin: Style.space(6)
                      anchors.rightMargin: Style.space(6)
                      spacing: Style.space(4)

                      Text {
                        textFormat: Text.PlainText
                        Layout.fillWidth: true
                        text: netSysCard.sm ? root.displayMetricDetail(netSysCard.sm) : "systemd clean"
                        color: netSysCard.sm !== null ? root.stateColor("warn") : root.inkDim
                        font.family: root.fontFamily
                        font.pixelSize: Style.font.caption
                        font.bold: true
                        elide: Text.ElideRight
                      }

                      Text {
                        textFormat: Text.PlainText
                        text: netSysCard.smMuted ? "MUTED" : "MUTE"
                        color: netSysCard.smMuted ? root.inkMuted : root.stateColor("warn")
                        font.family: root.fontFamily
                        font.pixelSize: Math.max(8, Style.font.caption - 1)
                        font.bold: true
                      }
                    }

                    MouseArea {
                      id: systemdMouse
                      anchors.fill: parent
                      hoverEnabled: true
                      cursorShape: Qt.PointingHandCursor
                      onClicked: root.toggleWarningMute(root.activeHost, "systemd-failed")

                      PanelToolTip {
                        visible: systemdMouse.containsMouse
                        text: netSysCard.sm
                          ? root.displayMetricTooltip(netSysCard.sm) + (netSysCard.smMuted ? "\nMuted · click to unmute" : "\nClick to mute")
                          : "Systemd alert muted · click to unmute"
                      }
                    }
                  }

                  Rectangle {
                    id: keyPill
                    visible: netSysCard.showKeyPill
                    Layout.fillWidth: true
                    Layout.preferredHeight: Style.space(20)
                    radius: Style.space(5)
                    readonly property string pillState: netSysCard.keyAlert ? netSysCard.keyExp.state : "pass"
                    color: keyMouse.containsMouse
                      ? Util.alpha(netSysCard.keyAlert ? root.stateColor(pillState) : root.ink, 0.22)
                      : Util.alpha(netSysCard.keyAlert ? root.stateColor(pillState) : root.ink, netSysCard.keyMuted ? 0.08 : 0.16)
                    border.width: 1
                    border.color: netSysCard.keyMuted ? root.cardEdge : Util.alpha(root.stateColor(pillState), 0.55)

                    RowLayout {
                      anchors.fill: parent
                      anchors.leftMargin: Style.space(6)
                      anchors.rightMargin: Style.space(6)
                      spacing: Style.space(4)

                      Text {
                        textFormat: Text.PlainText
                        Layout.fillWidth: true
                        text: netSysCard.keyAlert ? netSysCard.keyExp.text : "Node key ok"
                        color: netSysCard.keyAlert ? root.stateColor(keyPill.pillState) : root.inkDim
                        font.family: root.fontFamily
                        font.pixelSize: Style.font.caption
                        font.bold: true
                        elide: Text.ElideRight
                      }

                      Text {
                        textFormat: Text.PlainText
                        text: netSysCard.keyMuted ? "MUTED" : "MUTE"
                        color: netSysCard.keyMuted ? root.inkMuted : root.stateColor(keyPill.pillState)
                        font.family: root.fontFamily
                        font.pixelSize: Math.max(8, Style.font.caption - 1)
                        font.bold: true
                      }
                    }

                    MouseArea {
                      id: keyMouse
                      anchors.fill: parent
                      hoverEnabled: true
                      cursorShape: Qt.PointingHandCursor
                      onClicked: root.toggleWarningMute(root.activeHost, "tailscale-key-expiry")

                      PanelToolTip {
                        visible: keyMouse.containsMouse
                        text: netSysCard.keyMuted
                          ? "Tailscale key expiry alert muted · click to unmute"
                          : "Tailscale node key expiry · click to mute"
                      }
                    }
                  }

                  Rectangle {
                    id: rebootPill
                    visible: netSysCard.showRebootPill
                    Layout.fillWidth: true
                    Layout.preferredHeight: Style.space(20)
                    radius: Style.space(5)
                    color: rebootMouse.containsMouse
                      ? Util.alpha(netSysCard.rm !== null ? root.stateColor("warn") : root.ink, 0.22)
                      : Util.alpha(netSysCard.rm !== null ? root.stateColor("warn") : root.ink, netSysCard.rmMuted ? 0.08 : 0.16)
                    border.width: 1
                    border.color: netSysCard.rmMuted ? root.cardEdge : Util.alpha(root.stateColor("warn"), 0.50)

                    RowLayout {
                      anchors.fill: parent
                      anchors.leftMargin: Style.space(6)
                      anchors.rightMargin: Style.space(6)
                      spacing: Style.space(4)

                      Text {
                        textFormat: Text.PlainText
                        Layout.fillWidth: true
                        text: netSysCard.rm !== null ? "Reboot required" : "No reboot needed"
                        color: netSysCard.rm !== null ? root.stateColor("warn") : root.inkDim
                        font.family: root.fontFamily
                        font.pixelSize: Style.font.caption
                        font.bold: true
                        elide: Text.ElideRight
                      }

                      Text {
                        textFormat: Text.PlainText
                        text: netSysCard.rmMuted ? "MUTED" : "MUTE"
                        color: netSysCard.rmMuted ? root.inkMuted : root.stateColor("warn")
                        font.family: root.fontFamily
                        font.pixelSize: Math.max(8, Style.font.caption - 1)
                        font.bold: true
                      }
                    }

                    MouseArea {
                      id: rebootMouse
                      anchors.fill: parent
                      hoverEnabled: true
                      cursorShape: Qt.PointingHandCursor
                      onClicked: root.toggleWarningMute(root.activeHost, "reboot-required")

                      PanelToolTip {
                        visible: rebootMouse.containsMouse
                        text: netSysCard.rmMuted
                          ? "Reboot-required alert muted · click to unmute"
                          : "/run/reboot-required is present on this host · click to mute"
                      }
                    }
                  }

                  Rectangle {
                    id: psiPill
                    visible: netSysCard.showPsiPill
                    Layout.fillWidth: true
                    Layout.preferredHeight: Style.space(20)
                    radius: Style.space(5)
                    readonly property string pillState: netSysCard.pm !== null ? netSysCard.pm.state : "warn"
                    color: psiMouse.containsMouse
                      ? Util.alpha(netSysCard.pm !== null ? root.stateColor(pillState) : root.ink, 0.22)
                      : Util.alpha(netSysCard.pm !== null ? root.stateColor(pillState) : root.ink, netSysCard.pmMuted ? 0.08 : 0.16)
                    border.width: 1
                    border.color: netSysCard.pmMuted ? root.cardEdge : Util.alpha(root.stateColor(pillState), 0.50)

                    RowLayout {
                      anchors.fill: parent
                      anchors.leftMargin: Style.space(6)
                      anchors.rightMargin: Style.space(6)
                      spacing: Style.space(4)

                      Text {
                        textFormat: Text.PlainText
                        Layout.fillWidth: true
                        text: netSysCard.pm !== null ? ("PSI " + netSysCard.pm.detail) : "PSI calm"
                        color: netSysCard.pm !== null ? root.stateColor(psiPill.pillState) : root.inkDim
                        font.family: root.fontFamily
                        font.pixelSize: Style.font.caption
                        font.bold: true
                        elide: Text.ElideRight
                      }

                      Text {
                        textFormat: Text.PlainText
                        text: netSysCard.pmMuted ? "MUTED" : "MUTE"
                        color: netSysCard.pmMuted ? root.inkMuted : root.stateColor(psiPill.pillState)
                        font.family: root.fontFamily
                        font.pixelSize: Math.max(8, Style.font.caption - 1)
                        font.bold: true
                      }
                    }

                    MouseArea {
                      id: psiMouse
                      anchors.fill: parent
                      hoverEnabled: true
                      cursorShape: Qt.PointingHandCursor
                      onClicked: root.toggleWarningMute(root.activeHost, "psi-pressure")

                      PanelToolTip {
                        visible: psiMouse.containsMouse
                        text: netSysCard.pm
                          ? netSysCard.pm.tooltip + (netSysCard.pmMuted ? "\nMuted · click to unmute" : "\nClick to mute")
                          : "PSI pressure alert muted · click to unmute"
                      }
                    }
                  }

                  Text {
                    visible: !netSysCard.showSystemdPill && !netSysCard.showKeyPill && !netSysCard.showRebootPill && !netSysCard.showPsiPill
                    textFormat: Text.PlainText
                    Layout.fillWidth: true
                    text: root.hostInfo && root.hostInfo.kernel ? `kernel ${root.hostInfo.kernel}` : (root.activeSource === "grafana" ? "Host metrics only" : "systemd clean")
                    color: root.inkDim
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.caption
                    elide: Text.ElideRight
                  }
                }
              }
            }
          }

          // ==== STORAGE POOLS STRIP (grouped btrfs + ZFS + local disks) ======
          Column {
            id: storageSection
            width: parent.width
            spacing: Style.space(4)
            visible: root.activeDevice && root.activeDevice.online && root.activeDevice.supportsMetrics && root.hostInfo && root.diskRows.length > 0

            PanelSectionHeader {
              id: storageHeader
              text: `STORAGE POOLS · ${root.diskRows.length}`
              foreground: root.ink
              fontFamily: root.fontFamily
            }

            // Adaptive in-place list: fits all storage pools without scrolling
            // whenever viewport allows; scrolls cleanly in place on dense hosts.
            Item {
              id: diskViewport
              width: parent.width
              height: contentColumn.diskViewportHeight
              clip: true

              Flickable {
                id: diskFlick
                anchors.fill: parent
                contentWidth: width
                contentHeight: diskFlow.implicitHeight + Style.space(3)
                boundsBehavior: Flickable.StopAtBounds
                interactive: contentHeight > height + 1

                WheelHandler {
                  onWheel: function(event) {
                    if (diskFlick.contentHeight > diskFlick.height + 1)
                      root.scrollFlickable(diskFlick, event, Style.space(58))
                    else
                      event.accepted = false
                  }
                }

                Flow {
                  id: diskFlow
                  width: diskFlick.width - (diskFlick.contentHeight > diskFlick.height + 1 ? Style.space(8) : 0)
                  spacing: Style.space(5)
                  readonly property int cols: width >= Style.space(840)
                    ? (root.diskRows.length > 8 ? 5 : 4)
                    : (width >= Style.space(520) ? 3 : 2)

                  Repeater {
                    model: root.diskRows

                    MetricTile {
                      required property var modelData
                      width: Math.floor((diskFlow.width - diskFlow.spacing * (diskFlow.cols - 1)) / diskFlow.cols)
                      metric: modelData
                      hostAlias: root.activeHost
                      allowMute: true
                    }
                  }
                }
              }

              Rectangle {
                visible: diskFlick.contentHeight > diskFlick.height + 1
                anchors.right: parent.right
                width: Style.space(4)
                radius: width / 2
                y: (diskFlick.contentY / Math.max(1, diskFlick.contentHeight)) * parent.height
                height: Math.max(Style.space(20), (diskFlick.height / Math.max(1, diskFlick.contentHeight)) * parent.height)
                color: Util.alpha(root.ink, 0.36)
              }
            }
          }

          // Loading placeholder for online Linux host with no cached snapshot yet
          Rectangle {
            id: noTelemetryCard
            readonly property bool noTelMuted: root.alertPolicyRevision >= 0 && root.isWarningMuted(root.activeHost, "no-telemetry")
            width: parent.width
            height: Style.space(58)
            radius: Style.space(10)
            color: noTelMouse.containsMouse ? root.cardHover : root.card
            border.width: 1
            border.color: !noTelMuted && root.startupSweepComplete ? Util.alpha(root.stateColor("warn"), 0.50) : root.cardEdge
            visible: root.activeDevice && root.activeDevice.online && root.activeDevice.supportsMetrics && !root.hostInfo

            RowLayout {
              anchors.fill: parent
              anchors.leftMargin: Style.space(14)
              anchors.rightMargin: Style.space(14)
              spacing: Style.space(10)

              Text {
                textFormat: Text.PlainText
                Layout.fillWidth: true
                text: root.refreshing
                  ? `Collecting telemetry from ${root.displayHostName(root.activeHost, root.activeDevice.name, root.activeDevice)}…`
                  : "Host telemetry is not available yet. Press r to scan."
                color: root.inkDim
                font.family: root.fontFamily
                font.pixelSize: Style.font.bodySmall
                elide: Text.ElideRight
              }

              Rectangle {
                visible: root.activeHost !== ""
                Layout.preferredWidth: noTelMuteTxt.implicitWidth + Style.space(12)
                Layout.preferredHeight: Style.space(22)
                radius: Style.space(5)
                color: noTelemetryCard.noTelMuted
                  ? Util.alpha(root.ink, 0.08)
                  : Util.alpha(root.stateColor("warn"), 0.16)
                border.width: 1
                border.color: noTelemetryCard.noTelMuted
                  ? root.cardEdge
                  : Util.alpha(root.stateColor("warn"), 0.55)

                Text {
                  id: noTelMuteTxt
                  anchors.centerIn: parent
                  textFormat: Text.PlainText
                  text: noTelemetryCard.noTelMuted ? "MUTED" : "MUTE"
                  color: noTelemetryCard.noTelMuted ? root.inkMuted : root.stateColor("warn")
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  font.bold: true
                }
              }
            }

            MouseArea {
              id: noTelMouse
              anchors.fill: parent
              hoverEnabled: true
              cursorShape: Qt.PointingHandCursor
              onClicked: root.toggleWarningMute(root.activeHost, "no-telemetry")

              PanelToolTip {
                visible: noTelMouse.containsMouse
                text: noTelemetryCard.noTelMuted
                  ? "Missing-telemetry alert muted · click to unmute"
                  : "Click to mute missing-telemetry alert for this host"
              }
            }
          }

          // ==== WORKLOADS DECK (Containers + Virtual Machines, in-place bounded) ====
          Column {
            id: workloadsSection
            width: parent.width
            spacing: Style.space(4)
            visible: root.activeDevice && (root.appContainers.length > 0 || root.virtualMachines.length > 0)

            // Header + runtime filter pills
            Item {
              id: workloadsHeader
              width: parent.width
              height: Style.space(22)

              PanelSectionHeader {
                anchors.left: parent.left
                anchors.verticalCenter: parent.verticalCenter
                text: {
                  var parts = []
                  if (root.appContainers.length > 0) parts.push(`CONTAINERS · ${root.appContainers.length}`)
                  if (root.virtualMachines.length > 0) parts.push(`VIRTUAL MACHINES · ${root.virtualMachines.length}`)
                  return parts.join("   |   ")
                }
                foreground: root.ink
                fontFamily: root.fontFamily
              }

              Row {
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                spacing: Style.space(4)
                visible: root.availableWorkloadFilters().length > 2

                Repeater {
                  model: root.availableWorkloadFilters()

                  Rectangle {
                    id: wfPill
                    required property var modelData
                    readonly property bool active: root.workloadFilter === modelData.key
                    readonly property bool attention: modelData.attention === true
                    width: wfRow.implicitWidth + Style.space(12)
                    height: Style.space(22)
                    radius: Style.space(5)
                    color: active
                      ? Util.alpha(attention ? root.stateColor("warn") : Commons.Color.accent, 0.22)
                      : (wfMouse.containsMouse ? root.cardHover : (attention ? Util.alpha(root.stateColor("warn"), 0.10) : root.card))
                    border.width: 1
                    border.color: active
                      ? (attention ? root.stateColor("warn") : Commons.Color.accent)
                      : (attention ? Util.alpha(root.stateColor("warn"), 0.55) : root.cardEdge)

                    Row {
                      id: wfRow
                      anchors.centerIn: parent
                      spacing: Style.space(4)

                      Text {
                        textFormat: Text.PlainText
                        text: wfPill.modelData.label
                        color: wfPill.active ? root.ink : root.inkDim
                        font.family: root.fontFamily
                        font.pixelSize: Style.font.caption
                        font.bold: wfPill.active
                      }

                      Text {
                        textFormat: Text.PlainText
                        text: String(wfPill.modelData.count)
                        color: wfPill.active ? Commons.Color.accent : root.inkMuted
                        font.family: root.fontFamily
                        font.pixelSize: Math.max(8, Style.font.caption - 1)
                        font.bold: true
                      }
                    }

                    MouseArea {
                      id: wfMouse
                      anchors.fill: parent
                      hoverEnabled: true
                      cursorShape: Qt.PointingHandCursor
                      onClicked: root.workloadFilter = wfPill.modelData.key
                    }
                  }
                }
              }
            }

            // Adaptive in-place workload viewport (always fits cleanly above
            // the footer so the very last row is always reachable on scroll).
            Item {
              id: workloadViewport
              width: parent.width
              height: contentColumn.workloadViewportHeight
              clip: true

              Flickable {
                id: workloadFlick
                anchors.fill: parent
                contentWidth: width
                contentHeight: workloadCol.implicitHeight + Style.space(3)
                boundsBehavior: Flickable.StopAtBounds
                interactive: contentHeight > height + 1

                WheelHandler {
                  onWheel: function(event) {
                    if (workloadFlick.contentHeight > workloadFlick.height + 1)
                      root.scrollFlickable(workloadFlick, event, Style.space(58))
                    else
                      event.accepted = false
                  }
                }

                Column {
                  id: workloadCol
                  width: workloadFlick.width - (workloadFlick.contentHeight > workloadFlick.height + 1 ? Style.space(8) : 0)
                  spacing: Style.space(6)

                  // Containers section (Docker, Podman, LXC)
                  Column {
                    width: parent.width
                    spacing: Style.space(4)
                    visible: root.filteredAppContainers.length > 0

                    PanelSectionHeader {
                      visible: root.filteredVirtualMachines.length > 0
                      text: `CONTAINERS · ${root.filteredAppContainers.length}`
                      foreground: root.inkDim
                      fontFamily: root.fontFamily
                    }

                    Flow {
                      id: containerFlow
                      width: parent.width
                      spacing: Style.space(5)
                      readonly property int columns: width >= Style.space(840)
                        ? (root.filteredAppContainers.length > 8 ? 5 : (root.filteredAppContainers.length > 6 ? 4 : 3))
                        : (width >= Style.space(540) ? 2 : 1)

                      Repeater {
                        model: root.filteredAppContainers

                        ContainerTile {
                          required property var modelData
                          width: Math.floor((containerFlow.width - containerFlow.spacing * (containerFlow.columns - 1)) / containerFlow.columns)
                          container: modelData
                        }
                      }
                    }
                  }

                  // Virtual Machines section (KVM/libvirt, Proxmox VE)
                  Column {
                    width: parent.width
                    spacing: Style.space(4)
                    visible: root.filteredVirtualMachines.length > 0

                    PanelSectionHeader {
                      visible: root.filteredAppContainers.length > 0
                      text: `VIRTUAL MACHINES · ${root.filteredVirtualMachines.length}`
                      foreground: root.inkDim
                      fontFamily: root.fontFamily
                    }

                    Flow {
                      id: vmFlow
                      width: parent.width
                      spacing: Style.space(5)
                      readonly property int columns: width >= Style.space(840)
                        ? (root.filteredVirtualMachines.length > 8 ? 5 : (root.filteredVirtualMachines.length > 6 ? 4 : 3))
                        : (width >= Style.space(540) ? 2 : 1)

                      Repeater {
                        model: root.filteredVirtualMachines

                        VmTile {
                          required property var modelData
                          width: Math.floor((vmFlow.width - vmFlow.spacing * (vmFlow.columns - 1)) / vmFlow.columns)
                          vm: modelData
                        }
                      }
                    }
                  }
                }
              }

              Rectangle {
                visible: workloadFlick.contentHeight > workloadFlick.height + 1
                anchors.right: parent.right
                width: Style.space(4)
                radius: width / 2
                y: (workloadFlick.contentY / Math.max(1, workloadFlick.contentHeight)) * parent.height
                height: Math.max(Style.space(20), (workloadFlick.height / Math.max(1, workloadFlick.contentHeight)) * parent.height)
                color: Util.alpha(root.ink, 0.36)
              }
            }
          }

          // ==== NON-LINUX / OFFLINE NODE INFO DECK ===========================
          Column {
            width: parent.width
            spacing: Style.space(6)
            visible: root.activeDevice && (!root.activeDevice.online || !root.activeDevice.supportsMetrics)

            PanelSectionHeader {
              text: "AVAILABLE TAILSCALE INFO"
              foreground: root.ink
              fontFamily: root.fontFamily
            }

            Flow {
              id: availableInfoFlow
              width: parent.width
              spacing: Style.space(6)
              readonly property int cols: width >= Style.space(660) ? 3 : 2

              Repeater {
                model: root.tailnetRows(root.activeDevice)

                MetricTile {
                  required property var modelData
                  width: Math.floor((availableInfoFlow.width - Style.space(6) * (availableInfoFlow.cols - 1)) / availableInfoFlow.cols)
                  metric: modelData
                  hostAlias: root.activeHost
                  allowMute: {
                    var id = String(modelData && modelData.id || "")
                    return id === "tailscale-key-expiry" || id === "tailscale-status" || id === "not-on-tailnet"
                  }
                }
              }
            }
          }

          // Empty monitored-fleet call-to-action
          Rectangle {
            visible: root.activeDevice === null
            width: parent.width
            height: Style.space(92)
            radius: Style.space(10)
            color: root.card
            border.width: 1
            border.color: root.cardEdge

            Column {
              anchors.centerIn: parent
              spacing: Style.space(6)

              Text {
                anchors.horizontalCenter: parent.horizontalCenter
                textFormat: Text.PlainText
                text: "No monitored nodes selected yet"
                color: root.ink
                font.family: root.fontFamily
                font.pixelSize: Style.font.body
                font.bold: true
              }

              Text {
                anchors.horizontalCenter: parent.horizontalCenter
                textFormat: Text.PlainText
                text: "Click + Nodes or open the Nodes tab to choose machines from your Tailscale network."
                color: root.inkDim
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
              }
            }
          }
        }

        // ==== TAB 2: FLEET TELEMETRY MATRIX ==================================
        FleetView {
          id: fleetView
          visible: root.activeTab === "fleet"
          width: parent.width
          host: root
          maxBodyHeight: contentColumn.tabBodyMaxHeight
        }

        // ==== TAB 3: TAILSCALE NODE MANAGER ==================================
        NodesView {
          id: nodesView
          visible: root.activeTab === "nodes"
          width: parent.width
          host: root
          maxBodyHeight: contentColumn.tabBodyMaxHeight
        }

        // ==== TAB 4: ABOUT & DIAGNOSTICS =====================================
        AboutView {
          id: aboutView
          visible: root.activeTab === "about"
          width: parent.width
          host: root
        }

        // ==== FOOTER BAR: Cadence + Snapshot Timestamp + About Links =========
        Item {
          id: footerBar
          width: parent.width
          height: Style.space(16)

          Text {
            textFormat: Text.PlainText
            anchors.left: parent.left
            anchors.right: aboutRow.left
            anchors.rightMargin: Style.space(12)
            anchors.verticalCenter: parent.verticalCenter
            text: !root.startupSweepComplete
              ? `${root.startupProgressText()} · ${root.sourceName(root.metricsSource)}`
              : (root.snapshot && root.snapshot.generatedAt && root.activeTab === "host" && root.activeDevice && root.activeDevice.supportsMetrics
                  ? `${root.activeSource === "grafana" ? "Grafana · host only" : "SSH"} · ${root.snapshot.error ? "Failed" : "Updated"} ${new Date(root.snapshot.generatedAt).toLocaleTimeString()}${root.refreshing && root.fetchHost === root.activeHost ? " · refreshing…" : ""} · cadence ${root.cadenceText(root.hostScanIntervalSec)} / ${root.cadenceText(root.tailnetScanIntervalSec)} / ${root.cadenceText(root.allHostsScanIntervalSec)}`
                  : `Cadence · host ${root.cadenceText(root.hostScanIntervalSec)} · tailnet ${root.cadenceText(root.tailnetScanIntervalSec)} · sweep ${root.cadenceText(root.allHostsScanIntervalSec)}`)
            color: root.inkMuted
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            elide: Text.ElideRight
          }

          Row {
            id: aboutRow
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            spacing: Style.space(6)

            Text {
              text: `${root.pluginName} ${root.pluginVersion}`
              textFormat: Text.PlainText
              color: root.inkMuted
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
            }

            Text {
              text: "·"
              textFormat: Text.PlainText
              color: root.inkMuted
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
            }

            AboutLink {
              label: "GitHub"
              url: root.repoUrl
            }

            Text {
              text: "·"
              textFormat: Text.PlainText
              color: root.inkMuted
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
            }

            AboutLink {
              label: "nixfred.com"
              url: root.authorUrl
            }
          }
        }
        }
      }

      // Safety-net outer scrollbar (only shown if a tiny screen physically
      // cannot fit the fixed cockpit chrome; hidden on normal displays).
      Rectangle {
        visible: panelFlick.contentHeight > panelFlick.height + 1
        anchors.right: parent.right
        width: Style.space(4)
        radius: width / 2
        y: (panelFlick.contentY / Math.max(1, panelFlick.contentHeight)) * parent.height
        height: Math.max(Style.space(24), (panelFlick.height / Math.max(1, panelFlick.contentHeight)) * parent.height)
        color: Util.alpha(root.ink, 0.36)
        z: 50
      }

      // Floating drag ghost for monitored host chips
      Rectangle {
        id: hostDragGhost
        visible: root.draggedHost !== ""
        readonly property point pointer: monitoredFlow.mapToItem(
          keyCatcher, root.dragPointerX, root.dragPointerY)
        x: pointer.x - width / 2
        y: pointer.y - height / 2
        width: Math.max(root.dragGhostWidth, dragGhostContent.implicitWidth + Style.space(20))
        height: Math.max(root.dragGhostHeight, dragGhostContent.implicitHeight + Style.space(10))
        radius: height / 2
        color: Util.alpha(Commons.Color.accent, 0.32)
        border.width: 2
        border.color: Commons.Color.accent
        rotation: -2
        scale: visible ? 1.06 : 0.96
        z: 200

        Behavior on scale { NumberAnimation { duration: root.animMs(80) } }

        Row {
          id: dragGhostContent
          anchors.centerIn: parent
          spacing: Style.space(5)

          Rectangle {
            anchors.verticalCenter: parent.verticalCenter
            width: Style.space(8)
            height: width
            radius: width / 2
            color: root.stateColor(root.hostIndicatorState(root.draggedHost))
          }

          Text {
            textFormat: Text.PlainText
            anchors.verticalCenter: parent.verticalCenter
            text: root.draggedHostName
            color: root.ink
            font.family: root.fontFamily
            font.pixelSize: Style.font.bodySmall
            font.bold: true
          }
        }
      }
    }
  }

  // ---- Processes & File Watchers (Bounded SplitParser streams only) -------
  Process {
    id: statusProcess
    stdout: SplitParser {
      splitMarker: ""
      onRead: function(chunk) {
        root.processOutput += chunk
        if (root.processOutput.length > root.maxBackendOutputChars) {
          root.processOutput = ""
          root.processError = "server-status output exceeded limit"
          statusProcess.signal(15)
          statusKillTimer.start()
        }
      }
    }
    stderr: SplitParser {
      splitMarker: ""
      onRead: function(chunk) {
        if (root.processError.length < root.maxBackendErrorChars)
          root.processError += chunk
      }
    }
    onExited: function(exitCode) {
      statusKillTimer.stop()
      var completedHost = root.fetchHost
      var generation = root.fetchGeneration
      var rawOut = root.processOutput
      var rawErr = root.processError.trim()
      root.processError = rawErr
      var storedOk = generation === root.sourceGeneration && rawOut !== "" && root.storeSnapshot(completedHost, rawOut)
      Qt.callLater(function() {
        if (typeof root === "undefined" || !root || typeof root.finishStartupHost !== "function") return
        if (generation !== root.sourceGeneration) {
          root.fetchHost = ""
          root.pump()
          return
        }
        if (exitCode !== 0 || rawOut === "" || !storedOk) {
          root.setHostFetchFailed(completedHost, true)
          if (completedHost === root.activeHost && (exitCode !== 0 || rawOut === ""))
            root.lastError = rawErr || ("server-status exited " + exitCode + " with no output")
        }
        root.finishStartupHost(completedHost)
        root.fetchHost = ""
        if (!root.startupSweepComplete && root.pendingHosts.length > 0 && root.sourceFor(completedHost) === "ssh")
          startupPaceTimer.restart()
        else
          root.pump()
      })
    }
  }

  // Locates the bun runtime once, before any backend spawn. /bin/sh always
  // exists, so the probe itself cannot fail to start.
  Process {
    id: runtimeProbe
    stdout: SplitParser {
      splitMarker: ""
      onRead: function(chunk) {
        if (root.runtimeProbeOutput.length < 4096) root.runtimeProbeOutput += chunk
      }
    }
    onExited: function(exitCode) {
      runtimeProbeKillTimer.stop()
      if (exitCode !== 0) {
        root.storeRuntimeProbe("")
        return
      }
      root.storeRuntimeProbe(root.runtimeProbeOutput)
    }
  }

  Timer {
    id: runtimeProbeKillTimer
    interval: 2000
    onTriggered: runtimeProbe.signal(9)
  }

  Process {
    id: snapshotCachePermissionsProcess
    command: ["/usr/bin/chmod", "600", root.snapshotCachePath]
  }

  FileView {
    id: selectionFile
    path: root.selectionPath
    watchChanges: true
    atomicWrites: true
    printErrors: false
    onLoaded: root.loadSelection(text())
    onLoadFailed: root.loadSelection("")
    onSaved: root.selectionSaveError = ""
    onSaveFailed: root.selectionSaveError = "Could not save alert settings to " + root.selectionPath
    onFileChanged: reload()
  }

  FileView {
    id: themeColorsFile
    path: root.themeColorsPath
    watchChanges: true
    printErrors: false
    onFileChanged: reload()
    onLoaded: root.themeColorValues = ThemePalette.parseColorsToml(text())
    onLoadFailed: root.themeColorValues = ({})
  }

  FileView {
    id: snapshotCacheFile
    path: root.selectionReady ? root.snapshotCachePath : ""
    atomicWrites: true
    printErrors: false
    onLoaded: root.loadSnapshotCache(text())
    onLoadFailed: root.loadSnapshotCache("")
  }

  Process {
    id: tailnetProcess
    stdout: SplitParser {
      splitMarker: ""
      onRead: function(chunk) {
        root.tailnetOutput += chunk
        if (root.tailnetOutput.length > root.maxBackendOutputChars) {
          root.tailnetOutput = ""
          root.tailnetProcessError = "tailscale discovery output exceeded limit"
          tailnetProcess.signal(15)
          tailnetKillTimer.start()
        }
      }
    }
    stderr: SplitParser {
      splitMarker: ""
      onRead: function(chunk) {
        if (root.tailnetProcessError.length < root.maxBackendErrorChars)
          root.tailnetProcessError += chunk
      }
    }
    onExited: function(exitCode) {
      tailnetKillTimer.stop()
      root.tailnetProcessError = root.tailnetProcessError.trim()
      if (root.tailnetOutput !== "") root.storeTailnet(root.tailnetOutput)
      root.tailnetRefreshing = false
      if (exitCode !== 0)
        root.tailnetError = root.tailnetProcessError || ("tailscale discovery exited " + exitCode + " with no output")
      if (!root.tailnetInitialScanComplete) {
        root.tailnetInitialScanComplete = true
        root.maybeStartStartupSweep()
      }
    }
  }

  // Only the selected host receives frequent telemetry while the panel is
  // open. Tailnet discovery and all-host sweeps run on independent cadences.
  Timer {
    interval: root.hostScanIntervalSec * 1000
    repeat: true
    running: root.opened
    onTriggered: root.refreshSelectedHost(true)
  }

  Timer {
    interval: root.tailnetScanIntervalSec * 1000
    repeat: true
    running: true
    triggeredOnStart: true
    onTriggered: root.refreshTailnet()
  }

  Timer {
    interval: root.allHostsScanIntervalSec * 1000
    repeat: true
    running: true
    onTriggered: root.refreshAllHosts()
  }

  Timer {
    id: copyReset
    interval: 1600
    onTriggered: root.copiedValue = ""
  }

  Timer {
    id: snapshotCacheWriteTimer
    interval: 500
    onTriggered: root.writeSnapshotCache()
  }

  Timer {
    id: snapshotCachePermissionsTimer
    interval: 1000
    onTriggered: if (!snapshotCachePermissionsProcess.running)
      snapshotCachePermissionsProcess.running = true
  }

  Timer {
    id: startupPaceTimer
    interval: 2000
    onTriggered: {
      stop()
      root.pump()
    }
  }

  Timer {
    id: statusKillTimer
    interval: 2000
    onTriggered: statusProcess.signal(9)
  }

  Timer {
    id: tailnetKillTimer
    interval: 2000
    onTriggered: tailnetProcess.signal(9)
  }

  // ---- Inline Cockpit Components ------------------------------------------
  component InfoField: Item {
    id: infoField
    required property string label
    required property string value
    property color valueColor: root.ink
    property bool clickable: false
    property string tooltipText: ""
    signal activated()
    implicitHeight: infoFieldContent.implicitHeight

    Column {
      id: infoFieldContent
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      spacing: Style.space(2)

      Text {
        textFormat: Text.PlainText
        width: parent.width
        text: infoField.label
        color: root.inkMuted
        font.family: root.fontFamily
        font.pixelSize: Math.max(9, Style.font.caption)
        font.bold: true
        font.letterSpacing: 0.6
        elide: Text.ElideRight
      }

      Text {
        textFormat: Text.PlainText
        width: parent.width
        text: infoField.value
        color: infoField.valueColor
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
        font.bold: true
        elide: Text.ElideRight
      }
    }

    MouseArea {
      id: infoMouse
      anchors.fill: parent
      hoverEnabled: infoField.tooltipText !== "" || infoField.clickable
      acceptedButtons: infoField.clickable ? Qt.LeftButton : Qt.NoButton
      cursorShape: infoField.clickable ? Qt.PointingHandCursor : Qt.ArrowCursor
      onClicked: infoField.activated()

      PanelToolTip {
        visible: infoMouse.containsMouse && infoField.tooltipText !== ""
        text: infoField.tooltipText
      }
    }
  }

  component MetricTile: Rectangle {
    id: metricTile
    required property var metric
    property string hostAlias: root.activeHost
    property bool allowMute: false
    readonly property bool muted: allowMute && root.alertPolicyRevision >= 0 && root.isWarningMuted(hostAlias, String(metric.id || ""))
    readonly property bool canToggleMute: allowMute && (muted || metric.state === "warn" || metric.state === "fail")
    // Muting changes alert policy only. The card keeps rendering the actual
    // state, value, detail, and capacity color so no host information is lost.
    readonly property string displayState: String(metric.state || "unknown")
    readonly property string tooltipText: {
      var base = root.displayMetricTooltip(metric)
      if (!canToggleMute) return base
      var hint = muted ? "Muted · click to unmute" : "Click to mute this alert"
      return base !== "" ? base + "\n" + hint : hint
    }
    implicitHeight: Style.space(41)
    radius: Style.space(7)
    color: metricHover.containsMouse ? root.cardHover : root.card
    border.width: 1
    border.color: !muted && (displayState === "warn" || displayState === "fail") && allowMute ? Util.alpha(root.stateColor(displayState), 0.58) : root.cardEdge

    Column {
      anchors.fill: parent
      anchors.margins: Style.space(5)
      spacing: Style.space(2)

      Row {
        width: parent.width
        spacing: Style.space(5)

        Rectangle {
          anchors.verticalCenter: parent.verticalCenter
          width: Style.space(7)
          height: width
          radius: width / 2
          color: root.stateColor(metricTile.displayState)
        }

        Text {
          textFormat: Text.PlainText
          width: Math.max(Style.space(40), parent.width
            - (metricPercent.visible ? metricPercent.implicitWidth + Style.space(5) : 0)
            - (muteAction.visible ? muteAction.implicitWidth + Style.space(5) : 0)
            - Style.space(14))
          text: root.displayMetricLabel(metricTile.metric)
          color: root.ink
          font.family: root.fontFamily
          font.pixelSize: Style.font.bodySmall
          font.bold: true
          elide: String(metricTile.metric && metricTile.metric.id || "").indexOf("disk-") === 0 ? Text.ElideMiddle : Text.ElideRight
        }

        Text {
          id: metricPercent
          textFormat: Text.PlainText
          visible: metricTile.metric.value > 0
          text: Math.round(metricTile.metric.value * 100) + "%"
          color: root.stateColor(metricTile.displayState)
          font.family: root.fontFamily
          font.pixelSize: Style.font.bodySmall
          font.bold: true
        }

        Text {
          id: muteAction
          textFormat: Text.PlainText
          visible: metricTile.canToggleMute
          text: metricTile.muted ? "MUTED" : "MUTE"
          color: metricTile.muted ? root.inkMuted : root.stateColor(metricTile.metric.state)
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          font.bold: true
        }
      }

      Text {
        textFormat: Text.PlainText
        width: parent.width
        text: root.displayMetricDetail(metricTile.metric)
        color: root.inkDim
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        elide: Text.ElideRight
      }

      Rectangle {
        width: parent.width
        visible: metricTile.metric.value > 0
        height: Style.space(3)
        radius: height / 2
        color: Util.alpha(root.ink, 0.09)

        Rectangle {
          anchors.left: parent.left
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          width: parent.width * Math.min(1, metricTile.metric.value)
          radius: parent.radius
          color: root.stateColor(metricTile.displayState)
        }
      }
    }

    MouseArea {
      id: metricHover
      anchors.fill: parent
      hoverEnabled: true
      acceptedButtons: metricTile.canToggleMute ? Qt.LeftButton : Qt.NoButton
      cursorShape: metricTile.canToggleMute ? Qt.PointingHandCursor : Qt.ArrowCursor
      onClicked: root.toggleWarningMute(metricTile.hostAlias, String(metricTile.metric.id || ""))

      PanelToolTip {
        visible: metricHover.containsMouse && metricTile.tooltipText !== ""
        text: metricTile.tooltipText
      }
    }
  }

  component AboutLink: Text {
    id: aboutLink
    required property string label
    required property string url

    text: label
    textFormat: Text.PlainText
    color: linkHover.containsMouse ? Commons.Color.accent : root.inkMuted
    font.family: root.fontFamily
    font.pixelSize: Style.font.caption
    font.underline: linkHover.containsMouse

    MouseArea {
      id: linkHover
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onClicked: root.openUrl(aboutLink.url)

      PanelToolTip {
        visible: linkHover.containsMouse
        text: aboutLink.url
      }
    }
  }

  component ContainerTile: Rectangle {
    id: containerTile
    required property var container
    readonly property string healthState: root.containerState(container)
    readonly property string warningId: root.containerWarningId(container)
    readonly property bool muted: root.alertPolicyRevision >= 0 && root.isWarningMuted(root.activeHost, warningId)
    readonly property bool patternMuted: root.alertPolicyRevision >= 0 && root.isPatternMuted(root.activeHost, warningId)
    readonly property bool canToggleMute: muted || healthState === "warn" || healthState === "fail"
    readonly property string displayState: healthState
    readonly property string tipText: {
      var base = root.containerTooltip(container)
      if (!canToggleMute) return base
      var hint = patternMuted
        ? "Muted by prefix pattern in selection file (press E to edit)"
        : (muted ? "Muted · click to unmute" : "Click to mute this alert")
      return base !== "" ? base + "\n" + hint : hint
    }

    implicitHeight: Style.space(40)
    radius: Style.space(7)
    color: containerMouse.containsMouse ? root.cardHover : root.card
    border.width: 1
    border.color: !muted && (displayState === "warn" || displayState === "fail") ? Util.alpha(root.stateColor(displayState), 0.58) : root.cardEdge
    opacity: healthState === "idle" ? 0.72 : 1.0

    RowLayout {
      anchors.fill: parent
      anchors.margins: Style.space(5)
      spacing: Style.space(6)

      Rectangle {
        Layout.preferredWidth: Style.space(9)
        Layout.preferredHeight: Style.space(9)
        radius: width / 2
        color: root.stateColor(containerTile.displayState)
      }

      ColumnLayout {
        Layout.fillWidth: true
        spacing: Style.space(2)

        RowLayout {
          Layout.fillWidth: true
          spacing: Style.space(5)

          Text {
            textFormat: Text.PlainText
            Layout.fillWidth: true
            text: root.displayContainerName(containerTile.container)
            color: root.ink
            font.family: root.fontFamily
            font.pixelSize: Style.font.bodySmall
            font.bold: true
            elide: Text.ElideRight
          }

          Rectangle {
            Layout.preferredHeight: Style.space(14)
            Layout.preferredWidth: rtBadgeTxt.implicitWidth + Style.space(8)
            radius: Style.space(3)
            color: Util.alpha(root.ink, 0.08)

            Text {
              id: rtBadgeTxt
              anchors.centerIn: parent
              textFormat: Text.PlainText
              text: root.runtimeBadgeLabel(containerTile.container)
              color: root.inkMuted
              font.family: root.fontFamily
              font.pixelSize: Math.max(8, Style.font.caption - 1)
              font.bold: true
            }
          }
        }

        Text {
          textFormat: Text.PlainText
          Layout.fillWidth: true
          text: root.containerDetail(containerTile.container)
          color: root.inkDim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          elide: Text.ElideRight
        }
      }

      Text {
        textFormat: Text.PlainText
        visible: containerTile.canToggleMute || (containerTile.container.memPercent !== null && containerTile.container.memPercent !== undefined)
        text: containerTile.muted
          ? "MUTED"
          : (containerTile.canToggleMute ? "MUTE" : Math.round(containerTile.container.memPercent) + "%")
        color: containerTile.muted ? root.inkMuted : root.stateColor(containerTile.displayState)
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        font.bold: true
      }
    }

    MouseArea {
      id: containerMouse
      anchors.fill: parent
      hoverEnabled: true
      acceptedButtons: containerTile.canToggleMute ? Qt.LeftButton : Qt.NoButton
      cursorShape: containerTile.canToggleMute ? Qt.PointingHandCursor : Qt.ArrowCursor
      onClicked: root.toggleWarningMute(root.activeHost, containerTile.warningId)

      PanelToolTip {
        visible: containerMouse.containsMouse && containerTile.tipText !== ""
        text: containerTile.tipText
      }
    }
  }

  component VmTile: Rectangle {
    id: vmTile
    required property var vm
    readonly property string healthState: root.containerState(vm)
    readonly property string warningId: root.containerWarningId(vm)
    readonly property bool muted: root.alertPolicyRevision >= 0 && root.isWarningMuted(root.activeHost, warningId)
    readonly property bool patternMuted: root.alertPolicyRevision >= 0 && root.isPatternMuted(root.activeHost, warningId)
    readonly property bool canToggleMute: muted || healthState === "warn" || healthState === "fail"
    readonly property string displayState: healthState
    readonly property string tipText: {
      var base = root.containerTooltip(vm)
      if (!canToggleMute) return base
      var hint = patternMuted
        ? "Muted by prefix pattern in selection file (press E to edit)"
        : (muted ? "Muted · click to unmute" : "Click to mute this alert")
      return base !== "" ? base + "\n" + hint : hint
    }

    implicitHeight: Style.space(40)
    radius: Style.space(7)
    color: vmMouse.containsMouse ? root.cardHover : root.card
    border.width: 1
    border.color: !muted && (displayState === "warn" || displayState === "fail") ? Util.alpha(root.stateColor(displayState), 0.58) : root.cardEdge
    opacity: healthState === "idle" ? 0.72 : 1.0

    RowLayout {
      anchors.fill: parent
      anchors.margins: Style.space(5)
      spacing: Style.space(6)

      Rectangle {
        Layout.preferredWidth: Style.space(9)
        Layout.preferredHeight: Style.space(9)
        radius: width / 2
        color: root.stateColor(vmTile.displayState)
      }

      ColumnLayout {
        Layout.fillWidth: true
        spacing: Style.space(2)

        RowLayout {
          Layout.fillWidth: true
          spacing: Style.space(5)

          Text {
            textFormat: Text.PlainText
            Layout.fillWidth: true
            text: root.displayContainerName(vmTile.vm)
            color: root.ink
            font.family: root.fontFamily
            font.pixelSize: Style.font.bodySmall
            font.bold: true
            elide: Text.ElideRight
          }

          Rectangle {
            Layout.preferredHeight: Style.space(14)
            Layout.preferredWidth: vmRtTxt.implicitWidth + Style.space(8)
            radius: Style.space(3)
            color: Util.alpha(root.ink, 0.08)

            Text {
              id: vmRtTxt
              anchors.centerIn: parent
              textFormat: Text.PlainText
              text: root.runtimeBadgeLabel(vmTile.vm)
              color: root.inkMuted
              font.family: root.fontFamily
              font.pixelSize: Math.max(8, Style.font.caption - 1)
              font.bold: true
            }
          }
        }

        Text {
          textFormat: Text.PlainText
          Layout.fillWidth: true
          text: root.vmDetail(vmTile.vm)
          color: root.inkDim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          elide: Text.ElideRight
        }
      }

      Text {
        textFormat: Text.PlainText
        visible: vmTile.canToggleMute || (vmTile.vm.memPercent !== null && vmTile.vm.memPercent !== undefined)
        text: vmTile.muted
          ? "MUTED"
          : (vmTile.canToggleMute ? "MUTE" : Math.round(vmTile.vm.memPercent) + "%")
        color: vmTile.muted ? root.inkMuted : root.stateColor(vmTile.displayState)
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        font.bold: true
      }
    }

    MouseArea {
      id: vmMouse
      anchors.fill: parent
      hoverEnabled: true
      acceptedButtons: vmTile.canToggleMute ? Qt.LeftButton : Qt.NoButton
      cursorShape: vmTile.canToggleMute ? Qt.PointingHandCursor : Qt.ArrowCursor
      onClicked: root.toggleWarningMute(root.activeHost, vmTile.warningId)

      PanelToolTip {
        visible: vmMouse.containsMouse && vmTile.tipText !== ""
        text: vmTile.tipText
      }
    }
  }
}
