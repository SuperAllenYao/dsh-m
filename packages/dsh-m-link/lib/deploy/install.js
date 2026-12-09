/**
 * install.js — remote side of the one-click deploy: bundle upload, installer
 * invocation, machine-readable summary and rollback.
 *
 * The Mac-side engine owns the state machine and user interaction; this module
 * owns the SSH command sequence and stays free of UI concerns so it can be unit
 * tested with a fake transport.
 *
 * Remote layout per attempt (all under a 0700 temp dir, removed on exit):
 * /tmp/dshm-deploy-<id>/dshm-relay prebuilt linux binary
 * /tmp/dshm-deploy-<id>/install.sh server installer (idempotent)
 * /tmp/dshm-deploy-<id>/dshm-relay.service systemd unit
 * /tmp/dshm-deploy-<id>/summary.json root-only JSON summary (has secret)
 */

import { CODES, DeployError } from './errors.js';
import { shellQuote } from './ssh.js';
import { DEFAULT_LANG, tr } from '../i18n.js';

export const REMOTE_TMP_ROOT = '/tmp';

/** Absolute remote paths for one deploy attempt. */
export function buildRemoteLayout({ id, installBin = '/usr/local/bin/dshm-relay', configDir = '/etc/dshm-relay', dataDir = '/var/lib/dshm-relay', unitPath = '/etc/systemd/system/dshm-relay.service' }) {
  const safeId = String(id).replace(/[^A-Za-z0-9_-]/gu, '').slice(0, 24) || 'deploy';
  const tmpDir = REMOTE_TMP_ROOT + '/dshm-deploy-' + safeId;
  return {
    tmpDir,
    binary: tmpDir + '/dshm-relay',
    installScript: tmpDir + '/install.sh',
    unitFile: tmpDir + '/dshm-relay.service',
    summary: tmpDir + '/summary.json',
    installBin,
    configDir,
    dataDir,
    unitPath,
  };
}

/**
 * Build the installer command line (without sudo wrapping).
 * `--public-host` is `plan.publicHost` when the plan carries one: the server's own
 * publicHost for plain join/upgrade (so the summary's controlOrigin/appConfig
 * match what the tunnel will use), or the user's new address for an address
 * update (that is the value init --force writes into relay.yaml).
 * 调用方：runRemoteInstaller（engine.stepInstall）；真值：plan.publicHost，落到 install.sh 的 --public-host 参数。
 * @param {{layout: ReturnType<typeof buildRemoteLayout>, input: Record<string, any>, plan: Record<string, any>, forceReinit?: boolean}} options
 */
export function buildInstallCommand({ layout, input, plan, forceReinit = false }) {
  const publicHost = typeof plan?.publicHost === 'string' && plan.publicHost.length > 0 ? plan.publicHost : input.host;
  const parts = [
    'bash',
    shellQuote(layout.installScript),
    '--engine',
    '--json-out',
    shellQuote(layout.summary),
    '--public-host',
    shellQuote(publicHost),
    '--control-port',
    String(plan.controlPort),
    '--bridge-start',
    String(plan.bridgeRange.start),
    '--bridge-end',
    String(plan.bridgeRange.end),
    '--binary',
    shellQuote(layout.binary),
    '--unit-src',
    shellQuote(layout.unitFile),
    '--install-bin',
    shellQuote(layout.installBin),
    '--config-dir',
    shellQuote(layout.configDir),
    '--data-dir',
    shellQuote(layout.dataDir),
    '--unit-dst',
    shellQuote(layout.unitPath),
  ];
  if (input.forceReinstall === true) parts.push('--force-reinstall');
  if (forceReinit === true) parts.push('--force-reinit');
  return parts.join(' ');
}

/** Ensure the remote temp dir exists (owned by the login user). */
export async function ensureRemoteTemp({ transport, layout, lang = DEFAULT_LANG }) {
  const script = ['mkdir -p ' + shellQuote(layout.tmpDir), 'chmod 700 ' + shellQuote(layout.tmpDir)].join('\n');
  await transport.exec(script, { label: tr(lang, '写入临时目录 {dir}', { dir: layout.tmpDir }), timeoutMs: 20_000 });
}

/**
 * Upload binary + installer + unit and verify the binary checksum on the host.
 * @param {{transport: any, layout: any, binaryPath: string, binarySha256: string, installScriptPath: string, unitPath: string, lang?: unknown}} options
 */
