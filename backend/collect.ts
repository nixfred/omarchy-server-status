import type {
  ContainerMetrics,
  DiskMetrics,
  HostMetrics,
  PsiMetrics,
  ServerSnapshot,
  StoragePoolHealth,
} from "./model";

const SSH_TIMEOUT_MS = 20_000;
const KILL_ESCALATION_MS = 1_000;
const MAX_SSH_STDOUT_BYTES = 1_048_576; // 1 MiB
const MAX_SSH_STDERR_BYTES = 16_384;
const MAX_STDERR_DRAIN_BYTES = 131_072; // 128 KiB hard ceiling before killing runaway stderr
const MAX_CONTAINERS = 256;
export const MAX_DISKS = 64;
const MAX_FAILED_UNITS = 16;
const MAX_STORAGE_POOLS = 32;

/**
 * Send SIGTERM to a subprocess and escalate to SIGKILL after KILL_ESCALATION_MS
 * if it has not exited yet. Returns a cancel handle to clear the escalation
 * timer once process.exited resolves.
 */
export function terminateProcess(
  proc: { kill: (signal?: number | NodeJS.Signals) => void },
): () => void {
  let killTimer: ReturnType<typeof setTimeout> | null = null;
  try {
    proc.kill();
  } catch {
    // already exited
  }
  killTimer = setTimeout(() => {
    try {
      proc.kill(9);
    } catch {
      // already exited
    }
  }, KILL_ESCALATION_MS);
  return () => {
    if (killTimer !== null) {
      clearTimeout(killTimer);
      killTimer = null;
    }
  };
}

/**
 * Collect stderr up to maxBytes without immediately killing the child on minor
 * warnings/MOTD noise. If stderr keeps streaming past maxDrainBytes, invoke
 * onRunaway so an infinite error loop still terminates cleanly.
 */
export async function readStderrBounded(
  stream: ReadableStream<Uint8Array>,
  maxBytes: number,
  onRunaway: () => void,
  maxDrainBytes = MAX_STDERR_DRAIN_BYTES,
): Promise<{ text: string; overflow: boolean; runaway: boolean }> {
  const reader = stream.getReader();
  const chunks: Uint8Array[] = [];
  let kept = 0;
  let total = 0;
  let overflow = false;
  let runaway = false;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      total += value.byteLength;
      if (!overflow) {
        if (kept + value.byteLength <= maxBytes) {
          chunks.push(value);
          kept += value.byteLength;
        } else {
          const remaining = maxBytes - kept;
          if (remaining > 0) chunks.push(value.subarray(0, remaining));
          overflow = true;
        }
      }
      if (total > maxDrainBytes) {
        runaway = true;
        onRunaway();
        break;
      }
    }
  } finally {
    reader.cancel().catch(() => {});
  }
  return { text: Buffer.concat(chunks).toString("utf8"), overflow, runaway };
}

/**
 * Collect a stream under a byte budget. The cap sits at the producer,
 * before the bytes accumulate in memory; overflow kills the child via
 * onOverflow and is reported rather than silently truncated.
 */
export async function readBounded(
  stream: ReadableStream<Uint8Array>,
  maxBytes: number,
  onOverflow: () => void,
): Promise<{ text: string; overflow: boolean }> {
  const reader = stream.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      total += value.byteLength;
      if (total > maxBytes) {
        onOverflow();
        return { text: "", overflow: true };
      }
      chunks.push(value);
    }
  } finally {
    reader.cancel().catch(() => {});
  }
  return { text: Buffer.concat(chunks).toString("utf8"), overflow: false };
}

/**
 * One read-only remote script per refresh.
 *
 * Collects kernel telemetry (/proc/loadavg, /proc/uptime, /proc/stat,
 * /proc/meminfo, /proc/net/dev, hwmon/thermal, failed systemd units),
 * storage pools (df with hang protection), Docker and Podman independently,
 * KVM/libvirt domains across both system and session URIs, and Proxmox VE
 * QEMU/LXC guests (qm/pct) when present. Unprivileged access is attempted
 * before `sudo -n` so hosts without passwordless sudo do not fill auth logs.
 * `inspect` / `domstats` stay narrow so environment variables and domain XML
 * never leave the host.
 */
