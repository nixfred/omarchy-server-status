export type FlowState = "pass" | "running" | "warn" | "fail" | "unknown" | "idle";

export type ContainerRuntime = "docker" | "podman" | "kvm" | "pve" | "lxc";

export type TailnetConnectionType = "self" | "direct" | "relay" | "unknown" | "offline";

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
  netRxBytes: number;
  netTxBytes: number;
  /** Cumulative /proc/stat jiffies; the panel derives live CPU % between refreshes. */
  cpuTicksTotal?: number;
  cpuTicksIdle?: number;
  /** Human-readable OS name from /etc/os-release PRETTY_NAME. */
  osName?: string;
  /** Kernel release from uname -r. */
  kernel?: string;
  /** CPU package temperature in Celsius when exposed by hwmon or thermal_zone. */
  cpuTempC?: number | null;
  /** Failed systemd unit names (capped at 16). Empty when clean or non-systemd. */
  failedUnits?: string[];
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
  generatedAt: string;
  sshHost: string;
  host: HostMetrics | null;
  containers: ContainerMetrics[];
  error: string;
  /** End-to-end SSH telemetry round-trip time in milliseconds. */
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
}

export interface TailnetSnapshot {
  schemaVersion: 1;
  generatedAt: string;
  backendState: string;
  devices: TailnetDevice[];
  error: string;
  /** Local Tailscale daemon version string when reported. */
  version?: string;
}
