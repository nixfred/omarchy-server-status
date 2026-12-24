import { describe, expect, test } from "bun:test";
import { readFileSync, readdirSync } from "node:fs";
import {
  REMOTE_SCRIPT,
  groupDisksBySource,
  parseContainers,
  parseDiskRows,
  parseHost,
  parseSize,
  parseStorageHealth,
  splitSections,
} from "../backend/collect";
import { deviceKind, parseTailnetStatus } from "../backend/tailnet";

const SAMPLE = `@@HOST@@
demo-app-01
4
0.35 0.20 0.19 1/523 12345
563122.33 2100000.00
@@MEM@@
Mem:      7789748224  2670592000   245760000    41943040  4873356224  5119148032
Swap:     2147479552   536870912  1610608640
@@DISK@@
/dev/vda1 ext4 /               126692061184  21474836480 100086840320
efivarfs efivarfs /sys/firmware/efi/efivars 262144 212992 49152
/dev/vdb1 ext4 /lhcos-data  281474976710656            0 281474976710656
@@NET@@
    lo: 8000000    100    0    0    0     0          0         0  8000000    100    0    0    0     0       0          0
  eth0: 18579456000 200000    0    0    0     0          0         0 1073741824 150000    0    0    0     0       0          0
tailscale0: 52428800   9000    0    0    0     0          0         0 31457280   8000    0    0    0     0       0          0
docker0: 999999999   500    0    0    0     0          0         0 999999999   500    0    0    0     0       0          0
@@DOCKER_PS@@
{"Names":"web-1","Image":"example/web:sha-abc","Status":"Up 6 days (healthy)","State":"running"}
{"Names":"redis-1","Image":"redis:8.10-alpine","Status":"Up 6 days (healthy)","State":"running"}
@@DOCKER_STATS@@
{"Name":"web-1","CPUPerc":"9.39%","MemUsage":"1.254GiB / 4GiB","MemPerc":"31.34%","NetIO":"1.2GB / 300MB","BlockIO":"10MB / 5MB","PIDs":"58"}
{"Name":"redis-1","CPUPerc":"0.20%","MemUsage":"4.2MiB / 512MiB","MemPerc":"0.82%","NetIO":"100MB / 90MB","BlockIO":"1MB / 0B","PIDs":"6"}
@@DOCKER_INSPECT@@
{"Name":"/web-1","Restarts":0,"StartedAt":"2026-08-13T02:00:00Z","Status":"running","OOM":false,"Health":"healthy"}
{"Name":"/redis-1","Restarts":2,"StartedAt":"2026-08-13T02:00:00Z","Status":"running","OOM":false,"Health":"healthy"}
@@END@@
`;

describe("SSH command construction", () => {
  test("terminates SSH options before the host supplied by discovery or settings", async () => {
    const collect = await import("../backend/collect");
    const commandForHost = (collect as Record<string, unknown>).sshCommandForHost;
    expect(typeof commandForHost).toBe("function");
    if (typeof commandForHost !== "function") return;
    expect(commandForHost("-oProxyCommand=touch /tmp/should-not-run")).toEqual([
      "ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "--",
      "-oProxyCommand=touch /tmp/should-not-run",
    ]);
  });

  test("excludes read-only ISO mounts from disk capacity alerts", () => {
    expect(REMOTE_SCRIPT).toContain("-x iso9660");
  });

  test("keeps the remote script alive under zsh login shells", () => {
    // zsh aborts a script on an unmatched glob ("no matches found"), which cut
    // off memory, network, disk and container sections on zsh hosts, and skips
    // POSIX word-splitting on $DF_ARGS / $bin / $ids unless emulating sh.
    expect(REMOTE_SCRIPT).toContain("emulate sh 2>/dev/null || true");
    expect(REMOTE_SCRIPT).toContain("ls -d /sys/class/hwmon/hwmon*");
  });

  test("collects docker and podman independently and lists libvirt domains", () => {
    expect(REMOTE_SCRIPT).toContain("sudo -n docker version");
    expect(REMOTE_SCRIPT).toContain("sudo -n podman version");
    expect(REMOTE_SCRIPT).toContain("dump_engine \"$DOCKER\" DOCKER");
    expect(REMOTE_SCRIPT).toContain("dump_engine \"$PODMAN\" PODMAN");
    expect(REMOTE_SCRIPT).toContain("grep -qi podman");
    expect(REMOTE_SCRIPT).toContain("@@KVM@@");
    expect(REMOTE_SCRIPT).toContain("domstats --state --balloon --vcpu");
    expect(REMOTE_SCRIPT).toContain("qemu:///system");
    expect(REMOTE_SCRIPT).toContain("qemu:///session");
  });
});

describe("splitSections", () => {
  test("splits marker-delimited sections", () => {
    const sections = splitSections(SAMPLE);
    expect([...sections.keys()]).toEqual([
      "HOST",
      "MEM",
      "DISK",
      "NET",
      "DOCKER_PS",
      "DOCKER_STATS",
      "DOCKER_INSPECT",
    ]);
    expect(sections.get("DOCKER_PS")?.length).toBe(2);
  });
});

describe("parseHost", () => {
  const host = parseHost(splitSections(SAMPLE));

  test("reads hostname, cpu, load, uptime", () => {
    expect(host?.hostname).toBe("demo-app-01");
    expect(host?.cpuCount).toBe(4);
    expect(host?.load1).toBe(0.35);
    expect(host?.uptimeSeconds).toBe(563122);
  });

  test("reads memory and swap", () => {
    expect(host?.memTotalBytes).toBe(7789748224);
    expect(host?.memUsedBytes).toBe(2670592000);
    expect(host?.memAvailableBytes).toBe(5119148032);
    expect(host?.swapUsedBytes).toBe(536870912);
  });

  test("keeps real disks and drops pseudo COS mounts", () => {
    expect(host?.disks.length).toBe(1);
    expect(host?.disks[0].mount).toBe("/");
  });

  test("reports df source and type alongside each disk", () => {
    expect(host?.disks[0].source).toBe("/dev/vda1");
    expect(host?.disks[0].fstype).toBe("ext4");
    expect(host?.disks[0].sharedMounts).toEqual([]);
  });

  test("sums physical interfaces only", () => {
    // lo, docker0 excluded; eth0 + tailscale0 included
    expect(host?.netRxBytes).toBe(18579456000 + 52428800);
    expect(host?.netTxBytes).toBe(1073741824 + 31457280);
  });
});

describe("parseContainers", () => {
  const containers = parseContainers(splitSections(SAMPLE));

  test("joins ps, stats, and inspect by name", () => {
    expect(containers.length).toBe(2);
    const web = containers.find((c) => c.name === "web-1");
    expect(web?.health).toBe("healthy");
    expect(web?.cpuPercent).toBe(9.39);
    expect(web?.memUsageBytes).toBe(parseSize("1.254GiB"));
    expect(web?.memLimitBytes).toBe(4 * 1024 ** 3);
    expect(web?.memPercent).toBe(31.3);
    const redis = containers.find((c) => c.name === "redis-1");
    expect(redis?.restarts).toBe(2);
    expect(web?.runtime).toBe("docker");
  });
});

const PODMAN_SAMPLE = `@@HOST@@
omarchy
4
0.10 0.10 0.10 1/200 1
100 0
@@MEM@@
Mem:      1 1 1 1 1 1
Swap:     1 0 1
@@DISK@@
/dev/sda1 ext4 / 1 1 1
@@NET@@
    lo: 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0
@@PODMAN_PS@@
{"Names":["openclaw"],"Image":"ghcr.io/openclaw/openclaw:latest","Status":"","State":"running"}
{"Names":["hermes"],"Image":"docker.io/nousresearch/hermes-agent:latest","Status":"","State":"running"}
@@PODMAN_STATS@@
{"Name":"openclaw","CPU":1.95,"MemUsage":600338432,"MemLimit":4294967296,"MemPerc":13.97,"PIDs":13}
{"Name":"hermes","CPU":2.24,"MemUsage":440020992,"MemLimit":4294967296,"MemPerc":10.25,"PIDs":39}
@@PODMAN_INSPECT@@
{"Name":"openclaw","Restarts":0,"StartedAt":"2026-09-09T09:55:09Z","Status":"running","OOM":false,"Health":"none"}
{"Name":"hermes","Restarts":1,"StartedAt":"2026-09-09T09:55:10Z","Status":"running","OOM":false,"Health":"none"}
@@END@@
`;

describe("parseContainers podman JSON", () => {
  const containers = parseContainers(splitSections(PODMAN_SAMPLE));

  test("reads array Names and numeric stats from podman --format json", () => {
    expect(containers.length).toBe(2);
    const openclaw = containers.find((c) => c.name === "openclaw");
    expect(openclaw?.state).toBe("running");
    expect(openclaw?.cpuPercent).toBe(2.0);
    expect(openclaw?.memUsageBytes).toBe(600338432);
    expect(openclaw?.memLimitBytes).toBe(4294967296);
    expect(openclaw?.memPercent).toBe(14.0);
    expect(openclaw?.pids).toBe(13);
    const hermes = containers.find((c) => c.name === "hermes");
    expect(hermes?.restarts).toBe(1);
    expect(hermes?.cpuPercent).toBe(2.2);
    expect(openclaw?.runtime).toBe("podman");
  });
});

const BOTH_AND_KVM_SAMPLE = `@@HOST@@
lab
2
0 0 0 1/1 1
1 0
@@MEM@@
Mem: 1 1 1 1 1 1
Swap: 1 0 1
@@DISK@@
/dev/sda1 ext4 / 1 1 1
@@NET@@
    lo: 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0
@@DOCKER_PS@@
{"Names":"web-1","Image":"example/web:1","Status":"Up","State":"running"}
@@DOCKER_STATS@@
{"Name":"web-1","CPUPerc":"1.00%","MemUsage":"10MiB / 100MiB","MemPerc":"10.00%","PIDs":"2"}
@@DOCKER_INSPECT@@
{"Name":"/web-1","Restarts":0,"StartedAt":"2026-09-09T00:00:00Z","Status":"running","OOM":false,"Health":"none"}
@@PODMAN_PS@@
{"Names":["openclaw"],"Image":"ghcr.io/openclaw/openclaw:latest","Status":"","State":"running"}
@@PODMAN_STATS@@
{"Name":"openclaw","CPU":1.5,"MemUsage":1000,"MemLimit":2000,"MemPerc":50,"PIDs":3}
@@PODMAN_INSPECT@@
{"Name":"openclaw","Restarts":0,"StartedAt":"2026-09-09T00:00:00Z","Status":"running","OOM":false,"Health":"none"}
@@KVM@@
{"Name":"win10","State":"running","Cpus":4,"MaxMemKib":8388608,"UsedMemKib":4194304,"Uri":"qemu:///system"}
{"Name":"debian","State":"shut off","Cpus":2,"MaxMemKib":2097152,"UsedMemKib":0,"Uri":"qemu:///session"}
@@END@@
`;