export const REMOTE_SCRIPT = `
emulate sh 2>/dev/null || true
set -o pipefail 2>/dev/null || true
run_to() {
  if command -v timeout >/dev/null 2>&1; then
    timeout "$@"
  else
    shift
    "$@"
  fi
}
HAS_SUDO=0
if [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1 && sudo -n true >/dev/null 2>&1; then
  HAS_SUDO=1
fi
echo "@@HOST@@"
hostname 2>/dev/null || uname -n 2>/dev/null || cat /proc/sys/kernel/hostname 2>/dev/null || echo unknown
nproc 2>/dev/null || grep -c ^processor /proc/cpuinfo 2>/dev/null || echo 1
cat /proc/loadavg
cat /proc/uptime
echo "@@STAT@@"
head -n 1 /proc/stat 2>/dev/null || true
echo "@@SYS@@"
printf 'KERNEL=%s\n' "$(uname -r 2>/dev/null || true)"
printf 'OS=%s\n' "$(sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | head -n 1 | tr -d '\"')"
TEMP_RAW=""
for hw in $(ls -d /sys/class/hwmon/hwmon* 2>/dev/null); do
  [ -r "$hw/name" ] && [ -r "$hw/temp1_input" ] || continue
  case "$(cat "$hw/name" 2>/dev/null)" in
    k10temp|coretemp|zenpower|cpu_thermal|x86_pkg_temp|soc_thermal|acpitz)
      TEMP_RAW=$(cat "$hw/temp1_input" 2>/dev/null || true)
      [ -n "$TEMP_RAW" ] && break
      ;;
  esac
done
if [ -z "$TEMP_RAW" ] && [ -r /sys/class/thermal/thermal_zone0/temp ]; then
  TEMP_RAW=$(cat /sys/class/thermal/thermal_zone0/temp 2>/dev/null || true)
fi
printf 'TEMP=%s\n' "$TEMP_RAW"
if command -v systemctl >/dev/null 2>&1; then
  systemctl --failed --no-legend --plain 2>/dev/null | awk 'NF>0 {print "FAILED=" $1}' | head -n 16 || true
fi
for p in cpu memory io; do
  if [ -r "/proc/pressure/$p" ]; then
    val=$(awk '/^some /{for(i=2;i<=NF;i++) if($i~/^avg60=/){sub(/^avg60=/,"",$i); print $i; exit}}' "/proc/pressure/$p" 2>/dev/null || true)
    [ -n "$val" ] && printf 'PSI_%s=%s\n' "$p" "$val"
  fi
done
if [ -e /run/reboot-required ] || [ -e /var/run/reboot-required ]; then
  printf 'REBOOT=1\n'
fi
echo "@@MEMINFO@@"
cat /proc/meminfo 2>/dev/null || true
echo "@@MEM@@"
free -b 2>/dev/null | sed -n "2p;3p" || true
echo "@@DISK@@"
DF_ARGS="-B1 --output=source,fstype,target,size,used,avail -x tmpfs -x devtmpfs -x overlay -x squashfs -x iso9660 -x efivarfs -x devpts -x fuse.lxcfs -x autofs"
(timeout 4 df $DF_ARGS 2>/dev/null || df -l $DF_ARGS 2>/dev/null) | tail -n +2 || true
echo "@@STORAGE_HEALTH@@"
if command -v zpool >/dev/null 2>&1; then
  run_to 4 zpool list -H -o name,health,cap 2>/dev/null | awk 'NF>=2 {print "ZFS\t" $1 "\t" $2 "\t" $3}' || true
fi
if command -v btrfs >/dev/null 2>&1; then
  awk '$3=="btrfs" && !seen[$1]++ {print $2}' /proc/mounts 2>/dev/null | head -n 8 | while IFS= read -r mp; do
    [ -n "$mp" ] || continue
    out=$(run_to 4 btrfs device stats "$mp" 2>/dev/null || ([ "$HAS_SUDO" -eq 1 ] && run_to 4 sudo -n btrfs device stats "$mp" 2>/dev/null) || true)
    if [ -n "$out" ]; then
      errs=$(printf '%s\n' "$out" | awk '{s+=$NF} END{print s+0}')
      printf 'BTRFS\t%s\t%s\n' "$mp" "$errs"
    fi
  done || true
fi
echo "@@NET@@"
tail -n +3 /proc/net/dev 2>/dev/null || true
dump_engine() {
  bin="$1"
  prefix="$2"
  echo "@@"\${prefix}"_PS@@"
  [ -n "$bin" ] && run_to 4 $bin ps --all --format "{{json .}}" 2>/dev/null || true
  echo "@@"\${prefix}"_STATS@@"
  [ -n "$bin" ] && run_to 4 $bin stats --no-stream --format "{{json .}}" 2>/dev/null || true
  echo "@@"\${prefix}"_INSPECT@@"
  ids=$([ -n "$bin" ] && run_to 4 $bin ps -aq 2>/dev/null || true)
  if [ -n "$ids" ]; then
    run_to 4 $bin inspect --format '{"Name":{{json .Name}},"Restarts":{{.RestartCount}},"StartedAt":{{json .State.StartedAt}},"Status":{{json .State.Status}},"OOM":{{.State.OOMKilled}},"Health":{{if .State.Health}}{{json .State.Health.Status}}{{else}}"none"{{end}}}' $ids 2>/dev/null || true
  fi
}
DOCKER=""
if command -v docker >/dev/null 2>&1; then
  if docker version >/dev/null 2>&1; then DOCKER="docker"
  elif [ "$HAS_SUDO" -eq 1 ] && sudo -n docker version >/dev/null 2>&1; then DOCKER="sudo -n docker"; fi
fi
PODMAN=""
if command -v podman >/dev/null 2>&1; then
  if [ "$(id -u)" -eq 0 ]; then PODMAN="podman"
  elif [ -n "$(run_to 4 podman ps -aq 2>/dev/null)" ]; then PODMAN="podman"
  elif [ "$HAS_SUDO" -eq 1 ] && sudo -n podman version >/dev/null 2>&1; then PODMAN="sudo -n podman"
  elif podman version >/dev/null 2>&1; then PODMAN="podman"; fi
fi
if [ -n "$DOCKER" ] && run_to 4 $DOCKER info 2>/dev/null | grep -qi podman; then
  [ -n "$PODMAN" ] || PODMAN="$DOCKER"
  DOCKER=""
fi
dump_engine "$DOCKER" DOCKER
dump_engine "$PODMAN" PODMAN
dump_kvm_uri() {
  uri="$1"
  command -v virsh >/dev/null 2>&1 || return 1
  bin=""
  if run_to 4 virsh -c "$uri" domstats --state >/dev/null 2>&1; then bin="virsh"
  elif [ "$HAS_SUDO" -eq 1 ] && run_to 4 sudo -n virsh -c "$uri" domstats --state >/dev/null 2>&1; then bin="sudo -n virsh"
  fi
  [ -n "$bin" ] || return 1
  stats=$(run_to 4 $bin -c "$uri" domstats --state --balloon --vcpu 2>/dev/null)
  [ -n "$stats" ] || return 1
  echo "URI: $uri"
  printf '%s\n' "$stats"
  return 0
}
echo "@@KVM@@"
dump_kvm_uri qemu:///system || true
dump_kvm_uri qemu:///session || true
echo "@@PVE_QM@@"
if command -v qm >/dev/null 2>&1; then
  run_to 4 qm list 2>/dev/null || ([ "$HAS_SUDO" -eq 1 ] && run_to 4 sudo -n qm list 2>/dev/null) || true
fi
echo "@@PVE_PCT@@"
if command -v pct >/dev/null 2>&1; then
  run_to 4 pct list 2>/dev/null || ([ "$HAS_SUDO" -eq 1 ] && run_to 4 sudo -n pct list 2>/dev/null) || true
fi
echo "@@END@@"
`;

