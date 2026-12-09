/**
 * engine.js — the one-click relay deploy state machine (M2b-1).
 *
 * Runs inside the desktop plugin host process (Node 22, no extra deps). The
 * desktop settings UI starts a deploy and then polls `deploy.status` for the
 * step list and streamed log lines; the host fingerprint confirmation is an
 * explicit pause that `deploy.confirm` resumes (MITM protection, m2b-plan
 * §2.2 step 1).
 *
 * Non-negotiables implemented here:
 * - streaming log with a monotonic cursor, ring-buffered and always masked;
 * - explicit host-key confirmation, plugin-private known_hosts;
 * - port avoidance with an externally verified control port;
 * - idempotent upgrade (existing relay => only binary/systemd touched);
 * - failure rollback (fresh: remove resources created by this attempt;
 * upgrade: installer restores the previous binary);
 * - every failure maps to a stable code + actionable Chinese hint.
 *
 * The engine is dependency-injected (`transportFactory`, `assets`, `probes`) so
 * `test/m2b-deploy.mjs` drives it with a fake SSH runner and never touches a
 * real server.
 */

import { randomBytes } from 'node:crypto';
import { existsSync, readFileSync } from 'node:fs';

import { loadAssets } from './assets.js';
import { CODES, DeployError, toDeployError } from './errors.js';
import { resolveDataDir } from './home.js';
import { DEFAULT_LANG, joinList, normalizeLang, tr } from '../i18n.js';
import {
  buildDoctorCommand,
  buildKeepServerBinaryCommand,
  buildRemoteLayout,
  buildRestartCommand,
  buildRestoreCommand,
  buildSnapshotCommand,
  cleanupRemoteTemp,
  diffSnapshots,
  parseFileOperationOutput,
  pushBundle,
  readDoctorPin,
  rollbackFreshInstall,
  runRemoteInstaller,
  snapshotDirName,
} from './install.js';
import { SecretMasker } from './mask.js';
import { assessPreflight, describeSnapshot, firstDeployError, PREFLIGHT_SCRIPT, parsePreflightOutput, SNAPSHOT_SCRIPT, parseSnapshotOutput } from './preflight.js';
import { externalSelfCheck } from './selfcheck.js';
import { forgetKnownHostKey, makeDeployWorkDir, SshTransport } from './ssh.js';
import { buildProfileSnippet, readTunnelState, tunnelPaths, writeFileAtomic, writeTunnelState } from './tunnel-config.js';

export const STEP_DEFINITIONS = [
  { id: 'precheck', title: '预检：SSH 连接与主机指纹' },
  { id: 'discover', title: '探测：系统 / 架构 / 端口 / 已有 relay' },
  { id: 'plan', title: '规划：端口选择与安装方案' },
  { id: 'upload', title: '上传：relay 二进制与安装脚本（sha256 校验）' },
  { id: 'install', title: '安装：用户 / 目录 / systemd（幂等）' },
  { id: 'verify', title: '自检：外网 healthz + TLS pin' },
  { id: 'finalize', title: '完成：写入本机隧道配置' },
];

/**
 * Localized copy of {@link STEP_DEFINITIONS}: step titles are server-owned copy,
 * so a run renders them in the language captured when it started.
 * @param {unknown} [lang]
 */
export function stepDefinitions(lang = DEFAULT_LANG) {
  return STEP_DEFINITIONS.map((step) => ({ ...step, title: tr(lang, step.title) }));
}

const HOST_KEY_CONFIRM_TIMEOUT_MS = 5 * 60 * 1000;
const LOG_RING_LIMIT = 2000;
const LOG_POLL_LIMIT = 500;
const DEFAULT_BIN_DIR = '/usr/local/bin';
const DEFAULT_CONFIG_DIR = '/etc/dshm-relay';
const DEFAULT_DATA_DIR = '/var/lib/dshm-relay';
const DEFAULT_UNIT_PATH = '/etc/systemd/system/dshm-relay.service';

