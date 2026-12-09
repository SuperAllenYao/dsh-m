/**
 * devices.js — persistent device registry ($DSH_HOME/plugin-data/dsh-m-link/devices.json).
 *
 * Stores only what verification needs: the device public key (SPKI DER), a
 * hash of the long-term credential, display metadata and the revocation state.
 * Plaintext credentials never touch disk; a stolen devices.json cannot be used
 * to impersonate a phone (the private key lives in the phone's Secure Enclave,
 * the credential is only a lookup secret and is stored hashed here).
 */

import { createHash, createPublicKey, randomBytes, randomUUID, timingSafeEqual } from 'node:crypto';
import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

/**
 * Device push/notification language (C-2): the phone reports the language its
 * user reads (zh|en). This iteration ships Simplified Chinese and English only;
 * a missing or unknown value falls back to `zh`, which also covers devices
 * registered before the field existed (old records read as zh).
 */
export const DEVICE_LANGUAGES = Object.freeze(['zh', 'en']);

/** Coerce any reported value to a persisted device language (C-2: zh|en). */
export function normalizeDeviceLanguage(value) {
  return value === 'en' ? 'en' : 'zh';
}

/** sha256 fingerprint of an SPKI DER public key, colon-separated hex. */
export function keyFingerprint256(spkiDer) {
  const hex = createHash('sha256').update(spkiDer).digest('hex').toUpperCase();
  return hex.match(/.{2}/g).join(':');
}

/** sha256 fingerprint of an SPKI DER public key, base64url (pin form). */
export function keyPin(spkiDer) {
  return createHash('sha256').update(spkiDer).digest('base64url');
}

/** Normalize a submitted public key to SPKI DER; accepts DER or X9.63 point. */
export function normalizeDevicePublicKey(input) {
  if (typeof input !== 'string' || input.length === 0) throw new Error('device public key missing');
  let bytes;
  try {
    bytes = Buffer.from(input, 'base64url');
  } catch {
    throw new Error('device public key is not base64url');
  }
  if (bytes.length === 0) throw new Error('device public key is empty');
  if (bytes.length === 65 && bytes[0] === 0x04) {
 // Uncompressed X9.63 P-256 point (what SecKeyCopyExternalRepresentation
 // returns for an EC public key): wrap it in a P-256 SPKI header.
    const header = Buffer.from('3059301306072a8648ce3d020106082a8648ce3d030107034200', 'hex');
    bytes = Buffer.concat([header, bytes]);
  } else if (!(bytes[0] === 0x30)) {
    throw new Error('device public key must be a P-256 SPKI DER or an X9.63 uncompressed point');
  }
  const key = createPublicKey({ key: bytes, format: 'der', type: 'spki' });
  if (key.asymmetricKeyType !== 'ec') throw new Error('device public key is not an EC key');
  if (key.asymmetricKeyDetails?.namedCurve !== 'prime256v1') throw new Error('device public key is not P-256');
  return bytes;
}

function sha256(value) {
  return createHash('sha256').update(value).digest('base64url');
}

/**
 * 设备公钥的持久化形式（SPKI DER base64url）；接受 Buffer 或已是 base64url 的字符串。
 * 调用方：findActiveByPublicKey / findRevokedByPublicKey。真值：devices.json devices[].publicKey。
 */
function publicKeyToString(publicKey) {
  if (Buffer.isBuffer(publicKey)) return publicKey.toString('base64url');
  if (typeof publicKey === 'string' && publicKey.length > 0) return publicKey;
  return undefined;
}

/**
 * Serialize exactly the durable device fields.
 *
 * The in-memory device object carries runtime state added by the link server
 * (idleTimer, peer, downstream WebSocket). idleTimer is a Node Timeout with
 * circular _idlePrev/_idleNext links, so JSON.stringify(device) throws
 * "Converting circular structure to JSON" — that is the M1 regression the iOS
 * E2E hit as /auth/verify 500. Never serialize the live object: only the
 * whitelisted fields below reach disk.
 */