export function sshCommandForHost(sshHost: string): string[] {
  return ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "--", sshHost];
}

/**
 * Readable error for a child process that could not be started at all. A
 * missing executable is the common case and gets an actionable message; the
 * message never includes a path or a stack trace.
 */
export function spawnFailure(command: string, error: unknown, hint: string): string {
  const code = (error as { code?: string } | null)?.code;
  if (code === "ENOENT") return `${command} was not found on PATH. ${hint}.`;
  const detail = String((error as { message?: string } | null)?.message || error)
    .replace(/\s+/g, " ")
    .slice(0, 160);
  return `Could not start ${command}: ${detail}`;
}

export async function runSsh(sshHost: string): Promise<{ stdout: string; error: string }> {
  let process: ReturnType<typeof Bun.spawn>;
  try {
    process = Bun.spawn(
      [...sshCommandForHost(sshHost), REMOTE_SCRIPT],
      { stdout: "pipe", stderr: "pipe", env: { ...Bun.env } },
    );
  } catch (error) {
    return { stdout: "", error: spawnFailure("ssh", error, "Install an OpenSSH client to collect host metrics") };
  }

  let timedOut = false;
  const cancelKills: Array<() => void> = [];
  const killEscalated = () => {
    cancelKills.push(terminateProcess(process));
  };
  const timer = setTimeout(() => {
    timedOut = true;
    killEscalated();
  }, SSH_TIMEOUT_MS);

  const [stdout, stderr, exitCode] = await Promise.all([
    readBounded(process.stdout as ReadableStream<Uint8Array>, MAX_SSH_STDOUT_BYTES, killEscalated),
    readStderrBounded(process.stderr as ReadableStream<Uint8Array>, MAX_SSH_STDERR_BYTES, killEscalated),
    process.exited,
  ]);
  clearTimeout(timer);
  for (const cancel of cancelKills) cancel();

  if (timedOut) return { stdout: "", error: `ssh ${sshHost} timed out` };
  if (stdout.overflow) {
    return { stdout: "", error: `ssh ${sshHost} stdout exceeded ${MAX_SSH_STDOUT_BYTES} bytes` };
  }
  const hasSnapshot = stdout.text.includes("@@HOST@@");
  if (stderr.runaway && !hasSnapshot) {
    return { stdout: "", error: `ssh ${sshHost} stderr exceeded ${MAX_SSH_STDERR_BYTES} bytes` };
  }
  if (exitCode !== 0 && !hasSnapshot) {
    return {
      stdout: "",
      error: stderr.text.trim().replace(/\s+/g, " ").slice(0, 240)
        || (stderr.overflow ? `ssh ${sshHost} stderr exceeded ${MAX_SSH_STDERR_BYTES} bytes` : `ssh exited ${exitCode}`),
    };
  }
  return { stdout: stdout.text, error: "" };
}

export function splitSections(raw: string): Map<string, string[]> {
  const sections = new Map<string, string[]>();
  let current = "";
  for (const line of raw.split("\n")) {
    const marker = line.trim().match(/^@@([A-Z_]+)@@$/);
    if (marker) {
      current = marker[1];
      if (current !== "END") sections.set(current, []);
      continue;
    }
    if (current && current !== "END" && line.trim() !== "") {
      sections.get(current)?.push(line);
    }
  }
  return sections;
}

function parseJsonLines<T>(lines: string[]): T[] {
  const rows: T[] = [];
  for (const line of lines) {
    try {
      rows.push(JSON.parse(line) as T);
    } catch {
      // tolerate stray non-JSON output between rows
    }
  }
  return rows;
}

/** "142.3MiB / 4GiB" -> bytes. */
export function parseSize(value: string): number | null {
  const match = value.trim().match(/^([\d.]+)\s*([KMGTP]?i?B)$/i);
  if (!match) return null;
  const units: Record<string, number> = {
    b: 1,
    kb: 1e3,
    kib: 1024,
    mb: 1e6,
    mib: 1024 ** 2,
    gb: 1e9,
    gib: 1024 ** 3,
    tb: 1e12,
    tib: 1024 ** 4,
    pb: 1e15,
    pib: 1024 ** 5,
  };
  const factor = units[match[2].toLowerCase()];
  return factor === undefined ? null : Math.round(Number(match[1]) * factor);
}

export interface DiskRow {
  source: string;
  fstype: string;
  mount: string;
  totalBytes: number;
  usedBytes: number;
  availBytes: number;
}

const IGNORED_FSTYPES = new Set([
  "efivarfs",
  "fuse.lxcfs",
  "autofs",
  "devpts",
  "squashfs",
  "iso9660",
  "tmpfs",
  "devtmpfs",
  "overlay",
]);

const LARGE_POOL_FSTYPES = new Set([
  "zfs",
  "btrfs",
]);

export function includeDisk({ mount, totalBytes, source, fstype }: DiskRow): boolean {
  const type = fstype.toLowerCase();
  return mount.startsWith("/") && totalBytes > 0 &&
    (totalBytes < 50 * 1024 ** 4 || LARGE_POOL_FSTYPES.has(type)) &&
    !IGNORED_FSTYPES.has(type) && !(source === "/dev/fuse" && type === "fuse") &&
    !/^\/(sys|proc|dev|run)\//.test(mount) && mount !== "/etc/pve";
}