/** Strip a pasted URL down to a bare host (keeps IPv6 literals). */
export function normalizeHostInput(raw) {
  if (typeof raw !== 'string') return '';
  let value = raw.trim();
  if (value.length === 0) return '';
  value = value.replace(/^[a-z][a-z0-9+.-]*:\/\//iu, '');
  value = value.replace(/\/.*$/u, '');
  value = value.replace(/^\[|\]$/gu, '');
  const hostPort = value.match(/^([^:]+):(\d+)$/u);
  if (hostPort !== null) return hostPort[1];
  return value;
}

/**
 * Validate + sanitize user input. Returns the internal shape; throws DeployError
 * with `input/invalid` for bad values. Secrets stay only in the returned object
 * (never persisted, never logged).
 */
export function normalizeInput(raw, lang = DEFAULT_LANG) {
  if (raw === null || typeof raw !== 'object') throw new DeployError(CODES.inputInvalid, tr(lang, '缺少部署参数'));
  const host = normalizeHostInput(raw.host ?? raw.address ?? raw.server);
  if (host.length === 0) throw new DeployError(CODES.inputInvalid, tr(lang, '请填写服务器地址（IP 或域名）'));
  if (!/^[A-Za-z0-9.:-]+$/u.test(host) || host.length > 253) {
    throw new DeployError(CODES.inputInvalid, tr(lang, '服务器地址格式不正确：{host}', { host }), { hint: tr(lang, '只填 IP 或域名，不要带 https:// 或路径。') });
  }
  const sshPort = raw.sshPort === undefined || raw.sshPort === '' ? 22 : Number(raw.sshPort);
  if (!Number.isInteger(sshPort) || sshPort < 1 || sshPort > 65535) throw new DeployError(CODES.inputInvalid, tr(lang, 'SSH 端口必须是 1-65535 的整数'));
  const user = typeof raw.user === 'string' && raw.user.trim().length > 0 ? raw.user.trim() : 'root';
  if (!/^[A-Za-z_][A-Za-z0-9_-]{0,31}$/u.test(user)) throw new DeployError(CODES.inputInvalid, tr(lang, '登录用户名不合法：{user}', { user }));
  const auth = raw.auth === 'password' ? 'password' : raw.auth === 'key' ? 'key' : undefined;
  if (auth === undefined) throw new DeployError(CODES.inputInvalid, tr(lang, '请选择认证方式（私钥文件或密码）'));
  let privateKey;
  let password;
  if (auth === 'key') {
    privateKey = typeof raw.privateKey === 'string' ? raw.privateKey : '';
    if (!privateKey.includes('PRIVATE KEY-----')) {
      throw new DeployError(CODES.inputInvalid, tr(lang, '私钥文件内容无效'), { hint: tr(lang, '请选择 OpenSSH / PEM 私钥文件（id_ed25519、id_rsa 等）。') });
    }
  } else {
    password = typeof raw.password === 'string' ? raw.password : '';
    if (password.length === 0) throw new DeployError(CODES.inputInvalid, tr(lang, '请输入 SSH 密码'));
  }
  const controlPort = raw.controlPort === undefined || raw.controlPort === '' || raw.controlPort === 0 || raw.controlPort === null ? undefined : Number(raw.controlPort);
  if (controlPort !== undefined && (!Number.isInteger(controlPort) || controlPort < 1 || controlPort > 65535)) {
    throw new DeployError(CODES.inputInvalid, tr(lang, '控制端口必须是 1-65535 的整数（留空自动选择）'));
  }
  let bridgeRange;
  if (typeof raw.bridgeRange === 'string' && raw.bridgeRange.trim().length > 0) {
    bridgeRange = raw.bridgeRange.trim();
    if (!/^\d{2,5}-\d{2,5}$/u.test(bridgeRange)) throw new DeployError(CODES.inputInvalid, tr(lang, 'bridge 端口段格式应为 start-end，例如 30000-30009'));
  }
  const installDir = typeof raw.installDir === 'string' && raw.installDir.trim().length > 0 ? raw.installDir.trim() : DEFAULT_BIN_DIR;
  if (!/^\/[A-Za-z0-9._/-]+$/u.test(installDir) || installDir.includes('..')) {
    throw new DeployError(CODES.inputInvalid, tr(lang, '安装目录必须是绝对路径且不含空格：{dir}', { dir: installDir }));
  }
  return {
    host,
    sshPort,
    user,
    auth,
    privateKey,
    password,
    controlPort,
    bridgeRange,
    installDir,
    forceReinstall: raw.forceReinstall === true,
    acceptNewHostKey: raw.acceptNewHostKey === true,
  // 「更新对外地址」(AC-31): the UI only sends this after the user confirmed the
  // consequences dialog; the engine then snapshots + reinit + explicit restart.
    updateAddress: raw.updateAddress === true,
 // Read-only plan probe used by the CLI/e2e script: stops after planning.
    dryRun: raw.dryRun === true,
  };
}

/** Public (persistable/loggable) view of an input. */
export function publicInput(input) {
  return {
    host: input.host,
    sshPort: input.sshPort,
    user: input.user,
    auth: input.auth,
    controlPort: input.controlPort,
    bridgeRange: input.bridgeRange,
    installDir: input.installDir,
    forceReinstall: input.forceReinstall,
    ...(input.updateAddress === true ? { updateAddress: true } : {}),
    ...(input.dryRun === true ? { dryRun: true } : {}),
  };
}

/** Default transport factory: real ssh/scp with plugin-private known_hosts. */
function defaultTransportFactory({ input, workDir, knownHostsFile, log, masker, lang }) {
  const transport = new SshTransport({
    lang,
    host: input.host,
    port: input.sshPort,
    user: input.user,
    auth: input.auth,
    privateKey: input.privateKey,
    password: input.password,
    workDir,
    knownHostsFile,
    log,
    masker,
    logger: masker,
  });
  return transport;
}

/**
 * DeployEngine — one instance per plugin lifetime; one deploy at a time.
 */
export class DeployEngine {
 /**
 * @param {{
 * dataDir?: string,
 * ctx?: object,
 * log?: (level: string, text: string) => void,
 * transportFactory?: Function,
 * assets?: ReturnType<typeof loadAssets>,
 * probes?: {externalSelfCheck?: Function},
 * tunnelActivator?: (activation: object) => Promise<object>,
 * tunnelStatus?: => object|null,
 * now?: => number,
 * idFactory?: => string,
 * hostKeyTimeoutMs?: number,
 * }} [options]
 */
  constructor(options = {}) {
    this.dataDir = options.dataDir ?? resolveDataDir(options.ctx);
    this.log = options.log ?? (() => {});
    this.transportFactory = options.transportFactory ?? defaultTransportFactory;
    this.assets = options.assets ?? loadAssets();
    this.probes = { externalSelfCheck, ...(options.probes ?? {}) };
 // M2b-1 runtime activation: provided by the live plugin (admin.js); absent
 // in headless CLI/e2e runs, which then rely on "reload or restart DSH".
    this.tunnelActivator = typeof options.tunnelActivator === 'function' ? options.tunnelActivator : undefined;
    this.tunnelStatus = typeof options.tunnelStatus === 'function' ? options.tunnelStatus : () => undefined;
    this.now = options.now ?? (() => Date.now());
    this.idFactory = options.idFactory ?? (() => randomBytes(8).toString('hex'));
    this.hostKeyTimeoutMs = options.hostKeyTimeoutMs ?? HOST_KEY_CONFIRM_TIMEOUT_MS;
 /** @type {DeployRun | undefined} */
    this.active = undefined;
 /** @type {DeployRun | undefined} */
    this.last = undefined;
    this.paths = tunnelPaths({ dataDir: this.dataDir });
  }

 // -------------------------------------------------------------------------
 // Public actions (dispatched by deploy/admin.js)
 // -------------------------------------------------------------------------

 /**
 * @param {Record<string, any>} body
 * @returns {Promise<{ok: boolean, data?: any, error?: string, message?: string}>}
 */
  async handleAction(body, options = {}) {
    const lang = options?.lang;
    const action = typeof body?.action === 'string' ? body.action : '';
    switch (action) {
      case 'env':
        return { ok: true, data: this.envPayload() };
      case 'start':
        return this.start(body.input ?? body, lang);
      case 'status':
        return { ok: true, data: this.status({ deployId: body.deployId, since: body.since }, lang) };
      case 'last':
        return { ok: true, data: this.lastPayload() };
      case 'confirm':
        return this.confirm({ deployId: body.deployId, fingerprint: body.fingerprint, acceptNew: body.acceptNew === true }, lang);
      case 'cancel':
        return this.cancel({ deployId: body.deployId }, lang);
      case 'forgetHost':
        return this.forgetHost({ host: body.host, sshPort: body.sshPort }, lang);
      case 'tunnel.activate':
        return await this.activatePersistedTunnel(body, { lang });
      case 'tunnel.status':
        return { ok: true, data: { tunnel: this.tunnelStatus() ?? null } };
      default:
        return { ok: false, error: 'admin/unknown-action', message: action };
    }
  }

 /** Environment/tools/assets snapshot for the settings card. */
  envPayload() {
    const tunnel = readTunnelState({ dataDir: this.dataDir });
    const sshPaths = this.resolveSshBinaries();
    return {
      assets: {
        dir: this.assets.assetsDir,
        version: this.assets.version,
        targets: this.assets.targets,
        installScriptExists: this.assets.installScriptPath !== undefined,
        error: this.assets.manifestError,
      },
      sshBinaries: sshPaths,
      dataDir: this.dataDir,
      knownHostsFile: this.paths.knownHostsFile,
      tunnel: tunnel.ok === true ? { configured: true, controlOrigin: tunnel.state?.controlOrigin, pin: tunnel.state?.pin, deployedAt: tunnel.state?.deployedAt, appConfig: tunnel.state?.appConfig } : { configured: false },
      canActivate: this.tunnelActivator !== undefined,
      runtimeTunnel: this.tunnelStatus() ?? null,
      busy: this.active !== undefined && this.active.done !== true,
      sshAvailable: Object.values(sshPaths).every((path) => typeof path === 'string' && path.length > 0),
    };
  }

 /** Resolve ssh/scp/ssh-keyscan on this Mac (used by `env` for UI checks). */
  resolveSshBinaries() {
    const resolveOne = (name) => {
      const paths = String(process.env.PATH ?? '').split(':').filter(Boolean);
      const candidates = ['/usr/bin', '/usr/local/bin', '/opt/homebrew/bin', ...paths];
      for (const dir of candidates) {
        const candidate = dir + '/' + name;
        if (existsSync(candidate)) return candidate;
      }
      return undefined;
    };
    return { ssh: resolveOne('ssh'), scp: resolveOne('scp'), keyscan: resolveOne('ssh-keyscan') };
  }

 /** Start one deploy attempt. Returns the deploy id immediately. */
  start(rawInput, lang = DEFAULT_LANG) {
    if (this.active !== undefined && this.active.done !== true) {
      return { ok: false, error: CODES.deployBusy, message: tr(lang, '已有部署在进行中，请先等待完成或取消') };
    }
    let input;
    try {
      input = normalizeInput(rawInput, lang);
    } catch (error) {
      return { ok: false, error: error.code ?? CODES.inputInvalid, message: error.message };
    }
    const id = this.idFactory();
    const masker = new SecretMasker();
    if (input.password) masker.add(input.password);
    if (input.privateKey) masker.add(input.privateKey);
 /** @type {DeployRun} */
    const run = {
      id,
      lang: normalizeLang(lang),
      state: 'starting',
      createdAt: this.now(),
      updatedAt: this.now(),
      steps: stepDefinitions(lang).map((step) => ({ ...step, status: 'pending' })),
      logs: [],
      seq: 0,
      input,
      publicInput: publicInput(input),
      masker,
      prompt: undefined,
      error: undefined,
      result: undefined,
      rollback: undefined,
      cancelled: false,
      done: false,
      transport: undefined,
      workDir: makeDeployWorkDir(this.paths.workDir, id),
      waiting: undefined,
    };
    this.active = run;
    this.runPromise = this.execute(run).catch((error) => {
 // execute() handles its own errors; this is a last-resort guard so a
 // programming error never leaves the UI stuck on "running".
      run.error = toDeployError(error).toJSON();
      run.state = 'failed';
      run.done = true;
      this.logRun(run, 'error', tr(run.lang, '内部错误: {error}', { error: String(error?.stack ?? error) }));
      this.finish(run);
    });
    return { ok: true, data: { deployId: id } };
  }

 /** Poll snapshot. `since` is the last log seq the client has seen. */
  status({ deployId, since } = {}, lang = DEFAULT_LANG) {
    const run = this.active !== undefined && (deployId === undefined || deployId === this.active.id) ? this.active : undefined;
    if (run === undefined) {
      const persisted = this.lastPayload();
      if (persisted !== undefined && (deployId === undefined || deployId === persisted.deployId)) return { ...persisted, active: false };
      return { deployId, state: 'idle', steps: stepDefinitions(lang).map((step) => ({ ...step, status: 'pending' })), logs: [], cursor: 0, active: false };
    }
    const requested = Number.isFinite(Number(since)) ? Math.max(0, Number(since)) : 0;
    const logs = run.logs.filter((entry) => entry.seq > requested).slice(-LOG_POLL_LIMIT);
    return {
      deployId: run.id,
      state: run.state,
      active: run.done !== true,
      startedAt: run.createdAt,
      updatedAt: run.updatedAt,
      steps: run.steps,
      logs,
      cursor: run.seq,
      prompt: run.prompt,
      result: run.result,
      error: run.error,
      rollback: run.rollback,
      input: run.publicInput,
    };
  }

 /** Resume a paused host-fingerprint confirmation. */
  confirm({ deployId, fingerprint, acceptNew = false } = {}, lang = DEFAULT_LANG) {
    const run = this.active;
    if (run === undefined || run.done === true) return { ok: false, error: 'deploy/not-running', message: tr(lang, '没有进行中的部署') };
    if (deployId !== undefined && deployId !== run.id) return { ok: false, error: 'deploy/not-running', message: tr(lang, '部署 id 不匹配') };
    if (run.waiting === undefined || run.prompt?.kind !== 'host-fingerprint') return { ok: false, error: 'deploy/no-prompt', message: tr(lang, '当前没有等待确认的主机指纹') };
    if (typeof fingerprint === 'string' && fingerprint.length > 0 && fingerprint !== run.prompt.fingerprint) {
      return { ok: false, error: CODES.sshHostKeyMismatch, message: tr(lang, '确认的指纹与扫描结果不一致') };
    }
    const waiting = run.waiting;
    run.waiting = undefined;
    run.prompt = undefined;
    run.state = 'running';
    waiting.resolve({ accepted: true, acceptNew });
    return { ok: true, data: { deployId: run.id } };
  }

 /** Cancel the active deploy (rolls back what was created). */
  cancel({ deployId } = {}, lang = DEFAULT_LANG) {
    const run = this.active;
    if (run === undefined || run.done === true) return { ok: false, error: 'deploy/not-running', message: tr(lang, '没有进行中的部署') };
    if (deployId !== undefined && deployId !== run.id) return { ok: false, error: 'deploy/not-running', message: tr(lang, '部署 id 不匹配') };
    run.cancelled = true;
    this.logRun(run, 'warn', tr(run.lang, '收到取消请求，正在停止后续步骤…'));
    if (run.waiting !== undefined) {
      const waiting = run.waiting;
      run.waiting = undefined;
      run.prompt = undefined;
      waiting.reject(new DeployError(CODES.deployCancelled, tr(run.lang, '部署已取消')));
    }
    return { ok: true, data: { deployId: run.id } };
  }

 /** Remove the stored host key for a server (after a legitimate reinstall). */
  forgetHost({ host, sshPort } = {}, lang = DEFAULT_LANG) {
    const normalized = normalizeHostInput(host ?? '');
    if (normalized.length === 0) return { ok: false, error: CODES.inputInvalid, message: tr(lang, '缺少服务器地址') };
    const port = Number.isInteger(Number(sshPort)) ? Number(sshPort) : 22;
    const removed = forgetKnownHostKey(this.paths.knownHostsFile, normalized, port);
    return { ok: true, data: { removed, host: normalized, knownHostsFile: this.paths.knownHostsFile } };
  }

 // -------------------------------------------------------------------------
 // State machine
 // -------------------------------------------------------------------------

 /** @param {DeployRun} run */
  async execute(run) {
    try {
      await this.stepPrecheck(run);
      this.checkCancelled(run);
      const facts = await this.stepDiscover(run);
      this.checkCancelled(run);
      const plan = this.stepPlan(run, facts);
      this.checkCancelled(run);
      if (run.input.dryRun === true) {
        run.result = {
          dryRun: true,
          mode: plan.mode,
          kind: plan.kind,
          controlPort: plan.controlPort,
          bridgePorts: plan.bridgePorts,
          publicHost: plan.publicHost,
          serverVersion: plan.serverVersion,
          localVersion: plan.localVersion,
          hostsAtDiscover: plan.hostsAtDiscover,
          skipUpload: plan.skipUpload === true,
          skipInstall: plan.skipInstall === true,
          ...(plan.addressNote === undefined ? {} : { addressNote: plan.addressNote }),
          ...(plan.addressUpdate === undefined ? {} : { addressUpdate: { ok: true, requested: true, applied: false, pending: plan.addressUpdate.pending, from: plan.addressUpdate.from, to: plan.addressUpdate.to, reason: plan.addressUpdate.reason } }),
          ...(plan.versionNote === undefined ? {} : { versionNote: plan.versionNote }),
          target: run.binary?.target,
          binaryVersion: this.assets.version,
          existingRelay: { installed: facts.existingRelay.installed, active: facts.existingRelay.active },
          system: { os: String(facts.os?.PRETTY_NAME ?? ''), arch: facts.unameM, memoryMb: facts.memoryMb, diskAvailableMb: facts.diskAvailableKb === undefined ? undefined : Math.floor(facts.diskAvailableKb / 1024) },
          warnings: [],
        };
        run.state = 'done';
        run.done = true;
        this.logRun(run, 'info', tr(run.lang, 'dry-run 完成：预检与规划通过，未对服务器做任何修改'));
        this.finish(run);
        return;
      }
      await this.stepUpload(run, plan);
      this.checkCancelled(run);
      const installed = await this.stepInstall(run, plan);
      this.checkCancelled(run);
      await this.stepVerify(run, plan, installed);
      this.checkCancelled(run);
      await this.stepFinalize(run, plan, installed, facts);
      run.state = 'done';
      run.done = true;
      this.logRun(run, 'info', tr(run.lang, '✅ 部署完成：App 服务器配置已生成，本机 tunnel 配置已写入（重载插件后启用公网隧道）'));
      this.finish(run);
    } catch (error) {
      await this.fail(run, error);
    }
  }

 /** @param {DeployRun} run */
  async stepPrecheck(run) {
    this.setStep(run, 'precheck', 'running');
    run.state = 'running';
    this.logRun(run, 'info', tr(run.lang, '连接 {user}@{host}:{port}（认证：{auth}）', {
      user: run.input.user,
      host: run.input.host,
      port: String(run.input.sshPort),
      auth: tr(run.lang, run.input.auth === 'password' ? '密码（仅内存）' : '私钥文件'),
    }));
    const transport = this.transportFactory({
      lang: run.lang,
      input: run.input,
      workDir: run.workDir,
      knownHostsFile: this.paths.knownHostsFile,
      log: (level, text) => this.logRun(run, level, text),
      masker: run.masker,
    });
    run.transport = transport;
    let scan;
    try {
      scan = await transport.scanHostKey();
    } catch (error) {
      throw toDeployError(error, CODES.sshUnreachable);
    }
    if (scan.status === 'mismatch' && run.input.acceptNewHostKey !== true) {
      throw new DeployError(CODES.sshHostKeyMismatch, tr(run.lang, '服务器主机指纹与上次部署记录不一致'), {
        hint: tr(run.lang, '如果服务器刚重装/换过 SSH 主机密钥，请重新发起部署并勾选「信任新指纹」；否则可能存在中间人攻击，请停止。'),
        detail: tr(run.lang, '记录指纹: {known} / 本次指纹: {current}', {
          known: String(scan.knownFingerprints?.join(', ')),
          current: String(scan.fingerprint),
        }),
      });
    }
    if (scan.status === 'trusted') {
      this.logRun(run, 'info', tr(run.lang, '主机指纹已信任: {fingerprint}', { fingerprint: String(scan.fingerprint) }));
    } else {
      run.prompt = {
        kind: 'host-fingerprint',
        host: run.input.host,
        port: run.input.sshPort,
        keyType: scan.candidates[0]?.keyType,
        fingerprint: scan.candidates[0]?.fingerprint,
        all: scan.candidates.map((candidate) => ({ keyType: candidate.keyType, fingerprint: candidate.fingerprint })),
        mismatch: scan.status === 'mismatch',
        knownFingerprints: scan.knownFingerprints,
      };
      run.state = 'waiting-host-key';
      this.logRun(run, 'warn', tr(run.lang, '首次连接该服务器：请核对主机指纹后确认（{fingerprint}）', { fingerprint: String(scan.candidates[0]?.fingerprint) }));
      await this.waitForFingerprint(run);
      this.checkCancelled(run);
      const acceptNew = scan.status === 'mismatch';
      transport.trustHostKey({ ...scan.candidates[0], hostPart: scan.hostPart }, { acceptNew });
      this.logRun(run, 'info', tr(run.lang, '已把主机指纹写入插件私有 known_hosts（未改动 ~/.ssh/known_hosts）'));
    }
    run.state = 'running';
 // Prove the credential actually works before touching anything.
    const idResult = await transport.exec('id -u; id -un', { label: tr(run.lang, 'SSH 连通性/认证检查'), allowFailure: true });
    if (idResult.code !== 0) throw transport.classifyFailure(idResult, tr(run.lang, 'SSH 认证检查'));
    this.logRun(run, 'info', tr(run.lang, 'SSH 认证成功（{identity}）', { identity: idResult.stdout.trim().replace(/\n/gu, ' / ') }));
    this.setStep(run, 'precheck', 'ok', tr(run.lang, '指纹 {fingerprint}', { fingerprint: String(scan.candidates[0]?.fingerprint) }));
  }

 /** Wait until the user confirms the shown fingerprint (or cancel/timeout). */
  async waitForFingerprint(run) {
    await new Promise((resolve, reject) => {
      let settled = false;
      const timer = setTimeout(() => {
        if (settled) return;
        settled = true;
        run.waiting = undefined;
        run.prompt = undefined;
        reject(new DeployError(CODES.deployTimeout, tr(run.lang, '等待主机指纹确认超时（5 分钟）'), { hint: tr(run.lang, '重新发起部署并确认服务器主机指纹。') }));
      }, this.hostKeyTimeoutMs);
      run.waiting = {
        resolve: (value) => {
          if (settled) return;
          settled = true;
          clearTimeout(timer);
          resolve(value);
        },
        reject: (error) => {
          if (settled) return;
          settled = true;
          clearTimeout(timer);
          reject(error);
        },
      };
    });
  }

 /** @param {DeployRun} run
 * 调用方：execute；真值：服务器 PREFLIGHT_SCRIPT 输出（系统信息、relayVersion、@@relayhealth）与 SNAPSHOT_SCRIPT 基线。
 */
  async stepDiscover(run) {
    this.setStep(run, 'discover', 'running');
    const transport = run.transport;
    this.logRun(run, 'info', tr(run.lang, '读取服务器系统信息（只读，不会修改任何服务）'));
    const result = await transport.exec(PREFLIGHT_SCRIPT, { label: tr(run.lang, '预检：系统/端口/已有服务'), timeoutMs: 60_000, allowFailure: true });
    if (result.code !== 0) throw transport.classifyFailure(result, tr(run.lang, '预检'));
    const facts = parsePreflightOutput(result.stdout);
    facts.existingRelay = { ...facts.existingRelay };
    run.facts = facts;
    transport.setPrivilege({ isRoot: facts.privilege.isRoot, sudoOk: facts.privilege.sudoOk });
    this.logRun(
      run,
      'info',
      tr(run.lang, '系统: {os} · 架构 {arch} · 内存 {memory}MB · 磁盘可用 {disk}MB', {
        os: String(facts.os?.PRETTY_NAME ?? facts.unameS),
        arch: String(facts.unameM),
        memory: String(facts.memoryMb ?? '?'),
        disk: String(facts.diskAvailableKb === undefined ? '?' : Math.floor(facts.diskAvailableKb / 1024)),
      }),
    );
    this.logRun(
      run,
      'info',
      tr(run.lang, '发现: {relay}', { relay: this.describeDiscoveredRelay(run.facts.existingRelay, run.lang) }),
    );
    try {
      // DEF-018: the snapshot script's stdout is machine input (200+ lines of unit/port//etc
      // names) — do not echo it into the user-visible log; log one summary line instead.
      const snapshot = await transport.exec(SNAPSHOT_SCRIPT, { label: tr(run.lang, '非破坏性基线快照'), timeoutMs: 30_000, allowFailure: true, quiet: true });
      run.snapshotBefore = snapshot.code === 0 ? parseSnapshotOutput(snapshot.stdout) : { units: [], ports: [], etc: [], root: [] };
      this.logRun(run, snapshot.code === 0 ? 'info' : 'warn', snapshot.code === 0
        ? tr(run.lang, '非破坏性基线已记录：{summary}', { summary: describeSnapshot(run.snapshotBefore, run.lang) })
        : tr(run.lang, '非破坏性基线快照失败（退出码 {code}），完成步将无法对比', { code: String(snapshot.code) }));
    } catch {
      run.snapshotBefore = { units: [], ports: [], etc: [], root: [] };
    }
    this.setStep(run, 'discover', 'ok', this.discoverStepDetail(run.facts, run.lang));
    return run.facts;
  }

 /** @param {DeployRun} run @param {any} facts
 * 调用方：execute；真值：assessPreflight 的 plan（kind / publicHost / 端口取自服务器 relay.yaml）。
 */
  stepPlan(run, facts) {
    this.setStep(run, 'plan', 'running');
    const assessment = assessPreflight({ facts, input: run.input, assets: this.assets, lang: run.lang });
    for (const warning of assessment.warnings) this.logRun(run, 'warn', warning);
    const firstError = firstDeployError(assessment.errors);
    if (firstError !== undefined) throw firstError;
    const plan = assessment.plan;
    run.plan = plan;
    const binary = this.assets.binary(assessment.target, run.lang);
    if (binary.ok !== true) throw new DeployError(CODES.relayBinaryMissing, binary.error);
    run.binary = binary;
    run.layout = buildRemoteLayout({
      id: run.id,
      installBin: run.input.installDir + '/dshm-relay',
      configDir: DEFAULT_CONFIG_DIR,
      dataDir: DEFAULT_DATA_DIR,
      unitPath: DEFAULT_UNIT_PATH,
    });
    this.logRun(run, 'info', tr(run.lang, '方案: {plan}', { plan: this.describePlan(plan, assessment, binary, run.lang) }));
    this.setStep(run, 'plan', 'ok', this.planStepDetail(plan, assessment, run.lang));
    return plan;
  }

  /**
   * One-line human description of what discover found (log only). Truth =
   * preflight facts: installed flag, `dshm-relay version`, loopback /healthz hosts.
   * 调用方：stepDiscover 日志；真值：发现阶段 facts.existingRelay（relayVersion 行、@@relayhealth 的 hosts）。
   * @param {any} existing
   */
  describeDiscoveredRelay(existing, lang = DEFAULT_LANG) {
    if (existing?.installed !== true) return tr(lang, '未发现中转服务 → 全新部署');
    const state = tr(lang, existing.active ? '运行中' : '未运行');
    const version = typeof existing.version === 'string' ? 'v' + existing.version : tr(lang, '版本未知');
    const online = typeof existing.health?.hosts === 'number' ? tr(lang, '· 已接入 {count} 台 Mac', { count: String(existing.health.hosts) }) : '';
    return tr(lang, '发现现有中转服务 {version}（{state}）{online}', { version, state, online });
  }

  /**
   * Plan log line (matches the #deploy-* copy: join / upgrade / keep / fresh).
   * 调用方：stepPlan 日志；真值：plan.kind / controlPort / bridgePorts 与 assessment 的版本号。
   * @param {any} plan @param {any} assessment @param {any} binary
   */
  describePlan(plan, assessment, binary, lang = DEFAULT_LANG) {
    // DEF-017: an address update is a join-kind plan whose `addressUpdate.pending`
    // is set separately — describe the UPDATE first, in the same words as the plan
    // step row, so the log never says 「不改动服务器」 about a re-init + restart.
    if (plan.addressUpdate?.pending === true) {
      return tr(lang, '{detail} · 控制端口 {port} · bridge {bridge}', { detail: this.planStepDetail(plan, assessment, lang), port: String(plan.controlPort), bridge: String(plan.bridgePorts) });
    }
    const ports = tr(lang, ' · 控制端口 {port} · bridge {bridge}', { port: String(plan.controlPort), bridge: String(plan.bridgePorts) });
    const target = tr(lang, ' · 二进制 {target} ({sha}…)', { target: String(assessment.target), sha: String(binary.sha256).slice(0, 12) });
    if (plan.kind === 'fresh') return tr(lang, '全新部署') + ports + target;
    if (plan.kind === 'upgrade') return tr(lang, '本机 v{version} 较新 → 升级服务器（服务会重启，已接入的 Mac 会短暂重连）', { version: String(assessment.localVersion) }) + ports + target;
    if (plan.kind === 'keep') return tr(lang, '服务器版本更新，保持不动 · 本机直接接入') + ports;
    return tr(lang, '本机直接接入现有服务，不改动服务器') + ports;
  }

  /**
   * Step-list detail for the plan step — the exact sentences of the
   * #deploy-fresh / #deploy-join / #deploy-upgrade / #deploy-newer renders.
   * 调用方：stepPlan；真值：plan.kind / plan.controlPort / assessment 版本 / plan.addressUpdate。
   * @param {any} plan @param {any} assessment
   */
  planStepDetail(plan, assessment, lang = DEFAULT_LANG) {
    if (plan.addressUpdate?.pending === true) {
      return tr(lang, '更新对外地址 {from} → {to}（重新生成证书与 secret，relay 会重启）', { from: String(plan.addressUpdate.from ?? ''), to: String(plan.addressUpdate.to) });
    }
    if (plan.kind === 'fresh') return tr(lang, '全新部署 · 控制端口 {port} · bridge {bridge}', { port: String(plan.controlPort), bridge: String(plan.bridgePorts) });
    if (plan.kind === 'upgrade') return tr(lang, '本机 v{version} 较新 → 升级服务器（服务会重启，已接入的 Mac 会短暂重连）', { version: String(assessment.localVersion) });
    if (plan.kind === 'keep') return tr(lang, '服务器版本更新，保持不动 · 本机直接接入');
    return tr(lang, '本机直接接入现有服务，不改动服务器');
  }

  /**
   * Step-list detail for the discover step (#deploy-* renders): the existing
   * relay line when one is installed, the arch line on a fresh server.
   * 调用方：stepDiscover；真值：facts.existingRelay（installed / version / health.hosts）与 facts.unameM。
   * @param {any} facts
   */
  discoverStepDetail(facts, lang = DEFAULT_LANG) {
    const existing = facts?.existingRelay;
    if (existing?.installed !== true) return tr(lang, '架构 linux-{arch}', { arch: String(facts?.unameM ?? '') });
    return this.describeDiscoveredRelay(existing, lang);
  }

 /** @param {DeployRun} run @param {any} plan
 * 调用方：execute；真值：plan.skipUpload（join/keep 且未要求更新地址时跳过，不上传任何文件）。
 */
  async stepUpload(run, plan) {
    if (plan.skipUpload === true) {
      // join / keep: the server already runs the same (or a newer) binary — nothing to push.
      const reason = tr(run.lang, plan.kind === 'keep' ? '服务器版本更新，无需上传' : '版本一致，无需上传');
      this.setStep(run, 'upload', 'skipped', tr(run.lang, '跳过 · {reason}', { reason }));
      this.logRun(run, 'info', tr(run.lang, '跳过上传：{reason}，服务器上的文件不改动', { reason }));
      return;
    }
    this.setStep(run, 'upload', 'running');
    const transport = run.transport;
    const size = String(Math.round((run.binary.size ?? 0) / 1024));
    this.logRun(run, 'info', tr(run.lang, '上传 relay 二进制（{size}KB）与安装脚本到 {dir}', { size, dir: run.layout.tmpDir }));
    await pushBundle({
      lang: run.lang,
      transport,
      layout: run.layout,
      binaryPath: run.binary.path,
      binarySha256: run.binary.sha256,
      installScriptPath: this.assets.installScriptPath,
      unitPath: this.assets.unitPath,
    });
    this.setStep(run, 'upload', 'ok', tr(run.lang, '中转服务 v{version} 已上传 · sha256 校验通过', { version: String(this.assets.version ?? '') }));
  }

 /** @param {DeployRun} run @param {any} plan
 * 调用方：execute；真值：plan.skipInstall（join/keep 读取服务器 secret + doctor pin）、plan.addressUpdate.pending（快照 → install.sh --force-reinit → 显式重启）。
 */
  async stepInstall(run, plan) {
    // Remember an address-update request even when nothing is pending (the
    // typed address already matches), so the result can say "无需更新".
    if (plan.addressUpdate !== undefined && run.addressUpdate === undefined) {
      run.addressUpdate = { requested: true, pending: plan.addressUpdate.pending === true, from: plan.addressUpdate.from, to: plan.addressUpdate.to };
    }
    if (plan.skipInstall === true) {
      return this.joinExistingRelay(run, plan);
    }
    this.setStep(run, 'install', 'running');
    // Re-init (new cert + secret) only when the user explicitly asked to update
    // the public address (AC-31); the 「强制重装」 checkbox alone no longer rotates them.
    const reinit = plan.addressUpdate?.pending === true;
    if (reinit) {
      await this.snapshotForAddressUpdate(run, plan);
      this.logRun(run, 'warn', tr(run.lang, '更新对外地址：重新生成 relay 证书与 secret（pin 变化，所有手机需重新扫码服务器配置，其它 Mac 需更新配置）'));
    }
    if (plan.keepServerBinary === true) {
      // Server runs a NEWER binary and the user only asked for an address change:
      // hand install.sh the server's own binary so the reinit cannot downgrade it (AC-33).
      await run.transport.execRoot(buildKeepServerBinaryCommand(run.layout), { label: tr(run.lang, '沿用服务器上更新的 relay 二进制（不降级）'), timeoutMs: 20_000 });
      this.logRun(run, 'info', tr(run.lang, '服务器版本更新：沿用服务器上的二进制，不降级'));
    }
    run.installAttempted = true;
    const installed = await runRemoteInstaller({ lang: run.lang, transport: run.transport, layout: run.layout, input: run.input, plan, forceReinit: reinit });
    if (installed.code !== 0 || installed.summary === undefined || installed.summary.ok !== true) {
      const tail = String(installed.stderr ?? '')
        .split('\n')
        .filter((line) => line.trim().length > 0)
        .slice(-6)
        .join(' | ');
      throw new DeployError(CODES.relayInstallFailed, tr(run.lang, '服务器端安装脚本执行失败（退出码 {code}）', { code: String(installed.code) }), {
        hint: tr(run.lang, '安装脚本会回滚本次新建的资源；查看下方安装日志定位原因（端口占用/权限/磁盘）。'),
        detail: run.masker.mask(tail).slice(0, 1000),
      });
    }
    run.summary = installed.summary;
    for (const entry of installed.summary.warnings ?? []) this.logRun(run, 'warn', String(entry));
    this.logRun(
      run,
      'info',
      tr(run.lang, '安装完成: mode={mode} action={action} restarted={restarted} version={version}', {
        mode: String(installed.summary.mode),
        action: String(installed.summary.action),
        restarted: String(installed.summary.restarted),
        version: String(installed.summary.version),
      }),
    );
 // Collect the relay secret (needed for the Mac tunnel config) without ever
 // logging it. Fresh: the init JSON in the summary; upgrade: existing file.
    let secret = typeof installed.summary.init?.secret === 'string' ? installed.summary.init.secret : undefined;
    if (secret === undefined) {
      const read = await run.transport.execRoot('cat ' + JSON.stringify(run.layout.dataDir + '/relay.secret'), { label: tr(run.lang, '读取服务器上的 relay secret'), sensitive: true, allowFailure: true, timeoutMs: 20_000 });
      if (read.code === 0 && read.stdout.trim().length >= 16) secret = read.stdout.trim();
    }
    if (typeof secret !== 'string' || secret.length < 16) {
      throw new DeployError(CODES.relayInstallFailed, tr(run.lang, '无法从服务器读取 relay secret，无法生成本机隧道配置'), { hint: tr(run.lang, '确认 /var/lib/dshm-relay/relay.secret 存在且 root 可读。') });
    }
    run.masker.add(secret);
    run.secret = secret;
    const pin = String(installed.summary.pin ?? '');
    if (pin.length === 0) throw new DeployError(CODES.relayHealthFailed, tr(run.lang, '安装摘要缺少证书 pin'));
    const publicHost = plan.publicHost ?? run.input.host;
    const controlOrigin = String(installed.summary.controlOrigin ?? 'https://' + publicHost + ':' + String(plan.controlPort));
    const appConfig = String(installed.summary.appConfig ?? '') || 'dshm-relay://' + publicHost + ':' + String(plan.controlPort) + '?pin=' + pin + '&v=1';
    const persisted = writeTunnelState({
      dataDir: this.dataDir,
      controlOrigin,
      pin,
      secret,
      publicHost,
      controlPort: plan.controlPort,
      bridgePorts: String(plan.bridgePorts ?? ''),
      appConfig,
      relayVersion: String(installed.summary.version ?? ''),
      mode: plan.mode,
      deployedAt: new Date(this.now()).toISOString(),
    });
    run.tunnelState = persisted.state;
    run.installResult = {
      mode: installed.summary.mode,
      action: installed.summary.action,
      restarted: installed.summary.restarted,
      version: installed.summary.version,
      changed: installed.summary.changed,
      had: installed.summary.had,
      healthOk: installed.summary.healthOk,
      pin,
      controlOrigin,
      appConfig,
      secretFile: persisted.secretFile,
      tunnelStateFile: persisted.tunnelStateFile,
    };
    if (reinit) await this.restartAfterAddressUpdate(run, plan, installed.summary);
    this.setStep(run, 'install', 'ok', this.installStepDetail(run, plan, installed.summary));
    return run.installResult;
  }

  /**
   * Install step detail (matches #deploy-upgrade / #deploy-fresh copy).
   * 调用方：stepInstall；真值：install.sh 摘要的 restarted/version、plan.addressUpdate。
   */
  installStepDetail(run, plan, summary) {
    if (plan.addressUpdate?.pending === true) return tr(run.lang, '对外地址已更新为 {host} · relay 已重启', { host: String(plan.publicHost) });
    const restarted = summary.restarted === 1 || run.addressUpdate?.restarted === true;
    if (plan.kind === 'upgrade') {
      return tr(run.lang, '安装完成 · relay v{version}{restart}', {
        version: String(summary.version ?? ''),
        restart: tr(run.lang, restarted ? ' · 已重启（其它 Mac 自动重连）' : ' · 未重启'),
      });
    }
    return tr(run.lang, '安装完成 · relay v{version}{restart}', {
      version: String(summary.version ?? ''),
      restart: tr(run.lang, restarted ? ' · 已启动' : ' · 未重启'),
    });
  }

  /**
   * Address update (AC-31 / DD-14) step 1: snapshot the 4 files `init --force`
   * will rewrite, and remember the CURRENT pin so a restore can be re-verified
   * against the OLD address. Truth on the server: the snapshot dir (0700 root)
   * and `dshm-relay doctor --config <relay.yaml>` output. Failure here means the
   * server is still untouched → stable code, no restart.
   * 调用方：stepInstall（plan.addressUpdate.pending）；真值：服务器快照目录内容 + doctor 输出的 tls pin 行。
   * @param {DeployRun} run @param {any} plan
   */
  async snapshotForAddressUpdate(run, plan) {
    const snapshotDir = snapshotDirName({ id: run.id, now: this.now });
    run.addressUpdate = { requested: true, pending: true, from: plan.addressUpdate.from, to: plan.addressUpdate.to, snapshotDir, previousPin: undefined };
    const doctor = await run.transport.execRoot(buildDoctorCommand(run.layout), { label: tr(run.lang, '读取当前 relay 证书 pin（更新前）'), timeoutMs: 20_000, allowFailure: true });
    // DEF-012: the pin is read from doctor's output, not gated on its exit code — while the
    // relay runs, the bind probes fail (exit 1) yet `tls pin:` is printed and is the truth.
    const previous = readDoctorPin(doctor);
    run.addressUpdate.previousPin = previous.pin;
    if (previous.pin === undefined) this.logRun(run, 'warn', tr(run.lang, 'doctor 未输出证书 pin（退出码 {code}）；恢复后无法复核原地址', { code: String(previous.exitCode) }));
    else if (previous.exitCode !== 0) this.logRun(run, 'info', tr(run.lang, 'dshm-relay doctor 退出码 {code}（relay 运行中时端口探测必然失败），证书 pin 已从输出读取', { code: String(previous.exitCode) }));
    this.logRun(run, 'info', tr(run.lang, '更新前快照 → {dir}（0700，仅 root）', { dir: snapshotDir }));
    const snap = await run.transport.execRoot(buildSnapshotCommand({ layout: run.layout, snapshotDir }), { label: tr(run.lang, '快照 relay.yaml / 证书 / 私钥 / secret'), timeoutMs: 30_000, allowFailure: true });
    const parsed = snap.code === 0 ? parseFileOperationOutput(snap.stdout) : {};
    run.addressUpdate.snapshot = { snapshotted: parsed.snapshotted ?? [], missing: parsed.missing ?? [], failed: parsed.failed ?? [] };
    if (snap.code !== 0 || run.addressUpdate.snapshot.snapshotted.length === 0 || run.addressUpdate.snapshot.failed.length > 0) {
      run.addressUpdate.pending = false;
      run.addressUpdate.snapshotDir = undefined;
      throw new DeployError(CODES.relayAddressSnapshotFailed, tr(run.lang, '更新对外地址前无法完成快照，服务器未被改动'), {
        hint: tr(run.lang, '确认服务器有 /var/backups 可写且 root 可读 relay 配置目录；处理后重试「更新对外地址」。'),
        detail: run.masker.mask(String(snap.stderr ?? '').split('\n').filter((line) => line.trim().length > 0).slice(-4).join(' | ')).slice(0, 600),
      });
    }
    run.addressUpdate.snapshotOk = true;
    const snapshotted = joinList(run.lang, run.addressUpdate.snapshot.snapshotted);
    this.logRun(run, 'info', run.addressUpdate.snapshot.missing.length > 0
      ? tr(run.lang, '快照完成：{files}（原本不存在：{missing}）', { files: snapshotted, missing: joinList(run.lang, run.addressUpdate.snapshot.missing) })
      : tr(run.lang, '快照完成：{files}', { files: snapshotted }));
  }

  /**
   * Address update step 3: install.sh's restart check (:260) skips the restart
   * when the binary is unchanged and 「强制重装」 is not ticked, so the engine
   * restarts dshm-relay itself and waits for the loopback healthz. Skipped only
   * when install.sh already restarted (binary changed).
   * 调用方：stepInstall（更新对外地址且摘要 restarted=0）；真值：systemctl restart dshm-relay 的退出码 + 服务器本机 healthz。
   * @param {DeployRun} run @param {any} plan @param {any} summary
   */
  async restartAfterAddressUpdate(run, plan, summary) {
    if (summary.restarted === 1) {
      run.addressUpdate.restarted = true;
      this.logRun(run, 'info', tr(run.lang, '安装脚本已重启 dshm-relay，无需再次重启'));
      return;
    }
    this.logRun(run, 'info', tr(run.lang, '重启 dshm-relay 使新对外地址 {host} 生效…', { host: String(plan.publicHost) }));
    const restart = await run.transport.execRoot(buildRestartCommand({ controlPort: plan.controlPort, useCurl: run.facts?.tools?.includes('curl') === true }), { label: tr(run.lang, '重启 dshm-relay（更新对外地址）'), timeoutMs: 60_000, allowFailure: true });
    if (restart.code !== 0) {
      throw new DeployError(CODES.relayAddressUpdateFailed, tr(run.lang, 'relay 重启后未通过本机健康检查（新对外地址）'), {
        hint: tr(run.lang, '引擎将按快照恢复原地址；查看 journalctl -u dshm-relay 定位原因。'),
        detail: run.masker.mask(String(restart.stderr ?? '').split('\n').filter((line) => line.trim().length > 0).slice(-4).join(' | ')).slice(0, 600),
      });
    }
    run.addressUpdate.restarted = true;
    this.logRun(run, 'info', tr(run.lang, 'dshm-relay 已重启，本机 healthz 通过'));
  }

  /**
   * join / keep: no upload, no install.sh, no restart. Read what the Mac tunnel
   * needs straight from the server (truth: <dataDir>/relay.secret and
   * `dshm-relay doctor --config <relay.yaml>` for the pin) and persist it with the
   * SERVER's publicHost so the tunnel joins the existing service (BASIS-30).
   * 调用方：stepInstall（plan.skipInstall，即 join/keep）；真值：服务器 /var/lib/dshm-relay/relay.secret 与 doctor 的 tls pin。
   * @param {DeployRun} run @param {any} plan
   */
  async joinExistingRelay(run, plan) {
    const reason = tr(run.lang, plan.kind === 'keep' ? '服务器版本更新' : '版本一致');
    this.setStep(run, 'install', 'skipped', tr(run.lang, '跳过 · 不改动服务器'));
    this.logRun(run, 'info', tr(run.lang, '跳过安装：{reason}，不上传、不安装、不重启，读取现有接入信息', { reason }));
    const secretRead = await run.transport.execRoot('cat ' + JSON.stringify(run.layout.dataDir + '/relay.secret'), { label: tr(run.lang, '读取服务器上的 relay secret'), sensitive: true, allowFailure: true, timeoutMs: 20_000 });
    const secret = secretRead.code === 0 ? secretRead.stdout.trim() : '';
    if (secret.length < 16) {
      throw new DeployError(CODES.relayInstallFailed, tr(run.lang, '无法从服务器读取 relay secret，无法生成本机隧道配置'), { hint: tr(run.lang, '确认 /var/lib/dshm-relay/relay.secret 存在且 root 可读。') });
    }
    run.masker.add(secret);
    run.secret = secret;
    const doctor = await run.transport.execRoot(buildDoctorCommand(run.layout), { label: tr(run.lang, '读取服务器上的证书 pin'), timeoutMs: 20_000, allowFailure: true });
    // DEF-012: while the relay is running, doctor's bind probes fail (exit 1) but the
    // `tls pin:` line is still printed — read the pin from the output, never gate on exit code.
    const read = readDoctorPin(doctor);
    const pin = read.pin;
    if (read.exitCode !== 0 && pin !== undefined) {
      this.logRun(run, 'info', tr(run.lang, 'dshm-relay doctor 退出码 {code}（relay 运行中时端口探测必然失败），证书 pin 已从输出读取', { code: String(read.exitCode) }));
    }
    if (pin === undefined) {
      throw new DeployError(CODES.relayHealthFailed, tr(run.lang, '无法从服务器读取 relay 证书 pin'), {
        hint: tr(run.lang, '确认 dshm-relay doctor 可运行（root / sudo）；查看日志定位原因。'),
        detail: tr(run.lang, 'doctor 退出码 {code}', { code: String(read.exitCode) }) + (String(doctor.stderr ?? '').trim().length > 0 ? tr(run.lang, '；stderr: {stderr}', { stderr: run.masker.mask(String(doctor.stderr).trim().split('\n').slice(-3).join(' | ')).slice(0, 400) }) : ''),
      });
    }
    const publicHost = plan.publicHost ?? run.input.host;
    const controlOrigin = 'https://' + publicHost + ':' + String(plan.controlPort);
    const appConfig = 'dshm-relay://' + publicHost + ':' + String(plan.controlPort) + '?pin=' + pin + '&v=1';
    const version = typeof plan.serverVersion === 'string' ? plan.serverVersion : String(run.facts?.existingRelay?.version ?? '');
    const persisted = writeTunnelState({
      dataDir: this.dataDir,
      controlOrigin,
      pin,
      secret,
      publicHost,
      controlPort: plan.controlPort,
      bridgePorts: String(plan.bridgePorts ?? ''),
      appConfig,
      relayVersion: version,
      mode: 'upgrade',
      deployedAt: new Date(this.now()).toISOString(),
    });
    run.tunnelState = persisted.state;
    run.installResult = {
      mode: 'upgrade',
      action: 'noop',
      restarted: 0,
      version,
      changed: { user: 0, configDir: 0, dataDir: 0, binary: 0, config: 0, unit: 0 },
      had: { user: 1, config: 1, binary: 1, unit: 1, active: run.facts?.existingRelay?.active === true ? 1 : 0 },
      healthOk: run.facts?.existingRelay?.active === true ? 1 : 0,
      pin,
      controlOrigin,
      appConfig,
      secretFile: persisted.secretFile,
      tunnelStateFile: persisted.tunnelStateFile,
    };
    return run.installResult;
  }

 /** @param {DeployRun} run @param {any} plan @param {any} installed
 * 调用方：execute；真值：Mac 侧 externalSelfCheck 对 plan.publicHost（服务器对外地址或更新后的新地址）的 TLS pin + /healthz。
 */
  async stepVerify(run, plan, installed) {
    this.setStep(run, 'verify', 'running');
    // Verify the address the tunnel will actually use: the server's publicHost
    // for join/keep/plain upgrade, the new address after an address update.
    const host = plan.publicHost ?? run.input.host;
    this.logRun(run, 'info', tr(run.lang, '从 Mac 侧验证公网可达性：TCP {host}:{port} → TLS pin → /healthz', { host, port: String(plan.controlPort) }));
    const check = await this.probes.externalSelfCheck({
      host,
      port: plan.controlPort,
      pin: installed.pin,
      timeoutMs: 10_000,
      lang: run.lang,
    });
    if (check.ok !== true) throw this.addressNotePointer(toDeployError(check.error ?? new DeployError(CODES.networkUnreachable, tr(run.lang, '外网自检失败'))), plan, run, host);
    run.verifyHealth = check.health;
    this.logRun(run, 'info', tr(run.lang, '外网 healthz 通过: {health}', { health: JSON.stringify(check.health ?? {}).slice(0, 300) }));
    this.logRun(run, 'info', tr(run.lang, 'TLS pin 校验通过: {pin}', { pin: String(installed.pin) }));
    if (plan.addressUpdate?.pending === true) {
      this.setStep(run, 'verify', 'ok', tr(run.lang, '新对外地址 {host} 可达 · TLS pin 校验通过', { host }));
    } else if (plan.skipInstall === true) {
      this.setStep(run, 'verify', 'ok', tr(run.lang, '服务器上的服务未改动 · 已读取接入信息'));
    } else {
      this.setStep(run, 'verify', 'ok', tr(run.lang, '外网 healthz + TLS pin ok'));
    }
  }

  /**
   * DEF-024: `plan.addressNote` (AC-30) means the typed address differs from the
   * server's publicHost, so the self-check in stepVerify ran against the SERVER's
   * address — not the one the user typed. When that address is unreachable there are
   * two very different causes: the server moved to the typed address, or the server's
   * own address is really blocked. The probe's hint only knows the second one
   * (security group / firewall). Prefix the hint with what was actually probed and the
   * way out (「更新对外地址」); code / message / detail are kept untouched.
   * 调用方：stepVerify（自检失败）；真值：plan.addressNote.input / .server、plan.publicHost、plan.controlPort。
   * @param {any} error @param {any} plan @param {DeployRun} run @param {string} host
   */
  addressNotePointer(error, plan, run, host) {
    const note = plan?.addressNote;
    if (note === undefined || note === null) return error;
    const typed = typeof note.input === 'string' && note.input.length > 0 ? note.input : String(run.input.host);
    const pointer = tr(run.lang, '本次自检的是服务器对外地址 {host}:{port}（你填的是 {typed}）。若服务器地址确实已变为 {typed}，请使用「更新对外地址」', {
      host,
      port: String(plan.controlPort),
      typed,
    });
    const hint = typeof error.hint === 'string' && error.hint.length > 0
      ? tr(run.lang, '{pointer}；若没变，按此排查：{hint}', { pointer, hint: error.hint })
      : tr(run.lang, '{pointer}。', { pointer });
    return new DeployError(error.code, error.message, {
      hint,
      ...(error.detail === undefined ? {} : { detail: error.detail }),
      ...(error.cause === undefined ? {} : { cause: error.cause }),
    });
  }

 /** @param {DeployRun} run @param {any} plan @param {any} installed @param {any} facts
 * 调用方：execute；真值：run.secret / installed.pin 写入本机 tunnel.json；隧道激活后再读一次 healthz.hosts 作为 result.hosts。
 */
  async stepFinalize(run, plan, installed, facts) {
    this.setStep(run, 'finalize', 'running');
 // Non-destructive proof: snapshot after and diff against the pre-deploy one.
    let diff;
    try {
      const snapshot = await run.transport.exec(SNAPSHOT_SCRIPT, { label: tr(run.lang, '非破坏性对比快照'), timeoutMs: 30_000, allowFailure: true, quiet: true });
      const after = snapshot.code === 0 ? parseSnapshotOutput(snapshot.stdout) : undefined;
      if (after !== undefined) {
        diff = diffSnapshots({
          before: run.snapshotBefore ?? { units: [], ports: [], etc: [], root: [] },
          after,
          expectedPorts: [plan.controlPort, plan.bridgeRange.start],
          expectedUnits: ['dshm-relay.service'],
        });
        if (diff.ok !== true) {
          this.logRun(run, 'warn', tr(run.lang, '非破坏性对比发现差异：{diff}', { diff: JSON.stringify({ newUnits: diff.newUnits, newEtc: diff.newEtc, newRoot: diff.newRoot, unexpectedNewPorts: diff.unexpectedNewPorts }) }));
        } else {
          this.logRun(run, 'info', tr(run.lang, '非破坏性对比通过：既有 systemd 服务 / 端口 / /etc 条目未变化（{summary}）', { summary: describeSnapshot(after, run.lang) }));
        }
      } else {
        this.logRun(run, 'warn', tr(run.lang, '非破坏性对比快照失败（退出码 {code}），本次无法证明未改动其它服务', { code: String(snapshot.code) }));
      }
    } catch {
      diff = undefined;
    }
    const profileSnippet = buildProfileSnippet({ dataDir: this.dataDir, controlOrigin: installed.controlOrigin, pin: installed.pin });
    run.result = {
      mode: installed.mode,
      action: installed.action,
      restarted: installed.restarted,
      changed: installed.changed,
      nonDestructiveOk: diff?.ok,
      controlOrigin: installed.controlOrigin,
      pin: installed.pin,
      appConfig: installed.appConfig,
      bridgePorts: plan.bridgePorts,
      controlPort: plan.controlPort,
      publicHost: plan.publicHost ?? run.input.host,
      inputHost: run.input.host,
      relayVersion: installed.version,
      secretFile: installed.secretFile,
      tunnelStateFile: installed.tunnelStateFile,
      profileSnippet,
      nonDestructive: diff ?? null,
      deployedAt: new Date(this.now()).toISOString(),
      // multi-mac result fields (DD-13 / BASIS-31); rendered by client.js.
      kind: plan.kind,
      serverVersion: plan.serverVersion,
      localVersion: plan.localVersion,
      hostsAtDiscover: plan.hostsAtDiscover,
      ...(plan.addressNote === undefined ? {} : { addressNote: plan.addressNote }),
      ...(plan.versionNote === undefined ? {} : { versionNote: plan.versionNote }),
      ...(run.addressUpdate === undefined ? {} : { addressUpdate: this.addressUpdateResult(run, plan, true) }),
    };
 // M2b-1: activate the new tunnel in-process instead of asking for a plugin
 // reload (a live plugin reload leaves a zombie TLS listener; see notes §12).
    if (this.tunnelActivator !== undefined) {
      this.logRun(run, 'info', tr(run.lang, '运行时激活隧道（无需重载插件）…'));
      try {
        const activation = await this.tunnelActivator({
          controlOrigin: installed.controlOrigin,
          pin: installed.pin,
          secret: run.secret,
          secretFile: installed.secretFile,
          timeoutMs: 15_000,
        });
        run.result.tunnelActivation = {
          ok: activation?.ok === true,
          state: activation?.state,
          origin: activation?.origin ?? null,
          port: activation?.port ?? null,
          error: activation?.error,
          unchanged: activation?.unchanged === true,
          rolledBack: activation?.rolledBack,
        };
        if (activation?.ok === true) {
          const bridge = activation.port ? tr(run.lang, ' (bridge 端口 {port})', { port: String(activation.port) }) : '';
          const note = activation.unchanged === true ? tr(run.lang, '（配置未变化，未重连）') : '';
          this.logRun(run, 'info', tr(run.lang, '运行时隧道已就绪: {origin}{bridge}{note}', { origin: String(activation.origin ?? ''), bridge, note }));
          this.logRun(run, 'info', tr(run.lang, '无需重载插件：手机可直接扫「服务器配置」二维码配对。'));
        } else {
          this.logRun(run, 'warn', tr(run.lang, '运行时隧道激活失败: {error}（可点「激活连接」重试；仍失败请重启 DSH）{rolledBack}', {
            error: String(activation?.error ?? 'unknown'),
            rolledBack: activation?.rolledBack === true ? tr(run.lang, '；已回退到旧隧道配置') : '',
          }));
        }
      } catch (error) {
        run.result.tunnelActivation = { ok: false, state: 'error', origin: null, port: null, error: String(error?.message ?? error) };
        this.logRun(run, 'warn', tr(run.lang, '运行时隧道激活异常: {error}（可点「激活连接」重试；仍失败请重启 DSH）', { error: String(error?.message ?? error) }));
      }
    } else {
      this.logRun(run, 'warn', tr(run.lang, '无运行时隧道接口（headless 模式）：重载插件或重启 DSH 后公网隧道生效。'));
    }
 // "当前共 N 台 Mac 在线" must count THIS Mac: sample healthz.hosts only now,
 // after the local tunnel joined (BASIS-28/35). The discover-time number is
 // kept separately in `hostsAtDiscover` for the discover step line.
    run.result.hosts = await this.sampleHosts(run, plan, installed);
    this.setStep(run, 'finalize', 'ok', this.finalizeStepDetail(run, plan));
    this.logRun(run, 'info', this.finalizeLogLine(run, plan));
    this.logRun(run, 'info', tr(run.lang, 'App「服务器配置」（扫码/粘贴）: {config}', { config: installed.appConfig }));
    this.logRun(run, 'info', tr(run.lang, '本机 tunnel 配置已写入 {stateFile}，secret 文件 {secretFile}（0600）。', { stateFile: installed.tunnelStateFile, secretFile: installed.secretFile }));
  }

  /**
   * Re-read /healthz from the Mac after the tunnel joined; returns the online
   * host count or undefined when the probe fails (never fails the deploy).
   * Truth = `hosts` in the relay's healthz (hostCount() of connected hosts).
   * 调用方：stepFinalize（本机隧道激活之后）；真值：Mac 侧 externalSelfCheck 读到的 /healthz.hosts。
   * @param {DeployRun} run @param {any} plan @param {any} installed
   */
  async sampleHosts(run, plan, installed) {
    try {
      const check = await this.probes.externalSelfCheck({ host: plan.publicHost ?? run.input.host, port: plan.controlPort, pin: installed.pin, timeoutMs: 10_000 });
      if (check.ok !== true || typeof check.health?.hosts !== 'number') return undefined;
      return check.health.hosts;
    } catch {
      return undefined;
    }
  }

  /**
   * Finalize step detail — the exact #deploy-* sentence; the online count is
   * deliberately NOT appended here (the render puts it on the result row).
   * 调用方：stepFinalize；真值：plan.kind / plan.localVersion / plan.publicHost。
   */
  finalizeStepDetail(run, plan) {
    if (plan.addressUpdate?.pending === true) return tr(run.lang, '对外地址已更新为 {host}', { host: String(plan.publicHost) });
    if (plan.kind === 'fresh') return tr(run.lang, '已部署新服务 v{version}', { version: String(plan.localVersion ?? '') });
    if (plan.kind === 'upgrade') return tr(run.lang, '已升级现有服务到 v{version}', { version: String(plan.localVersion ?? '') });
    if (plan.kind === 'keep') return tr(run.lang, '已接入现有服务 · 服务器版本更新，未改动');
    return tr(run.lang, '已接入现有服务 · 服务器零改动');
  }

  /**
   * Finalize log line: the step sentence plus the post-join online count
   * (the count lives in the log stream, not in the step row).
   * 调用方：stepFinalize 日志；真值：同 finalizeStepDetail + finalize 后采样的 result.hosts（healthz.hosts）。
   */
  finalizeLogLine(run, plan) {
    const hosts = typeof run.result?.hosts === 'number' ? tr(run.lang, ' · 当前共 {count} 台 Mac 在线', { count: String(run.result.hosts) }) : '';
    return tr(run.lang, '{detail}{hosts}', { detail: this.finalizeStepDetail(run, plan), hosts });
  }

  /**
   * Public view of an address update for the result object (never contains the
   * secret; `snapshotDir` is kept on failure so the release stage can recover).
   * 调用方：stepFinalize（成功）/ attachResultSummary（失败）；真值：run.addressUpdate。
   * @param {DeployRun} run @param {any} plan @param {boolean} ok
   */
  addressUpdateResult(run, plan, ok) {
    const update = run.addressUpdate ?? {};
    const snapshotDir = typeof update.snapshotDir === 'string' ? update.snapshotDir : undefined;
    return {
      ok,
      requested: true,
      applied: ok === true && update.pending !== false,
      from: update.from ?? plan.addressUpdate?.from,
      to: update.to ?? plan.addressUpdate?.to,
      ...(ok === true ? {} : { reason: update.failureReason }),
      ...(ok === true ? {} : { restored: update.restored === true, restoreSteps: update.restoreSteps }),
      ...(ok === true || update.restored !== true ? {} : { originalAddressVerified: update.originalAddressVerified === true }),
      ...(snapshotDir === undefined ? {} : { snapshotDir }),
      ...(ok === true || update.restored === true ? {} : { text: tr(run.lang, '恢复未完成：服务器可能停在部分新、部分旧的状态；快照保留在 {dir}，请按快照人工恢复。', { dir: String(snapshotDir ?? '') }) }),
    };
  }

 // -------------------------------------------------------------------------
 // Failure / rollback / housekeeping
 // -------------------------------------------------------------------------

 /** @param {DeployRun} run @param {unknown} error
 * 调用方：execute 的 catch；真值：run.addressUpdate.restoreFailed（恢复未完成 → relay/address-restore-failed + 快照目录）。
 */
  async fail(run, error) {
    const normalized = toDeployError(error, CODES.sshCommandFailed);
    const cancelled = run.cancelled === true || normalized.code === CODES.deployCancelled;
    run.error = normalized.toJSON();
    if (cancelled) {
      run.state = 'cancelled';
      this.logRun(run, 'warn', tr(run.lang, '部署已取消{suffix}', {
        suffix: run.installAttempted === true ? tr(run.lang, '，正在回滚本次新增资源…') : '',
      }));
    } else {
      run.state = 'failed';
      this.logRun(run, 'error', tr(run.lang, '部署失败: [{code}] {message}{hint}', {
        code: normalized.code,
        message: normalized.message,
        hint: normalized.hint === undefined ? '' : tr(run.lang, ' — {hint}', { hint: normalized.hint }),
      }));
    }
    if (run.addressUpdate !== undefined && run.addressUpdate.failureReason === undefined) {
      run.addressUpdate.failureReason = '[' + normalized.code + '] ' + normalized.message;
    }
    try {
      await this.rollback(run);
    } catch (rollbackError) {
      run.rollback = { ok: false, error: String(rollbackError?.message ?? rollbackError) };
      this.logRun(run, 'error', tr(run.lang, '回滚失败: {error}（请人工检查服务器上的 dshm-relay 资源）', { error: String(rollbackError?.message ?? rollbackError) }));
    }
    this.attachResultSummary(run);
    // An address update whose restore did not complete is the one failure the
    // user cannot fix by retrying: surface a stable code + snapshot path (DD-14).
    if (run.addressUpdate?.restoreFailed === true) {
      run.error = new DeployError(CODES.relayAddressRestoreFailed, tr(run.lang, '更新对外地址失败，且按快照恢复未完成'), {
        hint: tr(run.lang, '服务器可能停在部分新、部分旧的状态；快照目录 {dir} 保留在服务器上（仅 root 可读），请按快照人工恢复后再重试。', { dir: String(run.addressUpdate.snapshotDir ?? '') }),
        detail: tr(run.lang, '原始失败: [{code}] {message}{steps}', {
          code: normalized.code,
          message: normalized.message,
          steps: run.addressUpdate.restoreSteps ? tr(run.lang, '；恢复步骤: {steps}', { steps: JSON.stringify(run.addressUpdate.restoreSteps) }) : '',
        }),
      }).toJSON();
      this.logRun(run, 'error', tr(run.lang, '[{code}] 恢复未完成 · 快照目录 {dir}', { code: CODES.relayAddressRestoreFailed, dir: String(run.addressUpdate.snapshotDir ?? '') }));
    }
    run.done = true;
    this.finish(run);
  }

  /**
   * Make sure a failed/cancelled run still carries the classification fields the
   * desktop card needs (kind / versions / address note / address update), since
   * `result` is otherwise only built in finalize.
   * 调用方：fail()；真值：run.plan / run.addressUpdate。
   * @param {DeployRun} run
   */
  attachResultSummary(run) {
    const plan = run.plan;
    if (plan === undefined) return;
    run.result = {
      ...(run.result ?? {}),
      mode: run.result?.mode ?? plan.mode,
      kind: plan.kind,
      serverVersion: plan.serverVersion,
      localVersion: plan.localVersion,
      hostsAtDiscover: plan.hostsAtDiscover,
      publicHost: plan.publicHost ?? run.input.host,
      inputHost: run.input.host,
      controlPort: plan.controlPort,
      ...(plan.addressNote === undefined ? {} : { addressNote: plan.addressNote }),
      ...(plan.versionNote === undefined ? {} : { versionNote: plan.versionNote }),
      ...(run.addressUpdate === undefined ? {} : { addressUpdate: this.addressUpdateResult(run, plan, false) }),
    };
  }

 /** @param {DeployRun} run
 * 调用方：fail()；真值：run.addressUpdate.snapshotOk → restoreAddressUpdate（逐文件 cp -a 快照 + 重启 + 复核原地址）。
 */
  async rollback(run) {
    // An address update touched config/cert/secret: restoring the snapshot is
    // the only rollback that matters here, and it runs before anything else.
    if (run.addressUpdate?.snapshotOk === true) {
      await this.restoreAddressUpdate(run);
      if (run.layout !== undefined && run.transport !== undefined) await cleanupRemoteTemp({ lang: run.lang, transport: run.transport, layout: run.layout });
      run.rollback = { ok: run.addressUpdate.restored === true, skipped: false, reason: run.addressUpdate.restored === true ? 'address-update: snapshot restored' : 'address-update: restore incomplete, snapshot kept', restoreSteps: run.addressUpdate.restoreSteps };
      this.setStep(run, run.currentStepId ?? 'install', 'failed');
      return;
    }
    if (run.installAttempted !== true) {
 // Nothing was created; still clear the remote temp dir if any.
      if (run.layout !== undefined && run.transport !== undefined) await cleanupRemoteTemp({ lang: run.lang, transport: run.transport, layout: run.layout });
      run.rollback = { ok: true, skipped: true, reason: tr(run.lang, '尚未开始安装，无需回滚') };
      this.setStep(run, run.currentStepId ?? 'install', 'failed');
      return;
    }
    const isFresh = run.plan?.mode !== 'upgrade' && run.facts?.existingRelay?.installed !== true;
    if (isFresh === true) {
      const had = {
        user: run.facts?.existingRelay?.userPresent === true,
        configDir: run.facts?.existingRelay?.configDirPresent === true,
        dataDir: run.facts?.existingRelay?.dataDirPresent === true,
        binary: run.facts?.existingRelay?.binPresent === true,
        config: run.facts?.existingRelay?.configPresent === true,
        unit: run.facts?.existingRelay?.unitFilePresent === true,
      };
      this.logRun(run, 'warn', tr(run.lang, '回滚本次新增（只删除本次创建的资源，不动既有服务）'));
      const result = await rollbackFreshInstall({ lang: run.lang, transport: run.transport, layout: run.layout, had, log: (level, text) => this.logRun(run, level, text) });
      run.rollback = result;
      this.logRun(run, result.ok ? 'info' : 'error', tr(run.lang, result.ok ? '回滚完成：本次新增的 unit/文件/用户已清理' : '回滚未完全成功，请查看上方日志'));
    } else {
      this.logRun(run, 'warn', tr(run.lang, '升级失败：服务器端安装脚本已尝试恢复旧二进制；本次不删除既有配置/证书/secret/state'));
      if (run.layout !== undefined) await cleanupRemoteTemp({ lang: run.lang, transport: run.transport, layout: run.layout });
      run.rollback = { ok: true, skipped: true, reason: 'upgrade: installer restored previous binary' };
    }
  }

  /**
   * Address update failure path (DD-14): restore the SAME 4-file set from the
   * snapshot file by file (each step recorded), restart dshm-relay so it reads
   * the restored relay.yaml, then re-verify the OLD address from the Mac with the
   * pin read before the update. If any restore step fails the snapshot dir is
   * left in place and nothing is retried automatically.
   * Truth on the server: `cp -a <snapshot>/<file> <path>` per file, then
   * systemctl restart + loopback healthz; Mac side: externalSelfCheck(from).
   * 调用方：rollback()（run.addressUpdate.snapshotOk 且部署失败/取消）；真值：buildRestoreCommand 输出的 restored=/failed= 行、restart 退出码、原地址探测结果。
   * @param {DeployRun} run
   */
  async restoreAddressUpdate(run) {
    const update = run.addressUpdate;
    const plan = run.plan;
    const snapshotDir = String(update.snapshotDir ?? '');
    this.logRun(run, 'warn', tr(run.lang, '更新对外地址失败 → 按快照恢复原地址 {from}（{dir}）', { from: String(update.from ?? ''), dir: snapshotDir }));
    const restore = await run.transport.execRoot(buildRestoreCommand({ layout: run.layout, snapshotDir, entries: update.snapshot?.snapshotted ?? [] }), { label: tr(run.lang, '按快照恢复 relay.yaml / 证书 / 私钥 / secret'), timeoutMs: 60_000, allowFailure: true });
    const parsed = parseFileOperationOutput(restore.stdout);
    /** @type {{file: string, action: 'restore'|'remove', ok: boolean}[]} */
    const steps = [];
    for (const name of update.snapshot?.snapshotted ?? []) steps.push({ file: name, action: 'restore', ok: (parsed.restored ?? []).includes(name) });
    for (const name of update.snapshot?.missing ?? []) steps.push({ file: name, action: 'remove', ok: (parsed.removed ?? []).includes(name) });
    update.restoreSteps = steps;
    const restoreOk = restore.code === 0 && steps.length > 0 && steps.every((step) => step.ok === true) && (parsed.failed ?? []).length === 0;
    if (restoreOk !== true) {
      update.restored = false;
      update.restoreFailed = true;
      const failed = steps.filter((step) => step.ok !== true).map((step) => step.file);
      this.logRun(run, 'error', failed.length > 0
        ? tr(run.lang, '恢复未完成：{files}；快照保留在 {dir}，不自动重试', { files: joinList(run.lang, failed), dir: snapshotDir })
        : tr(run.lang, '恢复未完成：恢复命令退出码 {code}；快照保留在 {dir}，不自动重试', { code: String(restore.code), dir: snapshotDir }));
      return;
    }
    update.restored = true;
    this.logRun(run, 'info', tr(run.lang, '快照已逐文件恢复：{files}', {
      files: joinList(run.lang, steps.map((step) => step.file + (step.action === 'remove' ? tr(run.lang, '（移除）') : ''))),
    }));
    // DEF-020: the data dir must not keep init's staged copy (new address) after a restore.
    if ((parsed.removed ?? []).includes('data-relay.yaml')) this.logRun(run, 'info', tr(run.lang, '已清理数据目录残留的暂存 relay.yaml（新地址，未落地）'));
    const restart = await run.transport.execRoot(buildRestartCommand({ controlPort: plan.controlPort, useCurl: run.facts?.tools?.includes('curl') === true }), { label: tr(run.lang, '恢复后重启 dshm-relay'), timeoutMs: 60_000, allowFailure: true });
    if (restart.code !== 0) {
      update.restored = false;
      update.restoreFailed = true;
      this.logRun(run, 'error', tr(run.lang, '文件已恢复但 dshm-relay 未能以原配置重启；快照保留在 {dir}，不自动重试', { dir: snapshotDir }));
      return;
    }
    this.logRun(run, 'info', tr(run.lang, 'dshm-relay 已按原配置重启'));
    if (typeof update.previousPin === 'string' && update.previousPin.length > 0 && typeof update.from === 'string') {
      try {
        const check = await this.probes.externalSelfCheck({ host: update.from, port: plan.controlPort, pin: update.previousPin, timeoutMs: 10_000, lang: run.lang });
        update.originalAddressVerified = check.ok === true;
        this.logRun(run, check.ok === true ? 'info' : 'warn', check.ok === true
          ? tr(run.lang, '原地址 {from} 复核通过（外网 healthz + TLS pin）', { from: update.from })
          : tr(run.lang, '原地址 {from} 复核未通过（{error}）；服务器文件已按快照恢复', { from: update.from, error: String(check.error?.message ?? 'unknown') }));
      } catch (error) {
        update.originalAddressVerified = false;
        this.logRun(run, 'warn', tr(run.lang, '原地址复核异常: {error}；服务器文件已按快照恢复', { error: String(error?.message ?? error) }));
      }
    }
    // DEF-013: a restore whose every step succeeded — whether by copy or because the file
    // already matched the snapshot — is a complete restore. Say so in the user's words.
    if (update.restored === true) {
      this.logRun(run, 'info', tr(run.lang, '原地址保持可用：服务器已回到更新前状态{detail}', {
        detail: update.originalAddressVerified === true
          ? tr(run.lang, '（4 个文件与快照一致，已复核原地址 {from}）', { from: String(update.from ?? '') })
          : '',
      }));
    }
  }

 /** Persist and detach the finished run. */
  finish(run) {
    run.updatedAt = this.now();
    run.prompt = undefined;
    if (run.waiting !== undefined) {
      const waiting = run.waiting;
      run.waiting = undefined;
      waiting.reject(new DeployError(CODES.deployCancelled, tr(run.lang, '部署结束')));
    }
    try {
      run.transport?.dispose?.();
    } catch {
 /* best effort */
    }
    run.transport = undefined;
    this.persist(run);
    this.last = run;
    this.active = run;
  }

 /** Persist a secret-free summary for the next UI session. */
  persist(run) {
    try {
      const payload = {
        version: 1,
        deployId: run.id,
        state: run.state,
        startedAt: run.createdAt,
        updatedAt: run.updatedAt,
        steps: run.steps,
        error: run.error,
        result: run.result,
        rollback: run.rollback,
        input: run.publicInput,
      };
      writeFileAtomic(this.paths.lastDeployFile, JSON.stringify(payload, null, 2) + '\n', 0o600);
    } catch (error) {
      this.logRun(run, 'warn', tr(run.lang, '写入上次部署摘要失败: {error}', { error: String(error?.message ?? error) }));
    }
  }

 /** Read the persisted last deploy (secret-free). */
  lastPayload() {
    try {
      const parsed = JSON.parse(readFileSync(this.paths.lastDeployFile, 'utf8'));
      if (parsed === null || typeof parsed !== 'object') return undefined;
      return { deployId: parsed.deployId, state: parsed.state, steps: parsed.steps, error: parsed.error, result: parsed.result, rollback: parsed.rollback, input: parsed.input, startedAt: parsed.startedAt, updatedAt: parsed.updatedAt, logs: [], cursor: 0 };
    } catch {
      return undefined;
    }
  }

 /** Append one masked log line (ring buffered). */
  logRun(run, level, text) {
    const masked = run.masker.mask(String(text ?? ''));
    run.updatedAt = this.now();
    for (const line of masked.split(/\r?\n/)) {
      if (line.length === 0) continue;
      run.seq += 1;
      run.logs.push({ seq: run.seq, ts: this.now(), level: level === 'debug' ? 'debug' : level, text: line.slice(0, 4000) });
    }
    if (run.logs.length > LOG_RING_LIMIT) run.logs.splice(0, run.logs.length - LOG_RING_LIMIT);
    this.log(level, '[deploy ' + run.id.slice(0, 8) + '] ' + masked);
  }

 /** Update a step status. */
  setStep(run, id, status, detail) {
    run.currentStepId = id;
    const step = run.steps.find((entry) => entry.id === id);
    if (step === undefined) return;
    step.status = status;
    if (detail !== undefined) step.detail = detail;
  }

 /** Throw a stable cancellation error when the user cancelled. */
  checkCancelled(run) {
    if (run.cancelled === true) throw new DeployError(CODES.deployCancelled, tr(run.lang, '部署已取消'));
  }

 /**
 * Activate the persisted (last deployed) tunnel config at runtime.
 * Idempotent: repeated calls are cheap when the target is already ready.
 * Explicit `body` values (controlOrigin/pin/secret/secretFile) override the
 * persisted state — no secret is ever returned to the caller.
 */
  async activatePersistedTunnel(body = {}, options = {}) {
    const lang = options?.lang;
    if (this.tunnelActivator === undefined) {
      return { ok: false, error: 'deploy/tunnel-unavailable', message: tr(lang, '当前运行模式不支持运行时激活（headless CLI）；请使用桌面插件或在部署后重载插件/重启 DSH') };
    }
    const persisted = readTunnelState({ dataDir: this.dataDir });
    const state = persisted.ok === true ? persisted.state : undefined;
    const controlOrigin = typeof body?.controlOrigin === 'string' && body.controlOrigin.length > 0 ? body.controlOrigin : state?.controlOrigin;
    const pin = typeof body?.pin === 'string' && body.pin.length > 0 ? body.pin : state?.pin;
    if (typeof controlOrigin !== 'string' || typeof pin !== 'string' || controlOrigin.length === 0 || pin.length === 0) {
      return { ok: false, error: 'deploy/no-tunnel-config', message: tr(lang, '本机还没有部署生成的 tunnel 配置，请先完成一次部署') };
    }
    let secret = typeof body?.secret === 'string' && body.secret.length > 0 ? body.secret : undefined;
    const secretFile = typeof body?.secretFile === 'string' && body.secretFile.length > 0 ? body.secretFile : state?.secretFile;
    if (secret === undefined && typeof secretFile === 'string' && secretFile.length > 0) {
      try {
        const value = readFileSync(secretFile, 'utf8').trim();
        if (value.length >= 16) secret = value;
      } catch {
 /* fall through to error below */
      }
    }
    if (secret === undefined) {
      return { ok: false, error: 'deploy/tunnel-secret-missing', message: tr(lang, '找不到 tunnel secret 文件，无法运行时激活；请重新部署或检查 {file}', { file: String(secretFile ?? '<unset>') }) };
    }
    try {
      const activation = await this.tunnelActivator({
        controlOrigin,
        pin,
        secret,
        secretFile,
        ...(Number.isInteger(body?.wantPort) && body.wantPort > 0 ? { wantPort: body.wantPort } : {}),
        timeoutMs: Number.isInteger(body?.timeoutMs) ? body.timeoutMs : 15_000,
      });
      const payload = {
        ok: activation?.ok === true,
        state: activation?.state,
        origin: activation?.origin ?? null,
        port: activation?.port ?? null,
        pin,
        error: activation?.error,
        unchanged: activation?.unchanged === true,
        rolledBack: activation?.rolledBack,
        restoredState: activation?.restoredState,
        current: activation?.current ?? null,
      };
      if (payload.ok !== true) {
        return { ok: false, error: 'deploy/tunnel-activate-failed', message: String(activation?.error ?? tr(lang, '运行时激活失败')), data: payload };
      }
      return { ok: true, data: payload };
    } catch (error) {
      return { ok: false, error: 'deploy/tunnel-activate-failed', message: String(error?.message ?? error) };
    }
  }

 /** Plugin dispose: cancel an in-flight deploy and drop credentials. */
  dispose() {
    const run = this.active;
    if (run !== undefined && run.done !== true) {
      run.cancelled = true;
      if (run.waiting !== undefined) {
        const waiting = run.waiting;
        run.waiting = undefined;
        run.prompt = undefined;
        waiting.reject(new DeployError(CODES.deployCancelled, tr(run.lang, '部署已取消（插件卸载）')));
      }
      try {
        run.transport?.dispose?.();
      } catch {
 /* best effort */
      }
    }
  }
}

/** @typedef {ReturnType<DeployEngine['status']> & Record<string, any>} DeployRun */

/**
 * Coerce an arbitrary action body from the UI into a boolean-ish value for
 * advanced checkboxes (the UI sends real booleans; this guards string "true").
 */
export function asBool(value) {
  return value === true || value === 'true' || value === 1;
}