export function toPersistedDevice(device) {
  const record = {
    deviceId: device.deviceId,
    name: device.name,
    publicKey: device.publicKey,
    keyId: device.keyId,
    platform: device.platform,
    credentialHash: device.credentialHash,
    createdAt: device.createdAt,
    lastSeenAt: device.lastSeenAt,
    lastIp: device.lastIp,
    language: normalizeDeviceLanguage(device.language),
  };
  if (device.revokedAt !== undefined) {
    record.revokedAt = device.revokedAt;
    record.revokedReason = device.revokedReason;
  }
  if (device.pushToken !== undefined) {
    record.pushToken = device.pushToken;
    record.pushEnvironment = device.pushEnvironment;
  }
  return record;
}

/**
 * Serialize one desktop notice (same lenient shape as load() accepts).
 *
 * 调用方：DeviceStore.save()。真值：devices.json 顶层 `notices[]`。
 */
function toPersistedNotice(notice) {
  const record = { kind: notice.kind, at: notice.at };
  if (notice.kind === 'rejected') {
    if (typeof notice.name === 'string') record.name = notice.name;
    if (typeof notice.platform === 'string') record.platform = notice.platform;
    record.count = notice.count;
  } else {
    if (typeof notice.keptDeviceId === 'string') record.keptDeviceId = notice.keptDeviceId;
    if (Array.isArray(notice.revokedDeviceIds)) record.revokedDeviceIds = notice.revokedDeviceIds;
  }
  return record;
}

/** 桌面提示的合法类别（DD-11）：被拒的其它手机 / 升级整理说明。 */
const NOTICE_KINDS = new Set(['rejected', 'migration']);

/** Persisted device registry. */
export class DeviceStore {
 /** @param {{dir: string, hostId: string, log?: (message: string) => void}} options */
  constructor({ dir, hostId, log = () => {} }) {
    this.dir = dir;
    this.file = join(dir, 'devices.json');
    this.hostId = hostId;
    this.log = log;
    this.devices = new Map();
    // 桌面提示（DD-11）：内存真值，save() 时写回 devices.json 顶层 notices[]。
    this.notices = [];
    this.loaded = false;
  }

  load() {
    mkdirSync(this.dir, { recursive: true });
    if (!existsSync(this.file)) {
      this.loaded = true;
      return this;
    }
    let parsed;
    try {
      parsed = JSON.parse(readFileSync(this.file, 'utf8'));
    } catch (error) {
      const backup = this.file + '.corrupt-' + Date.now();
      try {
        renameSync(this.file, backup);
      } catch {
 /* best effort */
      }
      this.log('devices.json is corrupt (' + String(error?.message ?? error) + '); moved to ' + backup + ' and starting empty (all devices must re-pair)');
      this.loaded = true;
      return this;
    }
    // 桌面提示（DD-11 / BASIS-13）：可选顶层 notices[]，宽松加载——缺字段、旧文件、
    // 非法元素一律跳过；真值仍是本文件，旧插件加载器会忽略该字段（BASIS-39）。
    this.notices = [];
    if (Array.isArray(parsed.notices)) {
      for (const raw of parsed.notices) {
        if (raw === null || typeof raw !== 'object' || !NOTICE_KINDS.has(raw.kind)) continue;
        const notice = { kind: raw.kind, at: Number.isFinite(raw.at) ? raw.at : Date.now() };
        if (raw.kind === 'rejected') {
          if (typeof raw.name === 'string') notice.name = raw.name;
          if (typeof raw.platform === 'string') notice.platform = raw.platform;
          notice.count = Number.isFinite(raw.count) && raw.count > 0 ? Math.floor(raw.count) : 1;
        } else {
          if (typeof raw.keptDeviceId === 'string') notice.keptDeviceId = raw.keptDeviceId;
          if (Array.isArray(raw.revokedDeviceIds)) {
            notice.revokedDeviceIds = raw.revokedDeviceIds.filter((id) => typeof id === 'string');
          }
        }
        this.notices.push(notice);
      }
    }
    if (!Array.isArray(parsed.devices)) {
      this.log('devices.json has no devices array; ignoring');
      this.loaded = true;
      return this;
    }
    for (const raw of parsed.devices) {
      if (typeof raw?.deviceId !== 'string' || typeof raw?.publicKey !== 'string') continue;
      const device = {
        deviceId: raw.deviceId,
        name: typeof raw.name === 'string' ? raw.name : 'iOS device',
        publicKey: raw.publicKey,
        keyId: typeof raw.keyId === 'string' ? raw.keyId : keyPin(Buffer.from(raw.publicKey, 'base64url')),
        platform: typeof raw.platform === 'string' ? raw.platform : undefined,
        credentialHash: typeof raw.credentialHash === 'string' ? raw.credentialHash : undefined,
        createdAt: Number.isFinite(raw.createdAt) ? raw.createdAt : Date.now(),
        lastSeenAt: Number.isFinite(raw.lastSeenAt) ? raw.lastSeenAt : Date.now(),
        lastIp: typeof raw.lastIp === 'string' ? raw.lastIp : undefined,
        revokedAt: Number.isFinite(raw.revokedAt) ? raw.revokedAt : undefined,
        revokedReason: typeof raw.revokedReason === 'string' ? raw.revokedReason : undefined,
        pushToken: typeof raw.pushToken === 'string' ? raw.pushToken : undefined,
        pushEnvironment: typeof raw.pushEnvironment === 'string' ? raw.pushEnvironment : undefined,
        // C-2: records written before the field existed (or by an old App that
        // never reports it) are read as zh; the next report rewrites the value.
        language: normalizeDeviceLanguage(raw.language),
      };
      this.devices.set(device.deviceId, device);
    }
    this.loaded = true;
    return this;
  }