/**
 * df rows are `source fstype target size used avail`. Parse from both ends:
 * the three counters are always last and the source is always first, so a
 * mount point containing spaces stays intact instead of shifting every column.
 */
export function parseDiskRows(lines: string[]): DiskRow[] {
  const rows: DiskRow[] = [];
  for (const line of lines) {
    const parts = line.trim().split(/\s+/);
    if (parts.length < 6) continue;

    const totalBytes = Number(parts[parts.length - 3]);
    const usedBytes = Number(parts[parts.length - 2]);
    const availBytes = Number(parts[parts.length - 1]);
    if (!Number.isFinite(totalBytes) || !Number.isFinite(usedBytes) || !Number.isFinite(availBytes))
      continue;

    const source = parts[0];
    const fstype = parts[1];
    const mount = parts.slice(2, parts.length - 3).join(" ");

    // Drop pseudo filesystems (e.g. Tencent Lighthouse COS mounts report
    // hundreds of TB as ext4, efivarfs and Proxmox /etc/pve fuse config mounts
    // are not user storage). Exempt ZFS/btrfs pools so real >50 TiB storage
    // arrays are preserved.
    const row = { source, fstype, mount, totalBytes, usedBytes, availBytes };
    if (includeDisk(row)) rows.push(row);
  }
  return rows;
}

/** Prefer `/`, then the shallowest path, so a group's primary mount is stable. */
function compareMountPriority(a: DiskRow, b: DiskRow): number {
  const aRoot = a.mount === "/";
  const bRoot = b.mount === "/";
  if (aRoot !== bRoot) return aRoot ? -1 : 1;

  const depth = (mount: string) => mount.split("/").filter(Boolean).length;
  const byDepth = depth(a.mount) - depth(b.mount);
  if (byDepth !== 0) return byDepth;
  if (a.mount.length !== b.mount.length) return a.mount.length - b.mount.length;
  return a.mount.localeCompare(b.mount);
}

function diskGroupKey(row: DiskRow): string {
  if (row.source === "" || row.source === "-") return `mount:${row.mount}`;
  // ZFS datasets on one pool (e.g. vault, vault/pbs, vault/weights) share one
  // allocation pool just like btrfs subvolumes. Group them by root pool name.
  if (row.fstype.toLowerCase() === "zfs") {
    const pool = row.source.split("/")[0];
    if (pool) return `zfs:${pool}`;
  }
  // APFS volumes (disk3s5) and snapshots (disk3s1s1) share container disk3.
  if (row.fstype.toLowerCase() === "apfs") {
    const container = /^\/dev\/(disk\d+)s\d+(?:s\d+)?$/.exec(row.source);
    if (container) return `apfs:${container[1]}`;
  }
  return row.source;
}

/**
 * btrfs subvolumes, ZFS datasets on a shared zpool, bind mounts, and anything
 * else sharing a single allocation pool all report overlapping capacity.
 * Listing them separately means one filesystem crossing a threshold raises the
 * identical warning several times over — noise that also skews the host colour
 * and notification text. Group by filesystem pool/source so a shared pool
 * counts once, and name the other mounts on the survivor.
 */
export function groupDisksBySource(rows: DiskRow[]): DiskMetrics[] {
  const groups = new Map<string, DiskRow[]>();
  for (const row of rows) {
    const key = diskGroupKey(row);
    const existing = groups.get(key);
    if (existing) existing.push(row);
    else groups.set(key, [row]);
  }

  const disks: DiskMetrics[] = [];
  for (const group of groups.values()) {
    const primary = [...group].sort(compareMountPriority)[0];
    // Subvolume quotas and ZFS datasets can make members disagree; report the
    // member with the highest fullness ratio (breaking ties by usedBytes) so
    // grouping can never hide the member closest to full.
    const fullest = group.reduce((worst, row) => {
      const worstFrac = worst.totalBytes > 0 ? worst.usedBytes / worst.totalBytes : 0;
      const rowFrac = row.totalBytes > 0 ? row.usedBytes / row.totalBytes : 0;
      if (rowFrac !== worstFrac) return rowFrac > worstFrac ? row : worst;
      return row.usedBytes > worst.usedBytes ? row : worst;
    });
    const sharedMounts = group
      .map((row) => row.mount)
      .filter((mount) => mount !== primary.mount)
      .sort();

    disks.push({
      mount: primary.mount,
      totalBytes: fullest.totalBytes,
      usedBytes: fullest.usedBytes,
      availBytes: fullest.availBytes,
      source: primary.source,
      fstype: primary.fstype,
      sharedMounts,
    });
  }

  return disks.sort((a, b) => a.mount.localeCompare(b.mount));
}

function parseMeminfo(lines: string[]): {
  memTotalBytes: number;
  memUsedBytes: number;
  memAvailableBytes: number;
  swapTotalBytes: number;
  swapUsedBytes: number;
} | null {
  if (lines.length === 0) return null;
  const kib = new Map<string, number>();
  for (const line of lines) {
    const match = line.match(/^([A-Za-z0-9_()]+):\s+(\d+)/);
    if (match) kib.set(match[1], Number(match[2]));
  }
  const totalKib = kib.get("MemTotal");
  if (totalKib === undefined || totalKib <= 0) return null;
  const availKib =
    kib.get("MemAvailable") ??
    (kib.get("MemFree") ?? 0) +
      (kib.get("Buffers") ?? 0) +
      (kib.get("Cached") ?? 0) +
      (kib.get("SReclaimable") ?? 0);
  const swapTotalKib = kib.get("SwapTotal") ?? 0;
  const swapFreeKib = kib.get("SwapFree") ?? swapTotalKib;

  const memTotalBytes = totalKib * 1024;
  const memAvailableBytes = Math.min(memTotalBytes, Math.max(0, availKib * 1024));
  const memUsedBytes = Math.max(0, memTotalBytes - memAvailableBytes);
  const swapTotalBytes = swapTotalKib * 1024;
  const swapUsedBytes = Math.max(0, (swapTotalKib - swapFreeKib) * 1024);
  return { memTotalBytes, memUsedBytes, memAvailableBytes, swapTotalBytes, swapUsedBytes };
}