export async function pushBundle({ transport, layout, binaryPath, binarySha256, installScriptPath, unitPath, lang = DEFAULT_LANG }) {
  await ensureRemoteTemp({ transport, layout, lang });
  await transport.upload(binaryPath, layout.binary);
  await transport.upload(installScriptPath, layout.installScript);
  await transport.upload(unitPath, layout.unitFile);
  const verify = await transport.exec(
    'if command -v sha256sum >/dev/null 2>&1; then sha256sum ' +
      shellQuote(layout.binary) +
      '; else openssl dgst -sha256 ' +
      shellQuote(layout.binary) +
      '; fi',
    { label: tr(lang, '校验远端二进制 sha256'), timeoutMs: 60_000 },
  );
  if (!verify.stdout.includes(binarySha256)) {
    throw new DeployError(CODES.relayChecksumMismatch, tr(lang, '上传后的 relay 二进制 sha256 与本地清单不一致'), {
      hint: tr(lang, '网络传输损坏或上传了错误文件；重试部署。'),
      detail: tr(lang, '远端输出: {output}', { output: verify.stdout.trim().slice(0, 300) }),
    });
  }
  return { remoteBinary: layout.binary, sha256: binarySha256 };
}

/**
 * Run the server-side installer through sudo/root.
 * Returns the captured stdout/stderr plus the parsed summary (may be undefined
 * when the installer failed before writing one).
 *
 * @param {{transport: any, layout: any, input: Record<string, any>, plan: Record<string, any>, forceReinit?: boolean, lang?: unknown}} options
 */
export async function runRemoteInstaller({ transport, layout, input, plan, forceReinit = false, lang = DEFAULT_LANG }) {
  const command = buildInstallCommand({ layout, input, plan, forceReinit });
  const result = await transport.execRoot(command, {
    label: tr(lang, '运行服务器端安装脚本'),
    timeoutMs: 180_000,
    allowFailure: true,
  });
  let summary;
  let rawSummary;
  try {
    rawSummary = await transport.execRoot('cat ' + shellQuote(layout.summary), {
      label: tr(lang, '读取安装摘要'),
      timeoutMs: 20_000,
      allowFailure: true,
      sensitive: true,
    });
    if (rawSummary.code === 0 && rawSummary.stdout.trim().startsWith('{')) {
      summary = JSON.parse(rawSummary.stdout);
      if (typeof summary?.init?.secret === 'string') transport.logLine?.('debug', tr(lang, '  (安装摘要含 relay secret，已读入内存，不打印)'));
    }
  } catch {
    summary = undefined;
  }
  return { code: result.code, stdout: result.stdout, stderr: result.stderr, summary };
}

/** Best-effort removal of the remote temp dir (never fails the deploy). */
export async function cleanupRemoteTemp({ transport, layout, lang = DEFAULT_LANG }) {
  try {
    await transport.execRoot('rm -rf ' + shellQuote(layout.tmpDir), { label: tr(lang, '清理远端临时文件'), timeoutMs: 20_000, allowFailure: true });
  } catch {
 /* temp dir cleanup is best effort */
  }
}

/**
 * Roll back a failed FRESH install: remove only resources this attempt created.
 * The preflight snapshot tells us what existed before (`had`); anything that was
 * there before is never touched (m2b-plan §2.3).
 *
 * @param {{transport: any, layout: any, had: {user: boolean, configDir: boolean, dataDir: boolean, binary: boolean, config: boolean, unit: boolean}, log: Function, lang?: unknown}} options
 */
export async function rollbackFreshInstall({ transport, layout, had, log = () => {}, lang = DEFAULT_LANG }) {
  const steps = [];
  const add = (label, command) => steps.push({ label, command });
  add(tr(lang, '停止并禁用本次创建的 unit'), 'systemctl stop dshm-relay >/dev/null 2>&1 || true; systemctl disable dshm-relay >/dev/null 2>&1 || true; rm -f ' + shellQuote(layout.unitPath) + '; systemctl daemon-reload >/dev/null 2>&1 || true');
  if (had?.binary !== true) add(tr(lang, '删除本次安装的二进制'), 'rm -f ' + shellQuote(layout.installBin));
  add(tr(lang, '删除本次生成的配置目录'), had?.configDir === true ? 'true' : 'rm -rf ' + shellQuote(layout.configDir));
  add(tr(lang, '删除本次生成的数据目录'), had?.dataDir === true ? 'true' : 'rm -rf ' + shellQuote(layout.dataDir));
  if (had?.user !== true) add(tr(lang, '删除本次创建的系统用户'), 'userdel dshm-relay >/dev/null 2>&1 || true');
  add(tr(lang, '清理远端临时文件'), 'rm -rf ' + shellQuote(layout.tmpDir));
  const results = [];
  for (const step of steps) {
    log('info', tr(lang, '回滚: {label}', { label: step.label }));
    try {
      const result = await transport.execRoot(step.command, { label: tr(lang, '回滚: {label}', { label: step.label }), timeoutMs: 30_000, allowFailure: true });
      results.push({ label: step.label, code: result.code });
    } catch (error) {
      results.push({ label: step.label, code: -1, error: String(error?.message ?? error) });
    }
  }
  const failed = results.filter((entry) => entry.code !== 0 && entry.code !== undefined);
  return { ok: failed.length === 0, steps: results };
}