  size() {
    return this.devices.size;
  }

  active() {
    return [...this.devices.values()].filter((device) => device.revokedAt === undefined);
  }

  get(deviceId) {
    return this.devices.get(deviceId);
  }

 /** Persist atomically (tmp + rename), never world-readable. */
  save() {
    mkdirSync(this.dir, { recursive: true });
    const payload = {
      version: 1,
      hostId: this.hostId,
      updatedAt: new Date().toISOString(),
 // Whitelist only: runtime fields (idleTimer/peer/downstream) must never
 // reach the file, and idleTimer is not even JSON-serializable.
      devices: [...this.devices.values()].map(toPersistedDevice),
 // notices 只在有内容时写入：未触发过提示的安装保持与旧版字节相同的文件，
 // 旧插件 / 旧 App 完全不受影响（DD-15）。
      ...(this.notices.length > 0 ? { notices: this.notices.map(toPersistedNotice) } : {}),
    };
    const tmp = this.file + '.tmp-' + randomBytes(4).toString('hex');
    writeFileSync(tmp, JSON.stringify(payload, null, 2) + '\n', { mode: 0o600 });
    renameSync(tmp, this.file);
  }

 /**
 * Register a freshly paired device.
 * @param {{deviceId?: string, name: string, publicKey: Buffer, platform?: string, credential: string, ip?: string}} input
 */
  create({ deviceId = randomUUID(), name, publicKey, platform, credential, ip }) {
    const device = {
      deviceId,
      name,
      publicKey: publicKey.toString('base64url'),
      keyId: keyPin(publicKey),
      platform,
      credentialHash: sha256(credential),
      createdAt: Date.now(),
      lastSeenAt: Date.now(),
      lastIp: ip,
      revokedAt: undefined,
      revokedReason: undefined,
      pushToken: undefined,
      pushEnvironment: undefined,
      language: normalizeDeviceLanguage(undefined),
    };
    this.devices.set(deviceId, device);
    this.save();
    return device;
  }

 /** Look up an active device by its long-term credential (compared by hash). */
  findByCredential(credential) {
    if (typeof credential !== 'string' || credential.length === 0) return undefined;
    const hash = sha256(credential);
    for (const device of this.devices.values()) {
      if (typeof device.credentialHash !== 'string') continue;
      const left = Buffer.from(device.credentialHash);
      const right = Buffer.from(hash);
      if (left.length === right.length && timingSafeEqual(left, right)) return device;
    }
    return undefined;
  }

