/**
 * preflight.js — remote host discovery and deployment planning.
 *
 * One batched SSH command gathers everything the engine needs (OS/arch,
 * systemd, memory/disk, listening TCP ports, an existing dshm-relay install,
 * available CLI tools, uid/sudo). Parsing is pure so the unit tests can replay
 * the exact text captured from the acceptance server.
 *
 * Everything is read-only: preflight never changes the server.
 */

import { CODES, DeployError } from './errors.js';
import { DEFAULT_LANG, tr } from '../i18n.js';
import {
  parseBridgeRangeFromConfig,
  parseControlPortFromListen,
  parseListeningPorts,
  parsePortRange,
  parsePublicHostFromConfig,
  pickBridgeRange,
  pickControlPort,
} from './ports.js';

/** Marker-delimited probe script (POSIX sh; run as the SSH login user). */
export const PREFLIGHT_SCRIPT = String.raw`
echo "@@uname"; uname -sm 2>/dev/null
echo "@@os"; cat /etc/os-release 2>/dev/null | head -8
echo "@@kernel"; uname -r 2>/dev/null
echo "@@id"; id -u 2>/dev/null; id -un 2>/dev/null
echo "@@systemd"; systemctl --version 2>/dev/null | head -1; test -d /run/systemd/system && echo "systemd_dir=yes" || echo "systemd_dir=no"
echo "@@mem"; grep -E '^MemTotal:' /proc/meminfo 2>/dev/null | awk '{print int($2/1024)}'
echo "@@disk"; df -Pk / 2>/dev/null | awk 'NR==2 {print $4}'
echo "@@listen"; (ss -lntH 2>/dev/null || netstat -lnt 2>/dev/null) | head -200
echo "@@relay"
command -v systemctl >/dev/null 2>&1 && { unit=$(systemctl show dshm-relay -p FragmentPath --value 2>/dev/null); echo "unitPath=$unit"; echo "unitActive=$(systemctl is-active dshm-relay 2>/dev/null)"; echo "unitEnabled=$(systemctl is-enabled dshm-relay 2>/dev/null)"; }
for p in /usr/local/bin/dshm-relay /etc/dshm-relay/relay.yaml /var/lib/dshm-relay/relay.secret /etc/systemd/system/dshm-relay.service; do
  if test -e "$p"; then echo "exists=$p"; fi
done
for p in /etc/dshm-relay /var/lib/dshm-relay; do
  if test -d "$p"; then echo "existsdir=$p"; fi
done
if id -u dshm-relay >/dev/null 2>&1; then echo "user=dshm-relay"; fi
# Server relay version: "dshm-relay version" prints "dshm-relay <ver> (protocol ...)";
# an install old enough to lack the sub-command (or a missing binary) leaves this
# empty and the engine treats the version as unknown (DD-13).
if test -x /usr/local/bin/dshm-relay; then echo "relayVersion=$(/usr/local/bin/dshm-relay version 2>/dev/null | awk '{print $2}' | head -1)"; else echo "relayVersion="; fi
# relay.yaml lives in a 0750 root:dshm-relay dir, so a non-root login user cannot
# even stat the file, let alone read it. Probe the existence and the bytes through
# sudo -n too: an upgrade must be able to reuse the existing control port /
# publicHost. Regression: non-root redeploy used to fail with relay/config-unreadable.
echo "@@relayconfig"
relay_config=""
if [ "$(id -u)" = "0" ]; then
  relay_config=$(cat /etc/dshm-relay/relay.yaml 2>/dev/null)
elif command -v sudo >/dev/null 2>&1 && sudo -n test -f /etc/dshm-relay/relay.yaml 2>/dev/null; then
  relay_config=$(sudo -n cat /etc/dshm-relay/relay.yaml 2>/dev/null)
else
  relay_config=$(cat /etc/dshm-relay/relay.yaml 2>/dev/null)
fi
if [ -n "$relay_config" ]; then printf '%s\n' "$relay_config"; else echo "__unreadable__"; fi
# Online Mac count straight from the running relay's own /healthz (loopback, same
# probe install.sh uses). Informational only: this Mac is not connected yet, so
# the engine re-reads "hosts" after finalize for the result row (BASIS-28/35).
echo "@@relayhealth"
relay_health=""
if [ "$(systemctl is-active dshm-relay 2>/dev/null)" = "active" ] && command -v curl >/dev/null 2>&1; then
  relay_port=$(printf '%s\n' "$relay_config" | sed -n 's/^[[:space:]]*listen:.*:\([0-9][0-9]*\)"\{0,1\}[[:space:]]*$/\1/p' | head -1)
  if [ -n "$relay_port" ]; then relay_health=$(curl -fsSk --max-time 3 "https://127.0.0.1:$relay_port/healthz" 2>/dev/null || true); fi
fi
if [ -n "$relay_health" ]; then printf '%s\n' "$relay_health"; else echo "__none__"; fi
echo "@@sudo"
if test "$(id -u)" = "0"; then echo "uid0=yes"; else
  if command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then echo "sudo=ok"; else echo "sudo=no"; fi
fi
echo "@@tools"
for t in curl ss systemctl useradd install sha256sum openssl shred journalctl; do
  if command -v "$t" >/dev/null 2>&1; then echo "tool=$t"; fi
done
echo "@@end"
`;