// ---------------------------------------------------------------------------
// 「更新对外地址」(AC-31 / DD-14): snapshot → init --force → explicit restart
// → (on failure) restore the same 4-file set.
// ---------------------------------------------------------------------------

/** Root-only parent for address-update snapshots (never inside the relay data dir). */
export const SNAPSHOT_ROOT = '/var/backups/dshm-relay';

/**
 * The 4 files `relay init --force` rewrites (cmd_init.go writes list, in order):
 * TLS cert, TLS key, relay.secret under the data dir, plus relay.yaml which
 * install.sh moves to <configDir>/relay.yaml. Paths follow install.sh's layout
 * exactly (engine passes --config-dir / --data-dir = these constants).
 * Truth on the server: those four paths; nothing else is touched by a reinit.
 * 调用方：buildSnapshotCommand / buildRestoreCommand；真值：/etc/dshm-relay/relay.yaml、/var/lib/dshm-relay/{tls/cert.pem,tls/key.pem,relay.secret}。
 * @param {ReturnType<typeof buildRemoteLayout>} layout
 */
export function relayFilesToSnapshot(layout) {
  return [
    { name: 'relay.yaml', path: layout.configDir + '/relay.yaml' },
    { name: 'cert.pem', path: layout.dataDir + '/tls/cert.pem' },
    { name: 'key.pem', path: layout.dataDir + '/tls/key.pem' },
    { name: 'relay.secret', path: layout.dataDir + '/relay.secret' },
  ];
}

/**
 * Snapshot directory name for one attempt: timestamped + deploy id so two
 * attempts never share a dir and the release stage can find it by deploy id.
 * 调用方：engine.snapshotForAddressUpdate；真值：服务器 /var/backups/dshm-relay/address-<时间戳>-<deployId>（0700 root）。
 * @param {{id: string, now?: () => number}} options
 */
export function snapshotDirName({ id, now = () => Date.now() }) {
  const safeId = String(id).replace(/[^A-Za-z0-9_-]/gu, '').slice(0, 24) || 'deploy';
  const stamp = new Date(now()).toISOString().replace(/[-:]/gu, '').replace(/\.\d{3}Z$/u, 'Z');
  return SNAPSHOT_ROOT + '/address-' + stamp + '-' + safeId;
}

/**
 * Build the root-side snapshot script: `install -d -m 0700` the snapshot dir,
 * then `cp -a` each of the 4 files so mode/owner survive for an exact restore
 * (relay.yaml must come back as 0640 root:dshm-relay or the service cannot read
 * it). Prints one `snapshotted=<name>` / `missing=<name>` line per file.
 * Called by engine.stepInstall right before install.sh runs with --force-reinit.
 * 调用方：engine.snapshotForAddressUpdate（经 transport.execRoot 执行）；真值：脚本输出的 snapshotted=/missing= 行。
 * @param {{layout: ReturnType<typeof buildRemoteLayout>, snapshotDir: string}} options
 */
export function buildSnapshotCommand({ layout, snapshotDir }) {
  const lines = ['set -e', 'install -d -m 0700 ' + shellQuote(snapshotDir)];
  for (const entry of relayFilesToSnapshot(layout)) {
    lines.push(
      'if test -e ' + shellQuote(entry.path) + '; then cp -a ' + shellQuote(entry.path) + ' ' + shellQuote(snapshotDir + '/' + entry.name) + ' && echo ' + shellQuote('snapshotted=' + entry.name) +
        '; else echo ' + shellQuote('missing=' + entry.name) + '; fi',
    );
  }
  lines.push('chmod 0700 ' + shellQuote(snapshotDir));
  return lines.join('\n');
}

