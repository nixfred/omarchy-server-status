import { afterAll, beforeEach, describe, expect, test } from "bun:test";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmdirSync, unlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

// Exercise the real CLI in an isolated HOME without an SSH client.
const home = mkdtempSync(join(tmpdir(), "host-monitor-grafana-"));
const directory = join(home, ".config/tailscale-host-monitor");
mkdirSync(directory, { recursive: true });
const profile = join(directory, "grafana.json");
const canary = crypto.randomUUID();
const entry = new URL("../backend/server-status.ts", import.meta.url).pathname;
const panel = readFileSync(new URL("../Panel.qml", import.meta.url), "utf8");
let requests: { path: string; query: string; auth: string | null }[] = [];
let response: Response;
const server = Bun.serve({
  hostname: "127.0.0.1", port: 0,
  async fetch(request) {
    const url = new URL(request.url);
    requests.push({
      path: request.method + " " + url.pathname + url.search,
      query: new URLSearchParams(await request.text()).get("query") || "",
      auth: request.headers.get("authorization"),
    });
    return response;
  },
});
const baseUrl = "http://127.0.0.1:" + server.port + "/subpath/";
function configure(overrides: object = {}) {
  const config = { url: baseUrl, datasourceUid: "prom-1", token: canary, ...overrides };
  writeFileSync(profile, JSON.stringify(config), { mode: 0o600 });
  chmodSync(profile, 0o600);
}

function point(name: string, value: number | string, extra: Record<string, string> = {}) {
  const key = name.startsWith("node_") ? "__name__" : "thm_field";
  const metric: Record<string, string> = { instance: "demo:9100", job: "node", [key]: name, ...extra };
  return { metric, value: [Date.now() / 1000, String(value)] };
}
const now = Math.floor(Date.now() / 1000);
const core = [
  point("sample", now - 10), point("up", 1), point("cores", 4), point("idle", 0.75),
  point("node_load1", 1.4), point("node_load5", 1.3), point("node_load15", 1.1),
  point("node_boot_time_seconds", now - 1000),
];
const linux = [
  ...core, point("node_memory_MemTotal_bytes", 10000), point("node_memory_MemAvailable_bytes", 7000),
  point("node_memory_SwapTotal_bytes", 200), point("node_memory_SwapFree_bytes", 150),
  point("node_uname_info", 1, { nodename: "demo", release: "6.1", sysname: "Linux" }),
  point("node_os_info", 1, { pretty_name: "Example Linux" }),
];
const mac = [
  ...core, point("node_uname_info", 1, { sysname: "Darwin" }),
  point("node_memory_total_bytes", 10000), point("node_memory_active_bytes", 4000),
  point("node_memory_wired_bytes", 2000), point("node_memory_compressed_bytes", 500),
];
function vector(values: typeof linux) {
  return Response.json({ status: "success", data: { resultType: "vector", result: values } });
}

async function run(host = "demo.example.ts.net", args = ["--source", "grafana"]) {
  const proc = Bun.spawn([process.execPath, "run", entry, "status", "--host", host, "--compact", ...args], {
    env: { HOME: home, PATH: "/no-ssh", BUN_RUNTIME_TRANSPILER_CACHE_PATH: "0", BUN_CONFIG_VERBOSE_FETCH: "1" },
    stdout: "pipe", stderr: "pipe",
  });
  const [out, err, exit] = await Promise.all([new Response(proc.stdout).text(), new Response(proc.stderr).text(), proc.exited]);
  expect(out + err).not.toContain(canary);
  expect(exit).toBe(0);
  expect(err).toBe("");
  return JSON.parse(out);
}

beforeEach(() => {
  requests = [];
  configure();
  response = vector(linux);
});

afterAll(() => {
  server.stop(true);
  unlinkSync(profile);
  rmdirSync(directory);
  rmdirSync(join(home, ".config"));
  rmdirSync(home);
});

