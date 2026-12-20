import { closeSync, constants, fstatSync, openSync, readSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { groupDisksBySource, includeDisk, isVirtualNetIface, MAX_DISKS, readBounded, type DiskRow } from "./collect";
import type { HostMetrics, ServerSnapshot } from "./model";

const PROFILE = "~/.config/tailscale-host-monitor/grafana.json";
const MAX_RESPONSE = 2 * 1024 * 1024;
const MAX_AGE_SECONDS = 180;

class GrafanaError extends Error {}

interface Config {
  url: string;
  datasourceUid: string;
  token?: string;
  job?: string;
  instances?: Record<string, string>;
}

// Keep the token and its destination together. Neither is supplied by the
// panel, process arguments, tailnet discovery or remote responses.
function readConfig(): Config {
  const path = join(homedir(), ".config/tailscale-host-monitor/grafana.json");
  let fd: number | undefined;
  let config: Config;
  try {
    fd = openSync(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
    const stat = fstatSync(fd);
    if (!stat.isFile() || stat.uid !== process.getuid!() || (stat.mode & 0o077) !== 0)
      throw new GrafanaError("Use a private file owned by you (chmod 600): " + PROFILE);
    const buf = Buffer.alloc(65537);
    const length = readSync(fd, buf);
    if (length > 65536 || length !== stat.size) throw new GrafanaError("Invalid Grafana profile size.");
    config = JSON.parse(buf.toString("utf8", 0, length));
  } catch (error) {
    if (error instanceof GrafanaError) throw error;
    throw new GrafanaError("Check the private JSON profile at " + PROFILE);
  } finally {
    if (fd !== undefined) closeSync(fd);
  }
  if (!config || typeof config.url !== "string" ||
      typeof config.datasourceUid !== "string" || !/^[A-Za-z0-9_-]{1,40}$/.test(config.datasourceUid) ||
      (config.job !== undefined && !validLabel(config.job)) ||
      (config.instances !== undefined && (!config.instances || typeof config.instances !== "object" || Array.isArray(config.instances))) ||
      (config.token !== undefined && (typeof config.token !== "string" || !/^[!-~]{1,4096}$/.test(config.token))))
    throw new GrafanaError("Invalid Grafana profile. Check url, datasourceUid, token, job and instances.");
  let url: URL;
  try { url = new URL(config.url); }
  catch { throw new GrafanaError("Invalid Grafana server URL."); }
  const loopback = ["localhost", "127.0.0.1", "[::1]"].includes(url.hostname);
  if (url.username || url.password || url.search || url.hash ||
      (url.protocol !== "https:" && !(loopback && url.protocol === "http:")))
    throw new GrafanaError("Use a Grafana HTTPS base URL without credentials, query or fragment.");
  config.url = url.href.replace(/\/+$/, "");
  return config;
}

function validLabel(value: unknown): value is string {
  return typeof value === "string" && value.length > 0 && value.length <= 256 && !/[\x00-\x1f\x7f]/.test(value);
}

function targetFor(host: string, config: Config) {
  const alias = host.replace(/^.*@/, "").replace(/\.$/, "").toLowerCase();
  const instances = config.instances || {};
  const name = Object.hasOwn(instances, host) ? host : alias;
  const exact = Object.hasOwn(instances, name) ? instances[name] : undefined;
  let selector: string;
  let matches: (instance: string) => boolean;
  if (exact !== undefined) {
    if (!validLabel(exact)) throw new GrafanaError("Invalid instance mapping.");
    selector = "instance=" + JSON.stringify(exact);
    matches = instance => instance === exact;
  } else {
    // Prometheus regex matchers are fully anchored. Never shorten IPs.
    if (!/^[a-z0-9_][a-z0-9._-]{0,252}$/.test(alias))
      throw new GrafanaError("Map this host to an exact instance in the Grafana profile.");
    const names = new Set([alias]);
    if (!/^[0-9.]+$/.test(alias)) names.add(alias.split(".")[0]);
    const pattern = "(" + [...names].map(name => name.replace(/\./g, "\\.")).join("|") + ")(:[0-9]+)?";
    selector = "instance=~" + JSON.stringify(pattern);
    const regex = new RegExp("^" + pattern + "$");
    matches = instance => regex.test(instance);
  }
  if (config.job) selector += ",job=" + JSON.stringify(config.job);
  return { selector, matches, job: config.job };
}

const METRICS = [
  "node_load1", "node_load5", "node_load15", "node_boot_time_seconds", "node_os_info", "node_uname_info",
  "node_memory_MemTotal_bytes", "node_memory_MemAvailable_bytes", "node_memory_SwapTotal_bytes", "node_memory_SwapFree_bytes",
  "node_memory_total_bytes", "node_memory_active_bytes", "node_memory_wired_bytes", "node_memory_compressed_bytes",
  "node_memory_swap_total_bytes", "node_memory_swap_used_bytes",
  "node_network_receive_bytes_total", "node_network_transmit_bytes_total",
  "node_filesystem_size_bytes", "node_filesystem_free_bytes", "node_filesystem_avail_bytes", "node_filesystem_readonly",
  "node_zfs_zpool_state", "node_reboot_required",
];

// One instant query per host. The extra label keeps derived values distinct
// when PromQL drops the original metric name. Use the scrape timestamp, not
// the HTTP response time, when deriving rates between refreshes.
function promQuery(selector: string): string {
  const idle = 'node_cpu_seconds_total{' + selector + ',mode="idle"}';
  const derived = (key: string, expr: string) => 'label_replace(' + expr + ',"thm_field","' + key + '","","")';
  return [
    '{' + selector + ',__name__=~"' + METRICS.join("|") + '"}',
    derived("sample", "timestamp(node_load5{" + selector + "})"),
    derived("cores", "count by(instance,job) (" + idle + ")"),
    derived("idle", "avg by(instance,job) (rate(" + idle + "[2m]))"),
    derived("up", "(up{" + selector + "} and on(instance,job) node_load5{" + selector + "})"),
    derived("temp", "max by(instance,job) (node_hwmon_temp_celsius{" + selector +
      '} and on(instance,job,chip,sensor) node_hwmon_sensor_label{' + selector + ',label=~"Tctl|Tdie|Package id [0-9]+"})'),
    derived("failed", 'node_systemd_unit_state{' + selector + ',state="failed"} == 1'),
    ...["cpu", "memory", "io"].map(resource =>
      derived(resource + "_psi", "rate(node_pressure_" + resource + "_waiting_seconds_total{" + selector + "}[1m])")),
  ].join(" or ");
}

interface Point {
  labels: Record<string, string>;
  value: number;
}

type QueryResult = {
  status?: string;
  data?: { resultType?: string; result?: { metric: Record<string, string>; value: [number, string] }[] };
};

function parseMetrics(data: QueryResult, target: ReturnType<typeof targetFor>) {
  if (data?.status !== "success" || data.data?.resultType !== "vector" || !Array.isArray(data.data.result))
    throw new GrafanaError("Invalid query response. Check the Prometheus data source UID.");
  const series = new Map<string, Point[]>();
  const targets = new Set<string>();
  for (const item of data.data.result) {
    const labels = item?.metric;
    if (!labels || !validLabel(labels.instance) || !target.matches(labels.instance) ||
        Object.values(labels).some(value => typeof value !== "string" || value.length > 4096) ||
        (target.job && labels.job !== target.job) || !Array.isArray(item.value) || item.value.length !== 2)
      throw new GrafanaError("Unexpected series in Grafana response.");
    targets.add(JSON.stringify([labels.instance, labels.job]));
    const key = labels.thm_field || labels.__name__;
    const value = Number(item.value[1]);
    if (typeof item.value[1] !== "string" || !item.value[1].trim() || !Number.isFinite(value)) continue;
    if (!series.has(key)) series.set(key, []);
    series.get(key)!.push({ labels, value });
  }
  if (targets.size === 0) throw new GrafanaError("No node metrics. Check the instance mapping and job.");
  if (targets.size > 1) throw new GrafanaError("Multiple targets matched. Set an exact instance and job.");
  const all = (key: string) => series.get(key) || [];
  const one = (key: string) => {
    const values = all(key);
    if (values.length > 1) throw new GrafanaError("Duplicate metrics. Check the instance and job.");
    return values[0];
  };
  const required = (key: string) => {
    const value = one(key)?.value;
    if (value === undefined || value < 0) throw new GrafanaError("Missing or invalid node metric: " + key);
    return value;
  };
  if (one("up")?.value === 0) throw new GrafanaError("Prometheus reports the target down.");
  const sample = required("sample");
  const age = Date.now() / 1000 - sample;
  if (age > MAX_AGE_SECONDS || age < -30) throw new GrafanaError("Stale or future sample. Check the scrape and clocks.");
  const cpuCount = required("cores");
  const darwin = one("node_uname_info")?.labels.sysname === "Darwin";
  const memTotalBytes = required(darwin ? "node_memory_total_bytes" : "node_memory_MemTotal_bytes");
  const memAvailableBytes = darwin
    ? memTotalBytes - required("node_memory_active_bytes") - required("node_memory_wired_bytes") - required("node_memory_compressed_bytes")
    : required("node_memory_MemAvailable_bytes");
  if (!Number.isInteger(cpuCount) || cpuCount < 1 || !memTotalBytes || memAvailableBytes < 0 || memAvailableBytes > memTotalBytes)
    throw new GrafanaError("Invalid CPU or memory metrics.");
  const swapTotalBytes = one(darwin ? "node_memory_swap_total_bytes" : "node_memory_SwapTotal_bytes")?.value ?? 0;
  const swapUsedBytes = darwin ? one("node_memory_swap_used_bytes")?.value ?? 0
    : swapTotalBytes - (one("node_memory_SwapFree_bytes")?.value ?? swapTotalBytes);
  const sumNetwork = (key: string) => {
    const points = all(key).filter(p => validLabel(p.labels.device) && !isVirtualNetIface(p.labels.device) && p.labels.device !== "lo0");
    return points.length ? points.reduce((total, p) => total + p.value, 0) : null;
  };
  const diskKey = ({ labels }: Point) => JSON.stringify([labels.device, labels.mountpoint, labels.fstype]);
  const diskValues = (key: string) => new Map(all(key).map(p => [diskKey(p), p.value]));
  const available = diskValues("node_filesystem_avail_bytes");
  const free = diskValues("node_filesystem_free_bytes");
  const readOnly = diskValues("node_filesystem_readonly");
  const rows: DiskRow[] = [];
  for (const point of all("node_filesystem_size_bytes")) {
    const { mountpoint: mount, device: source, fstype } = point.labels;
    const totalBytes = point.value;
    const key = diskKey(point);
    const availBytes = available.get(key);
    if (!validLabel(mount) || !validLabel(source) || !validLabel(fstype) || availBytes === undefined) continue;
    // macOS mounts installers and simulator images nearly full. The sealed
    // system root is read-only too, but shares its storage with writable Data.
    if (darwin && (fstype === "devicefs" || (mount !== "/" && readOnly.get(key) === 1))) continue;
    const usedBytes = totalBytes - (free.get(key) ?? availBytes);
    const row = { source, fstype, mount, totalBytes, usedBytes, availBytes };
    if (includeDisk(row) && usedBytes >= 0 && usedBytes <= totalBytes && availBytes >= 0 && availBytes <= totalBytes)
      rows.push(row);
  }
  const uname = one("node_uname_info")?.labels;
  const os = one("node_os_info")?.labels;
  const idle = one("idle")?.value;
  const pressure = (key: string) => {
    const rate = one(key)?.value;
    return rate === undefined ? null : Math.max(0, Math.min(100, rate * 100));
  };
  const host: HostMetrics = {
    hostname: uname?.nodename || one("sample")!.labels.instance,
    cpuCount, load1: required("node_load1"), load5: required("node_load5"), load15: required("node_load15"),
    cpuUtilization: idle === undefined ? undefined : Math.min(1, Math.max(0, 1 - idle)),
    cpuTempC: one("temp")?.value,
    psi: { cpuAvg60: pressure("cpu_psi"), memAvg60: pressure("memory_psi"), ioAvg60: pressure("io_psi") },
    failedUnits: all("failed").map(p => p.labels.name).filter(validLabel).slice(0, 16),
    rebootRequired: one("node_reboot_required")?.value === 1,
    storageHealth: all("node_zfs_zpool_state")
      .filter(p => p.value === 1 && validLabel(p.labels.zpool) && validLabel(p.labels.state)).slice(0, 32)
      .map(p => ({ kind: "zfs", name: p.labels.zpool, health: p.labels.state.toUpperCase() })),
    uptimeSeconds: Math.max(0, Math.round(sample - required("node_boot_time_seconds"))),
    memTotalBytes, memAvailableBytes, memUsedBytes: memTotalBytes - memAvailableBytes,
    swapTotalBytes, swapUsedBytes,
    netRxBytes: sumNetwork("node_network_receive_bytes_total"),
    netTxBytes: sumNetwork("node_network_transmit_bytes_total"),
    disks: groupDisksBySource(rows).slice(0, MAX_DISKS),
    osName: os?.pretty_name || os?.name || uname?.sysname,
    kernel: uname?.release,
  };
  return { host, generatedAt: new Date(sample * 1000).toISOString() };
}

export async function collectGrafanaSnapshot(sshHost: string): Promise<ServerSnapshot> {
  const started = performance.now();
  const snapshot: ServerSnapshot = {
    schemaVersion: 1, source: "grafana", sshHost, generatedAt: new Date().toISOString(),
    host: null, containers: [], error: "",
  };
  const abort = new AbortController();
  const timer = setTimeout(() => abort.abort(), 10_000);
  try {
    const config = readConfig();
    const target = targetFor(sshHost, config);
    const response = await fetch(config.url + "/api/datasources/proxy/uid/" + config.datasourceUid + "/api/v1/query", {
      // Suppress Bun's optional HTTP debug log, including Authorization.
      method: "POST", redirect: "manual", signal: abort.signal, verbose: false,
      headers: {
        Accept: "application/json", "Content-Type": "application/x-www-form-urlencoded",
        ...(config.token ? { Authorization: "Bearer " + config.token } : {}),
      },
      body: new URLSearchParams({ query: promQuery(target.selector) }).toString(),
    });
    if (!response.ok || !response.body) {
      await response.body?.cancel();
      const hint = response.status === 401 || response.status === 403
        ? "Check the token and data source permissions."
        : "Check the server URL and data source UID.";
      throw new GrafanaError("HTTP " + response.status + ". " + hint);
    }
    const { text, overflow } = await readBounded(response.body, MAX_RESPONSE, () => abort.abort());
    if (overflow) throw new GrafanaError("Response exceeds 2 MiB.");
    let result: QueryResult;
    try { result = JSON.parse(text); }
    catch { throw new GrafanaError("Expected JSON. Check the server URL and authentication."); }
    Object.assign(snapshot, parseMetrics(result, target));
  } catch (error) {
    // Never echo server bodies, fetch errors, configuration fields or credentials.
    snapshot.error = "Grafana: " + (error instanceof GrafanaError ? error.message
      : abort.signal.aborted ? "Query timed out." : "Connection failed. Check HTTPS and server reachability.");
  } finally {
    clearTimeout(timer);
    snapshot.rttMs = Math.max(1, Math.round(performance.now() - started));
  }
  return snapshot;
}