describe("parseContainers mixed docker, podman, and kvm", () => {
  const containers = parseContainers(splitSections(BOTH_AND_KVM_SAMPLE));

  test("keeps docker and podman rows instead of picking one engine", () => {
    expect(containers.map((c) => `${c.runtime}:${c.name}`).sort()).toEqual([
      "docker:web-1",
      "kvm:debian",
      "kvm:win10",
      "podman:openclaw",
    ]);
  });

  test("maps libvirt domains onto the same card model", () => {
    const win = containers.find((c) => c.name === "win10");
    expect(win?.runtime).toBe("kvm");
    expect(win?.state).toBe("running");
    expect(win?.memUsageBytes).toBe(4194304 * 1024);
    expect(win?.memLimitBytes).toBe(8388608 * 1024);
    expect(win?.memPercent).toBe(50);
    const debian = containers.find((c) => c.name === "debian");
    expect(debian?.state).toBe("exited");
  });
});

const DOMSTATS_KVM_SAMPLE = `@@HOST@@
lab
2
0 0 0 1/1 1
1 0
@@MEM@@
Mem: 1 1 1 1 1 1
Swap: 1 0 1
@@DISK@@
/dev/sda1 ext4 / 1 1 1
@@NET@@
    lo: 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0
@@KVM@@
URI: qemu:///system
Domain: 'win10'
  state.state=1
  state.reason=1
  balloon.current=4194304
  balloon.maximum=8388608
  vcpu.current=4
  vcpu.maximum=4
Domain: 'debian'
  state.state=5
  state.reason=2
  balloon.maximum=2097152
  vcpu.current=2
Domain: 'win10'
  state.state=1
  balloon.current=4194304
  balloon.maximum=8388608
@@END@@
`;

describe("parseContainers batched virsh domstats", () => {
  const containers = parseContainers(splitSections(DOMSTATS_KVM_SAMPLE));

  test("parses domain stats and deduplicates by domain name", () => {
    expect(containers.map((c) => `${c.runtime}:${c.name}`).sort()).toEqual([
      "kvm:debian",
      "kvm:win10",
    ]);
  });

  test("maps domstats fields onto container card model", () => {
    const win = containers.find((c) => c.name === "win10");
    expect(win?.runtime).toBe("kvm");
    expect(win?.state).toBe("running");
    expect(win?.status).toBe("running");
    expect(win?.image).toBe("kvm qemu:///system");
    expect(win?.memUsageBytes).toBe(4194304 * 1024);
    expect(win?.memLimitBytes).toBe(8388608 * 1024);
    expect(win?.memPercent).toBe(50);
    const debian = containers.find((c) => c.name === "debian");
    expect(debian?.runtime).toBe("kvm");
    expect(debian?.state).toBe("exited");
    expect(debian?.status).toBe("shut off");
  });
});

describe("parseSize", () => {
  test("handles binary and decimal units", () => {
    expect(parseSize("512MiB")).toBe(512 * 1024 ** 2);
    expect(parseSize("1.5GB")).toBe(1_500_000_000);
    expect(parseSize("bogus")).toBe(null);
  });
});

describe("parseTailnetStatus", () => {
  const snapshot = parseTailnetStatus(JSON.stringify({
    BackendState: "Running",
    Self: {
      ID: "self-1", HostName: "server-one", DNSName: "server-one.example.ts.net.", OS: "linux",
      Online: true, TailscaleIPs: ["100.64.0.1"], Tags: ["tag:server"],
    },
    Peer: {
      ios: {
        ID: "ios-1", HostName: "localhost", DNSName: "iphone.example.ts.net.", OS: "iOS",
        Online: false, LastSeen: "2026-08-20T12:00:00Z", TailscaleIPs: ["100.64.0.2"],
      },
      mac: {
        ID: "mac-1", HostName: "laptop-one", DNSName: "laptop-one.example.ts.net.", OS: "macOS",
        Online: true, TailscaleIPs: ["100.64.0.3"],
      },
    },
  }));

  test("keeps self and offline peers clickable in the discovery model", () => {
    expect(snapshot.devices.map((device) => device.id)).toEqual(["self-1", "ios-1", "mac-1"]);
    expect(snapshot.devices.find((device) => device.id === "ios-1")?.online).toBe(false);
  });

  test("uses MagicDNS for generic mobile hostnames", () => {
    const iphone = snapshot.devices.find((device) => device.id === "ios-1");
    expect(iphone?.name).toBe("iphone");
    expect(iphone?.sshHost).toBe("iphone.example.ts.net");
    expect(iphone?.supportsMetrics).toBe(false);
  });

  test("classifies host types and Linux metric support", () => {
    expect(snapshot.devices[0].kind).toBe("Linux server");
    expect(snapshot.devices[0].supportsMetrics).toBe(true);
    expect(deviceKind("android", [])).toBe("Android device");
  });
});