describe("Grafana source", () => {
  test("SSH stays the default even with a valid profile", async () => {
    const snapshot = await run("demo", []);
    expect(snapshot.source).toBe("ssh");
    expect(snapshot.error).toContain("ssh was not found");
    expect(requests).toHaveLength(0);
    const manifest = JSON.parse(readFileSync(new URL("../manifest.json", import.meta.url), "utf8"));
    expect(manifest.barWidget.defaults.metricsSource).toBe("SSH");
    expect(manifest.barWidget.schema.find((s: any) => s.key === "metricsSource").options).toEqual(["SSH", "Grafana"]);
  });

  test("a bad source never runs either collector", () => {
    const result = Bun.spawnSync([process.execPath, "run", entry, "--host", "demo", "--source", "other"]);
    expect(result.exitCode).toBe(2);
    expect(result.stderr.toString()).toContain("--source requires");
    expect(result.stdout.length).toBe(0);
  });

  test("one Grafana proxy query supplies host metrics independently of SSH", async () => {
    const disk = (mountpoint: string, fstype = "btrfs") => {
      const labels = { mountpoint, device: "/dev/disk", fstype };
      return [point("node_filesystem_size_bytes", 1000, labels), point("node_filesystem_free_bytes", 400, labels),
        point("node_filesystem_avail_bytes", 350, labels)];
    };
    response = vector([
      ...linux, ...disk("/home"), ...disk("/"), ...disk("/run", "tmpfs"),
      point("node_network_receive_bytes_total", 800, { device: "eth0" }),
      point("node_network_transmit_bytes_total", 300, { device: "eth0" }),
      point("node_network_receive_bytes_total", 5000, { device: "veth1" }),
    ]);
    const snapshot = await run();
    expect(requests).toHaveLength(1);
    expect(requests[0].path).toBe("POST /subpath/api/datasources/proxy/uid/prom-1/api/v1/query");
    expect(requests[0].auth).toBe("Bearer " + canary);
    expect(requests[0].query).toContain('instance=~"(demo\\\\.example\\\\.ts\\\\.net|demo)(:[0-9]+)?"');
    expect(requests[0].query).toContain("timestamp(node_load5");
    expect(requests[0].query).not.toContain(canary);
    expect(snapshot).toMatchObject({ schemaVersion: 1, source: "grafana", error: "", containers: [],
      generatedAt: new Date((now - 10) * 1000).toISOString() });
    expect(snapshot.host).toMatchObject({ hostname: "demo", load5: 1.3, cpuCount: 4, cpuUtilization: 0.25,
      memUsedBytes: 3000, swapUsedBytes: 50, uptimeSeconds: 990, netRxBytes: 800, netTxBytes: 300,
      kernel: "6.1", osName: "Example Linux" });
    expect(snapshot.host.disks).toHaveLength(1);
    expect(snapshot.host.disks[0]).toMatchObject({ mount: "/", usedBytes: 600, availBytes: 350, sharedMounts: ["/home"] });
  });

  test("optional pressure, temperatures, systemd and ZFS use the existing alert model", async () => {
    response = vector([...linux, point("io_psi", 0.4), point("temp", 58),
      point("node_zfs_zpool_state", 0, { zpool: "data", state: "online" }),
      point("node_zfs_zpool_state", 1, { zpool: "data", state: "degraded" }),
      point("failed", 1, { name: "backup.service" }), point("node_reboot_required", 1)]);
    expect((await run()).host).toMatchObject({ cpuTempC: 58, psi: { ioAvg60: 40 },
      failedUnits: ["backup.service"], rebootRequired: true,
      storageHealth: [{ kind: "zfs", name: "data", health: "DEGRADED" }] });
  });

  test("Mac host memory and optional counters", async () => {
    response = vector(mac);
    expect((await run()).host).toMatchObject({ memUsedBytes: 6500, memAvailableBytes: 3500,
      netRxBytes: null, netTxBytes: null, disks: [] });
  });

  test("Mac storage counts each APFS container once and omits read-only images", async () => {
    const volume = (device: string, mountpoint: string, free: number, readonly: number, fstype = "apfs") => {
      const labels = { mountpoint, device, fstype };
      return [point("node_filesystem_size_bytes", 1000, labels), point("node_filesystem_avail_bytes", free, labels),
        point("node_filesystem_readonly", readonly, labels)];
    };
    response = vector([...mac,
      ...volume("/dev/disk3s1s1", "/", 250, 1),
      ...volume("/dev/disk3s5", "/System/Volumes/Data", 200, 0),
      ...volume("/dev/disk8s2", "/Volumes/Backup", 150, 0),
      ...volume("/dev/disk4s1", "/Volumes/Installer", 1, 1, "hfs"),
      ...volume("/dev/disk9s1", "/private/var/run/simulator", 10, 1),
      ...volume("devices", "/Users/demo/DeviceFS", 1000, 0, "devicefs"),
    ]);
    const disks = (await run()).host.disks;
    expect(requests[0].query).toContain("node_filesystem_readonly");
    expect(disks).toHaveLength(2);
    expect(disks[0]).toMatchObject({ mount: "/", source: "/dev/disk3s1s1", usedBytes: 800,
      sharedMounts: ["/System/Volumes/Data"] });
    expect(disks[1]).toMatchObject({ mount: "/Volumes/Backup", usedBytes: 850 });

    response = vector([...linux, ...volume("/dev/sda1", "/var", 50, 1, "ext4")]);
    expect((await run()).host.disks[0]).toMatchObject({ mount: "/var", usedBytes: 950 });
  });

  test("exact instance mappings, job and anonymous Grafana", async () => {
    configure({ token: undefined, instances: { "server.local": "demo:9100" }, job: "node" });
    expect((await run("pi@server.local")).error).toBe("");
    expect(requests[0].query).toContain('instance="demo:9100",job="node"');
    expect(requests[0].auth).toBeNull();
  });

  test("a numeric address never uses its first octet as a hostname", async () => {
    expect((await run("100.64.0.1")).error).toContain("Unexpected series");
    expect(requests[0].query).not.toContain("|100)");
  });

  test("rejects untrusted selector syntax before any request", async () => {
    expect((await run('host"} or vector(1)')).error).toContain("Map this host");
    expect(requests).toHaveLength(0);
  });

  test("refuses insecure profiles, embedded credentials, invalid UIDs and remote HTTP", async () => {
    chmodSync(profile, 0o644);
    expect((await run()).error).toContain("chmod 600");
    for (const bad of [{ url: "https://" + canary + "@example.org" }, { url: "http://example.org" },
      { url: baseUrl + "?q=" + canary }, { datasourceUid: "../other" }]) {
      configure(bad);
      expect((await run()).error).toStartWith("Grafana:");
    }
    expect(requests).toHaveLength(0);
  });

  test("no fallback or raw error details for failed authorization, redirects and non-JSON", async () => {
    for (const status of [401, 403, 302, 200]) {
      response = new Response(canary, { status, headers: { location: baseUrl + "elsewhere" } });
      const snapshot = await run();
      expect(snapshot.host).toBeNull();
      expect(snapshot.error).toContain(status === 200 ? "JSON" : "HTTP " + status);
    }
    expect(requests).toHaveLength(4);
  });

  test("body budget applies before parsing", async () => {
    response = new Response("x".repeat(2 * 1024 * 1024 + 1));
    expect((await run()).error).toContain("2 MiB");
  });

  test("absent, down, ambiguous, stale and incomplete results cannot report healthy", async () => {
    const cases: [typeof linux, string][] = [
      [[], "No node metrics"],
      [[...linux, point("node_load1", 1, { job: "duplicate" })], "Multiple targets"],
      [[...linux, point("node_load1", 1)], "Duplicate"],
      [linux.filter(p => p.metric.__name__ !== "node_memory_MemTotal_bytes"), "Missing"],
      [linux.map(p => p.metric.thm_field === "up" ? point("up", 0) : p), "target down"],
      [linux.map(p => p.metric.thm_field === "sample" ? point("sample", now - 181) : p), "Stale"],
      [linux.map(p => p.metric.__name__ === "node_load1" ? point("node_load1", "NaN") : p), "Missing"],
    ];
    for (const [rows, error] of cases) {
      response = vector(rows);
      const snapshot = await run();
      expect(snapshot.error).toContain(error);
      expect(snapshot.host).toBeNull();
    }
  });
});