/**
 * Non-destructive baseline snapshot: running systemd services, listening TCP
 * endpoints, top-level /etc entries and /root entries. The engine takes it
 * before and after a deploy to prove no other service/port/config changed.
 * Template instances (`unit@instance.service`, e.g. the transient `sshd@<conn>`
 * unit the engine's own second SSH connection spawns) are excluded at the source
 * — they come and go with connections and are never a deploy side effect (DEF-019).
 */
export const SNAPSHOT_SCRIPT = String.raw`
echo "@@units"; systemctl list-units --type=service --state=running --no-legend --plain 2>/dev/null | awk '{print $1}' | grep -v '@' | sort
echo "@@ports"; (ss -lntH 2>/dev/null || netstat -lnt 2>/dev/null) | awk '{print $4}' | sort
echo "@@etc"; find /etc -maxdepth 1 -mindepth 1 -printf '%f\n' 2>/dev/null | sort
echo "@@root"; ls -A /root 2>/dev/null | sort
echo "@@end"
`;

/** Parse SNAPSHOT_SCRIPT output. */
export function parseSnapshotOutput(stdout) {
  const sections = new Map();
  let current = null;
  for (const rawLine of String(stdout ?? '').split(/\r?\n/)) {
    const line = rawLine.replace(/\r$/u, '');
    const marker = line.match(/^@@([a-z]+)$/u);
    if (marker !== null) {
      current = marker[1];
      if (!sections.has(current)) sections.set(current, []);
      continue;
    }
    if (current !== null && line.trim().length > 0) sections.get(current).push(line.trim());
  }
  return {
    units: sections.get('units') ?? [],
    ports: sections.get('ports') ?? [],
    etc: sections.get('etc') ?? [],
    root: sections.get('root') ?? [],
  };
}

/**
 * One-line, content-free summary of a parsed snapshot for the deploy log (counts
 * only — never the unit / port / /etc names themselves, DEF-018).
 * 调用方：engine.stepDiscover / stepFinalize；真值：parseSnapshotOutput 的返回值。
 * @param {{units?: string[], ports?: string[], etc?: string[], root?: string[]}} snapshot
 */
export function describeSnapshot(snapshot, lang = DEFAULT_LANG) {
  const n = (list) => String(Array.isArray(list) ? list.length : 0);
  return tr(lang, '{units} 个 systemd 服务 / {ports} 个监听端口 / {etc} 个 /etc 条目 / {root} 个 /root 条目', {
    units: n(snapshot?.units),
    ports: n(snapshot?.ports),
    etc: n(snapshot?.etc),
    root: n(snapshot?.root),
  });
}

/** Normalize `uname -m` to the plugin asset target arch. */
export function normalizeArch(unameM) {
  const value = String(unameM ?? '').trim().toLowerCase();
  if (value === 'x86_64' || value === 'amd64' || value === 'x64') return 'amd64';
  if (value === 'aarch64' || value === 'arm64' || value === 'armv8' || value === 'armv8l') return 'arm64';
  return undefined;
}