describe("Panel.qml delayed callbacks", () => {
  const panel = readFileSync(new URL("../Panel.qml", import.meta.url), "utf8");

  test("does not defer unbound QML methods across plugin teardown", () => {
    expect(panel).not.toMatch(/Qt\.callLater\(\s*(?:refreshSelectedHost|refreshTailnetIfStale|root\.openTerminal)\s*\)/);
  });

  test("terminates SSH options before interactive terminal hosts", () => {
    const terminalCommand = panel.match(/function terminalCommand\([^)]*\)\s*\{[\s\S]*?\n  \}/)?.[0] || "";
    const openBtop = panel.match(/function openBtop\(\)\s*\{[\s\S]*?\n  \}/)?.[0] || "";
    expect(terminalCommand).toContain('"ssh", "-t", "--", host');
    expect(openBtop).toContain('terminalCommand(activeHost, ["btop || htop || top"])');
  });

  test("left-click selects machine chips and right-click opens SSH", () => {
    const openTerminalFor = panel.match(/function openTerminalFor\([^)]*\)\s*\{[\s\S]*?\n  \}/)?.[0] || "";
    expect(openTerminalFor).toContain("Quickshell.execDetached(terminalCommand(host, []))");
    expect(openTerminalFor).not.toContain("launchInNewWorkspace");
    expect(panel).toContain('text: "MACHINES · LEFT-CLICK TO INSPECT · RIGHT-CLICK TO SSH"');
    expect(panel).toContain("root.selectDevice(parent.modelData)");
    expect(panel).toContain("root.openTerminalFor(parent.target, parent.modelData)");
    expect(panel).not.toContain("id: chipSshAction");
  });

  test("alerts on the 5-minute load average, not the sampling-window spike", () => {
    // The plugin's own SSH connection spikes the remote run queue (PAM session
    // hooks and update-motd.d scripts firing alongside our docker queries), so
    // load1 read during a refresh reports a critical alert on an idle host.
    // That burst recurs on every refresh, so the averaging window — not a
    // debounce — is what rejects it.
    const hostRows = panel.match(/function hostRows\([^)]*\)\s*\{[\s\S]*?\n  \}/)?.[0] || "";
    expect(hostRows).toContain("info.load5 / info.cpuCount");
    expect(hostRows).not.toContain("info.load1 / info.cpuCount");
  });

  test("still shows all three load averages so nothing is hidden", () => {
    const hostRows = panel.match(/function hostRows\([^)]*\)\s*\{[\s\S]*?\n  \}/)?.[0] || "";
    expect(hostRows).toContain('"1m " + info.load1.toFixed(2)');
    expect(hostRows).toContain('" · 5m " + info.load5.toFixed(2)');
    expect(hostRows).toContain('" · 15m " + info.load15.toFixed(2)');
  });

  test("puts the grouped-volume count in the label, not the elided detail", () => {
    // The detail row is a single elided Text on a quarter-width tile, so a
    // suffix appended there is cut off before it can be read. The count has to
    // ride on the short bold label instead.
    const hostRows = panel.match(/function hostRows\([^)]*\)\s*\{[\s\S]*?\n  \}/)?.[0] || "";
    expect(hostRows).toContain('label: "Disk " + disk.mount + (sharedCount > 0 ? " +" + sharedCount : "")');
    const suffix = panel.match(/function diskShareSuffix\([^)]*\)\s*\{[\s\S]*?\n  \}/)?.[0] || "";
    expect(suffix).not.toContain("volumes");
  });

  test("sanitizes remote mount paths before the shell-owned tooltip", () => {
    // PanelToolTip cannot be pinned to PlainText from here, so each host-derived
    // entry goes through plain() individually — plain() strips newlines, so
    // sanitizing the joined string would collapse the list into one line.
    const tooltip = panel.match(/function diskTooltip\([^)]*\)\s*\{[\s\S]*?\n  \}/)?.[0] || "";
    expect(tooltip).toContain("mounts.map(plain).join");
    expect(tooltip).toContain("plain(fstype)");
    expect(tooltip).not.toMatch(/plain\([^)]*mounts\.join/);
  });

  test("names every grouped mount in the tooltip", () => {
    const tooltip = panel.match(/function diskTooltip\([^)]*\)\s*\{[\s\S]*?\n  \}/)?.[0] || "";
    expect(tooltip).toContain("[String(disk.mount)].concat(shared)");
    expect(tooltip).toContain("volumes on one filesystem");
    expect(panel).toContain("text: metricTile.tooltipText");
  });

  test("metric tiles report hover even when they cannot be muted", () => {
    // The MouseArea used to be disabled unless the tile was mutable, which
    // meant a healthy grouped disk could never show its tooltip.
    expect(panel).toContain("hoverEnabled: true");
    expect(panel).toContain("acceptedButtons: metricTile.canToggleMute ? Qt.LeftButton : Qt.NoButton");
    expect(panel).not.toContain("enabled: metricTile.canToggleMute");
  });

  test("privacy mode keeps the volume count but drops the mount paths", () => {
    const label = panel.match(/function displayMetricLabel\([^)]*\)\s*\{[\s\S]*?\n  \}/)?.[0] || "";
    expect(label).toContain('"Disk volume" + (grouped ? grouped[0] : "")');
    const tip = panel.match(/function displayMetricTooltip\([^)]*\)\s*\{[\s\S]*?\n  \}/)?.[0] || "";
    expect(tip).toContain('text.split("\\n")[0]');
  });

  test("panel version matches manifest.json", () => {
    // pluginVersion is hardcoded so the panel needs no runtime file read; this
    // test is what keeps it honest when the manifest is bumped.
    const manifest = JSON.parse(readFileSync(new URL("../manifest.json", import.meta.url), "utf8"));
    const declared = panel.match(/readonly property string pluginVersion:\s*"([^"]+)"/)?.[1];
    expect(declared).toBe(manifest.version);
  });

  test("about row carries the version and both links", () => {
    expect(panel).toContain('readonly property string repoUrl: "https://github.com/nixfred/omarchy-server-status"');
    expect(panel).toContain('readonly property string authorUrl: "https://nixfred.com"');
    expect(panel).toContain("`${root.pluginName} ${root.pluginVersion}`");
    expect(panel).toContain('label: "GitHub"');
    expect(panel).toContain('label: "nixfred.com"');
  });

  test("about links open through the omarchy browser launcher", () => {
    const openUrl = panel.match(/function openUrl\([^)]*\)\s*\{[\s\S]*?\n  \}/)?.[0] || "";
    expect(openUrl).toContain('Quickshell.execDetached(["omarchy-launch-browser", String(url)])');
    expect(openUrl).toContain("root.close()");
  });

  test("keeps no hardcoded status colours outside the documented fallback", () => {
    // The only literal colours left should be the three fallback values; every
    // other colour is derived from the theme.
    const literals = panel.match(/#[0-9a-fA-F]{6}/g) || [];
    expect(literals.sort()).toEqual(["#69c58a", "#e5b45d", "#e66a6a"]);
    const stateColor = panel.match(/function stateColor\([^)]*\)\s*\{[\s\S]*?\n  \}/)?.[0] || "";
    expect(stateColor).toContain("statusColors.pass");
    expect(stateColor).toContain("statusColors.warn");
    expect(stateColor).toContain("statusColors.fail");
    expect(stateColor).not.toMatch(/#[0-9a-fA-F]{6}/);
  });

  test("reloads the theme palette on change and on panel open", () => {
    expect(panel).toContain("watchChanges: true");
    expect(panel).toContain("onFileChanged: reload()");
    expect(panel).toContain("themeColorsFile.reload()");
    expect(panel).toContain('import "ThemePalette.js" as ThemePalette');
  });

  test("honours container mutes recorded before runtime ids existed", () => {
    // PR #2 changed container warning ids from "container-<name>" to
    // "container-<runtime>-<name>". Without a compatibility path every mute a
    // user had already recorded silently reverts, and the warnings they
    // deliberately silenced come back.
    const isMuted = panel.match(/function isWarningMuted\([^)]*\)\s*\{[\s\S]*?\n  \}/)?.[0] || "";
    expect(isMuted).toContain("legacyWarningId(id)");
    const legacy = panel.match(/function legacyWarningId\([^)]*\)\s*\{[\s\S]*?\n  \}/)?.[0] || "";
    expect(legacy).toContain('id.indexOf("container-docker-") === 0');
  });

  test("unmuting clears the legacy id too", () => {
    // Otherwise the compatibility path would immediately re-mute the card.
    const toggle = panel.match(/function toggleWarningMute\([^)]*\)\s*\{[\s\S]*?\n  \}/)?.[0] || "";
    expect(toggle).toContain("legacyIndex");
    expect(toggle).toContain("legacyWarningId(id)");
  });

  describe("prefix-pattern mutes", () => {
    // Run the real functions out of Panel.qml, not a copy, against a mute map.
    const fn = (name: string) =>
      panel.match(new RegExp(`function ${name}\\([^)]*\\)\\s*\\{[\\s\\S]*?\\n  \\}`))?.[0] || "";
    const source = ["warningIds", "isWarningMuted", "legacyWarningId", "matchesMutePattern"].map(fn).join("\n");
    const isMutedFor = (map: Record<string, string[]>) =>
      new Function("mutedWarningsByHost", `${source}\nreturn isWarningMuted;`)(map) as (host: string, id: string) => boolean;

    test("extracts every function it needs", () => {
      for (const name of ["warningIds", "isWarningMuted", "legacyWarningId", "matchesMutePattern"]) {
        expect(fn(name)).not.toBe("");
      }
    });

    test("a trailing * mutes every id with that prefix, including ones created later", () => {
      const muted = isMutedFor({ hostA: ["container-kvm-test-drive-*"] });
      expect(muted("hostA", "container-kvm-test-drive-alpha")).toBe(true);
      expect(muted("hostA", "container-kvm-test-drive-a-vm-that-did-not-exist-yesterday")).toBe(true);
    });

    test("a pattern does not reach beyond its prefix or its host", () => {
      const muted = isMutedFor({ hostA: ["container-kvm-test-drive-*"] });
      expect(muted("hostA", "container-kvm-omarchy-lab")).toBe(false);
      expect(muted("hostA", "container-docker-qdrant")).toBe(false);
      expect(muted("hostA", "disk-/")).toBe(false);
      expect(muted("hostB", "container-kvm-test-drive-alpha")).toBe(false);
    });

    test("a bare * mutes nothing, so a typo cannot hide a full disk", () => {
      const muted = isMutedFor({ hostA: ["*"] });
      expect(muted("hostA", "disk-/")).toBe(false);
      expect(muted("hostA", "container-kvm-test-drive-alpha")).toBe(false);
    });

    test("exact ids and the legacy docker form still work next to patterns", () => {
      const muted = isMutedFor({ hostA: ["disk-/", "container-qdrant", "container-kvm-test-drive-*"] });
      expect(muted("hostA", "disk-/")).toBe(true);
      expect(muted("hostA", "container-docker-qdrant")).toBe(true);
      expect(muted("hostA", "disk-/boot")).toBe(false);
    });

    test("the card button cannot add a redundant exact mute for a pattern-muted id", () => {
      const toggle = panel.match(/function toggleWarningMute\([^)]*\)\s*\{[\s\S]*?\n  \}/)?.[0] || "";
      expect(toggle).toMatch(/else if \(isWarningMuted\(host, id\)\) \{[\s\S]*?return[\s\S]*?\} else nextIds\.push\(id\)/);
    });
  });

  test("separates containers and virtual machines into dedicated sections", () => {
    expect(panel).toContain("readonly property var appContainers:");
    expect(panel).toContain("readonly property var virtualMachines:");
    expect(panel).toContain("CONTAINERS · ${root.appContainers.length}");
    expect(panel).toContain("VIRTUAL MACHINES · ${root.virtualMachines.length}");
    expect(panel).toContain("component VmTile:");
  });

  test("contains no Hyprland workspace-switch launch path", () => {
    expect(panel).not.toContain("launchInNewWorkspace");
    expect(panel).not.toContain("workspaceProcess");
    expect(panel).not.toContain("pendingWorkspaceLaunch");
    expect(panel).not.toContain("Hyprland workspace switch failed");
  });

  test("guards deferred callbacks before invoking root methods", () => {
    const callbacks = [...panel.matchAll(/Qt\.callLater\(function\(\)\s*\{([\s\S]*?)\}\)/g)];
    expect(callbacks.length).toBeGreaterThan(0);
    for (const callback of callbacks) {
      if (/\broot\.[A-Za-z_$][\w$]*\s*\(/.test(callback[1])) {
        expect(callback[1]).toMatch(/if \(typeof root === "undefined" \|\| !root \|\| typeof root\.[A-Za-z_$][\w$]* !== "function"\) return/);
      }
    }
  });

  test("masks container names in privacy-mode notification bodies", () => {
    const describeProblems = panel.match(/function describeProblems\([\s\S]*?\n  \}/)?.[0] || "";
    expect(describeProblems).not.toContain("problems.push(list[c].name");
    expect(describeProblems).toContain("displayContainerName(list[c], list)");
  });

  test("masks collector errors in privacy-mode notification bodies", () => {
    const maybeNotify = panel.match(/function maybeNotify\([\s\S]*?\n  \}/)?.[0] || "";
    expect(maybeNotify).not.toContain("String(next.error");
    expect(maybeNotify).toContain("displayError(next.error)");
  });

  test("masks metric labels in privacy-mode notification bodies", () => {
    const describeProblems = panel.match(/function describeProblems\([\s\S]*?\n  \}/)?.[0] || "";
    expect(describeProblems).not.toContain("problems.push(rows[index].label");
    expect(describeProblems).toContain("displayMetricLabel(rows[index])");
  });
});

describe("Panel.qml alert policy", () => {
  const panel = readFileSync(new URL("../Panel.qml", import.meta.url), "utf8");

  test("forces bar and host indicators to repaint immediately after mute changes", () => {
    const barState = panel.match(/readonly property string barState:\s*\{[\s\S]*?\n  \}/)?.[0] || "";
    const toggleWarningMute = panel.match(/function toggleWarningMute\([^)]*\)\s*\{[\s\S]*?\n  \}/)?.[0] || "";
    const hostIndicatorState = panel.match(/function hostIndicatorState\([^)]*\)\s*\{[\s\S]*?\n  \}/)?.[0] || "";
    expect(barState).toContain("alertPolicyRevision");
    expect(toggleWarningMute).toContain("alertPolicyRevision += 1");
    expect(hostIndicatorState).toContain("alertPolicyRevision");
  });

  test("excludes muted metrics and containers before choosing the host state", () => {
    const summary = panel.match(/function summaryFor\([^)]*\)\s*\{[\s\S]*?\n  \}/)?.[0] || "";
    expect(summary).toMatch(/isWarningMuted\(hostAlias, rows\[index\]\.id\)\) continue[\s\S]*rows\[index\]\.state === "fail"/);
    expect(summary).toMatch(/isWarningMuted\(hostAlias, containerWarningId\(list\[c\]\)\)\) continue[\s\S]*state === "fail"/);
  });
});

describe("btrfs subvolume grouping", () => {
  // The reporter's layout: one disk, two partitions, four btrfs subvolumes
  // sharing the btrfs partition plus a separate boot partition.
  const BTRFS_DF = [
    "/dev/nvme0n1p2 btrfs / 500107862016 460099244032 40008617984",
    "/dev/nvme0n1p2 btrfs /home 500107862016 460099244032 40008617984",
    "/dev/nvme0n1p2 btrfs /var/log 500107862016 460099244032 40008617984",
    "/dev/nvme0n1p2 btrfs /.snapshots 500107862016 460099244032 40008617984",
    "/dev/nvme0n1p1 vfat /boot 1073741824 268435456 805306368",
  ];

  const disks = groupDisksBySource(parseDiskRows(BTRFS_DF));

  test("collapses subvolumes of one filesystem into a single disk", () => {
    expect(disks.length).toBe(2);
  });

  test("keeps separate partitions of the same physical disk apart", () => {
    expect(disks.map((disk) => disk.mount).sort()).toEqual(["/", "/boot"]);
  });

  test("picks the shallowest mount as the group's primary", () => {
    const pool = disks.find((disk) => disk.source === "/dev/nvme0n1p2");
    expect(pool?.mount).toBe("/");
    expect(pool?.fstype).toBe("btrfs");
    expect(pool?.sharedMounts).toEqual(["/.snapshots", "/home", "/var/log"]);
  });

  test("raises one warning, not four, for a filesystem near capacity", () => {
    // 460099244032 / 500107862016 = 92% — over the 80% fail threshold. Before
    // grouping this produced four identical red cards and skewed the rollup.
    const failing = disks.filter((disk) => disk.usedBytes / disk.totalBytes >= 0.8);
    expect(failing.length).toBe(1);
  });

  test("reports the fullest member so quotas cannot hide a full subvolume", () => {
    const quota = groupDisksBySource(parseDiskRows([
      "/dev/nvme0n1p2 btrfs / 1000 100 900",
      "/dev/nvme0n1p2 btrfs /home 1000 950 50",
    ]));
    expect(quota.length).toBe(1);
    expect(quota[0].mount).toBe("/");
    expect(quota[0].usedBytes).toBe(950);
  });

  test("does not group filesystems df cannot name", () => {
    const unnamed = groupDisksBySource(parseDiskRows([
      "- fuse /mnt/a 1000 100 900",
      "- fuse /mnt/b 2000 200 1800",
    ]));
    expect(unnamed.length).toBe(2);
  });

  test("keeps mount points containing spaces intact", () => {
    const rows = parseDiskRows(["/dev/sdb1 ext4 /mnt/my backup drive 1000 100 900"]);
    expect(rows.length).toBe(1);
    expect(rows[0].mount).toBe("/mnt/my backup drive");
    expect(rows[0].usedBytes).toBe(100);
  });

  test("asks df for the source and type columns", () => {
    expect(REMOTE_SCRIPT).toContain("--output=source,fstype,target,size,used,avail");
  });
});