describe("source switching", () => {
  const fn = (name: string) => panel.match(new RegExp("function " + name + "\\([^)]*\\)\\s*\\{[\\s\\S]*?\\n  \\}"))![0];
  test("persisted choice and per-host SSH exceptions leave other hosts on Grafana", () => {
    const run = new Function(
      "var selectionReady=true, selectedHosts=['web','db'], activeHost='web', activeDevice={os:'linux'}, " +
      "metricsSource='grafana', sourceChoice='', activeSource='grafana', sshOverrides=[], mutedHostAlerts=['db'], " +
      "mutedWarningsByHost={web:['cpu']}, saved, selectionFile={ setText: text => saved=JSON.parse(text) };\n" +
      ["chooseSource", "sourceFor", "toggleSshOverride", "writeSelection"].map(fn).join("\n") +
      "\nchooseSource('grafana'); toggleSshOverride(); return [sourceFor('web'),sourceFor('db'),saved];"
    );
    expect(run()).toEqual(["ssh", "grafana", { version: 1, activeHost: "web", monitoredHosts: ["web", "db"],
      mutedHosts: ["db"], mutedWarnings: { web: ["cpu"] }, metricsSource: "grafana", sshOverrides: ["web"] }]);
  });
  test("older caches belong to SSH, mismatched sources are excluded", () => {
    const run = new Function(
      "var snapshotsByHost={},snapshotCacheReady=false,metricsSource='grafana',sshOverrides=['local'];" +
      "function seedHistoryFromCache(){}; var snapshotCacheWriteTimer={restart(){}};\n" +
      fn("sourceFor") + "\n" + fn("loadSnapshotCache") +
      "\nloadSnapshotCache(JSON.stringify({version:1,snapshots:{old:{schemaVersion:1},local:{schemaVersion:1}," +
      "web:{schemaVersion:1,source:'grafana'}}}));return Object.keys(snapshotsByHost);"
    );
    expect(run()).toEqual(["local","web"]);
    expect(panel).toContain("generation === root.sourceGeneration");
    expect(panel).toContain('sourceFor(fetchHost)');
    expect(panel).not.toContain("Authorization");
  });

  test("a repeated scrape preserves the previous distinct network sample", () => {
    const run = new Function(
      "var metricsSource='grafana',sshOverrides=[],activeHost='web',lastError='',samples=0," +
      "snapshotsByHost={},previousByHost={}; function maybeNotify(){} function scheduleSnapshotCacheWrite(){} " +
      "function setHostFetchFailed(){} function recordHistorySample(){samples++}\n" +
      fn("sourceFor") + "\n" + fn("storeSnapshot") +
      "\nfor(const time of [1,2,2])storeSnapshot('web',JSON.stringify({schemaVersion:1,source:'grafana'," +
      "sshHost:'web',host:{},generatedAt:time}));return [samples,previousByHost.web.generatedAt,lastError];"
    );
    expect(run()).toEqual([2, 1, ""]);
  });
});