/** Target key used in the asset manifest: `linux-amd64` / `linux-arm64`. */
export function assetTarget(arch) {
  return arch === undefined ? undefined : 'linux-' + arch;
}

/** Parse `cat /etc/os-release` into a flat object. */
export function parseOsRelease(text) {
 /** @type {Record<string,string>} */
  const values = {};
  for (const rawLine of String(text ?? '').split(/\r?\n/)) {
    const match = rawLine.match(/^([A-Z_]+)=(.*)$/u);
    if (match === null) continue;
    values[match[1]] = match[2].replace(/^"|"$/gu, '');
  }
  return values;
}

/**
 * Parse the marker-delimited preflight output.
 * 调用方：engine.stepDiscover；真值：PREFLIGHT_SCRIPT 在服务器上的输出（@@relay 的 relayVersion=、@@relayhealth 的 healthz JSON）。
 * @param {string} stdout
 */
export function parsePreflightOutput(stdout) {
  const sections = new Map();
  let current = null;
  for (const rawLine of String(stdout ?? '').split(/\r?\n/)) {
    const line = rawLine.replace(/\r$/u, '');
    const marker = line.match(/^@@([a-z]+)$/u);
    if (marker !== null) {
      current = marker[1];
      if (!sections.has(current)) sections.set(current, []);
      continue;
    }
    if (current !== null) sections.get(current).push(line);
  }
  const lines = (name) => sections.get(name) ?? [];
  const uname = (lines('uname')[0] ?? '').trim().split(/\s+/);
  const unameS = uname[0] ?? '';
  const unameM = uname[1] ?? '';
  const idLines = lines('id');
  const uid = Number.parseInt(String(idLines[0] ?? '').trim(), 10);
  const loginUser = String(idLines[1] ?? '').trim();
  const systemdLines = lines('systemd');
  const systemdVersion = String(systemdLines[0] ?? '').trim();
  const systemdDir = systemdLines.some((line) => line.includes('systemd_dir=yes'));
  const listenText = lines('listen').join('\n');
  const relayLines = lines('relay');
  const relayConfigLines = lines('relayconfig');
  const relayHealthText = lines('relayhealth').join('\n').trim();
  const sudoLines = lines('sudo');
  const toolLines = lines('tools');
  const facts = {
    unameS,
    unameM,
    kernel: String(lines('kernel')[0] ?? '').trim(),
    os: parseOsRelease(lines('os').join('\n')),
    uid: Number.isInteger(uid) ? uid : undefined,
    loginUser: loginUser.length > 0 ? loginUser : undefined,
    memoryMb: Number.parseInt(String(lines('mem')[0] ?? '').trim(), 10) || undefined,
    diskAvailableKb: Number.parseInt(String(lines('disk')[0] ?? '').trim(), 10) || undefined,
    listeningPorts: [...parseListeningPorts(listenText)].sort((a, b) => a - b),
    listeningText: listenText,
    systemd: {
      present: systemdDir || /systemd \d+/u.test(systemdVersion),
      version: systemdVersion.length > 0 ? systemdVersion : undefined,
    },
    privilege: {
      isRoot: uid === 0,
      sudoOk: sudoLines.some((line) => line.trim() === 'sudo=ok') || uid === 0,
    },
    existingRelay: {
      unitPath: undefined,
      active: false,
      enabled: false,
      userPresent: false,
      files: /** @type {string[]} */ ([]),
      configText: relayConfigLines.join('\n').trim(),
      // Truth = `/usr/local/bin/dshm-relay version` on the server (empty → unknown).
      version: undefined,
      // Truth = the running relay's own /healthz (loopback); undefined when not running.
      health: undefined,
    },
    tools: toolLines
      .map((line) => line.trim())
      .filter((line) => line.startsWith('tool='))
      .map((line) => line.slice('tool='.length)),
  };
  if (relayHealthText.length > 0 && relayHealthText !== '__none__' && relayHealthText.startsWith('{')) {
    try {
      const parsed = JSON.parse(relayHealthText);
      if (parsed !== null && typeof parsed === 'object') facts.existingRelay.health = parsed;
    } catch {
      facts.existingRelay.health = undefined;
    }
  }
  for (const line of relayLines) {
    const [key, ...rest] = line.split('=');
    const value = rest.join('=');
    if (key === 'unitPath') facts.existingRelay.unitPath = value.trim();
    else if (key === 'unitActive') facts.existingRelay.active = value.trim() === 'active';
    else if (key === 'unitEnabled') facts.existingRelay.enabled = value.trim() === 'enabled';
    else if (key === 'exists') facts.existingRelay.files.push(value.trim());
    else if (key === 'existsdir') {
      if (value.trim() === '/etc/dshm-relay') facts.existingRelay.configDirPresent = true;
      if (value.trim() === '/var/lib/dshm-relay') facts.existingRelay.dataDirPresent = true;
    }
    else if (key === 'user') facts.existingRelay.userPresent = value.trim() === 'dshm-relay';
    else if (key === 'relayVersion' && value.trim().length > 0) facts.existingRelay.version = value.trim();
  }
  facts.existingRelay.binPresent = facts.existingRelay.files.includes('/usr/local/bin/dshm-relay');
  facts.existingRelay.configPresent = facts.existingRelay.files.includes('/etc/dshm-relay/relay.yaml');
  facts.existingRelay.unitFilePresent = facts.existingRelay.files.includes('/etc/systemd/system/dshm-relay.service') || Boolean(facts.existingRelay.unitPath);
  facts.existingRelay.installed = Boolean(facts.existingRelay.binPresent || facts.existingRelay.configPresent || facts.existingRelay.unitFilePresent);
  return facts;
}