/**
 * Build the root-side restore script: every file that was snapshotted is compared
 * with the snapshot first (`cmp -s`); a file that is already identical is counted
 * as restored WITHOUT a copy (DEF-013: an immutable / read-only target that was never
 * changed must not turn the restore into a false 「恢复未完成」). Only a file that
 * differs is copied back with `cp -a` (exact mode/owner); a file that did not exist
 * before the update is removed again. Never `set -e`: each file reports its own
 * outcome (`restored=` / `removed=` / `failed=`) so the engine can list per-step
 * results. The snapshot dir itself is never deleted here.
 * 调用方：engine.restoreAddressUpdate（经 transport.execRoot 执行）；真值：脚本输出的 restored=/removed=/failed= 行。
 * @param {{layout: ReturnType<typeof buildRemoteLayout>, snapshotDir: string, entries: string[]}} options entries = names that were snapshotted
 */
export function buildRestoreCommand({ layout, snapshotDir, entries }) {
  const snapshotted = new Set(entries);
  const lines = [];
  for (const entry of relayFilesToSnapshot(layout)) {
    const target = shellQuote(entry.path);
    const source = shellQuote(snapshotDir + '/' + entry.name);
    if (snapshotted.has(entry.name)) {
      // cmp -s: identical → restored (no cp); else cp -a; cp failure → failed.
      lines.push(
        'if cmp -s ' + source + ' ' + target + '; then echo ' + shellQuote('restored=' + entry.name) + '; ' +
          'else cp -a ' + source + ' ' + target + ' && echo ' + shellQuote('restored=' + entry.name) + ' || echo ' + shellQuote('failed=' + entry.name) + '; fi',
      );
    } else {
      lines.push('rm -f ' + target + ' && echo ' + shellQuote('removed=' + entry.name) + ' || echo ' + shellQuote('failed=' + entry.name));
    }
  }
  // DEF-020 belt-and-braces: install.sh's own rollback removes the staged copy, but if that
  // ever fails the data dir would keep a `relay.yaml` with the NEW address — exactly what a
  // user told to 「按快照人工恢复」 might copy back. In a healthy state this path never
  // exists (init's copy is always moved away), so removing it is always safe.
  lines.push(
    "if test -e " + shellQuote(layout.dataDir + '/relay.yaml') + "; then rm -f " + shellQuote(layout.dataDir + '/relay.yaml') +
      " && echo " + shellQuote('removed=data-relay.yaml') + " || echo " + shellQuote('failed=data-relay.yaml') + "; fi",
  );
  return lines.join('\n');
}

/** Parse snapshot/restore output lines (`key=name`) into {key: [names]}.
 * 调用方：engine.snapshotForAddressUpdate / restoreAddressUpdate；真值：buildSnapshotCommand / buildRestoreCommand 的 stdout。 */
export function parseFileOperationOutput(stdout) {
  /** @type {Record<string, string[]>} */
  const result = {};
  for (const rawLine of String(stdout ?? '').split(/\r?\n/)) {
    const match = rawLine.trim().match(/^(snapshotted|missing|restored|removed|failed)=([A-Za-z0-9_.-]+)$/u);
    if (match === null) continue;
    (result[match[1]] ??= []).push(match[2]);
  }
  return result;
}

/**
 * Build the explicit restart the engine issues after an address update
 * (install.sh's own restart check at :260 skips the restart when the binary is
 * unchanged and 「强制重装」 is not ticked, so the engine cannot rely on it).
 * Restarts dshm-relay, then waits for the loopback /healthz the same way
 * install.sh does (curl, up to ~12s); without curl it only restarts and the
 * Mac-side verify step is the health gate.
 * 调用方：engine.restartAfterAddressUpdate / restoreAddressUpdate；真值：systemctl restart dshm-relay + https://127.0.0.1:<controlPort>/healthz。
 * @param {{controlPort: number, useCurl?: boolean}} options
 */
export function buildRestartCommand({ controlPort, useCurl = true }) {
  const restart = 'systemctl restart dshm-relay';
  if (useCurl !== true) return restart;
  return [
    restart,
    'ok=0',
    'for _ in $(seq 1 24); do if curl -fsSk --max-time 3 ' + shellQuote('https://127.0.0.1:' + String(controlPort) + '/healthz') + ' 2>/dev/null | grep -q \'"ok":true\'; then ok=1; break; fi; sleep 0.5; done',
    'test "$ok" = "1"',
  ].join('\n');
}