  /**
   * active 设备里公钥相同的那一台（DD-11 分支①：认得出的手机重新配对）。
   * 调用方：LinkServer.completeRedeem。真值：内存设备表（= devices.json devices[]）。
   * 「认得出」= 设备身份公钥（SPKI DER base64url）逐字相同；deviceId 每次配对随机，不能用它。
   */
  findActiveByPublicKey(publicKey) {
    const key = publicKeyToString(publicKey);
    if (key === undefined) return undefined;
    return this.active().find((device) => device.publicKey === key);
  }

  /**
   * 已撤销记录里公钥相同、最近活跃的那一台（DD-11 分支③：active 为空时复活）。
   * 调用方：LinkServer.completeRedeem。真值：内存设备表里 revokedAt 已设置的记录。
   * 多条同公钥的已撤销记录（旧版残留）只返回 lastSeenAt 最大的一条，其余保持已撤销。
   */
  findRevokedByPublicKey(publicKey) {
    const key = publicKeyToString(publicKey);
    if (key === undefined) return undefined;
    let best;
    for (const device of this.devices.values()) {
      if (device.revokedAt === undefined || device.publicKey !== key) continue;
      if (best === undefined || (device.lastSeenAt ?? 0) > (best.lastSeenAt ?? 0)) best = device;
    }
    return best;
  }

  /**
   * 在既有记录上落一次配对（DD-11 分支①/③）：换新凭据、刷新名称 / 平台 / 活跃时间，
   * 已撤销的清掉 revokedAt。返回被覆盖字段的快照，供上游连接失败时 restoreRedemption 回滚。
   * 调用方：LinkServer.completeRedeem。真值：devices.json 该设备记录。
   */
  applyRedemption(device, { credential, ip, name, platform }) {
    const snapshot = {
      credentialHash: device.credentialHash,
      lastSeenAt: device.lastSeenAt,
      lastIp: device.lastIp,
      name: device.name,
      platform: device.platform,
      revokedAt: device.revokedAt,
      revokedReason: device.revokedReason,
    };
    device.credentialHash = sha256(credential);
    device.lastSeenAt = Date.now();
    if (typeof ip === 'string' && ip.length > 0) device.lastIp = ip;
    if (typeof name === 'string' && name.length > 0) device.name = name;
    if (typeof platform === 'string' && platform.length > 0) device.platform = platform;
    device.revokedAt = undefined;
    device.revokedReason = undefined;
    this.save();
    return snapshot;
  }

  /** 撤销 applyRedemption 的字段改动（配对上游连接失败时调用）；真值同上。 */
  restoreRedemption(device, snapshot) {
    Object.assign(device, snapshot);
    this.save();
  }

  /** 桌面提示列表（status 下发用）；返回副本，调用方改不到真值。 */
  noticesList() {
    return this.notices.map((notice) => ({ ...notice, ...(Array.isArray(notice.revokedDeviceIds) ? { revokedDeviceIds: [...notice.revokedDeviceIds] } : {}) }));
  }

  /**
   * 记一次「已拒绝一台其它手机的配对尝试」（DD-11 / AC-26）。
   * 调用方：LinkServer.completeRedeem 分支②。真值：devices.json notices[] 里 kind=rejected 的元素。
   * 同类只保留一个元素：已有未确认的 rejected 时只更新时间 / 名称 / 平台并 count += 1。
   */
  recordRejectedNotice({ name, platform } = {}) {
    const now = Date.now();
    const existing = this.notices.find((notice) => notice.kind === 'rejected');
    if (existing !== undefined) {
      existing.at = now;
      if (typeof name === 'string' && name.length > 0) existing.name = name;
      if (typeof platform === 'string' && platform.length > 0) existing.platform = platform;
      existing.count = (Number.isFinite(existing.count) ? existing.count : 1) + 1;
    } else {
      this.notices.push({
        kind: 'rejected',
        at: now,
        ...(typeof name === 'string' && name.length > 0 ? { name } : {}),
        ...(typeof platform === 'string' && platform.length > 0 ? { platform } : {}),
        count: 1,
      });
    }
    this.save();
  }