/**
 * Read what the engine needs out of an existing relay.yaml (upgrade path:
 * never move ports or change the public host silently).
 * @param {string} configText
 */
export function parseExistingRelayConfig(configText) {
  const text = String(configText ?? '');
  if (text.trim().length === 0 || text.includes('__unreadable__')) return undefined;
  const listen = text.match(/^\s*listen:\s*"?([^"\n]+)"?/mu);
  const publicHost = parsePublicHostFromConfig(text) ?? text.match(/^\s*publicHost:\s*"?([^"\n]+)"?/mu)?.[1]?.trim();
  const bridge = parseBridgeRangeFromConfig(text);
  return {
    controlPort: listen === null ? undefined : parseControlPortFromListen(listen[1].trim()),
    controlListen: listen === null ? undefined : listen[1].trim(),
    publicHost: publicHost?.trim(),
    bridgeRange: bridge,
    bridgeBind: text.match(/^\s*bridgeBind:\s*"?([^"\n]+)"?/mu)?.[1]?.trim(),
  };
}

/**
 * Address normalisation for "is this the same server address" (DD-12):
 * lowercase, drop one trailing dot, drop IPv6 brackets. Deliberately does NOT
 * resolve DNS — the comparison stays local and deterministic.
 * Called by assessPreflight; truth = the `publicHost:` line of relay.yaml vs the
 * user's input.
 * 调用方：assessPreflight（同一台服务器判定）；真值：服务器 /etc/dshm-relay/relay.yaml 的 publicHost 行。
 * @param {unknown} raw
 */
export function normalizeAddress(raw) {
  if (typeof raw !== 'string') return '';
  let value = raw.trim().toLowerCase();
  if (value.startsWith('[') && value.endsWith(']')) value = value.slice(1, -1);
  if (value.endsWith('.')) value = value.slice(0, -1);
  return value;
}

/**
 * Compare two dotted version strings numerically ("1.4.10" > "1.4.2"). Any
 * non-numeric suffix on a part ("-test", "-rc1") is ignored for that part; a
 * missing/empty version never compares equal to a real one.
 * Returns 1 when a > b, -1 when a < b, 0 when equal.
 * Truth = `dshm-relay version` (server) vs the asset manifest version (local).
 * 调用方：classifyDeployment；真值：服务器上 `/usr/local/bin/dshm-relay version` 第 2 列 vs 插件 assets/relay/index.json 的 version。
 * @param {unknown} a
 * @param {unknown} b
 */
export function compareVersions(a, b) {
  const parse = (value) => {
    if (typeof value !== 'string' || value.trim().length === 0) return undefined;
    return value.trim().split('.').map((part) => Number.parseInt(part.replace(/\D.*$/u, ''), 10));
  };
  const left = parse(a);
  const right = parse(b);
  if (left === undefined || right === undefined) return left === right ? 0 : left === undefined ? -1 : 1;
  const length = Math.max(left.length, right.length);
  for (let index = 0; index < length; index += 1) {
    const l = left[index] ?? 0;
    const r = right[index] ?? 0;
    if (l !== r) return l > r ? 1 : -1;
  }
  return 0;
}