function parseCpuStat(lines: string[]): { total: number; idle: number } | null {
  const first = (lines[0] || "").trim();
  if (!first.startsWith("cpu ")) return null;
  const nums = first
    .slice(4)
    .trim()
    .split(/\s+/)
    .map(Number)
    .filter((n) => Number.isFinite(n) && n >= 0);
  if (nums.length < 4) return null;
  // Linux /proc/stat user (0) and nice (1) already include guest (8) and
  // guest_nice (9); sum only the first 8 counters (user..steal) so KVM and
  // Proxmox hypervisors do not double-count guest time.
  const total = nums.slice(0, 8).reduce((acc, n) => acc + n, 0);
  const idle = (nums[3] ?? 0) + (nums[4] ?? 0);
  return total > 0 ? { total, idle } : null;
}

function parsePsiNumber(raw: string): number | null {
  const n = Number(raw.trim());
  if (!Number.isFinite(n) || n < 0 || n > 100) return null;
  return Math.round(n * 10) / 10;
}

export function parseStorageHealth(lines: string[]): StoragePoolHealth[] {
  const pools: StoragePoolHealth[] = [];
  const seen = new Set<string>();
  for (const line of lines) {
    if (pools.length >= MAX_STORAGE_POOLS) break;
    const parts = line.split("\t");
    if (parts.length < 3) continue;
    const kindRaw = parts[0].trim().toUpperCase();
    const name = parts[1].trim();
    if (!name) continue;
    if (kindRaw === "ZFS") {
      const health = parts[2].trim().toUpperCase();
      if (!health) continue;
      const key = `zfs:${name}`;
      if (seen.has(key)) continue;
      seen.add(key);
      const capRaw = (parts[3] || "").trim().replace(/%$/, "");
      const capNum = capRaw !== "" && capRaw !== "-" ? Number(capRaw) : NaN;
      const entry: StoragePoolHealth = { kind: "zfs", name, health };
      if (Number.isFinite(capNum) && capNum >= 0 && capNum <= 100) {
        entry.capacityPercent = Math.round(capNum);
      }
      pools.push(entry);
    } else if (kindRaw === "BTRFS") {
      const errs = Number(parts[2].trim());
      if (!Number.isFinite(errs) || errs < 0) continue;
      const key = `btrfs:${name}`;
      if (seen.has(key)) continue;
      seen.add(key);
      const count = Math.round(errs);
      pools.push({
        kind: "btrfs",
        name,
        health: count > 0 ? "ERRORS" : "OK",
        errors: count,
      });
    }
  }
  return pools;
}

function parseSysSection(lines: string[]): {
  osName?: string;
  kernel?: string;
  cpuTempC?: number | null;
  failedUnits?: string[];
  psi?: PsiMetrics;
  rebootRequired?: boolean;
} {
  let osName: string | undefined;
  let kernel: string | undefined;
  let cpuTempC: number | null | undefined;
  const failedUnits: string[] = [];
  const seenUnits = new Set<string>();
  let psiCpu: number | null = null;
  let psiMem: number | null = null;
  let psiIo: number | null = null;
  let rebootRequired = false;

  for (const line of lines) {
    if (line.startsWith("OS=")) {
      const v = line.slice(3).trim();
      if (v) osName = v;
    } else if (line.startsWith("KERNEL=")) {
      const v = line.slice(7).trim();
      if (v) kernel = v;
    } else if (line.startsWith("TEMP=")) {
      const raw = line.slice(5).trim();
      if (raw !== "") {
        const milli = Number(raw);
        if (Number.isFinite(milli)) {
          const c = milli > 1000 ? milli / 1000 : milli;
          if (c > -20 && c < 150) cpuTempC = Math.round(c * 10) / 10;
        }
      }
    } else if (line.startsWith("FAILED=")) {
      const unit = line.slice(7).trim();
      if (unit && !seenUnits.has(unit) && failedUnits.length < MAX_FAILED_UNITS) {
        seenUnits.add(unit);
        failedUnits.push(unit);
      }
    } else if (line.startsWith("PSI_cpu=")) {
      psiCpu = parsePsiNumber(line.slice(8));
    } else if (line.startsWith("PSI_memory=")) {
      psiMem = parsePsiNumber(line.slice(11));
    } else if (line.startsWith("PSI_io=")) {
      psiIo = parsePsiNumber(line.slice(7));
    } else if (line.trim() === "REBOOT=1") {
      rebootRequired = true;
    }
  }

  const out: {
    osName?: string;
    kernel?: string;
    cpuTempC?: number | null;
    failedUnits?: string[];
    psi?: PsiMetrics;
    rebootRequired?: boolean;
  } = {};
  if (osName !== undefined) out.osName = osName;
  if (kernel !== undefined) out.kernel = kernel;
  if (cpuTempC !== undefined) out.cpuTempC = cpuTempC;
  if (failedUnits.length > 0) out.failedUnits = failedUnits;
  if (psiCpu !== null || psiMem !== null || psiIo !== null) {
    out.psi = { cpuAvg60: psiCpu, memAvg60: psiMem, ioAvg60: psiIo };
  }
  if (rebootRequired) out.rebootRequired = true;
  return out;
}