  /**
   * 记一次升级整理说明（DD-11 / AC-27）：保留了哪台、哪几台失效。
   * 调用方：LinkServer.dedupeActiveDevicesAtStartup。真值：notices[] 里 kind=migration 的元素。
   * 同类只保留一个元素：已有未确认的 migration 时并入（失效列表取并集、保留最近一次的 keptDeviceId）。
   */
  recordMigrationNotice({ keptDeviceId, revokedDeviceIds = [] } = {}) {
    const now = Date.now();
    const existing = this.notices.find((notice) => notice.kind === 'migration');
    const revoked = revokedDeviceIds.filter((id) => typeof id === 'string');
    if (existing !== undefined) {
      existing.at = now;
      if (typeof keptDeviceId === 'string') existing.keptDeviceId = keptDeviceId;
      existing.revokedDeviceIds = [...new Set([...(existing.revokedDeviceIds ?? []), ...revoked])];
    } else {
      this.notices.push({
        kind: 'migration',
        at: now,
        ...(typeof keptDeviceId === 'string' ? { keptDeviceId } : {}),
        revokedDeviceIds: revoked,
      });
    }
    this.save();
  }

  /**
   * 桌面端「知道了」：移除指定 kind 的全部提示（DD-11 / DEC-21）。
   * 调用方：LinkServer admin 动作 notices.ack。真值：devices.json notices[]。
   * 返回移除的条数；提示不自动过期，只有这里会删。
   */
  removeNotices(kind) {
    const before = this.notices.length;
    this.notices = this.notices.filter((notice) => notice.kind !== kind);
    const removed = before - this.notices.length;
    if (removed > 0) this.save();
    return removed;
  }

  touch(device, ip) {
    device.lastSeenAt = Date.now();
    if (typeof ip === 'string' && ip.length > 0) device.lastIp = ip;
    this.save();
  }

 /** Remove a device record entirely (used when pairing cannot finish). */
  remove(deviceId) {
    const existed = this.devices.delete(deviceId);
    if (existed) this.save();
    return existed;
  }

 /** Mark one device revoked; returns the updated record or undefined. */
  revoke(deviceId, reason) {
    const device = this.devices.get(deviceId);
    if (device === undefined) return undefined;
    if (device.revokedAt !== undefined) return device;
    device.revokedAt = Date.now();
    device.revokedReason = reason;
    this.save();
    return device;
  }

  revokeAll(reason) {
    const revoked = [];
    for (const device of this.devices.values()) {
      if (device.revokedAt !== undefined) continue;
      device.revokedAt = Date.now();
      device.revokedReason = reason;
      revoked.push(device);
    }
    if (revoked.length > 0) this.save();
    return revoked;
  }

 /** Attach/remove the APNs device token for a paired phone. */
  setPushToken(deviceId, token, environment, language) {
    const device = this.devices.get(deviceId);
    if (device === undefined) return undefined;
    // C-2: language is optional and independent of the token; an old App that
    // does not send it leaves the stored value untouched (loaded default: zh).
    if (language !== undefined) device.language = normalizeDeviceLanguage(language);
    if (typeof token === 'string' && token.length > 0) {
      device.pushToken = token;
      device.pushEnvironment = environment;
    } else {
      device.pushToken = undefined;
      device.pushEnvironment = undefined;
    }
    this.save();
    return device;
  }

 /** Public projection for the admin UI (never exposes credential hashes). */
  publicList() {
    return [...this.devices.values()].map((device) => ({
      deviceId: device.deviceId,
      name: device.name,
      platform: device.platform,
      keyId: device.keyId,
      createdAt: device.createdAt,
      lastSeenAt: device.lastSeenAt,
      lastIp: device.lastIp,
      revoked: device.revokedAt !== undefined,
      revokedAt: device.revokedAt,
      revokedReason: device.revokedReason,
      hasPushToken: device.pushToken !== undefined,
      language: normalizeDeviceLanguage(device.language),
 // Only a short fingerprint ever leaves the store; the raw APNs token is
 // needed for delivery and stays in devices.json (0600) alone.
      pushTokenFingerprint: device.pushToken === undefined ? undefined : createHash('sha256').update(device.pushToken).digest('hex').slice(0, 10),
    }));
  }
}