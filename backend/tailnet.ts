import { readBounded, readStderrBounded, spawnFailure, terminateProcess } from "./collect";
import type { TailnetConnectionType, TailnetDevice, TailnetSnapshot } from "./model";

const TAILSCALE_TIMEOUT_MS = 10_000;
const MAX_TAILSCALE_STDOUT_BYTES = 4_194_304; // 4 MiB
const MAX_TAILSCALE_STDERR_BYTES = 16_384;
const MAX_DEVICES = 512;
const MAX_HEALTH_WARNINGS = 8;
const MAX_PRIMARY_ROUTES = 16;

type JsonRecord = Record<string, unknown>;

function record(value: unknown): JsonRecord {
  return value && typeof value === "object" ? (value as JsonRecord) : {};
}

function strings(value: unknown): string[] {
  return Array.isArray(value) ? value.map(String).filter(Boolean) : [];
}

function cleanDnsName(value: unknown): string {
  return String(value || "").replace(/\.+$/, "");
}

function dnsShortName(value: unknown): string {
  return cleanDnsName(value).split(".")[0] || "";
}

function cleanTimestamp(value: unknown): string {
  const raw = String(value || "");
  return raw.startsWith("0001-") ? "" : raw;
}

export function deviceKind(osValue: unknown, tagsValue: unknown): string {
  const os = String(osValue || "unknown").toLowerCase();
  const tags = strings(tagsValue).map((tag) => tag.toLowerCase());
  if (os === "linux") return tags.includes("tag:server") ? "Linux server" : "Linux host";
  if (os === "macos" || os === "darwin") return "Mac";
  if (os === "windows") return "Windows PC";
  if (os === "ios") return "iPhone / iPad";
  if (os === "android") return "Android device";
  return os === "unknown" ? "Unknown device" : String(osValue);
}

function connectionTypeFor(
  self: boolean,
  online: boolean,
  curAddr: string,
  relay: string,
): TailnetConnectionType {
  if (self) return "self";
  if (!online) return "offline";
  if (curAddr !== "") return "direct";
  if (relay !== "") return "relay";
  return "unknown";
}

function parseDevice(value: unknown, self: boolean): TailnetDevice | null {
  const source = record(value);
  const id = String(source.ID || source.StableID || "");
  const hostName = String(source.HostName || "");
  const dnsName = cleanDnsName(source.DNSName);
  const dnsShort = dnsShortName(dnsName);
  const genericHostName = hostName === "" || hostName.toLowerCase() === "localhost";
  const name = genericHostName ? dnsShort || hostName || id : hostName;
  if (id === "" && name === "") return null;
  const os = String(source.OS || "unknown");
  const online = Boolean(source.Online);
  const relay = String(source.Relay || "");
  const curAddr = String(source.CurAddr || "");
  const lastSeen = cleanTimestamp(source.LastSeen);
  const keyExpiry = cleanTimestamp(source.KeyExpiry);
  const rxBytes = Number(source.RxBytes);
  const txBytes = Number(source.TxBytes);

  const keyExpiryMs = keyExpiry !== "" ? Date.parse(keyExpiry) : NaN;
  const keyExpired = Boolean(source.Expired)
    || (Number.isFinite(keyExpiryMs) && keyExpiryMs <= Date.now());
  const rawRoutes = strings(source.PrimaryRoutes)
    .map((r) => r.trim())
    .filter((r) => r !== "" && r !== "0.0.0.0/0" && r !== "::/0");
  const primaryRoutes = [...new Set(rawRoutes)].slice(0, MAX_PRIMARY_ROUTES);

  const device: TailnetDevice = {
    id: id || `${dnsName}|${hostName}`,
    name,
    hostName,
    dnsName,
    os,
    kind: deviceKind(os, source.Tags),
    online,
    ips: strings(source.TailscaleIPs),
    tags: strings(source.Tags),
    lastSeen,
    active: Boolean(source.Active),
    self,
    sshHost: dnsName || hostName || name,
    supportsMetrics: os.toLowerCase() === "linux",
    relay,
    curAddr,
    connectionType: connectionTypeFor(self, online, curAddr, relay),
    exitNode: Boolean(source.ExitNode),
    exitNodeOption: Boolean(source.ExitNodeOption),
    keyExpiry,
    keyExpired,
    rxBytes: Number.isFinite(rxBytes) && rxBytes > 0 ? rxBytes : 0,
    txBytes: Number.isFinite(txBytes) && txBytes > 0 ? txBytes : 0,
  };
  if (primaryRoutes.length > 0) device.primaryRoutes = primaryRoutes;
  return device;
}