/**
 * Decide the deployment kind for an existing relay (DD-13): fresh (no relay),
 * join (same version, or unknown server version), upgrade (local newer), keep
 * (server newer). `updateAddress` never changes the kind — it is reported
 * separately via `plan.addressUpdate` so the UI can say "address updated".
 * 调用方：assessPreflight；真值：发现阶段 PREFLIGHT_SCRIPT 读到的 relayVersion 行（空=未知）。
 * @param {{installed: boolean, version?: string}} existing
 * @param {string|undefined} localVersion
 * @returns {{kind: 'fresh'|'join'|'upgrade'|'keep', versionNote?: string}}
 */
export function classifyDeployment(existing, localVersion, lang = DEFAULT_LANG) {
  if (existing.installed !== true) return { kind: 'fresh' };
  const serverVersion = typeof existing.version === 'string' && existing.version.trim().length > 0 ? existing.version.trim() : undefined;
  if (serverVersion === undefined) {
    return { kind: 'join', versionNote: tr(lang, '服务器上的 dshm-relay 版本未知（极老版本没有 version 命令）：按同版本接入，不改动服务器。') };
  }
  const order = compareVersions(localVersion, serverVersion);
  if (order > 0) return { kind: 'upgrade' };
  if (order < 0) return { kind: 'keep' };
  return { kind: 'join' };
}

/** OS families we know how to install on (system packages are not used, but the hint text differs). */
export const SUPPORTED_OS_IDS = ['ubuntu', 'debian', 'centos', 'rhel', 'rocky', 'almalinux', 'fedora', 'alpine', 'linuxmint'];

/**
 * Assess facts into a decision + plan.
 *
 * Plan shape (consumed by engine.js, surfaced to the desktop card):
 * - `mode`: 'fresh' | 'upgrade' (legacy flag: whether install.sh runs in upgrade mode)
 * - `kind`: 'fresh' | 'join' | 'upgrade' | 'keep' (DD-13; decides which steps are skipped)
 * - `publicHost`: the address the Mac tunnel must use — the server's own
 *   `publicHost` unless the user explicitly asked to update it (AC-30 / BASIS-30)
 * - `addressNote`: {input, server, text} when the typed address differs from the
 *   server's publicHost and NO update was requested (AC-30)
 * - `addressUpdate`: {pending: boolean, from, to, reason} when the user asked to
 *   update the address (AC-31); `pending` means the engine must snapshot + reinit
 * - `skipUpload` / `skipInstall`: join/keep without an address update
 * - `versionNote`: why an unknown server version was treated as join
 *
 * 调用方：engine.stepPlan；真值：facts.existingRelay.version（`dshm-relay version`）、configText（relay.yaml）、health.hosts（healthz）。
 *
 * @param {{facts: ReturnType<typeof parsePreflightOutput>, input: Record<string, any>, assets: {targets: string[]}}} options
 * @returns {{
 * ok: boolean,
 * mode: 'fresh'|'upgrade',
 * kind: 'fresh'|'join'|'upgrade'|'keep',
 * arch?: string,
 * target?: string,
 * serverVersion?: string,
 * localVersion?: string,
 * hostsAtDiscover?: number,
 * plan?: {controlPort: number, bridgeRange: {start:number,end:number}, mode: 'fresh'|'upgrade', kind: string, publicHost: string, bridgePorts?: string, addressNote?: {input: string, server: string, text: string}, addressUpdate?: {pending: boolean, from?: string, to: string, reason: string}, skipUpload: boolean, skipInstall: boolean, versionNote?: string},
 * errors: {code: string, message: string, hint?: string}[],
 * warnings: string[],
 * }}
 */