export function isVirtualNetIface(iface: string): boolean {
  return (
    iface === "lo" ||
    iface === "docker0" ||
    iface === "podman0" ||
    iface.startsWith("br-") ||
    iface.startsWith("veth") ||
    iface.startsWith("virbr") ||
    iface.startsWith("vnet") ||
    iface.startsWith("tap") ||
    iface.startsWith("fwbr") ||
    iface.startsWith("fwpr") ||
    iface.startsWith("fwln") ||
    iface.startsWith("cni") ||
    iface.startsWith("flannel") ||
    iface.startsWith("cali")
  );
}

export function parseHost(sections: Map<string, string[]>): HostMetrics | null {
  const hostLines = sections.get("HOST") || [];
  if (hostLines.length < 4) return null;
  const [hostname, cpuRaw, loadRaw, uptimeRaw] = hostLines;
  const load = loadRaw.trim().split(/\s+/);

  const meminfo = parseMeminfo(sections.get("MEMINFO") || []);
  const memLines = sections.get("MEM") || [];
  const memRow = (memLines[0] || "").trim().split(/\s+/);
  const swapRow = (memLines[1] || "").trim().split(/\s+/);

  const memTotalBytes = meminfo ? meminfo.memTotalBytes : Number(memRow[1]) || 0;
  const memUsedBytes = meminfo ? meminfo.memUsedBytes : Number(memRow[2]) || 0;
  const memAvailableBytes = meminfo ? meminfo.memAvailableBytes : Number(memRow[6]) || 0;
  const swapTotalBytes = meminfo ? meminfo.swapTotalBytes : Number(swapRow[1]) || 0;
  const swapUsedBytes = meminfo ? meminfo.swapUsedBytes : Number(swapRow[2]) || 0;

  // Cap after grouping: the cap exists to bound how much a compromised host
  // can make the panel hold, and grouping is what decides how many disks
  // there actually are.
  const disks = groupDisksBySource(parseDiskRows(sections.get("DISK") || [])).slice(0, MAX_DISKS);

  let netRx = 0;
  let netTx = 0;
  for (const line of sections.get("NET") || []) {
    // Split on the first colon so large counters touching the colon
    // (e.g. "eth0:1857945600000 ...") never shift every column right by one.
    const colon = line.indexOf(":");
    if (colon < 0) continue;
    const iface = line.slice(0, colon).trim();
    if (!iface || isVirtualNetIface(iface)) continue;
    const counters = line
      .slice(colon + 1)
      .trim()
      .split(/\s+/);
    if (counters.length < 9) continue;
    netRx += Number(counters[0]) || 0;
    netTx += Number(counters[8]) || 0;
  }

  const stat = parseCpuStat(sections.get("STAT") || []);
  const sys = parseSysSection(sections.get("SYS") || []);
  const storageHealth = parseStorageHealth(sections.get("STORAGE_HEALTH") || []);

  const result: HostMetrics = {
    hostname: hostname.trim(),
    cpuCount: Number(cpuRaw.trim()) || 1,
    load1: Number(load[0]) || 0,
    load5: Number(load[1]) || 0,
    load15: Number(load[2]) || 0,
    uptimeSeconds: Math.round(Number(uptimeRaw.trim().split(/\s+/)[0]) || 0),
    memTotalBytes,
    memUsedBytes,
    memAvailableBytes,
    swapTotalBytes,
    swapUsedBytes,
    disks,
    netRxBytes: netRx,
    netTxBytes: netTx,
  };
  if (stat) {
    result.cpuTicksTotal = stat.total;
    result.cpuTicksIdle = stat.idle;
  }
  if (sys.osName) result.osName = sys.osName;
  if (sys.kernel) result.kernel = sys.kernel;
  if (sys.cpuTempC !== undefined) result.cpuTempC = sys.cpuTempC;
  if (sys.failedUnits) result.failedUnits = sys.failedUnits;
  if (sys.psi) result.psi = sys.psi;
  if (sys.rebootRequired) result.rebootRequired = true;
  if (storageHealth.length > 0) result.storageHealth = storageHealth;
  return result;
}

interface PsRow {
  Names?: string | string[];
  Image?: string;
  Status?: string;
  State?: string;
}

interface StatsRow {
  Name?: string;
  CPUPerc?: string;
  CPU?: number | string;
  MemUsage?: string | number;
  MemLimit?: number;
  MemPerc?: string | number;
  NetIO?: string;
  BlockIO?: string;
  PIDs?: string | number;
}

function psName(row: PsRow): string {
  const names = row.Names;
  if (Array.isArray(names)) return String(names[0] || "");
  return String(names || "");
}

function cpuPercentFromStats(stat: StatsRow | undefined): number | null {
  if (!stat) return null;
  if (stat.CPUPerc != null && stat.CPUPerc !== "") {
    const n = Number(String(stat.CPUPerc).replace("%", ""));
    return Number.isFinite(n) ? n : null;
  }
  if (stat.CPU != null && stat.CPU !== "") {
    const n = Number(stat.CPU);
    return Number.isFinite(n) ? Math.round(n * 10) / 10 : null;
  }
  return null;
}