export function parseTailnetStatus(raw: string): TailnetSnapshot {
  const parsed = record(JSON.parse(raw));
  const devices: TailnetDevice[] = [];
  const self = parseDevice(parsed.Self, true);
  if (self) devices.push(self);

  const peerValue = parsed.Peer;
  const peers = Array.isArray(peerValue)
    ? peerValue
    : Object.values(record(peerValue));
  for (const peer of peers) {
    const device = parseDevice(peer, false);
    if (device) devices.push(device);
  }

  devices.sort((a, b) => {
    if (a.self !== b.self) return a.self ? -1 : 1;
    return a.name.localeCompare(b.name, undefined, { sensitivity: "base" });
  });
  const cappedDevices = devices.slice(0, MAX_DEVICES);

  const version = String(parsed.Version || "");
  const health = strings(parsed.Health)
    .map((entry) => entry.trim())
    .filter(Boolean)
    .slice(0, MAX_HEALTH_WARNINGS);
  const clientVersion = record(parsed.ClientVersion);
  const latestVersion = String(clientVersion.LatestVersion || "").trim();
  const updateAvailable = clientVersion.RunningLatest === false && latestVersion !== "";
  const urgentUpdate = Boolean(clientVersion.UrgentSecurityUpdate);

  const snapshot: TailnetSnapshot = {
    schemaVersion: 1,
    generatedAt: new Date().toISOString(),
    backendState: String(parsed.BackendState || "Unknown"),
    devices: cappedDevices,
    error: "",
  };
  if (version) snapshot.version = version;
  if (health.length > 0) snapshot.health = health;
  if (updateAvailable) {
    snapshot.latestVersion = latestVersion;
    snapshot.updateAvailable = true;
    if (urgentUpdate) snapshot.urgentUpdate = true;
  }
  return snapshot;
}

export async function collectTailnetSnapshot(): Promise<TailnetSnapshot> {
  // Bun.spawn throws synchronously when the executable is missing. Uncaught,
  // that crashed the backend and the panel printed Bun's raw stack trace, home
  // paths included, as its error text: the first thing anyone saw if they
  // installed the plugin before Tailscale.
  let process: ReturnType<typeof Bun.spawn>;
  try {
    process = Bun.spawn(["tailscale", "status", "--json"], {
      stdout: "pipe",
      stderr: "pipe",
      env: { ...Bun.env },
    });
  } catch (error) {
    return {
      schemaVersion: 1,
      generatedAt: new Date().toISOString(),
      backendState: "Unavailable",
      devices: [],
      error: spawnFailure("tailscale", error, "Install Tailscale to discover nodes"),
    };
  }
  let timedOut = false;
  const cancelKills: Array<() => void> = [];
  const killEscalated = () => {
    cancelKills.push(terminateProcess(process));
  };
  const timer = setTimeout(() => {
    timedOut = true;
    killEscalated();
  }, TAILSCALE_TIMEOUT_MS);
  const [stdout, stderr, exitCode] = await Promise.all([
    readBounded(process.stdout as ReadableStream<Uint8Array>, MAX_TAILSCALE_STDOUT_BYTES, killEscalated),
    readStderrBounded(process.stderr as ReadableStream<Uint8Array>, MAX_TAILSCALE_STDERR_BYTES, killEscalated),
    process.exited,
  ]);
  clearTimeout(timer);
  for (const cancel of cancelKills) cancel();

  if (timedOut || stdout.overflow) {
    return {
      schemaVersion: 1,
      generatedAt: new Date().toISOString(),
      backendState: "Unavailable",
      devices: [],
      error: timedOut
        ? "tailscale status timed out"
        : `tailscale status stdout exceeded ${MAX_TAILSCALE_STDOUT_BYTES} bytes`,
    };
  }

  if (exitCode === 0 && !stderr.runaway) {
    try {
      return parseTailnetStatus(stdout.text);
    } catch (error) {
      return {
        schemaVersion: 1,
        generatedAt: new Date().toISOString(),
        backendState: "Invalid",
        devices: [],
        error: `Could not read tailscale status: ${String(error)}`,
      };
    }
  }

  // If stderr overflowed/ran away or exitCode != 0, try parsing valid stdout first
  // unless exitCode is non-zero without valid JSON.
  if (stdout.text.trim() !== "") {
    try {
      const parsed = parseTailnetStatus(stdout.text);
      if (parsed.backendState !== "Unknown" || parsed.devices.length > 0) return parsed;
    } catch {
      // fall through to error reporting
    }
  }

  return {
    schemaVersion: 1,
    generatedAt: new Date().toISOString(),
    backendState: "Unavailable",
    devices: [],
    error: stderr.runaway
      ? `tailscale status stderr exceeded ${MAX_TAILSCALE_STDERR_BYTES} bytes`
      : stderr.text.trim().replace(/\s+/g, " ").slice(0, 240)
        || (stderr.overflow ? `tailscale status stderr exceeded ${MAX_TAILSCALE_STDERR_BYTES} bytes` : `tailscale exited ${exitCode}`),
  };
}