/**
 * Read the CURRENT relay pin from the server via `dshm-relay doctor` (same
 * source install.sh uses when there is no init JSON). Used before an address
 * update so the engine can re-verify the OLD address after a restore.
 * 调用方：engine.joinExistingRelay / snapshotForAddressUpdate；真值：服务器上 `<installBin> doctor --config <relay.yaml>` 的输出。
 * @param {ReturnType<typeof buildRemoteLayout>} layout
 */
export function buildDoctorCommand(layout) {
  return shellQuote(layout.installBin) + ' doctor --config ' + shellQuote(layout.configDir + '/relay.yaml') + ' 2>&1';
}

/** Extract `tls pin: <pin>` from doctor output (the line format is in cmd_doctor.go).
 * 调用方：engine.joinExistingRelay / snapshotForAddressUpdate；真值：doctor 输出里的 `tls pin:` 行。 */
export function parseDoctorPin(stdout) {
  const match = String(stdout ?? '').match(/tls pin:\s*([A-Za-z0-9_-]{43,128})/u);
  return match === null ? undefined : match[1];
}

/**
 * Read the relay pin from a `dshm-relay doctor` run WITHOUT trusting its exit
 * code. While the relay is running, doctor's two bind probes (`control listen`,
 * `bridge port`) necessarily fail with "address already in use" and the command
 * exits 1 — but the `tls pin:` line is still printed and is the truth we need
 * (DEF-012). Only a missing/empty pin is a failure.
 * 调用方：engine.joinExistingRelay / snapshotForAddressUpdate；真值：doctor 的 stdout（`tls pin:` 行）+ 退出码（仅记日志）。
 * @param {{code?: number, stdout?: string}} doctor
 * @returns {{pin: string|undefined, exitCode: number}}
 */
export function readDoctorPin(doctor) {
  const exitCode = typeof doctor?.code === 'number' ? doctor.code : -1;
  const pin = parseDoctorPin(doctor?.stdout);
  return { pin: typeof pin === 'string' && pin.length > 0 ? pin : undefined, exitCode };
}

/** Keep the server's newer binary during an address update: copy it over the uploaded one.
 * 调用方：engine.stepInstall（plan.keepServerBinary）；真值：服务器 /usr/local/bin/dshm-relay → <tmpDir>/dshm-relay。 */
export function buildKeepServerBinaryCommand(layout) {
  return 'install -m 0755 ' + shellQuote(layout.installBin) + ' ' + shellQuote(layout.binary);
}

/**
 * Post-install verification that the relay only added its own listeners: the
 * engine compares a pre/post snapshot of running units + listening ports.
 *
 * `expectedUnits` are the only new units the deploy is allowed to add
 * (`dshm-relay.service`); `expectedPorts` are the only allowed new listeners
 * (control port + first bridge port). Template instances (`name@instance.service`,
 * e.g. transient `sshd@<conn>.service` from the engine's own SSH connections) are
 * ignored on both sides: they are connection-scoped, not deploy side effects (DEF-019).
 *
 * @param {{before: {units: string[], ports: string[], etc: string[], root?: string[]}, after: {units: string[], ports: string[], etc: string[], root?: string[]}, expectedPorts?: number[], expectedUnits?: string[]}} options
 */
export function diffSnapshots({ before, after, expectedPorts = [], expectedUnits = ['dshm-relay.service'] }) {
  const persistent = (unit) => typeof unit === 'string' && !unit.includes('@');
  const beforeUnits = (before.units ?? []).filter(persistent);
  const afterUnits = (after.units ?? []).filter(persistent);
  const newUnits = afterUnits.filter((unit) => !beforeUnits.includes(unit) && !expectedUnits.includes(unit));
  const newEtc = (after.etc ?? []).filter((entry) => !(before.etc ?? []).includes(entry) && entry !== 'dshm-relay');
  const newRoot = (after.root ?? []).filter((entry) => !(before.root ?? []).includes(entry));
  const portNumber = (entry) => Number(String(entry).match(/:(\d+)$/u)?.[1] ?? 0);
  const newPorts = (after.ports ?? []).filter((entry) => !(before.ports ?? []).includes(entry));
  const unexpectedNewPorts = newPorts.filter((entry) => !expectedPorts.includes(portNumber(entry)) && portNumber(entry) !== 22);
  return {
    newUnits,
    newEtc,
    newRoot,
    newPorts,
    unexpectedNewPorts,
    ok: newUnits.length === 0 && newEtc.length === 0 && newRoot.length === 0 && unexpectedNewPorts.length === 0,
  };
}