function memFromStats(stat: StatsRow | undefined): {
  usage: number | null;
  limit: number | null;
  percent: number | null;
} {
  if (!stat) return { usage: null, limit: null, percent: null };

  let usage: number | null = null;
  let limit: number | null = null;
  if (typeof stat.MemUsage === "number") {
    usage = stat.MemUsage;
    limit = typeof stat.MemLimit === "number" ? stat.MemLimit : null;
  } else {
    const memParts = String(stat.MemUsage || "").split("/");
    usage = memParts.length === 2 ? parseSize(memParts[0]) : null;
    limit = memParts.length === 2 ? parseSize(memParts[1]) : null;
  }

  let percent: number | null = null;
  if (stat.MemPerc != null && stat.MemPerc !== "") {
    const n = Number(String(stat.MemPerc).replace("%", ""));
    if (Number.isFinite(n)) percent = Math.round(n * 10) / 10;
  }
  if (percent === null && usage !== null && limit !== null && limit > 0) {
    percent = Math.round((usage / limit) * 1000) / 10;
  }

  return { usage, limit, percent };
}

interface InspectRow {
  Name?: string;
  Restarts?: number;
  StartedAt?: string;
  Status?: string;
  OOM?: boolean;
  Health?: string;
}

function parseEngine(
  sections: Map<string, string[]>,
  prefix: string,
  runtime: "docker" | "podman",
): ContainerMetrics[] {
  const ps = parseJsonLines<PsRow>(sections.get(`${prefix}_PS`) || []);
  const stats = parseJsonLines<StatsRow>(sections.get(`${prefix}_STATS`) || []);
  const inspect = parseJsonLines<InspectRow>(sections.get(`${prefix}_INSPECT`) || []);

  const statsByName = new Map(stats.map((row) => [String(row.Name || ""), row]));
  const inspectByName = new Map(
    inspect.map((row) => [String(row.Name || "").replace(/^\//, ""), row]),
  );

  return ps.map((row) => {
    const name = psName(row);
    const stat = statsByName.get(name);
    const info = inspectByName.get(name);
    const mem = memFromStats(stat);

    return {
      name,
      runtime,
      image: String(row.Image || ""),
      status: String(row.Status || row.State || ""),
      state: String(info?.Status || row.State || ""),
      health: String(info?.Health || "none"),
      restarts: Number(info?.Restarts ?? 0),
      startedAt: String(info?.StartedAt || ""),
      oomKilled: Boolean(info?.OOM),
      cpuPercent: cpuPercentFromStats(stat),
      memUsageBytes: mem.usage,
      memLimitBytes: mem.limit,
      memPercent: mem.percent,
      netIo: String(stat?.NetIO || ""),
      blockIo: String(stat?.BlockIO || ""),
      pids: stat?.PIDs != null && stat.PIDs !== "" ? Number(stat.PIDs) : null,
    };
  });
}

interface KvmRow {
  Name?: string;
  State?: string;
  Cpus?: number | string;
  MaxMemKib?: number | string;
  UsedMemKib?: number | string;
  Uri?: string;
}

function kvmState(raw: string): string {
  const state = raw.toLowerCase().replace(/\s+/g, " ").trim();
  if (state === "1" || state === "running") return "running";
  if (state === "2" || state === "blocked") return "running";
  if (state === "3" || state === "paused" || state === "7" || state === "pmsuspended") return "paused";
  if (state === "4" || state === "shutdown" || state === "5" || state === "shut off" || state === "shutoff") return "exited";
  if (state === "6" || state === "crashed" || state === "dying") return "dead";
  return state || "unknown";
}

function kvmStatusDescription(rawState: string, normalizedState: string): string {
  switch (rawState) {
    case "1": return "running";
    case "2": return "blocked";
    case "3": return "paused";
    case "4": return "shutdown";
    case "5": return "shut off";
    case "6": return "crashed";
    case "7": return "pmsuspended";
    default: return rawState || normalizedState;
  }
}

function parseKvm(sections: Map<string, string[]>): ContainerMetrics[] {
  const lines = sections.get("KVM") || [];
  const seen = new Set<string>();
  const rows: ContainerMetrics[] = [];

  let currentUri = "";
  let currentDomain: {
    name: string;
    state?: string;
    cpus?: number;
    usedKib?: number;
    maxKib?: number;
  } | null = null;

  const flushDomain = () => {
    if (!currentDomain || !currentDomain.name) return;
    const name = currentDomain.name.trim();
    if (!name) return;
    const key = name.toLowerCase();
    if (seen.has(key)) return;
    seen.add(key);

    const usedKib = currentDomain.usedKib ?? null;
    const maxKib = currentDomain.maxKib ?? null;
    const usage = usedKib !== null && Number.isFinite(usedKib) ? Math.round(usedKib * 1024) : null;
    const limit = maxKib !== null && Number.isFinite(maxKib) ? Math.round(maxKib * 1024) : null;
    const rawState = currentDomain.state || "";
    const state = kvmState(rawState);
    const status = kvmStatusDescription(rawState, state);

    rows.push({
      name,
      runtime: "kvm",
      image: currentUri ? `kvm ${currentUri}` : "kvm",
      status,
      state,
      health: "none",
      restarts: 0,
      startedAt: "",
      oomKilled: false,
      cpuPercent: null,
      memUsageBytes: usage,
      memLimitBytes: limit,
      memPercent:
        usage !== null && limit !== null && limit > 0
          ? Math.round((usage / limit) * 1000) / 10
          : null,
      netIo: "",
      blockIo: "",
      pids: null,
      vcpus: currentDomain.cpus ?? null,
    });
  };

  for (const rawLine of lines) {
    const line = rawLine.trim();
    if (!line) continue;

    if (line.startsWith("{")) {
      try {
        const row = JSON.parse(line) as KvmRow;
        const name = String(row.Name || "").trim();
        if (!name) continue;
        const key = name.toLowerCase();
        if (seen.has(key)) continue;
        seen.add(key);
        const usedKib = Number(row.UsedMemKib);
        const maxKib = Number(row.MaxMemKib);
        const cpus = Number(row.Cpus);
        const usage = Number.isFinite(usedKib) ? Math.round(usedKib * 1024) : null;
        const limit = Number.isFinite(maxKib) ? Math.round(maxKib * 1024) : null;
        const uri = String(row.Uri || "");
        const rawState = String(row.State || "");
        const state = kvmState(rawState);
        rows.push({
          name,
          runtime: "kvm",
          image: uri ? `kvm ${uri}` : "kvm",
          status: String(row.State || state),
          state,
          health: "none",
          restarts: 0,
          startedAt: "",
          oomKilled: false,
          cpuPercent: null,
          memUsageBytes: usage,
          memLimitBytes: limit,
          memPercent:
            usage !== null && limit !== null && limit > 0
              ? Math.round((usage / limit) * 1000) / 10
              : null,
          netIo: "",
          blockIo: "",
          pids: null,
          vcpus: Number.isFinite(cpus) && cpus > 0 ? cpus : null,
        });
      } catch {}
      continue;
    }

    if (line.startsWith("URI:")) {
      currentUri = line.slice("URI:".length).trim();
      continue;
    }

    const domainMatch = line.match(/^Domain:\s*['"]?([^'"]+)['"]?$/);
    if (domainMatch) {
      flushDomain();
      currentDomain = { name: domainMatch[1].trim() };
      continue;
    }

    if (!currentDomain) continue;

    const eqIdx = line.indexOf("=");
    if (eqIdx < 0) continue;
    const k = line.slice(0, eqIdx).trim();
    const v = line.slice(eqIdx + 1).trim();

    if (k === "state.state") {
      currentDomain.state = v;
    } else if (k === "balloon.current") {
      const n = Number(v);
      if (Number.isFinite(n)) currentDomain.usedKib = n;
    } else if (k === "balloon.maximum") {
      const n = Number(v);
      if (Number.isFinite(n)) currentDomain.maxKib = n;
    } else if (k === "vcpu.current") {
      const n = Number(v);
      if (Number.isFinite(n)) currentDomain.cpus = n;
    }
  }

  flushDomain();
  return rows;
}

function normalizeProxmoxState(raw: string): string {
  const s = raw.toLowerCase().trim();
  if (s === "running") return "running";
  if (s === "paused" || s === "suspended") return "paused";
  if (s === "stopped") return "exited";
  return s || "unknown";
}

function parseProxmoxQm(sections: Map<string, string[]>): ContainerMetrics[] {
  const lines = sections.get("PVE_QM") || [];
  const rows: ContainerMetrics[] = [];
  for (const rawLine of lines) {
    const parts = rawLine.trim().split(/\s+/);
    if (parts.length < 4) continue;
    if (!/^\d+$/.test(parts[0])) continue;
    const vmid = parts[0];
    const name = parts[1];
    const rawStatus = parts[2];
    const memMiB = Number(parts[3]);
    const pid = parts.length >= 6 ? Number(parts[5]) : 0;
    const state = normalizeProxmoxState(rawStatus);
    const limit = Number.isFinite(memMiB) && memMiB > 0 ? Math.round(memMiB * 1024 * 1024) : null;
    rows.push({
      name,
      runtime: "pve",
      image: `pve vmid ${vmid}`,
      status: rawStatus,
      state,
      health: "none",
      restarts: 0,
      startedAt: "",
      oomKilled: false,
      cpuPercent: null,
      memUsageBytes: null,
      memLimitBytes: limit,
      memPercent: null,
      netIo: "",
      blockIo: "",
      pids: Number.isFinite(pid) && pid > 0 ? pid : null,
      vcpus: null,
    });
  }
  return rows;
}

function parseProxmoxPct(sections: Map<string, string[]>): ContainerMetrics[] {
  const lines = sections.get("PVE_PCT") || [];
  const rows: ContainerMetrics[] = [];
  for (const rawLine of lines) {
    const parts = rawLine.trim().split(/\s+/);
    if (parts.length < 3) continue;
    if (!/^\d+$/.test(parts[0])) continue;
    const vmid = parts[0];
    const rawStatus = parts[1];
    // Lock column is empty for unlocked LXCs (3 tokens) or populated (4 tokens).
    const lock = parts.length >= 4 ? parts[2] : "";
    const name = parts[parts.length - 1];
    const state = normalizeProxmoxState(rawStatus);
    rows.push({
      name,
      runtime: "lxc",
      image: `lxc vmid ${vmid}`,
      status: lock ? `${rawStatus} (${lock})` : rawStatus,
      state,
      health: "none",
      restarts: 0,
      startedAt: "",
      oomKilled: false,
      cpuPercent: null,
      memUsageBytes: null,
      memLimitBytes: null,
      memPercent: null,
      netIo: "",
      blockIo: "",
      pids: null,
    });
  }
  return rows;
}

export function parseContainers(sections: Map<string, string[]>): ContainerMetrics[] {
  return [
    ...parseEngine(sections, "DOCKER", "docker"),
    ...parseEngine(sections, "PODMAN", "podman"),
    ...parseProxmoxPct(sections),
    ...parseKvm(sections),
    ...parseProxmoxQm(sections),
  ].slice(0, MAX_CONTAINERS);
}

export async function collectSnapshot(sshHost: string): Promise<ServerSnapshot> {
  const startedAt = performance.now();
  const { stdout, error } = await runSsh(sshHost);
  const rttMs = Math.max(1, Math.round(performance.now() - startedAt));
  if (error) {
    return {
      schemaVersion: 1,
      generatedAt: new Date().toISOString(),
      sshHost,
      host: null,
      containers: [],
      error,
      rttMs,
    };
  }
  const sections = splitSections(stdout);
  return {
    schemaVersion: 1,
    generatedAt: new Date().toISOString(),
    sshHost,
    host: parseHost(sections),
    containers: parseContainers(sections),
    error: "",
    rttMs,
  };
}