describe("bounded collection", () => {
  const streamOf = (...chunks: string[]) => new ReadableStream<Uint8Array>({
    start(controller) {
      for (const chunk of chunks) controller.enqueue(new TextEncoder().encode(chunk));
      controller.close();
    },
  });

  test("returns the full text under the byte budget", async () => {
    const { readBounded } = await import("../backend/collect");
    const result = await readBounded(streamOf("hello ", "world"), 64, () => {});
    expect(result).toEqual({ text: "hello world", overflow: false });
  });

  test("kills the producer and reports overflow past the budget", async () => {
    const { readBounded } = await import("../backend/collect");
    let killed = false;
    const result = await readBounded(streamOf("a".repeat(10), "b".repeat(10)), 15, () => { killed = true; });
    expect(result.overflow).toBe(true);
    expect(result.text).toBe("");
    expect(killed).toBe(true);
  });

  test("caps container rows before they reach the panel", () => {
    const lines = Array.from({ length: 300 }, (_, i) =>
      `{"Names":"c${i}","Image":"img","Status":"Up","State":"running"}`);
    const sections = new Map<string, string[]>([
      ["DOCKER_PS", lines],
      ["DOCKER_STATS", []],
      ["DOCKER_INSPECT", []],
    ]);
    expect(parseContainers(sections).length).toBe(256);
  });

  test("caps tailnet devices before sorting", () => {
    const peers: Record<string, unknown> = {};
    for (let i = 0; i < 600; i += 1) peers[`p${i}`] = { ID: `id${i}`, HostName: `host${i}`, OS: "linux" };
    const snapshot = parseTailnetStatus(JSON.stringify({ BackendState: "Running", Peer: peers }));
    expect(snapshot.devices.length).toBe(512);
  });
});

