<div align="center">

<img src="assets/banner.jpg" alt="Tailscale Host Monitor v1.0.0: Pulse-series fleet cockpit for the Omarchy bar" width="100%">

# Tailscale Host Monitor

**Your whole tailnet, one glowing chip in the bar. Green means go.**

[![CI](https://img.shields.io/github/actions/workflow/status/nixfred/omarchy-server-status/ci.yml?branch=main&style=flat-square&label=CI)](https://github.com/nixfred/omarchy-server-status/actions/workflows/ci.yml)
[![Version 1.2.1](https://img.shields.io/badge/version-1.2.1-43f2a1?style=flat-square)](./manifest.json)
[![Omarchy plugin](https://img.shields.io/badge/Omarchy-bar%20widget-38bdf8?style=flat-square)](https://omarchy.org)
[![Tailscale native](https://img.shields.io/badge/Tailscale-native%20discovery-5eead4?style=flat-square)](https://tailscale.com)
[![Runs on Bun](https://img.shields.io/badge/runtime-Bun%201.2%2B-c084fc?style=flat-square)](https://bun.sh)
[![Agents installed](https://img.shields.io/badge/agents%20installed-zero-34d399?style=flat-square)](#architecture)
[![License MIT](https://img.shields.io/badge/license-MIT-8fa9c9?style=flat-square)](./LICENSE)

</div>

---

You run a homelab, a Proxmox hypervisor, a few VPSes, and Docker or Podman services. You should not have to open a browser tab or deploy agents everywhere to answer the only question you actually ask all day:

> **Is everything OK over there?**

**SSH is the default.** Already collecting metrics in Grafana? [Set up Grafana](#grafana-setup) and switch sources in **About**. You can keep individual Linux hosts on SSH for workload details. Tailscale discovery and right-click SSH work in either mode.

Nothing is installed, written, or left running on any remote server.

## Live Cockpit Tour

### Pulse Bar Indicator (`HostChip`)

<div align="center">
<img src="assets/screenshot-bar.png" alt="Pulse-series glowing HostChip bar indicator in the Omarchy bar" width="320">
</div>

*Live Canvas silicon die in the Omarchy bar: three blades track fleet presence, health, and workload density while the outer aura and beacon mirror the worst unmuted state across your monitored nodes. Switchable back to a minimal glyph via `barStyle`.*

### 1. Host Cockpit (`Host` tab)

<img src="assets/screenshot-host.png" alt="Host telemetry cockpit showing CPU and RAM arc gauges, network sparkline, btrfs and ZFS storage pools, and Docker/Podman/LXC/KVM/Proxmox workloads" width="100%">

*Real Omarchy Tokyo Night theme render: live 240-degree arc gauges, rolling sparklines, CPU package temperature, SSH probe RTT, Tailscale link state (`Direct` vs `DERP`), grouped btrfs + ZFS storage pools (`Disk / +3`, `Disk /vault +4`), runtime filter pills, and bounded in-place workload scrolling with zero page scroll.*

### 2. Fleet Telemetry Matrix (`Fleet` tab)

<img src="assets/screenshot-fleet.png" alt="Fleet telemetry matrix displaying all monitored hosts side by side with link type, RTT, CPU, RAM, disk bars, and workload counts" width="100%">

*Every monitored host on one screen, sortable by custom order, alerts, CPU, memory, or worst disk. Click any row to jump straight to its Host cockpit; right-click to open an SSH terminal; click the bell to mute or unmute host alerts.*

### 3. Tailscale Node Manager (`Nodes` tab)

<img src="assets/screenshot-nodes.png" alt="Searchable Tailscale Node Manager with instant filter bar and category pills" width="100%">

*Instant search by hostname, DNS name, IP, OS, or tag (`/` shortcut), category filters (`All`, `Selected`, `Online`, `Linux`, `Other`), `SELF` indicator, and stale saved-target cleanup for nodes removed from your tailnet.*

### 4. About & Diagnostics (`About` tab)

<img src="assets/screenshot-grafana.png" alt="About tab with Grafana selected, a per-host SSH override, Grafana setup link, status cards and shortcuts" width="100%">

*Full orbital `HostChip`, live Tailscale daemon and fleet health cards, transparent `ThemePalette` guard status (showing whether your active Omarchy theme passed or fell back and why), and a complete keyboard and mouse reference.*

---

## Architecture

<img src="assets/architecture.jpg" alt="Architecture diagram showing Omarchy Bar and Pulse Cockpit talking to local Bun backend, Tailscale daemon, and read-only SSH collector" width="100%">

```mermaid
flowchart LR
  subgraph Desktop["Omarchy Desktop (Quickshell + Qt 6)"]
    Bar["HostChip Bar Widget"]
    Cockpit["Pulse Cockpit (Host | Fleet | Nodes | About)"]
    Theme["ThemePalette Guard (colors.toml)"]
    Cache["0600 Snapshot Cache (~/.cache)"]
    Bar <--> Cockpit
    Theme --> Cockpit
    Cockpit <--> Cache
  end

  subgraph Local["Local Bun Backend (Bounded Streams)"]
    TS["tailscale status --json"]
    SSH["Read-Only SSH Collector (1 Round Trip, BatchMode=yes)"]
    Grafana["Optional Grafana collector"]
  end

  subgraph Remote["Remote Linux Servers (Zero Agents)"]
    Vitals["/proc/stat, /proc/meminfo, /proc/net/dev, hwmon, systemd"]
    Disks["Hang-Safe df + btrfs & ZFS Pool Grouping"]
    Containers["Docker + Podman + Proxmox LXC (pct)"]
    VMs["KVM/libvirt (system + session) + Proxmox VE (qm)"]
  end

  Cockpit --> TS
  Cockpit -->|Default| SSH
  Cockpit -->|Opt in| Grafana
  Grafana --> Proxy["Grafana data source proxy"] --> Prom["Prometheus node metrics"]
  SSH --> Vitals
  SSH --> Disks
  SSH --> Containers
  SSH --> VMs
```

Each host refresh uses **one read-only SSH round trip** or **one Grafana query**. A Grafana query error never triggers a fallback login.

- **Tailscale-native discovery**: reads `tailscale status --json` locally without probing your tailnet. Surfaces `Direct` vs `DERP` relay region, exit-node status, tunnel traffic, node tags, and **key-expiry warnings** (warns within 14 days, red when expired).
- **Host vitals**: reads `/proc/loadavg`, `/proc/uptime`, `/proc/stat` (exact live CPU utilization % between refreshes), `/proc/meminfo` (BusyBox and locale safe, with `free -b` fallback), `/proc/net/dev` (colon-safe parsing for >100 GiB counters), `/etc/os-release`, `uname -r`, CPU thermal sensors (`hwmon`/`thermal_zone`), failed systemd units, and end-to-end SSH probe RTT.
- **Storage pool grouping**: runs `timeout 4 df` with local-only fallback (`df -l`) so a hung NFS mount never stalls host collection. Collapses **btrfs subvolumes** and **ZFS datasets sharing a pool** (`vault`, `vault/pbs`, `vault/backups`) into one card (`Disk /vault +4`) reporting the fullest dataset, with every mount listed in the hover tooltip. Filters pseudo-filesystems (`iso9660`, `efivarfs`, `fuse.lxcfs`, `/etc/pve`, `/run/*`).
- **Multi-runtime workloads**: collects **Docker**, **Podman** (including rootless), **Proxmox LXC (`pct`)**, **KVM/libvirt** (`qemu:///system` and `qemu:///session` together, including vCPU counts), and **Proxmox VE QEMU VMs (`qm`)** in the same round trip. Unprivileged commands are attempted before `sudo -n` so hosts without passwordless sudo do not fill `/var/log/auth.log`. Cleanly stopped Proxmox VMs and LXCs render as calm `idle` so hypervisors holding templates and stopped guests never spam false warnings.

---

## Key Capabilities

- **Zero-page-scroll cockpit**: fixed command header, monitored chip rail, telemetry ribbon, vitals deck, and footer stay pinned while long lists (Fleet rows, Nodes grid, Storage pools >8, Workloads deck) scroll smoothly in place inside bounded boxes. Verified at both `1600x1000` and `1920x1080` logical viewports with zero clipping.
- **Muting without lying to yourself**: click any warning or critical metric, container, VM, or failed systemd banner to toggle per-host `MUTE`/`MUTED` (plus prefix wildcards like `"container-kvm-test-drive-*"` in `~/.config/omarchy/server-status.json`), or click **HOST ALERTS** for whole-host maintenance muting. Cards keep their real numbers and colors so a maintenance window never turns into a blind spot.
- **Session privacy mode**: press `P` or click the eye icon in the cockpit header (or enable `privacyMode` in plugin settings) to mask hostnames, Tailscale IPs, MagicDNS names, disk mount paths, container/VM names, failed unit names, and remote errors for screenshots and screen sharing.
- **Theme-aware status guard**: reads Omarchy's active `colors.toml` (updating live on IPC theme switches and panel open) and validates saturation, perceptual distance, background contrast, and hue bands in `ThemePalette.js`. Themes whose colors swap or flatten traffic-light roles (`hackerman`, `matte-black`, `lumon`, `vantablack`, `white`) automatically keep the built-in `#69c58a` / `#e5b45d` / `#e66a6a` fallback.
- **Startup sweep** checks saved hosts sequentially before sending notifications. SSH probes have a two-second pause during startup.
- **Saved targets no longer on the tailnet**: appear as dedicated red **"not on tailnet"** chips (only after a clean Tailscale discovery scan, never on a daemon error) with one-click **Remove** in both the Host ribbon and the Nodes tab.
- **Drag-to-reorder chips**: drag any monitored host chip to reorder and persist `monitoredHosts` immediately.

---

## Requirements

- [Omarchy](https://omarchy.org) Shell with third-party plugin support (Quickshell + Qt 6)
- [Bun](https://bun.sh) 1.2 or newer reachable from the shell's PATH (`pacman -S bun`, or symlink into `~/.local/bin` or `/usr/local/bin`)
- [Tailscale](https://tailscale.com) installed locally for node discovery
- Key-based passwordless SSH (`BatchMode=yes`) for SSH monitoring, or a Grafana server with a Prometheus data source for Grafana monitoring
- Optional remote runtimes (no install needed): `docker`, `podman`, `virsh`, Proxmox `qm` / `pct`

## Install & Update

```bash
omarchy plugin add https://github.com/nixfred/omarchy-server-status --enable --yes
```

From a local clone:

```bash
omarchy plugin validate ~/path/to/omarchy-server-status
omarchy plugin add file://$HOME/path/to/omarchy-server-status --enable --yes
```

Remove:

```bash
omarchy plugin remove io.github.nixfred.tailscale-host-monitor
```

Your saved node selection and mute rules remain in `~/.config/omarchy/server-status.json` unless you delete that file as well.

---

## Grafana setup

Skip this section to stay on SSH. Grafana mode queries existing **Prometheus node metrics** through the [Grafana data source proxy](https://grafana.com/docs/grafana/latest/developer-resources/api-reference/http-api/api-legacy/data_source/#data-source-proxy-calls). It needs no dashboard or direct Prometheus connection.

1. In Grafana Explore, select your Prometheus data source and run `node_load5`. Check the `instance` and `job` labels. Copy the **data source UID** from its settings URL. The dashboard UID and the display name are different values.
2. Create a [Grafana service account](https://grafana.com/docs/grafana/latest/administration/service-accounts/) with permission to query that data source. Use the least access your installation supports. Create a separate token per desktop.
3. On each desktop, create a private profile outside the plugin and any synced dotfiles. Edit the profile locally so the token stays out of shell history.

```bash
profile="$HOME/.config/tailscale-host-monitor/grafana.json"
mkdir -p -m 700 "$(dirname "$profile")"
(umask 077 && touch "$profile")
chmod 600 "$profile"
"${EDITOR:-nano}" "$profile"
```

Start with these fields. Replace the example URL and UID. Add a `token` field containing your service account token as a JSON string. Omit that field only for anonymous access. Use an HTTPS base URL including any subpath. Plain HTTP works only on loopback.

```json
{
  "url": "https://grafana.example.org",
  "datasourceUid": "prometheus",
  "job": "node",
  "instances": {
    "atlas.example.ts.net": "192.0.2.10:9100"
  }
}
```

`job` and `instances` are optional. Remove both for automatic matching by saved hostname or its short name, with an optional port. An IP address matches as a whole. For a custom label, map the exact saved target to its exact Prometheus `instance` as above. Set `job` to distinguish multiple scrape jobs.

4. In **About**, select **Grafana** under **Metrics**. Check the Host tab for the source, query duration and sample time. To monitor one Linux host over SSH, select that machine and choose **Use SSH here** in About. Click **SSH override on** to return it to Grafana. Selecting **SSH** switches the fleet back. The panel saves your choice and exceptions in `~/.config/omarchy/server-status.json`. Keep all credentials in the private profile.

**Coverage.** Node Exporter or Grafana Alloy must supply CPU, load, uptime and memory metrics. Filesystem, network, swap, CPU temperature, pressure, ZFS, failed units and reboot indicators depend on the exported series. macOS hosts with Darwin node metrics can also report vitals. CPU utilization uses the two-minute idle rate when available. Network rates need two distinct samples. Container and VM inventories, btrfs errors and mounts excluded by the exporter require SSH.

On macOS, the monitor groups APFS volumes by container and keeps the root volume. It skips devicefs and other mounts marked read-only, including installers and simulator images.

**Troubleshooting.** HTTP 401/403 usually means the token or query permission needs attention. For missing or ambiguous data, compare the saved name against `node_load5` in Explore. The collector rejects down targets, samples older than three minutes, and samples more than 30 seconds in the future. It uses a ten-second timeout and a 2 MiB response limit. After editing the profile, press `r` to retry. If you stop using Grafana, revoke the token in Grafana.

## Shortcuts & Controls

| Input | Action |
| --- | --- |
| `1`-`9` | Switch directly to monitored host 1 through 9 |
| `Left` / `Right` | Cycle cockpit tabs (`Host` / `Fleet` / `Nodes` / `About`) |
| `r` | Refresh selected host and Tailscale presence |
| `R` | Refresh all monitored hosts and Tailscale presence |
| `T` | Open SSH terminal to the selected host |
| `B` | Open `btop` / `htop` / `top` over SSH on the selected host |
| `P` | Toggle session privacy mask |
| `/` | Jump straight to the Nodes tab search input |
| `E` | Open `~/.config/omarchy/server-status.json` in your editor |
| `Esc` | Return to Host tab (or close the cockpit) |
| **Bar Left-click** | Toggle the cockpit popup |
| **Bar Middle-click** | Refresh all monitored hosts |
| **Bar Right-click** | Open SSH terminal to the active host |
| **Chip Left / Right / Drag** | Inspect host / Open SSH terminal / Reorder persistently |

## Settings

| Key | Default | Description |
| --- | --- | --- |
| `metricsSource` | `SSH` | Widget default, either `SSH` or `Grafana`. A saved choice in About takes precedence |
| `sshHosts` | *(empty)* | Legacy seed on first run; manage nodes from the `Nodes` tab afterward |
| `hostScanPreset` | `30 seconds` | Selected-host cadence while the cockpit is open |
| `customHostScanSec` | `30` | Custom seconds when `hostScanPreset` is `Custom` |
| `tailnetScanPreset` | `5 minutes` | Local `tailscale status --json` discovery cadence |
| `customTailnetScanSec` | `300` | Custom seconds when `tailnetScanPreset` is `Custom` |
| `allHostsScanPreset` | `5 minutes` | Background sweep cadence across selected hosts |
| `customAllHostsScanSec` | `300` | Custom seconds when `allHostsScanPreset` is `Custom` |
| `panelWidth` | `1040` | Cockpit popup width in layout units (`320`-`1400`) |
| `barStyle` | `chip` | `chip` (Pulse glowing Canvas die) or `icon` (minimalist glyph + dot) |
| `animateChip` | `true` | Subtle orbital and scan animation (auto-disabled under Reduce Motion) |
| `privacyMode` | `false` | Persistent privacy mask for screenshots and screen sharing |

## CLI Diagnostics & Testing

Run the collector standalone outside Omarchy to inspect raw JSON output:

```bash
bun run backend/server-status.ts tailnet
bun run backend/server-status.ts status --host <ssh-alias>
bun run backend/server-status.ts status --source grafana --host atlas.example.ts.net
```

Run the test suite and bundle check, including a local mock Grafana server and an isolated profile:

```bash
bun run check
omarchy plugin validate .
```

## The Observer Effect: Why Alerts Judge 5-Minute Load

Opening an SSH session runs PAM session hooks and `/etc/update-motd.d/` scripts concurrently with container queries, briefly spiking the kernel run queue on 2-4 core VMs. A 1-minute load sample inside that burst triggers false alerts on idle servers followed immediately by recovery notifications.

The plugin evaluates thresholds on **`load5 / cpuCount`** (warn at `0.7`, critical at `1.0`) while still displaying `1m`, `5m`, and `15m` load averages plus exact live CPU utilization % derived from `/proc/stat` deltas. Diagnosed by [@kanthi](https://github.com/kanthi) in [#1](https://github.com/nixfred/omarchy-server-status/pull/1).

## Security Architecture

- **Read-only remote probe**: zero writes, zero daemons, zero remote cleanup.
- **Zero secret leaks**: narrow `inspect` / `domstats` formatting excludes container environment variables and libvirt domain XML.
- **Strict `Text.PlainText` everywhere**: every `Text` element across `Panel.qml` and `ui/*.qml` pins `textFormat: Text.PlainText` (enforced by CI). Strings crossing shell-owned sinks (`PanelToolTip`, bar tooltip, `notify-send`) are stripped of markup, C0/C1, and bidi control characters and length-capped via `plain()`.
- **Bounded streams & cardinality**: producer byte budgets (`1 MiB` SSH stdout, `16 KiB` stderr, `4 MiB` Tailscale JSON) plus `SplitParser` guards in QML, capped at 256 workloads, 64 storage pools, 16 failed systemd units, and 512 tailnet nodes.
- **Option termination & fail-closed SSH**: `ssh -o BatchMode=yes -o ConnectTimeout=8 -- <host>` prevents option injection and password-prompt hangs.
- **Private cache permissions**: `~/.cache/omarchy-server-status-snapshots.json` is `chmod 600` and contains sanitized metrics only.

## Credits

The agentless core (read-only SSH collector, Docker parsing, and narrow `docker inspect` formatting) is the original work of **[ryu](https://github.com/ryuhzk)**. The Pulse-series cockpit UI, Tailscale discovery and link telemetry, Fleet Matrix, searchable Node Manager, ZFS/btrfs pool grouping, Podman/KVM/Proxmox VE collectors, alert muting, snapshot caching, and theme-guarded palette system were built on top of that foundation.

Built against the [Omarchy](https://omarchy.org) Shell plugin API and rendered with [Quickshell](https://quickshell.outfoxxed.me).

> Not affiliated with, endorsed by, or sponsored by Tailscale Inc. Tailscale is a trademark of Tailscale Inc.

## License

[MIT](./LICENSE)
