export type FlowState = "pass" | "running" | "warn" | "fail" | "unknown" | "idle";

export type ContainerRuntime = "docker" | "podman" | "kvm" | "pve" | "lxc";

export type TailnetConnectionType = "self" | "direct" | "relay" | "unknown" | "offline";

export interface PsiMetrics {
  /** 1-minute "some" stall percentage (0..100). */
  cpuAvg60: number | null;
  memAvg60: number | null;
  ioAvg60: number | null;
}

export interface StoragePoolHealth {
  kind: "zfs" | "btrfs";
  /** ZFS pool name or btrfs primary mount point. */
  name: string;
  /** ZFS state ("ONLINE", "DEGRADED", "FAULTED", ...) or btrfs ("OK", "ERRORS"). */
  health: string;
  /** Sum of btrfs device error counters when kind === "btrfs". */
  errors?: number;
  /** ZFS capacity percentage when reported. */
  capacityPercent?: number | null;
}

export interface HostMetrics {
  hostname: string;
  cpuCount: number;
  load1: number;
  load5: number;
  load15: number;
  uptimeSeconds: number;
  memTotalBytes: number;
  memUsedBytes: number;
  memAvailableBytes: number;
  swapTotalBytes: number;
  swapUsedBytes: number;
  disks: DiskMetrics[];
  /** Cumulative counters; the panel derives rates between refreshes. */
  netRxBytes: number | null;
  netTxBytes: number | null;
  /** Cumulative /proc/stat jiffies; the panel derives live CPU % between refreshes. */
  cpuTicksTotal?: number;
  cpuTicksIdle?: number;
  /** Fraction busy from a Grafana rate query, including on first refresh. */
  cpuUtilization?: number;
  /** Human-readable OS name from /etc/os-release PRETTY_NAME. */
  osName?: string;
  /** Kernel release from uname -r. */
  kernel?: string;
  /** CPU package temperature in Celsius when exposed by hwmon or thermal_zone. */
  cpuTempC?: number | null;
  /** Failed systemd unit names (capped at 16). Empty when clean or non-systemd. */
  failedUnits?: string[];
  /** Linux Pressure Stall Information (/proc/pressure/{cpu,memory,io} some avg60). */
  psi?: PsiMetrics;
  /** True when /run/reboot-required or /var/run/reboot-required exists. */
  rebootRequired?: boolean;
  /** Read-only ZFS zpool health and btrfs device error summaries. */
  storageHealth?: StoragePoolHealth[];
}

export interface DiskMetrics {
  mount: string;
  totalBytes: number;
  usedBytes: number;
  availBytes: number;
  /** Filesystem source as df reports it, e.g. "/dev/mapper/root" or "vault". */
  source?: string;
  /** Filesystem type, e.g. "btrfs", "zfs", or "ext4". */
  fstype?: string;
  /**
   * Other mount points backed by this same filesystem — btrfs subvolumes,
   * ZFS datasets in the same pool, or bind mounts. They share one allocation
   * pool, so they are reported as one disk rather than several identical ones.
   * Absent on snapshots cached by versions before grouping existed.
   */
  sharedMounts?: string[];
}

export interface ContainerMetrics {
  name: string;
  /** docker, podman, kvm, pve (Proxmox QEMU VM), or lxc (Proxmox LXC). */
  runtime?: ContainerRuntime;
  image: string;
  status: string;
  state: string;
  health: string;
  restarts: number;
  startedAt: string;
  oomKilled: boolean;
  cpuPercent: number | null;
  memUsageBytes: number | null;
  memLimitBytes: number | null;
  memPercent: number | null;
  netIo: string;
  blockIo: string;
  pids: number | null;
  /** Allocated vCPU count for KVM/Proxmox VMs when available. */
  vcpus?: number | null;
}

export interface ServerSnapshot {
  schemaVersion: 1;
  /** Older snapshots have no source and were always collected via SSH. */
  source?: "ssh" | "grafana";
  generatedAt: string;
  sshHost: string;
  host: HostMetrics | null;
  containers: ContainerMetrics[];
  error: string;
  /** End-to-end collector latency, not a network ping. */
  rttMs?: number | null;
}

export interface TailnetDevice {
  id: string;
  name: string;
  hostName: string;
  dnsName: string;
  os: string;
  kind: string;
  online: boolean;
  ips: string[];
  tags: string[];
  lastSeen: string;
  active: boolean;
  self: boolean;
  sshHost: string;
  supportsMetrics: boolean;
  /** DERP relay region code (e.g. "atl") when relayed or assigned. */
  relay?: string;
  /** Direct endpoint IP:port when connected peer-to-peer. */
  curAddr?: string;
  /** Derived Tailscale link state for badges. */
  connectionType?: TailnetConnectionType;
  /** True when this node is currently the active exit node. */
  exitNode?: boolean;
  /** True when this node advertises itself as an exit node. */
  exitNodeOption?: boolean;
  /** ISO timestamp when node key expires, or empty when key expiry is disabled. */
  keyExpiry?: string;
  /** True when Tailscale reports the node key is already expired. */
  keyExpired?: boolean;
  /** Tailscale tunnel bytes received/transmitted. */
  rxBytes?: number;
  txBytes?: number;
  /** Advertised primary subnet routes (excluding default 0.0.0.0/0 and ::/0). */
  primaryRoutes?: string[];
}

export interface TailnetSnapshot {
  schemaVersion: 1;
  generatedAt: string;
  backendState: string;
  devices: TailnetDevice[];
  error: string;
  /** Local Tailscale daemon version string when reported. */
  version?: string;
  /** Daemon-reported health warning strings from tailscale status --json. */
  health?: string[];
  /** Latest Tailscale version when ClientVersion reports an available update. */
  latestVersion?: string;
  /** True when ClientVersion.RunningLatest is explicitly false. */
  updateAvailable?: boolean;
  /** True when ClientVersion flags an urgent security update. */
  urgentUpdate?: boolean;
}