describe("Panel.qml rendering sinks", () => {
  const panel = readFileSync(new URL("../Panel.qml", import.meta.url), "utf8");

  test("pins every Text element to PlainText", () => {
    const textCount = (panel.match(/\bText\s*\{/g) || []).length;
    const pinned = (panel.match(/textFormat:\s*Text\.PlainText/g) || []).length;
    expect(textCount).toBeGreaterThan(0);
    expect(pinned).toBe(textCount);
  });

  test("sanitizes remote-derived strings before shell-owned sinks", () => {
    expect(panel).toContain("function plain(");
    expect(panel).toMatch(/tooltipText: root\.plain\(`Tailscale Host Monitor/);
    expect(panel).toMatch(/"notify-send",[^\n]*"--", plain\(title\), plain\(body\)/);
    expect(panel).toContain('["wl-copy", "--", text]');
  });

  test("collects backend output through a byte budget, not StdioCollector", () => {
    expect(panel).not.toContain("StdioCollector");
    // status + tailnet, stdout + stderr each, plus the one-shot runtime probe.
    expect((panel.match(/splitMarker: ""/g) || []).length).toBe(5);
    expect(panel).toContain("maxBackendOutputChars");
  });
});

describe("theme status palette", () => {
  // ThemePalette.js is plain JS with no .pragma or .import so both Panel.qml
  // and this suite can load it; evaluate it here to get at its functions.
  const source = readFileSync(new URL("../ThemePalette.js", import.meta.url), "utf8");
  const { parseColorsToml, statusPalette } = new Function(
    source + "; return { parseColorsToml, statusPalette };")();

  const FALLBACK = { pass: "#69c58a", warn: "#e5b45d", fail: "#e66a6a" };
  const resolve = (toml: string, background = "#101315") =>
    statusPalette(parseColorsToml(toml), FALLBACK, background);

  test("adopts a theme whose palette reads as a traffic light", () => {
    const result = resolve('green = "#9ece6a"\nyellow = "#e0af68"\nred = "#f7768e"');
    expect(result.themed).toBe(true);
    expect(result.pass).toBe("#9ece6a");
    expect(result.warn).toBe("#e0af68");
    expect(result.fail).toBe("#f7768e");
  });

  test("rejects a theme whose red is green", () => {
    // hackerman: red = #50f872. Adopting it would render a critical host as
    // healthy, which is the exact failure this guard exists to prevent.
    const result = resolve('green = "#4fe88f"\nyellow = "#50f7d4"\nred = "#50f872"');
    expect(result.themed).toBe(false);
    expect(result.fail).toBe(FALLBACK.fail);
  });

  test("rejects a theme that swaps green and yellow", () => {
    // matte-black: green = #FFC107 (amber), yellow = #b91c1c (red).
    const result = resolve('green = "#FFC107"\nyellow = "#b91c1c"\nred = "#D35F5F"');
    expect(result.themed).toBe(false);
  });

  test("rejects an all-grey palette", () => {
    const result = resolve('green = "#b6b6b6"\nyellow = "#cecece"\nred = "#a4a4a4"');
    expect(result.themed).toBe(false);
    expect(result.reason).toContain("desaturated");
  });

  test("rejects three colours too close to tell apart", () => {
    // pass and warn both land in the 60-70 degree overlap of their hue bands
    // and are near-identical, so only the separation check can catch them.
    const result = resolve('green = "#b8bf5a"\nyellow = "#babf5c"\nred = "#ea6962"');
    expect(result.themed).toBe(false);
    expect(result.reason).toContain("too close");
  });

  test("keeps muted but genuine greens", () => {
    // ethereal's sage sits at 0.10 saturation and is perfectly legible next to
    // its amber and red; an aggressive saturation floor wrongly rejected it.
    const result = resolve('green = "#92a593"\nyellow = "#E9BB4F"\nred = "#ED5B5A"');
    expect(result.themed).toBe(true);
    expect(result.pass).toBe("#92a593");
  });

  test("falls back when a status colour would vanish into the background", () => {
    const result = resolve(
      'green = "#9ece6a"\nyellow = "#e0af68"\nred = "#f7768e"', "#9ece6a");
    expect(result.themed).toBe(false);
    expect(result.reason).toContain("background");
  });

  test("accepts ANSI colour names when a theme omits the friendly ones", () => {
    const result = resolve('color2 = "#9ece6a"\ncolor3 = "#e0af68"\ncolor1 = "#f7768e"');
    expect(result.themed).toBe(true);
    expect(result.pass).toBe("#9ece6a");
  });

  test("falls back cleanly on an empty or unreadable theme file", () => {
    const result = resolve("");
    expect(result.themed).toBe(false);
    expect(result).toMatchObject(FALLBACK);
  });

  // Real palettes lifted from the themes Omarchy ships, so the thresholds are
  // pinned against actual data on every machine rather than only where Omarchy
  // is installed. `themed` records the decision each one must keep producing.
  const SHIPPED_THEMES = [
    { name: "tokyo-night", themed: true, green: "#9ece6a", yellow: "#e0af68", red: "#f7768e", background: "#1a1b26" },
    { name: "catppuccin", themed: true, green: "#a6e3a1", yellow: "#f9e2af", red: "#f38ba8", background: "#1e1e2e" },
    { name: "nord", themed: true, green: "#a3be8c", yellow: "#ebcb8b", red: "#bf616a", background: "#2e3440" },
    { name: "gruvbox", themed: true, green: "#a9b665", yellow: "#d8a657", red: "#ea6962", background: "#282828" },
    { name: "kanagawa", themed: true, green: "#76946a", yellow: "#c0a36e", red: "#c34043", background: "#1f1f28" },
    { name: "ethereal", themed: true, green: "#92a593", yellow: "#E9BB4F", red: "#ED5B5A", background: "#060B1E" },
    // hackerman's red is a green; adopting it renders a critical host healthy.
    { name: "hackerman", themed: false, green: "#4fe88f", yellow: "#50f7d4", red: "#50f872", background: "#0d0d0d" },
    // matte-black's green is amber and its yellow is red.
    { name: "matte-black", themed: false, green: "#FFC107", yellow: "#b91c1c", red: "#D35F5F", background: "#121212" },
    // lumon gives three near-identical blues.
    { name: "lumon", themed: false, green: "#5e95bc", yellow: "#6fa4c9", red: "#4d86b0", background: "#0b1a26" },
    { name: "vantablack", themed: false, green: "#b6b6b6", yellow: "#cecece", red: "#a4a4a4", background: "#000000" },
    { name: "white", themed: false, green: "#3a3a3a", yellow: "#4a4a4a", red: "#2a2a2a", background: "#ffffff" },
  ];

  test("shipped theme palettes keep their expected decision", () => {
    for (const theme of SHIPPED_THEMES) {
      const result = statusPalette(
        { green: theme.green, yellow: theme.yellow, red: theme.red },
        FALLBACK,
        theme.background,
      );
      expect({ name: theme.name, themed: result.themed })
        .toEqual({ name: theme.name, themed: theme.themed });
      // Whatever the decision, the three roles must stay distinct.
      expect(new Set([result.pass, result.warn, result.fail]).size).toBe(3);
      expect(result.reason).not.toBe("");
    }
  });

  test("sweeps the themes installed on this machine when there are any", () => {
    // A bonus pass on an Omarchy box. Skipped elsewhere so the suite runs for
    // contributors on any machine; SHIPPED_THEMES above is what pins the
    // thresholds everywhere.
    const dir = "/usr/share/omarchy/themes";
    let names: string[] = [];
    try { names = readdirSync(dir); } catch { return; }
    for (const name of names) {
      let raw = "";
      try { raw = readFileSync(`${dir}/${name}/colors.toml`, "utf8"); } catch { continue; }
      const values = parseColorsToml(raw);
      const result = statusPalette(values, FALLBACK, values.background || "#101315");
      expect(new Set([result.pass, result.warn, result.fail]).size).toBe(3);
      expect(result.reason).not.toBe("");
    }
  });
});

describe("missing executables", () => {
  // Run the real backend entry point with a PATH that contains nothing, using
  // bun's own absolute path, so this behaves identically on any machine or CI.
  const entry = new URL("../backend/server-status.ts", import.meta.url).pathname;
  const runWithoutPath = (...args: string[]) =>
    Bun.spawnSync([process.execPath, "run", entry, ...args], {
      env: { ...process.env, PATH: "/nonexistent-empty-path" },
      stdout: "pipe",
      stderr: "pipe",
    });

  test("a missing tailscale CLI yields a clean snapshot, not a stack trace", () => {
    const result = runWithoutPath("tailnet", "--compact");
    const out = result.stdout.toString();
    expect(result.exitCode).toBe(0);
    const snapshot = JSON.parse(out);
    expect(snapshot.backendState).toBe("Unavailable");
    expect(snapshot.error).toContain("tailscale was not found on PATH");
    expect(out + result.stderr.toString()).not.toContain("ENOENT");
    expect(snapshot.error).not.toContain("/");
  });

  test("a missing ssh client yields a clean host error, not a stack trace", () => {
    const result = runWithoutPath("status", "--host", "example-host", "--compact");
    const out = result.stdout.toString();
    expect(result.exitCode).toBe(0);
    const snapshot = JSON.parse(out);
    expect(snapshot.host).toBeNull();
    expect(snapshot.error).toContain("ssh was not found on PATH");
    expect(out + result.stderr.toString()).not.toContain("ENOENT");
  });

  test("spawnFailure never leaks a path for other start failures", async () => {
    const { spawnFailure } = await import("../backend/collect");
    expect(spawnFailure("ssh", { code: "ENOENT" }, "Install it")).toBe("ssh was not found on PATH. Install it.");
    expect(spawnFailure("ssh", { code: "EACCES", message: "permission denied" }, "x"))
      .toBe("Could not start ssh: permission denied");
  });
});

describe("v1.0 backend upgrades and bug fixes", () => {
  test("parses /proc/net/dev rows where huge byte counters touch the colon", () => {
    const raw = `@@HOST@@
big-traffic
4
0.10 0.10 0.10 1/100 1
1000 0
@@MEM@@
Mem: 1000 500 500 0 0 500
Swap: 0 0 0
@@DISK@@
/dev/sda1 ext4 / 10000 1000 9000
@@NET@@
  eth0:1857945600000 200000 0 0 0 0 0 0 987654321012 150000 0 0 0 0 0 0
  virbr0:999999 10 0 0 0 0 0 0 888888 10 0 0 0 0 0 0
  tap105i0:777777 10 0 0 0 0 0 0 666666 10 0 0 0 0 0 0
  fwbr105i0:555555 10 0 0 0 0 0 0 444444 10 0 0 0 0 0 0
@@END@@
`;
    const host = parseHost(splitSections(raw));
    expect(host?.netRxBytes).toBe(1857945600000);
    expect(host?.netTxBytes).toBe(987654321012);
  });

  test("groups ZFS datasets on the same pool and reports the fullest dataset", () => {
    const disks = groupDisksBySource(parseDiskRows([
      "vault zfs /vault 4146790924288 131072 4146790793216",
      "vault/archive zfs /vault/archive 4312147222528 165356429312 4146790793216",
      "vault/pbs zfs /vault/pbs 6673305632768 2526514839552 4146790793216",
      "vault/weights zfs /vault/weights 4765266198528 618475405312 4146790793216",
      "/dev/fuse fuse /etc/pve 134217728 32768 134184960",
      "/dev/nvme0n1p2 ext4 / 52613349376 10000000000 42613349376",
    ]));
    expect(disks.map((d) => d.mount)).toEqual(["/", "/vault"]);
    const zpool = disks.find((d) => d.mount === "/vault");
    expect(zpool?.fstype).toBe("zfs");
    expect(zpool?.sharedMounts).toEqual(["/vault/archive", "/vault/pbs", "/vault/weights"]);
    // vault/pbs has the highest utilization fraction (~38%)
    expect(zpool?.usedBytes).toBe(2526514839552);
  });

  test("prefers /proc/meminfo when present for BusyBox and locale resilience", () => {
    const raw = `@@HOST@@
alpine-box
2
0.05 0.05 0.05 1/50 1
500 0
@@MEMINFO@@
MemTotal:        8000000 kB
MemFree:         1000000 kB
MemAvailable:    5000000 kB
SwapTotal:       2000000 kB
SwapFree:        1500000 kB
@@MEM@@
@@DISK@@
/dev/vda1 ext4 / 10000 2000 8000
@@NET@@
@@END@@
`;
    const host = parseHost(splitSections(raw));
    expect(host?.memTotalBytes).toBe(8000000 * 1024);
    expect(host?.memAvailableBytes).toBe(5000000 * 1024);
    expect(host?.memUsedBytes).toBe(3000000 * 1024);
    expect(host?.swapTotalBytes).toBe(2000000 * 1024);
    expect(host?.swapUsedBytes).toBe(500000 * 1024);
  });

  test("parses /proc/stat CPU ticks and @@SYS@@ OS, kernel, temp, and failed systemd units", () => {
    const raw = `@@HOST@@
prod-01
8
0.50 0.40 0.30 1/200 1
86400 0
@@STAT@@
cpu  1000 100 500 8000 400 0 0 0 0 0
@@SYS@@
KERNEL=6.12.14-amd64
OS=Debian GNU/Linux 13 (trixie)
TEMP=63250
FAILED=backup.service
FAILED=certbot.timer
FAILED=backup.service
@@MEM@@
Mem: 1000 200 800 0 0 800
Swap: 0 0 0
@@DISK@@
/dev/sda1 ext4 / 10000 2000 8000
@@NET@@
@@END@@
`;
    const host = parseHost(splitSections(raw));
    expect(host?.cpuTicksTotal).toBe(10000);
    expect(host?.cpuTicksIdle).toBe(8400);
    expect(host?.kernel).toBe("6.12.14-amd64");
    expect(host?.osName).toBe("Debian GNU/Linux 13 (trixie)");
    expect(host?.cpuTempC).toBe(63.3);
    expect(host?.failedUnits).toEqual(["backup.service", "certbot.timer"]);
  });

  test("parses Proxmox VE qm VMs and pct LXCs (locked and unlocked) plus KVM vCPUs", () => {
    const raw = `@@HOST@@
pve-node
32
1.0 1.0 1.0 1/100 1
1000 0
@@MEM@@
Mem: 1000 200 800 0 0 800
Swap: 0 0 0
@@DISK@@
/dev/sda1 ext4 / 10000 1000 9000
@@NET@@
@@KVM@@
URI: qemu:///system
Domain: 'win11'
  state.state=1
  balloon.current=4194304
  balloon.maximum=8388608
  vcpu.current=6
@@PVE_QM@@
      VMID NAME                 STATUS     MEM(MiB)   BOOTDISK(GiB) PID
       105 app-vm               running    16384            200.00 756768
       900 template-vm          stopped    4096              64.00 0
@@PVE_PCT@@
VMID       Status     Lock         Name
103        running                 pihole
310        running    backup       nixnet
350        stopped                 lab-ct
@@END@@
`;
    const list = parseContainers(splitSections(raw));
    const kvm = list.find((c) => c.name === "win11");
    expect(kvm?.vcpus).toBe(6);

    const pveRunning = list.find((c) => c.name === "app-vm");
    expect(pveRunning?.runtime).toBe("pve");
    expect(pveRunning?.state).toBe("running");
    expect(pveRunning?.memLimitBytes).toBe(16384 * 1024 * 1024);
    expect(pveRunning?.image).toBe("pve vmid 105");

    const pveStopped = list.find((c) => c.name === "template-vm");
    expect(pveStopped?.runtime).toBe("pve");
    expect(pveStopped?.state).toBe("exited");

    const lxcUnlocked = list.find((c) => c.name === "pihole");
    expect(lxcUnlocked?.runtime).toBe("lxc");
    expect(lxcUnlocked?.state).toBe("running");
    expect(lxcUnlocked?.status).toBe("running");

    const lxcLocked = list.find((c) => c.name === "nixnet");
    expect(lxcLocked?.runtime).toBe("lxc");
    expect(lxcLocked?.status).toBe("running (backup)");

    const lxcStopped = list.find((c) => c.name === "lab-ct");
    expect(lxcStopped?.runtime).toBe("lxc");
    expect(lxcStopped?.state).toBe("exited");
  });

  test("parseSize supports PB and PiB units", () => {
    expect(parseSize("2PB")).toBe(2e15);
    expect(parseSize("1PiB")).toBe(1024 ** 5);
  });

  test("REMOTE_SCRIPT guards pipefail, protects df from NFS hangs, avoids sudo spam, falls back when hostname is absent, and queries both KVM URIs", () => {
    expect(REMOTE_SCRIPT).toContain("set -o pipefail 2>/dev/null || true");
    expect(REMOTE_SCRIPT).toContain("hostname 2>/dev/null || uname -n 2>/dev/null || cat /proc/sys/kernel/hostname");
    expect(REMOTE_SCRIPT).toContain("timeout 4 df");
    expect(REMOTE_SCRIPT).toContain("if docker version >/dev/null 2>&1; then DOCKER=\"docker\"");
    expect(REMOTE_SCRIPT).toContain("dump_kvm_uri qemu:///system || true");
    expect(REMOTE_SCRIPT).toContain("dump_kvm_uri qemu:///session || true");
    expect(REMOTE_SCRIPT).toContain("@@PVE_QM@@");
    expect(REMOTE_SCRIPT).toContain("@@PVE_PCT@@");
  });

  test("parseTailnetStatus extracts direct/relay connection type, exit node, key expiry, and daemon version", () => {
    const snap = parseTailnetStatus(JSON.stringify({
      BackendState: "Running",
      Version: "1.106.4-test",
      Self: {
        ID: "s1", HostName: "workstation", DNSName: "workstation.example.ts.net.", OS: "linux",
        Online: true, TailscaleIPs: ["100.64.0.1"],
      },
      Peer: {
        directPeer: {
          ID: "p1", HostName: "core", DNSName: "core.example.ts.net.", OS: "linux",
          Online: true, CurAddr: "198.51.100.2:41641", Relay: "atl", ExitNode: true,
          TailscaleIPs: ["100.64.0.2"], RxBytes: 1200, TxBytes: 3400,
        },
        relayedPeer: {
          ID: "p2", HostName: "edge", DNSName: "edge.example.ts.net.", OS: "linux",
          Online: true, CurAddr: "", Relay: "nyc", Expired: true,
          KeyExpiry: "2026-01-01T00:00:00Z", TailscaleIPs: ["100.64.0.3"],
        },
      },
    }));
    expect(snap.version).toBe("1.106.4-test");
    expect(snap.devices.find((d) => d.id === "s1")?.connectionType).toBe("self");
    const core = snap.devices.find((d) => d.id === "p1");
    expect(core?.connectionType).toBe("direct");
    expect(core?.exitNode).toBe(true);
    expect(core?.rxBytes).toBe(1200);
    const edge = snap.devices.find((d) => d.id === "p2");
    expect(edge?.connectionType).toBe("relay");
    expect(edge?.relay).toBe("nyc");
    expect(edge?.keyExpired).toBe(true);
  });
});

describe("QML fleet-wide craft, security, and Qt 6.12 invariants", () => {
  const rootDir = new URL("..", import.meta.url);
  const uiDir = new URL("../ui", import.meta.url);
  const qmlFiles = [
    { name: "Panel.qml", content: readFileSync(new URL("Panel.qml", rootDir), "utf8") },
    ...readdirSync(uiDir)
      .filter((f) => f.endsWith(".qml"))
      .map((f) => ({ name: `ui/${f}`, content: readFileSync(new URL(`../ui/${f}`, import.meta.url), "utf8") })),
  ];

  test("every Text element in every QML file pins Text.PlainText", () => {
    for (const file of qmlFiles) {
      const textCount = (file.content.match(/\bText\s*\{/g) || []).length;
      const pinned = (file.content.match(/textFormat:\s*Text\.PlainText/g) || []).length;
      expect({ file: file.name, pinned }).toEqual({ file: file.name, pinned: textCount });
    }
  });

  test("never uses bare Color.<role> or named 'transparent' canvas gradient stops (Qt 6.12)", () => {
    for (const file of qmlFiles) {
      // Strip comments before checking bare Color.
      const stripped = file.content.replace(/\/\/.*$/gm, "");
      const bareColor = stripped.match(/(?<![A-Za-z0-9_.])Color\./g) || [];
      expect({ file: file.name, bareColor: bareColor.length }).toEqual({ file: file.name, bareColor: 0 });
      expect(stripped).not.toMatch(/addColorStop\([^)]*["']transparent["']/);
    }
  });

  test("ui/*.qml contains zero hardcoded #rrggbb hex colors", () => {
    for (const file of qmlFiles.filter((f) => f.name.startsWith("ui/"))) {
      const stripped = file.content.replace(/\/\/.*$/gm, "");
      const hexes = stripped.match(/#[0-9a-fA-F]{6}/g) || [];
      expect({ file: file.name, hexes }).toEqual({ file: file.name, hexes: [] });
    }
  });

  test("deviceMatchesHost does not collide unrelated IPv4 addresses on their first octet", () => {
    const panel = qmlFiles[0].content;
    const fn = (name: string) =>
      panel.match(new RegExp(`function ${name}\\([^)]*\\)\\s*\\{[\\s\\S]*?\\n  \\}`))?.[0] || "";
    const src = ["isIpAddress", "normalizedHost", "deviceAliases", "deviceMatchesHost"].map(fn).join("\n");
    const matches = new Function(`${src}\nreturn deviceMatchesHost;`)() as (d: unknown, h: string) => boolean;

    const devA = { name: "box-a", hostName: "box-a", dnsName: "box-a.example.ts.net", sshHost: "100.64.0.10", ips: ["100.64.0.10"] };
    expect(matches(devA, "100.64.0.10")).toBe(true);
    expect(matches(devA, "100.99.88.77")).toBe(false);
    expect(matches(devA, "box-a")).toBe(true);
    expect(matches(devA, "root@box-a.example.ts.net")).toBe(true);
  });

  test("Proxmox VE stopped guests render as calm idle while Docker/Podman/KVM stopped workloads warn", () => {
    const panel = qmlFiles[0].content;
    const fn = panel.match(/function containerState\([^)]*\)\s*\{[\s\S]*?\n  \}/)?.[0] || "";
    const containerState = new Function(`${fn}\nreturn containerState;`)() as (c: unknown) => string;

    expect(containerState({ runtime: "pve", state: "exited", health: "none", oomKilled: false })).toBe("idle");
    expect(containerState({ runtime: "lxc", state: "exited", health: "none", oomKilled: false })).toBe("idle");
    expect(containerState({ runtime: "pve", state: "running", health: "none", oomKilled: false })).toBe("pass");
    expect(containerState({ runtime: "pve", state: "paused", health: "none", oomKilled: false })).toBe("warn");
    expect(containerState({ runtime: "docker", state: "exited", health: "none", oomKilled: false })).toBe("warn");
    expect(containerState({ runtime: "kvm", state: "exited", health: "none", oomKilled: false })).toBe("warn");
    expect(containerState({ runtime: "docker", state: "running", health: "unhealthy", oomKilled: false })).toBe("fail");
  });

  test("never flags saved hosts as missing when Tailscale discovery errored out", () => {
    const panel = qmlFiles[0].content;
    expect(panel).toContain("root.tailnetInitialScanComplete && root.tailnetError === \"\"");
  });

  test("listens to Commons.Color signals for live IPC theme switches", () => {
    const panel = qmlFiles[0].content;
    expect(panel).toContain("target: Commons.Color");
    expect(panel).toContain("function onBackgroundChanged() { themeColorsFile.reload() }");
  });

  test("uses only Omarchy 4.x portable QML APIs across all plugin files", () => {
    for (const file of qmlFiles) {
      const stripped = file.content.replace(/\/\/.*$/gm, "");
      expect(stripped).not.toMatch(/\bShellIpc\b/);
      expect(stripped).not.toMatch(/\bStyle\.duration\s*\(/);
      expect(stripped).not.toMatch(/\bUtil\.wheelScroll\s*\(/);
      expect(stripped).not.toMatch(/\bCommons\.Color\.warning\b/);
    }
  });
});

describe("comprehensive issue muteability and all-green bar icon", () => {
  const panel = readFileSync(new URL("../Panel.qml", import.meta.url), "utf8");
  const fn = (name: string) =>
    panel.match(new RegExp(`function ${name}\\([^)]*\\)\\s*\\{[\\s\\S]*?\\n  \\}`))?.[0] || "";

  // Execute the real Panel.qml alert & mute engine against synthetic fleet fixtures.
  function createHarness(init: {
    hostList: string[];
    tailnetDevices: Record<string, unknown>[];
    snapshotsByHost?: Record<string, unknown>;
    hostFetchFailedByHost?: Record<string, boolean>;
    mutedWarningsByHost?: Record<string, string[]>;
    mutedHostAlerts?: string[];
    tailnetError?: string;
    tailnetHealth?: string[];
    tailnetUrgentUpdate?: boolean;
    tailnetInitialScanComplete?: boolean;
  }) {
    const fnNames = [
      "isIpAddress", "normalizedHost", "deviceAliases", "deviceMatchesHost", "deviceForTarget",
      "warningIds", "isWarningMuted", "isPatternMuted", "matchesMutePattern", "legacyWarningId",
      "isHostMuted", "toggleWarningMute", "muteIssues", "containerWarningId",
      "plain", "keyExpiryInfo", "displayHostName", "displayMetricLabel", "displayMetricDetail",
      "displayContainerName", "formatBytes", "formatUptime", "levelFor", "liveCpuUtilization",
      "sharedMountsOf", "diskShareSuffix", "poolHealthState", "poolHealthForDisk", "psiSummary",
      "diskTooltip", "hostRows", "containerState",
      "sourceFor", "sourceName", "summaryFor", "activeIssuesFor", "fleetActiveIssues", "worstState", "summaryForSnapshot",
      "filterWorkloads",
    ];
    for (const name of fnNames) {
      if (!fn(name)) throw new Error(`Failed to extract function ${name} from Panel.qml`);
    }
    const source = fnNames.map(fn).join("\n");
    const factory = new Function(
      "state",
      `
      var hostList = state.hostList;
      var metricsSource = "ssh", sshOverrides = [];
      var tailnetDevices = state.tailnetDevices;
      var snapshotsByHost = state.snapshotsByHost;
      var hostFetchFailedByHost = state.hostFetchFailedByHost;
      var mutedWarningsByHost = state.mutedWarningsByHost;
      var mutedHostAlerts = state.mutedHostAlerts;
      var tailnetError = state.tailnetError;
      var tailnetHealth = state.tailnetHealth;
      var tailnetUrgentUpdate = state.tailnetUrgentUpdate;
      var tailnetInitialScanComplete = state.tailnetInitialScanComplete;
      var alertPolicyRevision = 0;
      var privacyMode = false;
      var containers = [];
      var writes = 0;
      function writeSelection() { writes += 1; }
      ${source}
      return {
        summaryFor,
        summaryForSnapshot,
        activeIssuesFor,
        fleetActiveIssues,
        worstState,
        toggleWarningMute,
        muteIssues,
        isWarningMuted,
        isPatternMuted,
        filterWorkloads,
        barState: function() {
          var s = worstState();
          if (s === "fail") return "fail";
          if (s === "pass") return "pass";
          return "warn";
        },
        getRevision: function() { return alertPolicyRevision; },
        getWrites: function() { return writes; },
        getMutedWarnings: function() { return mutedWarningsByHost; },
      };
      `,
    );
    return factory({
      hostList: init.hostList,
      tailnetDevices: init.tailnetDevices,
      snapshotsByHost: init.snapshotsByHost || {},
      hostFetchFailedByHost: init.hostFetchFailedByHost || {},
      mutedWarningsByHost: init.mutedWarningsByHost || {},
      mutedHostAlerts: init.mutedHostAlerts || [],
      tailnetError: init.tailnetError || "",
      tailnetHealth: init.tailnetHealth || [],
      tailnetUrgentUpdate: init.tailnetUrgentUpdate ?? false,
      tailnetInitialScanComplete: init.tailnetInitialScanComplete ?? true,
    });
  }

  const healthyHost = (hostname: string) => ({
    hostname,
    cpuCount: 4,
    load1: 0.2,
    load5: 0.2,
    load15: 0.2,
    uptimeSeconds: 3600,
    memTotalBytes: 10_000,
    memAvailableBytes: 7_000,
    swapUsedBytes: 0,
    netRxBytes: 100,
    netTxBytes: 100,
    disks: [{ mount: "/", source: "/dev/vda1", fstype: "ext4", totalBytes: 10_000, usedBytes: 2_000, sharedMounts: [] }],
    failedUnits: [],
  });

  const onlineLinux = (name: string, extra: Record<string, unknown> = {}) => ({
    id: `id-${name}`, name, hostName: name, dnsName: `${name}.example.ts.net`,
    sshHost: `${name}.example.ts.net`, ips: ["100.64.0.1"], os: "linux",
    kind: "Linux server", online: true, supportsMetrics: true, ...extra,
  });

  test("every single issue type can be muted individually to turn barState green ('pass')", () => {
    const expiringSoon = new Date(Date.now() + 5 * 86400 * 1000).toISOString();
    const h = createHarness({
      hostList: [
        "cpu-box", "mem-box", "disk-box", "sysd-box", "key-box",
        "ctr-box", "ssh-box", "nosnap-box", "off-box", "gone-box",
      ],
      tailnetDevices: [
        onlineLinux("cpu-box"),
        onlineLinux("mem-box"),
        onlineLinux("disk-box"),
        onlineLinux("sysd-box"),
        onlineLinux("key-box", { keyExpiry: expiringSoon }),
        onlineLinux("ctr-box"),
        onlineLinux("ssh-box"),
        onlineLinux("nosnap-box"),
        onlineLinux("off-box", { online: false }),
      ],
      snapshotsByHost: {
        "cpu-box": { schemaVersion: 1, error: "", host: { ...healthyHost("cpu-box"), load5: 4.5 }, containers: [] },
        "mem-box": { schemaVersion: 1, error: "", host: { ...healthyHost("mem-box"), memAvailableBytes: 1_000 }, containers: [] },
        "disk-box": { schemaVersion: 1, error: "", host: { ...healthyHost("disk-box"), disks: [{ mount: "/data", source: "/dev/vdb1", fstype: "ext4", totalBytes: 10_000, usedBytes: 8_500, sharedMounts: [] }] }, containers: [] },
        "sysd-box": { schemaVersion: 1, error: "", host: { ...healthyHost("sysd-box"), failedUnits: ["backup.service"] }, containers: [] },
        "key-box": { schemaVersion: 1, error: "", host: healthyHost("key-box"), containers: [] },
        "ctr-box": { schemaVersion: 1, error: "", host: healthyHost("ctr-box"), containers: [{ runtime: "kvm", name: "win11", state: "exited", health: "none", oomKilled: false }] },
        "ssh-box": { schemaVersion: 1, error: "ssh: connect to host ssh-box timed out", host: null, containers: [] },
      },
      hostFetchFailedByHost: { "ssh-box": true },
    });

    // Before muting: every single one of the 10 hosts reports a non-pass state and an active issue.
    expect(h.barState()).toBe("fail");
    const initialIssues = h.fleetActiveIssues();
    expect(initialIssues.map((x: { host: string; id: string }) => `${x.host}:${x.id}`).sort()).toEqual([
      "cpu-box:cpu",
      "ctr-box:container-kvm-win11",
      "disk-box:disk-/data",
      "gone-box:not-on-tailnet",
      "key-box:tailscale-key-expiry",
      "mem-box:mem",
      "nosnap-box:no-telemetry",
      "off-box:tailscale-status",
      "ssh-box:ssh-error",
      "sysd-box:systemd-failed",
    ]);

    // Muting all active issues in one batch turns every single host and barState all-green ("pass").
    h.muteIssues(initialIssues);
    expect(h.getWrites()).toBe(1);
    expect(h.getRevision()).toBe(1);
    expect(h.fleetActiveIssues()).toEqual([]);
    for (const host of ["cpu-box", "mem-box", "disk-box", "sysd-box", "key-box", "ctr-box", "ssh-box", "nosnap-box", "off-box", "gone-box"]) {
      expect({ host, state: h.summaryFor(host) }).toEqual({ host, state: "pass" });
    }
    expect(h.worstState()).toBe("pass");
    expect(h.barState()).toBe("pass");

    // Unmuting any single issue immediately flips that host and barState back to non-pass.
    h.toggleWarningMute("key-box", "tailscale-key-expiry");
    expect(h.summaryFor("key-box")).toBe("warn");
    expect(h.barState()).toBe("warn");
    // Re-muting restores all-green immediately.
    h.toggleWarningMute("key-box", "tailscale-key-expiry");
    expect(h.barState()).toBe("pass");
  });

  test("tailnet daemon error can also be muted to restore an all-green bar icon", () => {
    const h = createHarness({
      hostList: ["box-a"],
      tailnetDevices: [],
      tailnetError: "tailscale daemon is stopped",
      tailnetInitialScanComplete: true,
    });
    expect(h.barState()).toBe("warn");
    const issues = h.fleetActiveIssues();
    expect(issues.some((i: { host: string; id: string }) => i.host === "__tailnet__" && i.id === "tailnet-error")).toBe(true);
    h.toggleWarningMute("__tailnet__", "tailnet-error");
    expect(h.worstState()).toBe("pass");
    expect(h.barState()).toBe("pass");
  });

  test("alerts workload filter places unmuted alerts before muted ones", () => {
    const h = createHarness({
      hostList: ["lab"],
      tailnetDevices: [onlineLinux("lab")],
      mutedWarningsByHost: { lab: ["container-kvm-test-drive-*"] },
    });
    const list = [
      { runtime: "kvm", name: "test-drive-1", state: "exited", health: "none", oomKilled: false },
      { runtime: "kvm", name: "test-drive-2", state: "exited", health: "none", oomKilled: false },
      { runtime: "kvm", name: "win11-vm", state: "exited", health: "none", oomKilled: false },
      { runtime: "kvm", name: "running-vm", state: "running", health: "none", oomKilled: false },
    ];
    const filtered = h.filterWorkloads(list, "alerts", "lab");
    expect(filtered.map((c: { name: string }) => c.name)).toEqual(["win11-vm", "test-drive-1", "test-drive-2"]);
    expect(h.isPatternMuted("lab", "container-kvm-test-drive-1")).toBe(true);
    expect(h.isPatternMuted("lab", "container-kvm-win11-vm")).toBe(false);
  });

  test("barChip alertCount is guaranteed 0 whenever barState is pass", () => {
    expect(panel).toContain('alertCount: root.barState === "pass" ? 0 :');
    expect(panel).toContain('id: keyPill');
    expect(panel).toContain('onSaveFailed:');
    expect(panel).toContain('onSaved:');
  });

  test("measures host chrome accurately and keeps all storage/workload lists reachable", () => {
    expect(panel).toContain("readonly property real hostFixedHeight:");
    expect(panel).toContain("readonly property real diskViewportHeight:");
    expect(panel).toContain("readonly property real workloadViewportHeight:");
    expect(panel).toContain("id: panelFlick");
    expect(panel).toContain("diskFlick.contentY = 0");
    expect(panel).toContain("workloadFlick.contentY = 0");
  });
});

describe("v1.0.6 audit hardening and privacy fixes", () => {
  test("excludes /proc/stat guest and guest_nice counters so hypervisor CPU is not double-counted", () => {
    // user(1000) already includes guest(400); nice(100) already includes guest_nice(50).
    // Summing all 10 fields would give 10450 instead of the true 10000.
    const raw = `@@HOST@@
kvm-host
16
1.20 1.10 1.00 2/300 1
86400 0
@@STAT@@
cpu  1000 100 500 8000 400 0 0 0 400 50
@@MEM@@
Mem: 1000 200 800 0 0 800
Swap: 0 0 0
@@DISK@@
/dev/sda1 ext4 / 10000 2000 8000
@@NET@@
@@END@@
`;
    const host = parseHost(splitSections(raw));
    expect(host?.cpuTicksTotal).toBe(10000);
    expect(host?.cpuTicksIdle).toBe(8400);
  });

  test("preserves >50 TiB ZFS and btrfs pools while still dropping >50 TiB pseudo ext4 COS mounts", () => {
    const eightyTib = 80 * 1024 ** 4;
    const rows = parseDiskRows([
      `tank zfs /tank ${eightyTib} ${20 * 1024 ** 4} ${60 * 1024 ** 4}`,
      `/dev/md0 btrfs /archive ${eightyTib} ${10 * 1024 ** 4} ${70 * 1024 ** 4}`,
      `/dev/vdb1 ext4 /lhcos-data ${256 * 1024 ** 4} 0 ${256 * 1024 ** 4}`,
    ]);
    expect(rows.map((r) => `${r.fstype}:${r.mount}`)).toEqual(["zfs:/tank", "btrfs:/archive"]);
  });

  test("REMOTE_SCRIPT probes sudo once and bounds container/VM commands with run_to", () => {
    expect(REMOTE_SCRIPT).toContain("sudo -n true >/dev/null 2>&1");
    expect(REMOTE_SCRIPT).toContain('HAS_SUDO=1');
    expect(REMOTE_SCRIPT).toContain('[ "$HAS_SUDO" -eq 1 ] && sudo -n docker version');
    expect(REMOTE_SCRIPT).toContain('[ "$HAS_SUDO" -eq 1 ] && sudo -n podman version');
    expect(REMOTE_SCRIPT).toContain("run_to 4 $bin stats --no-stream");
    expect(REMOTE_SCRIPT).toContain("run_to 4 qm list");
    expect(REMOTE_SCRIPT).toContain("run_to 4 pct list");
  });

  test("readStderrBounded keeps modest stderr noise without killing and triggers onRunaway past ceiling", async () => {
    const { readStderrBounded } = await import("../backend/collect");
    const streamOf = (...chunks: string[]) => new ReadableStream<Uint8Array>({
      start(controller) {
        for (const chunk of chunks) controller.enqueue(new TextEncoder().encode(chunk));
        controller.close();
      },
    });
    let killed = false;
    const modest = await readStderrBounded(streamOf("a".repeat(20), "b".repeat(20)), 16, () => { killed = true; }, 128);
    expect(modest.overflow).toBe(true);
    expect(modest.runaway).toBe(false);
    expect(modest.text).toBe("a".repeat(16));
    expect(killed).toBe(false);

    const runaway = await readStderrBounded(streamOf("x".repeat(100), "y".repeat(100)), 16, () => { killed = true; }, 128);
    expect(runaway.overflow).toBe(true);
    expect(runaway.runaway).toBe(true);
    expect(killed).toBe(true);
  });

  test("terminateProcess sends SIGTERM immediately and can be cancelled before SIGKILL", async () => {
    const { terminateProcess } = await import("../backend/collect");
    const signals: Array<number | string | undefined> = [];
    const cancel = terminateProcess({
      kill(sig) { signals.push(sig); },
    });
    expect(signals).toEqual([undefined]);
    cancel();
  });

  test("parseTailnetStatus sorts deterministically before capping, checks past KeyExpiry, and labels idle links unknown", () => {
    const peers: Record<string, unknown> = {};
    for (let i = 0; i < 600; i += 1) {
      peers[`p${i}`] = { ID: `id${i}`, HostName: `z-node-${String(i).padStart(3, "0")}`, OS: "linux", Online: true };
    }
    peers.lateAlpha = {
      ID: "alpha-1",
      HostName: "aaa-first",
      OS: "linux",
      Online: true,
      KeyExpiry: "2020-01-01T00:00:00Z",
    };
    const snap = parseTailnetStatus(JSON.stringify({
      BackendState: "Running",
      Self: { ID: "self-0", HostName: "zzz-self", OS: "linux", Online: true },
      Peer: peers,
    }));
    expect(snap.devices.length).toBe(512);
    expect(snap.devices[0].id).toBe("self-0");
    expect(snap.devices[1].id).toBe("alpha-1");
    expect(snap.devices[1].keyExpired).toBe(true);
    expect(snap.devices[1].connectionType).toBe("unknown");
  });

  test("server-status CLI rejects flags passed as --host values", () => {
    const proc = Bun.spawnSync(["bun", "run", "backend/server-status.ts", "status", "--host", "--compact"], {
      cwd: new URL("..", import.meta.url).pathname,
      stderr: "pipe",
      stdout: "pipe",
    });
    expect(proc.exitCode).toBe(2);
    expect(new TextDecoder().decode(proc.stderr)).toContain("--host requires an ssh host alias");
  });

  test("ThemePalette.js parseColorsToml rejects 8-digit RGBA hex values", () => {
    const source = readFileSync(new URL("../ThemePalette.js", import.meta.url), "utf8");
    const { parseColorsToml } = new Function(source + "; return { parseColorsToml };")();
    const parsed = parseColorsToml('green = "#11223344"\nyellow = "#e0af68" # inline comment\nred = #f7768e\n');
    expect(parsed.green).toBeUndefined();
    expect(parsed.yellow).toBe("#e0af68");
    expect(parsed.red).toBe("#f7768e");
  });

  test("QML enforces privacy masking for saved-target, DERP relay, NodesView search, and zero-idle HostChip timer", () => {
    const panel = readFileSync(new URL("../Panel.qml", import.meta.url), "utf8");
    const nodes = readFileSync(new URL("../ui/NodesView.qml", import.meta.url), "utf8");
    const chip = readFileSync(new URL("../ui/HostChip.qml", import.meta.url), "utf8");
    const gauge = readFileSync(new URL("../ui/ArcGauge.qml", import.meta.url), "utf8");
    const fleet = readFileSync(new URL("../ui/FleetView.qml", import.meta.url), "utf8");

    expect(panel).toContain('if (id === "saved-target") return displayDns(');
    expect(panel).toContain('return privacyMode ? "DERP" : ("DERP " + String(device.relay).toUpperCase())');
    expect(panel).toContain('if (device.connectionType === "unknown")');
    expect(nodes).toContain("var hay = host.privacyMode");
    expect(nodes).toContain("root.host.privacyMode\n                ? `Filter ${root.host.tailnetDevices.length} nodes");
    expect(nodes).toContain("id: missingBanner");
    expect(nodes).toContain("missingBanner.visible ? (missingBanner.height + contentCol.spacing) : 0");
    expect(chip).toContain("readonly property bool tickRunning: root.animationActive && (!root.compact || root.activity > 0.01)");
    expect(gauge).toContain("var capAng = startAng + sweep");
    expect(fleet).toContain("readonly property bool compactCols:");
  });
});

describe("v1.1.0 storage health, PSI, reboot, Tailscale health/routes, and UI craft", () => {
  test("parses ZFS zpool health, btrfs device error sums, Linux PSI, and reboot-required", () => {
    const raw = `@@HOST@@
storage-01
16
0.80 0.70 0.60 2/300 1
86400 0
@@SYS@@
KERNEL=6.12.14-amd64
OS=Debian GNU/Linux 13 (trixie)
PSI_cpu=3.45
PSI_memory=18.20
PSI_io=27.84
REBOOT=1
@@MEM@@
Mem: 1000 200 800 0 0 800
Swap: 0 0 0
@@DISK@@
vault zfs /vault 100000 50000 50000
/dev/sda2 btrfs / 100000 20000 80000
@@STORAGE_HEALTH@@
ZFS\tvault\tDEGRADED\t50%
ZFS\tarchive\tONLINE\t22%
BTRFS\t/\t2
BTRFS\t/data\t0
@@NET@@
@@END@@
`;
    const host = parseHost(splitSections(raw));
    expect(host?.psi).toEqual({ cpuAvg60: 3.5, memAvg60: 18.2, ioAvg60: 27.8 });
    expect(host?.rebootRequired).toBe(true);
    expect(host?.storageHealth).toEqual([
      { kind: "zfs", name: "vault", health: "DEGRADED", capacityPercent: 50 },
      { kind: "zfs", name: "archive", health: "ONLINE", capacityPercent: 22 },
      { kind: "btrfs", name: "/", health: "ERRORS", errors: 2 },
      { kind: "btrfs", name: "/data", health: "OK", errors: 0 },
    ]);
  });

  test("parseStorageHealth deduplicates pools and ignores malformed lines", () => {
    const pools = parseStorageHealth([
      "ZFS\tvault\tFAULTED\t-",
      "ZFS\tvault\tONLINE\t10%",
      "BTRFS\t/\tnotanumber",
      "BOGUS\tfoo\tbar",
    ]);
    expect(pools).toEqual([{ kind: "zfs", name: "vault", health: "FAULTED" }]);
  });

  test("parseTailnetStatus extracts Health warnings, ClientVersion updates, and non-default PrimaryRoutes", () => {
    const snap = parseTailnetStatus(JSON.stringify({
      BackendState: "Running",
      Version: "1.104.7",
      Health: ["Some peers are advertising routes but --accept-routes is false"],
      ClientVersion: {
        RunningLatest: false,
        LatestVersion: "1.106.4",
        UrgentSecurityUpdate: true,
      },
      Self: {
        ID: "s1", HostName: "workstation", DNSName: "workstation.example.ts.net.", OS: "linux", Online: true,
      },
      Peer: {
        router: {
          ID: "r1", HostName: "gateway", DNSName: "gateway.example.ts.net.", OS: "linux", Online: true,
          CurAddr: "198.51.100.5:41641",
          PrimaryRoutes: ["10.0.0.0/24", "0.0.0.0/0", "::/0", "192.168.10.0/24", "10.0.0.0/24"],
        },
      },
    }));
    expect(snap.health).toEqual(["Some peers are advertising routes but --accept-routes is false"]);
    expect(snap.updateAvailable).toBe(true);
    expect(snap.latestVersion).toBe("1.106.4");
    expect(snap.urgentUpdate).toBe(true);
    expect(snap.devices.find((d) => d.id === "r1")?.primaryRoutes).toEqual(["10.0.0.0/24", "192.168.10.0/24"]);
    expect(snap.devices.find((d) => d.id === "s1")?.primaryRoutes).toBeUndefined();
  });

  test("REMOTE_SCRIPT collects PSI, reboot-required, ZFS zpool health, and deduplicated btrfs device stats", () => {
    expect(REMOTE_SCRIPT).toContain("/proc/pressure/$p");
    expect(REMOTE_SCRIPT).toContain("/run/reboot-required");
    expect(REMOTE_SCRIPT).toContain("@@STORAGE_HEALTH@@");
    expect(REMOTE_SCRIPT).toContain("zpool list -H -o name,health,cap");
    expect(REMOTE_SCRIPT).toContain("btrfs device stats");
  });

  test("every v1.1.0 alert (ZFS/btrfs health, PSI, reboot, Tailscale health & urgent update) is muteable to all-green", () => {
    const panel = readFileSync(new URL("../Panel.qml", import.meta.url), "utf8");
    const fn = (name: string) =>
      panel.match(new RegExp(`function ${name}\\([^)]*\\)\\s*\\{[\\s\\S]*?\\n  \\}`))?.[0] || "";
    const fnNames = [
      "isIpAddress", "normalizedHost", "deviceAliases", "deviceMatchesHost", "deviceForTarget",
      "warningIds", "isWarningMuted", "isPatternMuted", "matchesMutePattern", "legacyWarningId",
      "isHostMuted", "toggleWarningMute", "muteIssues", "containerWarningId",
      "plain", "keyExpiryInfo", "displayHostName", "displayMetricLabel", "displayMetricDetail",
      "displayContainerName", "formatBytes", "formatUptime", "levelFor", "liveCpuUtilization",
      "sharedMountsOf", "diskShareSuffix", "poolHealthState", "poolHealthForDisk", "psiSummary",
      "diskTooltip", "hostRows", "containerState",
      "sourceFor", "sourceName", "summaryFor", "activeIssuesFor", "fleetActiveIssues", "worstState",
    ];
    const src = fnNames.map(fn).join("\n");
    const h = new Function(
      "state",
      `
      var hostList = state.hostList;
      var metricsSource = "ssh", sshOverrides = [];
      var tailnetDevices = state.tailnetDevices;
      var snapshotsByHost = state.snapshotsByHost;
      var hostFetchFailedByHost = {};
      var mutedWarningsByHost = {};
      var mutedHostAlerts = [];
      var tailnetError = "";
      var tailnetHealth = state.tailnetHealth;
      var tailnetUrgentUpdate = state.tailnetUrgentUpdate;
      var tailnetInitialScanComplete = true;
      var alertPolicyRevision = 0;
      var privacyMode = false;
      var containers = [];
      function writeSelection() {}
      ${src}
      return {
        fleetActiveIssues,
        muteIssues,
        worstState,
        toggleWarningMute,
      };
      `,
    )({
      hostList: ["nas-a", "laptop-b"],
      tailnetDevices: [
        { id: "1", name: "nas-a", hostName: "nas-a", dnsName: "nas-a.example.ts.net", sshHost: "nas-a", ips: ["100.64.0.1"], os: "linux", kind: "Linux server", online: true, supportsMetrics: true },
        { id: "2", name: "laptop-b", hostName: "laptop-b", dnsName: "laptop-b.example.ts.net", sshHost: "laptop-b", ips: ["100.64.0.2"], os: "linux", kind: "Linux host", online: true, supportsMetrics: true },
      ],
      snapshotsByHost: {
        "nas-a": {
          schemaVersion: 1, error: "", containers: [],
          host: {
            hostname: "nas-a", cpuCount: 8, load1: 0.2, load5: 0.2, load15: 0.2, uptimeSeconds: 9999,
            memTotalBytes: 10000, memAvailableBytes: 8000, swapUsedBytes: 0, netRxBytes: 0, netTxBytes: 0,
            disks: [{ mount: "/vault", source: "vault", fstype: "zfs", totalBytes: 10000, usedBytes: 2000, sharedMounts: [] }],
            storageHealth: [
              { kind: "zfs", name: "vault", health: "FAULTED", capacityPercent: 20 },
              { kind: "zfs", name: "cleanpool", health: "ONLINE", capacityPercent: 10 },
            ],
            psi: { cpuAvg60: 2.0, memAvg60: 1.0, ioAvg60: 30.0 },
            rebootRequired: true,
          },
        },
        "laptop-b": {
          schemaVersion: 1, error: "", containers: [],
          host: {
            hostname: "laptop-b", cpuCount: 8, load1: 0.2, load5: 0.2, load15: 0.2, uptimeSeconds: 9999,
            memTotalBytes: 10000, memAvailableBytes: 8000, swapUsedBytes: 0, netRxBytes: 0, netTxBytes: 0,
            disks: [{ mount: "/", source: "/dev/sda2", fstype: "btrfs", totalBytes: 10000, usedBytes: 2000, sharedMounts: [] }],
            storageHealth: [{ kind: "btrfs", name: "/", health: "ERRORS", errors: 2 }],
            psi: { cpuAvg60: 0.5, memAvg60: 0.0, ioAvg60: 0.1 },
          },
        },
      },
      tailnetHealth: ["Some peers are advertising routes"],
      tailnetUrgentUpdate: true,
    });

    expect(h.worstState()).toBe("fail");
    const issues = h.fleetActiveIssues();
    expect(issues.map((i: { host: string; id: string }) => `${i.host}:${i.id}`).sort()).toEqual([
      "__tailnet__:tailnet-health",
      "__tailnet__:tailscale-update",
      "laptop-b:pool-btrfs-/",
      "nas-a:pool-zfs-vault",
      "nas-a:psi-pressure",
      "nas-a:reboot-required",
    ]);

    h.muteIssues(issues);
    expect(h.fleetActiveIssues()).toEqual([]);
    expect(h.worstState()).toBe("pass");

    // Unmuting tailnet-health flips worstState back to warn immediately
    h.toggleWarningMute("__tailnet__", "tailnet-health");
    expect(h.worstState()).toBe("warn");
  });

  test("QML wires 1-9 host chip index hints, Sparkline hover tooltips, FleetView clickable issue mutes, and v1.1.0 privacy masks", () => {
    const panel = readFileSync(new URL("../Panel.qml", import.meta.url), "utf8");
    const spark = readFileSync(new URL("../ui/Sparkline.qml", import.meta.url), "utf8");
    const fleet = readFileSync(new URL("../ui/FleetView.qml", import.meta.url), "utf8");
    const about = readFileSync(new URL("../ui/AboutView.qml", import.meta.url), "utf8");

    expect(panel).toContain('if (privacyMode && id.indexOf("pool-") === 0) return "Storage pool"');
    expect(panel).toContain('if (id === "tailscale-routes")');
    expect(panel).toContain('if (id.indexOf("pool-") === 0) return "Storage pool health alert"');
    expect(panel).toContain("visible: parent.parent.index < 9");
    expect(panel).toContain("id: rebootPill");
    expect(panel).toContain("id: psiPill");
    expect(panel).toContain("function sparklineTooltip(");
    expect(spark).toContain("property string tooltipText:");
    expect(spark).toContain("id: sparkHover");
    expect(fleet).toContain("id: issueSubMouse");
    expect(fleet).toContain("root.host.toggleWarningMute(rowCard.target, rowCard.issues[0].id)");
    expect(about).toContain("tailnetUpdateAvailable");
    expect(about).toContain("tailnetHealth");
  });
});