export function assessPreflight({ facts, input, assets, lang = DEFAULT_LANG }) {
 /** @type {{code: string, message: string, hint?: string}[]} */
  const errors = [];
 /** @type {string[]} */
  const warnings = [];
  const arch = normalizeArch(facts.unameM);
  if (facts.unameS !== 'Linux') {
    errors.push({ code: CODES.hostUnsupportedOs, message: tr(lang, '目标服务器不是 Linux（检测到 {os}）', { os: String(facts.unameS || tr(lang, '未知')) }), hint: tr(lang, '一键部署只支持 Linux + systemd（已验证 Ubuntu 22.04/24.04）。') });
  }
  if (arch === undefined) {
    errors.push({ code: CODES.hostUnsupportedArch, message: tr(lang, '不支持的 CPU 架构：{arch}', { arch: String(facts.unameM || tr(lang, '未知')) }), hint: tr(lang, '目前内置 linux-amd64 / linux-arm64 两个版本的 relay 二进制。') });
  } else if (assets !== undefined && Array.isArray(assets.targets) && !assets.targets.includes(assetTarget(arch))) {
    errors.push({ code: CODES.assetsUnavailable, message: tr(lang, '插件内缺少 linux-{arch} 的 relay 二进制', { arch }), hint: tr(lang, '在仓库执行 bash packages/dsh-m-relay/scripts/build-release.sh 后重试。') });
  }
  const osId = String(facts.os?.ID ?? '').toLowerCase();
  if (arch !== undefined && !facts.systemd.present) {
    errors.push({ code: CODES.hostNoSystemd, message: tr(lang, '服务器没有可用的 systemd'), hint: tr(lang, '当前只支持 systemd 管理的 Linux 发行版；容器/精简系统请手工部署。') });
  }
  if (osId.length > 0 && !SUPPORTED_OS_IDS.includes(osId)) {
    warnings.push(tr(lang, '发行版 {distro} 未在验证范围内；只要 systemd + 基础命令可用即可尝试。', { distro: facts.os?.PRETTY_NAME ?? osId }));
  }
  if (facts.privilege.isRoot !== true && facts.privilege.sudoOk !== true) {
    errors.push({ code: CODES.hostNoSudo, message: tr(lang, '登录用户不是 root 且没有免密 sudo 权限'), hint: tr(lang, '请使用 root，或给该用户配置 sudo 免密（NOPASSWD）。') });
  }
  if (typeof facts.memoryMb === 'number' && facts.memoryMb < 128) {
    errors.push({ code: 'host/low-memory', message: tr(lang, '服务器内存过小（{memory}MB）', { memory: String(facts.memoryMb) }), hint: tr(lang, 'relay 空载约 10–20MB，但建议至少 256MB。') });
  } else if (typeof facts.memoryMb === 'number' && facts.memoryMb < 256) {
    warnings.push(tr(lang, '服务器内存 {memory}MB，relay 空载约 10–20MB，可运行但余量偏小。', { memory: String(facts.memoryMb) }));
  }
  if (typeof facts.diskAvailableKb === 'number' && facts.diskAvailableKb < 100 * 1024) {
    errors.push({ code: CODES.hostLowDisk, message: tr(lang, '根分区可用空间不足 100MB（当前 {disk}MB）', { disk: String(Math.floor((facts.diskAvailableKb ?? 0) / 1024)) }), hint: tr(lang, '清理磁盘后重试。') });
  } else if (typeof facts.diskAvailableKb === 'number' && facts.diskAvailableKb < 200 * 1024) {
    warnings.push(tr(lang, '根分区可用空间不足 200MB，建议清理后部署。'));
  }
  const hasHash = facts.tools.includes('sha256sum') || facts.tools.includes('openssl');
  if (!hasHash) errors.push({ code: CODES.hostMissingTools, message: tr(lang, '服务器缺少 sha256sum/openssl，无法校验上传的二进制'), hint: tr(lang, '安装 coreutils 后重试。') });
  if (!facts.tools.includes('curl')) warnings.push(tr(lang, '服务器缺少 curl：本机 healthz 自检将改用 relay 二进制自身的 doctor 命令。'));
  const existing = facts.existingRelay;
  const mode = existing.installed ? 'upgrade' : 'fresh';
  const localVersion = typeof assets?.version === 'string' ? assets.version : undefined;
  const classified = classifyDeployment(existing, localVersion, lang);
  const kind = classified.kind;
  const versionNote = classified.versionNote;
  const hostsAtDiscover = typeof existing.health?.hosts === 'number' ? existing.health.hosts : undefined;
  const serverVersion = existing.version;
  let controlPort;
  let bridgeRange;
  // The address the Mac tunnel must use. Fresh / address-update: what the user
  // typed. Otherwise: whatever the server's relay.yaml says (BASIS-30).
  let publicHost = input.host;
  /** @type {{input: string, server: string, text: string} | undefined} */
  let addressNote;
  /** @type {{pending: boolean, from?: string, to: string, reason: string} | undefined} */
  let addressUpdate;
  if (mode === 'upgrade') {
    const config = parseExistingRelayConfig(existing.configText);
    if (config === undefined) {
      errors.push({ code: 'relay/config-unreadable', message: tr(lang, '检测到已安装 dshm-relay，但无法读取 /etc/dshm-relay/relay.yaml'), hint: tr(lang, '请用 root 或具备 sudo 的用户重试。') });
    } else {
      const serverHost = config.publicHost?.trim();
      const sameAddress = serverHost === undefined || normalizeAddress(serverHost) === normalizeAddress(input.host);
      if (input.updateAddress === true) {
        addressUpdate = sameAddress
          ? { pending: false, to: input.host, reason: 'already-current' }
          : { pending: true, from: serverHost, to: input.host, reason: 'address-changed' };
        if (addressUpdate.pending === true) {
          warnings.push(tr(lang, '更新对外地址：{from} → {to}，将重新生成 relay 证书与 secret（pin 变化，所有手机需重新扫码服务器配置，其它 Mac 需更新配置）。', { from: String(serverHost), to: input.host }));
        } else {
          warnings.push(tr(lang, '服务器对外地址已经是 {host}，无需更新。', { host: input.host }));
        }
      } else if (sameAddress === false) {
        addressNote = { input: input.host, server: String(serverHost), text: tr(lang, '你填的是 {input}，服务器对外地址是 {server}', { input: input.host, server: String(serverHost) }) };
        warnings.push(tr(lang, '{note}：已按服务器对外地址接入，服务器上的服务不改动。若服务器地址确实变了，请使用「更新对外地址」。', { note: addressNote.text }));
      }
      // Unless the user is updating the address, the tunnel joins with the
      // server's verbatim publicHost — never with the typed spelling (BASIS-30:
      // controlOrigin must stay byte-identical across Macs to avoid reconnects).
      if (addressUpdate?.pending !== true && serverHost !== undefined) publicHost = String(serverHost);
      controlPort = config.controlPort;
      bridgeRange = config.bridgeRange;
      if (Array.isArray(facts.listeningPorts) && controlPort !== undefined && facts.listeningPorts.includes(controlPort) && existing.active !== true) {
        warnings.push(tr(lang, '控制端口 {port} 已被其它进程占用，但 dshm-relay 未运行。', { port: String(controlPort) }));
      }
      const state = tr(lang, existing.active ? '运行中' : '未运行');
      const online = typeof hostsAtDiscover === 'number' ? tr(lang, '· 已接入 {count} 台 Mac', { count: String(hostsAtDiscover) }) : '';
      if (addressUpdate?.pending === true) {
        warnings.push(tr(lang, '检测到已有 dshm-relay（{state}）{online}：更新对外地址会重启 relay。', { state, online }));
      } else if (kind === 'join') {
        warnings.push(
          versionNote !== undefined
            ? tr(lang, '检测到已有 dshm-relay（{state}）{online}，版本未知：不上传、不安装、不重启，直接接入。', { state, online })
            : tr(lang, '检测到已有 dshm-relay（{state}）v{version}，与本机版本一致：不上传、不安装、不重启，直接接入。{online}', { state, version: String(serverVersion), online }),
        );
      } else if (kind === 'upgrade') {
        warnings.push(tr(lang, '检测到已有 dshm-relay（{state}）v{version}，本机 v{local} 较新：升级服务器（服务会重启，已接入的 Mac 会短暂重连）。{online}', { state, version: String(serverVersion), local: String(localVersion), online }));
      } else {
        warnings.push(tr(lang, '检测到已有 dshm-relay（{state}）v{version}，比本机（v{local}）新：保持不动，本机直接接入。{online}', { state, version: String(serverVersion), local: String(localVersion), online }));
      }
    }
  } else {
    const occupied = new Set(facts.listeningPorts ?? []);
    controlPort = pickControlPort(occupied, { preferred: input.controlPort, rng: input.rng });
    if (controlPort === undefined) {
      errors.push({ code: CODES.portNoneAvailable, message: tr(lang, '找不到可用的控制端口（443/8443/9443 及随机高位端口均被占用）'), hint: tr(lang, '在高级选项里指定一个空闲端口。') });
    }
    const bridgePreferred = typeof input.bridgeRange === 'string' ? parsePortRange(input.bridgeRange) : undefined;
    if (input.bridgeRange !== undefined && bridgePreferred === undefined) {
      errors.push({ code: CODES.inputInvalid, message: tr(lang, 'bridge 端口段格式应为 start-end，例如 30000-30009'), hint: tr(lang, '检查高级选项里的端口段。') });
    }
    bridgeRange = pickBridgeRange(occupied, { start: bridgePreferred?.start, end: bridgePreferred?.end, controlPort, rng: input.rng });
    if (bridgeRange === undefined) {
      errors.push({ code: CODES.portNoneAvailable, message: tr(lang, '找不到可用的 bridge 端口段'), hint: tr(lang, '在高级选项里指定一段空闲的 TCP 端口段，并在云安全组放行。') });
    }
    if (controlPort !== undefined && controlPort !== 443) {
      warnings.push(tr(lang, '443 端口被占用，控制端口将使用 {port}；需要在云安全组/防火墙放行 TCP {port}。', { port: String(controlPort) }));
    }
  }
  if (controlPort !== undefined && controlPort < 1024) {
    warnings.push(tr(lang, '控制端口 {port} 需要 CAP_NET_BIND_SERVICE（systemd unit 已声明）。', { port: String(controlPort) }));
  }
  if (input.controlPort !== undefined && mode === 'upgrade' && controlPort !== input.controlPort) {
    warnings.push(tr(lang, '已有部署的控制端口为 {port}，本次忽略高级选项里的 {option}（升级不换端口）。', { port: String(controlPort), option: String(input.controlPort) }));
  }
  const bridgeDisplay = bridgeRange === undefined ? undefined : String(bridgeRange.start) + '-' + String(bridgeRange.end);
  // join/keep touch nothing on the server — unless the user asked for an address
  // update, which needs install.sh (init --force) to run.
  const serverUntouched = mode === 'upgrade' && kind !== 'upgrade' && addressUpdate?.pending !== true;
  // Address update on a NEWER server still has to run install.sh (init --force);
  // install.sh re-installs whatever `--binary` points at, so the engine swaps
  // the uploaded (older) binary for the server's own copy first — no downgrade (AC-33).
  const keepServerBinary = serverUntouched === false && kind === 'keep' && addressUpdate?.pending === true;
  return {
    ok: errors.length === 0,
    mode,
    kind,
    arch,
    target: assetTarget(arch),
    serverVersion,
    localVersion,
    hostsAtDiscover,
    plan: errors.length === 0
      ? {
          controlPort,
          bridgeRange,
          mode,
          kind,
          publicHost,
          ...(serverVersion === undefined ? {} : { serverVersion }),
          ...(localVersion === undefined ? {} : { localVersion }),
          ...(typeof hostsAtDiscover === 'number' ? { hostsAtDiscover } : {}),
          bridgePorts: bridgeDisplay,
          ...(addressNote === undefined ? {} : { addressNote }),
          ...(addressUpdate === undefined ? {} : { addressUpdate }),
          skipUpload: serverUntouched,
          skipInstall: serverUntouched,
          ...(keepServerBinary ? { keepServerBinary: true } : {}),
          ...(versionNote === undefined ? {} : { versionNote }),
        }
      : undefined,
    errors,
    warnings,
  };
}

/** Convert error descriptors into DeployError instances. */
export function firstDeployError(errors) {
  const first = Array.isArray(errors) ? errors[0] : undefined;
  if (first === undefined) return undefined;
  return first instanceof DeployError ? first : new DeployError(first.code, first.message, { hint: first.hint });
}
