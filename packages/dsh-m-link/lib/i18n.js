/**
 * i18n.js — server-side text dictionary for dsh-m-link (DD-12 / DD-13).
 *
 * One registration point per surface:
 * - App UI: `Localizable.xcstrings` (owned by the iOS app);
 * - desktop panel: `ctx.locale.register('dsh-m-link', {zh, en})` (client.js);
 * - this module: **server-owned text** — push bodies/titles, the network-log
 *   export summary, admin/APNs-test copy and the one-click deploy text
 *   (`tr()` + `DEPLOY_TEXT` below: deploy validation errors, step titles,
 *   streamed log lines, results and error hints).
 *
 * Language sources:
 * - desktop panel requests: `x-dshm-lang` header (C-3), missing/invalid -> `zh`;
 * - device pushes: the device record's persisted `language` (C-2), missing or
 *   invalid -> `zh` (old devices / old app builds).
 *
 * Never translate user data (session titles, host names, device names, tool
 * names, audit event names) and never translate DSH pass-through output
 * (model text, tool output, external command logs).
 */

/** Request header carrying the desktop/client language (C-3). */
export const SERVER_LANG_HEADER = 'x-dshm-lang';

/** Fallback language for every surface (DD-13: 服务端词典默认 zh). */
export const DEFAULT_LANG = 'zh';

/** Languages this dictionary ships today; add a table + register it here. */
export const SUPPORTED_LANGS = Object.freeze(['zh', 'en']);

/**
 * Normalize an incoming language value (`zh`/`en`, plus locale variants such as
 * `en-US`/`zh-Hans`) to a supported dictionary key. Missing/unknown -> `zh`.
 *
 * @param {unknown} value
 * @returns {'zh'|'en'}
 */
export function normalizeLang(value) {
  if (typeof value !== 'string') return DEFAULT_LANG;
  const tag = value.trim().toLowerCase();
  if (tag.length === 0) return DEFAULT_LANG;
  if (tag === 'en' || tag.startsWith('en-') || tag.startsWith('en_')) return 'en';
  if (tag === 'zh' || tag.startsWith('zh-') || tag.startsWith('zh_')) return 'zh';
  return DEFAULT_LANG;
}

/**
 * Dictionary tables. Keys are grouped by surface; `{name}` placeholders are
 * replaced by {@link t}. Keep terminology aligned with the shared glossary
 * (C-5): 会话=Session、审批=Approval、作答=Answer.
 */
const DICT = {
  zh: {
    // ---- push (title fallbacks are UI copy; a real session title is user data)
    'push.title.unnamed': '未命名会话',
    'push.title.blank': '新会话',
    'push.approval.body': '等待审批：{toolName}',
    'push.approval.unknownTool': '未知工具',
    'push.question.body.one': '等待作答 1 个问题',
    'push.question.body.other': '等待作答 {count} 个问题',
    'push.question.body.unknown': '等待作答',
    'push.turnEnd.body': '回合结束',
    'push.failure.body': '回合失败',

    // ---- network-log export summary (AC-18: labels translated, data verbatim)
    'netlog.title': 'DSH-m 网络连接日志导出（Mac 插件）',
    'netlog.generatedAt': '生成时间: {time}',
    'netlog.pluginVersion': '插件版本: {version}',
    'netlog.node': 'Node: {version}',
    'netlog.system': '系统: {platform} {release} ({arch})',
    'netlog.hostName': '主机名: {name}',
    'netlog.hostId': '主机 ID: {id}',
    'netlog.auditFiles': '审计文件:',
    'netlog.auditFile': '- {name}: {bytes} 字节, {events} 事件',
    'netlog.devices': '设备: 总数 {total}，活跃 {active}',
    'netlog.topEvents': '事件计数 Top:',
    'netlog.noEvents': '- （无可解析事件）',
    'netlog.recent': '最近 {count} 条（ts / event / traceId）:',
    'netlog.privacy1': '隐私说明: 仅本机生成、不上传；不含会话正文、token、nonce、签名或 cookie。',
    'netlog.privacy2': '本文件用于协助排查两端连接问题；跨端对账请按同一 traceId 匹配手机日志。',

    // ---- admin APNs test pushes (desktop panel copy)
    'apnsTest.default.title': 'DSH 测试通知',
    'apnsTest.default.body': '如果你看到这条通知，APNs 配置可用。',
    'apnsTest.approval.body': '等待审批：bash（测试通知）',
    'apnsTest.question.body': '等待作答 2 个问题（测试通知）',
    'apnsTest.probe.title': 'DSH-m APNs 探针',
    'apnsTest.probe.body': '这是一条 dummy token 探针通知。',
  },
  en: {
    'push.title.unnamed': 'Untitled session',
    'push.title.blank': 'New session',
    'push.approval.body': 'Waiting for approval: {toolName}',
    'push.approval.unknownTool': 'unknown tool',
    'push.question.body.one': 'Answer needed: 1 question',
    'push.question.body.other': 'Answer needed: {count} questions',
    'push.question.body.unknown': 'Waiting for an answer',
    'push.turnEnd.body': 'Turn ended',
    'push.failure.body': 'Turn failed',

    'netlog.title': 'DSH-m network connection log export (Mac plugin)',
    'netlog.generatedAt': 'Generated at: {time}',
    'netlog.pluginVersion': 'Plugin version: {version}',
    'netlog.node': 'Node: {version}',
    'netlog.system': 'System: {platform} {release} ({arch})',
    'netlog.hostName': 'Host name: {name}',
    'netlog.hostId': 'Host ID: {id}',
    'netlog.auditFiles': 'Audit files:',
    'netlog.auditFile': '- {name}: {bytes} bytes, {events} events',
    'netlog.devices': 'Devices: total {total}, active {active}',
    'netlog.topEvents': 'Top events:',
    'netlog.noEvents': '- (no parsable events)',
    'netlog.recent': 'Most recent {count} (ts / event / traceId):',
    'netlog.privacy1': 'Privacy: generated locally on this Mac and never uploaded; contains no session bodies, tokens, nonces, signatures or cookies.',
    'netlog.privacy2': 'This file helps troubleshoot connectivity between the app and this Mac; match the same traceId across both ends.',

    'apnsTest.default.title': 'DSH test notification',
    'apnsTest.default.body': 'If you see this notification, APNs is configured correctly.',
    'apnsTest.approval.body': 'Waiting for approval: bash (test notification)',
    'apnsTest.question.body': 'Answer needed: 2 questions (test notification)',
    'apnsTest.probe.title': 'DSH-m APNs probe',
    'apnsTest.probe.body': 'This is a dummy-token probe notification.',
  },
};

/**
 * One dictionary table for a language (falls back to the default table).
 *
 * @param {unknown} lang
 * @returns {Record<string, string>}
 */
export function dictionary(lang) {
  return DICT[normalizeLang(lang)] ?? DICT[DEFAULT_LANG];
}

/**
 * Translate one server-owned key with `{name}` interpolation. Unknown keys fall
 * back to the default language, then to the key itself (never throws, never
 * returns an empty string for a known key).
 *
 * @param {unknown} lang
 * @param {string} key
 * @param {Record<string, unknown>} [params]
 * @returns {string}
 */
export function t(lang, key, params = {}) {
  const table = dictionary(lang);
  const template =
    typeof table[key] === 'string'
      ? table[key]
      : (typeof DICT[DEFAULT_LANG][key] === 'string' ? DICT[DEFAULT_LANG][key] : key);
  return template.replace(/\{(\w+)\}/g, (match, name) => {
    const value = params?.[name];
    return value === undefined || value === null ? match : String(value);
  });
}

/**
 * Deploy (one-click relay install) server-owned copy.
 *
 * The deploy modules (`lib/deploy/**`) own the text users see while a remote
 * install runs: form validation errors, step titles, streamed log lines, step
 * results, deploy errors + hints. Every one of those phrases is written in
 * Chinese at the call site (the product's source language) and passed through
 * {@link tr}, which looks the phrase up in this table.
 *
 * Key = the exact Chinese source phrase used in `lib/deploy/**`; `{name}`
 * placeholders are filled by `tr`. Chinese output is the source phrase itself
 * (so `zh` behaviour is unchanged and no second zh table can drift).
 *
 * DD-13: a third language = add one source-phrase table here and teach
 * `normalizeLang` / `SUPPORTED_LANGS` the language tag; no call site changes.
 * Only phrases listed here are translated — external command output
 * (ssh/scp/systemctl/healthz), host names, user names, paths and stable error
 * `code`s are data, never translated.
 */
const DEPLOY_TEXT = {
  en: {
    // ---- deploy step titles (engine.js STEP_DEFINITIONS)
    '预检：SSH 连接与主机指纹': 'Precheck: SSH connection and host fingerprint',
    '探测：系统 / 架构 / 端口 / 已有 relay': 'Discover: OS / architecture / ports / existing relay',
    '规划：端口选择与安装方案': 'Plan: port selection and install plan',
    '上传：relay 二进制与安装脚本（sha256 校验）': 'Upload: relay binary and install script (sha256 verified)',
    '安装：用户 / 目录 / systemd（幂等）': 'Install: user / directories / systemd (idempotent)',
    '自检：外网 healthz + TLS pin': 'Self-check: public healthz + TLS pin',
    '完成：写入本机隧道配置': 'Finish: write this Mac tunnel config',

    // ---- input validation (engine.normalizeInput)
    '缺少部署参数': 'Missing deploy parameters',
    '请填写服务器地址（IP 或域名）': 'Enter the server address (IP or domain)',
    '服务器地址格式不正确：{host}': 'Invalid server address: {host}',
    '只填 IP 或域名，不要带 https:// 或路径。': 'Enter only the IP or domain name — no https:// prefix or path.',
    'SSH 端口必须是 1-65535 的整数': 'SSH port must be an integer from 1 to 65535',
    '登录用户名不合法：{user}': 'Invalid login user name: {user}',
    '请选择认证方式（私钥文件或密码）': 'Choose an authentication method (private key file or password)',
    '私钥文件内容无效': 'Invalid private key file content',
    '请选择 OpenSSH / PEM 私钥文件（id_ed25519、id_rsa 等）。': 'Choose an OpenSSH / PEM private key file (id_ed25519, id_rsa, etc.).',
    '请输入 SSH 密码': 'Enter the SSH password',
    '控制端口必须是 1-65535 的整数（留空自动选择）': 'Control port must be an integer from 1 to 65535 (leave empty to choose automatically)',
    'bridge 端口段格式应为 start-end，例如 30000-30009': 'Bridge port range must be start-end, for example 30000-30009',
    '安装目录必须是绝对路径且不含空格：{dir}': 'Install directory must be an absolute path without spaces: {dir}',
    '未知': 'unknown',

    // ---- run lifecycle / workspace actions (engine.js)
    '已有部署在进行中，请先等待完成或取消': 'A deploy is already running; wait for it to finish or cancel it first',
    '内部错误: {error}': 'Internal error: {error}',
    '没有进行中的部署': 'No deploy is running',
    '部署 id 不匹配': 'Deploy id does not match',
    '当前没有等待确认的主机指纹': 'No host fingerprint is waiting for confirmation',
    '确认的指纹与扫描结果不一致': 'The confirmed fingerprint does not match the scan result',
    '收到取消请求，正在停止后续步骤…': 'Cancel requested; stopping the remaining steps…',
    '部署已取消': 'Deploy cancelled',
    '部署已取消{suffix}': 'Deploy cancelled{suffix}',
    '，正在回滚本次新增资源…': ', rolling back what this attempt created…',
    '部署结束': 'Deploy ended',
    '部署已取消（插件卸载）': 'Deploy cancelled (plugin unloaded)',
    '缺少服务器地址': 'Missing server address',
    '写入上次部署摘要失败: {error}': 'Failed to write the last deploy summary: {error}',
    '当前运行模式不支持运行时激活（headless CLI）；请使用桌面插件或在部署后重载插件/重启 DSH': 'This runtime mode does not support activation (headless CLI); use the desktop plugin, or reload the plugin / restart DSH after deploying',
    '本机还没有部署生成的 tunnel 配置，请先完成一次部署': 'This Mac has no tunnel config from a deploy yet; complete a deploy first',
    '找不到 tunnel secret 文件，无法运行时激活；请重新部署或检查 {file}': 'Tunnel secret file not found; cannot activate at runtime — deploy again or check {file}',
    '运行时激活失败': 'Runtime activation failed',

    // ---- precheck (engine.stepPrecheck)
    'dry-run 完成：预检与规划通过，未对服务器做任何修改': 'Dry run complete: precheck and planning passed; the server was not modified',
    '✅ 部署完成：App 服务器配置已生成，本机 tunnel 配置已写入（重载插件后启用公网隧道）': '✅ Deploy complete: the App server config was generated and this Mac tunnel config was written (reload the plugin to enable the public tunnel)',
    '连接 {user}@{host}:{port}（认证：{auth}）': 'Connecting to {user}@{host}:{port} (auth: {auth})',
    '密码（仅内存）': 'password (memory only)',
    '私钥文件': 'private key file',
    '服务器主机指纹与上次部署记录不一致': 'Server host fingerprint does not match the previous deploy record',
    '如果服务器刚重装/换过 SSH 主机密钥，请重新发起部署并勾选「信任新指纹」；否则可能存在中间人攻击，请停止。': 'If the server was just reinstalled or its SSH host key changed, start the deploy again and tick "Trust new fingerprint"; otherwise this may be a man-in-the-middle attack — stop.',
    '记录指纹: {known} / 本次指纹: {current}': 'Recorded fingerprint: {known} / current fingerprint: {current}',
    '主机指纹已信任: {fingerprint}': 'Host fingerprint trusted: {fingerprint}',
    '首次连接该服务器：请核对主机指纹后确认（{fingerprint}）': 'First connection to this server: verify the host fingerprint, then confirm ({fingerprint})',
    '已把主机指纹写入插件私有 known_hosts（未改动 ~/.ssh/known_hosts）': 'Wrote the host fingerprint to the plugin-private known_hosts (your ~/.ssh/known_hosts was not touched)',
    'SSH 连通性/认证检查': 'SSH connectivity/auth check',
    'SSH 认证检查': 'SSH auth check',
    'SSH 认证成功（{identity}）': 'SSH auth succeeded ({identity})',
    '指纹 {fingerprint}': 'Fingerprint {fingerprint}',
    '等待主机指纹确认超时（5 分钟）': 'Timed out waiting for host fingerprint confirmation (5 minutes)',
    '重新发起部署并确认服务器主机指纹。': 'Start the deploy again and confirm the server host fingerprint.',

    // ---- discover / plan (engine.stepDiscover, stepPlan, describe*)
    '读取服务器系统信息（只读，不会修改任何服务）': 'Reading server system information (read-only; no service is modified)',
    '预检：系统/端口/已有服务': 'Precheck: OS / ports / existing services',
    '预检': 'Precheck',
    '系统: {os} · 架构 {arch} · 内存 {memory}MB · 磁盘可用 {disk}MB': 'System: {os} · architecture {arch} · memory {memory}MB · disk available {disk}MB',
    '发现: {relay}': 'Found: {relay}',
    '非破坏性基线快照': 'Non-destructive baseline snapshot',
    '非破坏性基线已记录：{summary}': 'Non-destructive baseline recorded: {summary}',
    '非破坏性基线快照失败（退出码 {code}），完成步将无法对比': 'Non-destructive baseline snapshot failed (exit code {code}); the finish step cannot compare',
    '方案: {plan}': 'Plan: {plan}',
    '未发现中转服务 → 全新部署': 'No relay found → fresh deployment',
    '运行中': 'running',
    '未运行': 'not running',
    '版本未知': 'version unknown',
    '· 已接入 {count} 台 Mac': ' (connected Macs: {count})',
    '发现现有中转服务 {version}（{state}）{online}': 'Found an existing relay {version} ({state}){online}',
    '{detail} · 控制端口 {port} · bridge {bridge}': '{detail} · control port {port} · bridge {bridge}',
    ' · 控制端口 {port} · bridge {bridge}': ' · control port {port} · bridge {bridge}',
    ' · 二进制 {target} ({sha}…)': ' · binary {target} ({sha}…)',
    '全新部署': 'Fresh deployment',
    '本机 v{version} 较新 → 升级服务器（服务会重启，已接入的 Mac 会短暂重连）': 'This Mac (v{version}) is newer → upgrade the server (the service restarts; connected Macs reconnect briefly)',
    '服务器版本更新，保持不动 · 本机直接接入': 'Server version is newer; leave it unchanged · connect this Mac directly',
    '本机直接接入现有服务，不改动服务器': 'Connect this Mac directly to the existing service; server untouched',
    '更新对外地址 {from} → {to}（重新生成证书与 secret，relay 会重启）': 'Public address update {from} → {to} (regenerates the certificate and secret; relay restarts)',
    '全新部署 · 控制端口 {port} · bridge {bridge}': 'Fresh deployment · control port {port} · bridge {bridge}',
    '架构 linux-{arch}': 'Architecture linux-{arch}',

    // ---- upload / install (engine.stepUpload, stepInstall, installStepDetail)
    '服务器版本更新，无需上传': 'Server version is newer; no upload needed',
    '版本一致，无需上传': 'Versions match; no upload needed',
    '跳过 · {reason}': 'Skipped · {reason}',
    '跳过上传：{reason}，服务器上的文件不改动': 'Skipped upload: {reason}; files on the server are unchanged',
    '上传 relay 二进制（{size}KB）与安装脚本到 {dir}': 'Uploading relay binary ({size}KB) and install script to {dir}',
    '中转服务 v{version} 已上传 · sha256 校验通过': 'Relay v{version} uploaded · sha256 verified',
    '更新对外地址：重新生成 relay 证书与 secret（pin 变化，所有手机需重新扫码服务器配置，其它 Mac 需更新配置）': 'Public address update: regenerate the relay certificate and secret (the pin changes; every phone must scan the server config again and other Macs must update their config)',
    '沿用服务器上更新的 relay 二进制（不降级）': 'Reuse the newer relay binary on the server (no downgrade)',
    '服务器版本更新：沿用服务器上的二进制，不降级': 'Server version is newer: reusing the server binary, no downgrade',
    '服务器端安装脚本执行失败（退出码 {code}）': 'Server-side install script failed (exit code {code})',
    '安装脚本会回滚本次新建的资源；查看下方安装日志定位原因（端口占用/权限/磁盘）。': 'The install script rolls back what this attempt created; check the install log below (port in use / permissions / disk).',
    '安装完成: mode={mode} action={action} restarted={restarted} version={version}': 'Install complete: mode={mode} action={action} restarted={restarted} version={version}',
    '读取服务器上的 relay secret': 'Read the relay secret from the server',
    '无法从服务器读取 relay secret，无法生成本机隧道配置': 'Cannot read the relay secret from the server; cannot build this Mac tunnel config',
    '确认 /var/lib/dshm-relay/relay.secret 存在且 root 可读。': 'Make sure /var/lib/dshm-relay/relay.secret exists and is readable by root.',
    '安装摘要缺少证书 pin': 'Install summary has no certificate pin',
    '对外地址已更新为 {host} · relay 已重启': 'Public address updated to {host} · relay restarted',
    '安装完成 · relay v{version}{restart}': 'Install complete · relay v{version}{restart}',
    ' · 已重启（其它 Mac 自动重连）': ' · restarted (other Macs reconnect automatically)',
    ' · 未重启': ' · not restarted',
    ' · 已启动': ' · started',
    '跳过 · 不改动服务器': 'Skipped · server untouched',
    '跳过安装：{reason}，不上传、不安装、不重启，读取现有接入信息': 'Skipped install: {reason}; nothing is uploaded, installed or restarted; reading the existing connection details',
    '服务器版本更新': 'Server version is newer',
    '版本一致': 'Versions match',
    '读取服务器上的证书 pin': 'Read the certificate pin from the server',
    '无法从服务器读取 relay 证书 pin': 'Cannot read the relay certificate pin from the server',
    '确认 dshm-relay doctor 可运行（root / sudo）；查看日志定位原因。': 'Make sure dshm-relay doctor can run (root / sudo); check the log for the cause.',
    'doctor 退出码 {code}': 'doctor exit code {code}',
    '；stderr: {stderr}': '; stderr: {stderr}',

    // ---- address update / restore (engine.snapshotForAddressUpdate etc.)
    '读取当前 relay 证书 pin（更新前）': 'Read the current relay certificate pin (before the update)',
    'doctor 未输出证书 pin（退出码 {code}）；恢复后无法复核原地址': 'doctor printed no certificate pin (exit code {code}); the old address cannot be re-verified after a restore',
    'dshm-relay doctor 退出码 {code}（relay 运行中时端口探测必然失败），证书 pin 已从输出读取': 'dshm-relay doctor exited with code {code} (port probes always fail while the relay runs); the certificate pin was read from its output',
    '更新前快照 → {dir}（0700，仅 root）': 'Pre-update snapshot → {dir} (0700, root only)',
    '快照 relay.yaml / 证书 / 私钥 / secret': 'Snapshot relay.yaml / certificate / key / secret',
    '更新对外地址前无法完成快照，服务器未被改动': 'Cannot snapshot before the public address update; the server was not modified',
    '确认服务器有 /var/backups 可写且 root 可读 relay 配置目录；处理后重试「更新对外地址」。': 'Make sure /var/backups is writable and root can read the relay config directory; then retry the public address update.',
    '快照完成：{files}（原本不存在：{missing}）': 'Snapshot complete: {files} (did not exist before: {missing})',
    '快照完成：{files}': 'Snapshot complete: {files}',
    '安装脚本已重启 dshm-relay，无需再次重启': 'The install script already restarted dshm-relay; no second restart needed',
    '重启 dshm-relay 使新对外地址 {host} 生效…': 'Restarting dshm-relay so the new public address {host} takes effect…',
    '重启 dshm-relay（更新对外地址）': 'Restart dshm-relay (public address update)',
    'relay 重启后未通过本机健康检查（新对外地址）': 'relay did not pass the local health check after restart (new public address)',
    '引擎将按快照恢复原地址；查看 journalctl -u dshm-relay 定位原因。': 'The engine will restore the old address from the snapshot; check journalctl -u dshm-relay for the cause.',
    'dshm-relay 已重启，本机 healthz 通过': 'dshm-relay restarted; local healthz passed',
    '更新对外地址失败 → 按快照恢复原地址 {from}（{dir}）': 'The public address update failed → restoring the old address {from} from the snapshot ({dir})',
    '按快照恢复 relay.yaml / 证书 / 私钥 / secret': 'Restore relay.yaml / certificate / key / secret from the snapshot',
    '恢复未完成：{files}；快照保留在 {dir}，不自动重试': 'Restore incomplete: {files}; the snapshot is kept at {dir} and is not retried automatically',
    '恢复未完成：恢复命令退出码 {code}；快照保留在 {dir}，不自动重试': 'Restore incomplete: restore command exit code {code}; the snapshot is kept at {dir} and is not retried automatically',
    '快照已逐文件恢复：{files}': 'Snapshot restored file by file: {files}',
    '（移除）': ' (removed)',
    '已清理数据目录残留的暂存 relay.yaml（新地址，未落地）': 'Removed the stale staged relay.yaml (new address, never applied) from the data dir',
    '恢复后重启 dshm-relay': 'Restart dshm-relay after the restore',
    '文件已恢复但 dshm-relay 未能以原配置重启；快照保留在 {dir}，不自动重试': 'Files were restored but dshm-relay did not restart with the old config; the snapshot is kept at {dir} and is not retried automatically',
    'dshm-relay 已按原配置重启': 'dshm-relay restarted with the old config',
    '原地址 {from} 复核通过（外网 healthz + TLS pin）': 'Old address {from} re-verified (public healthz + TLS pin)',
    '原地址 {from} 复核未通过（{error}）；服务器文件已按快照恢复': 'Old address {from} re-verification failed ({error}); server files were restored from the snapshot',
    '原地址复核异常: {error}；服务器文件已按快照恢复': 'Old address re-verification error: {error}; server files were restored from the snapshot',
    '原地址保持可用：服务器已回到更新前状态{detail}': 'Old address still works: the server is back to its pre-update state{detail}',
    '（4 个文件与快照一致，已复核原地址 {from}）': ' (all 4 files match the snapshot; old address {from} re-verified)',

    // ---- verify / finalize (engine.stepVerify, stepFinalize, addressNotePointer)
    '从 Mac 侧验证公网可达性：TCP {host}:{port} → TLS pin → /healthz': 'Verifying public reachability from this Mac: TCP {host}:{port} → TLS pin → /healthz',
    '外网自检失败': 'Public self-check failed',
    '外网 healthz 通过: {health}': 'Public healthz passed: {health}',
    'TLS pin 校验通过: {pin}': 'TLS pin verified: {pin}',
    '新对外地址 {host} 可达 · TLS pin 校验通过': 'New public address {host} reachable · TLS pin verified',
    '服务器上的服务未改动 · 已读取接入信息': 'Service on the server unchanged · connection details read',
    '外网 healthz + TLS pin ok': 'Public healthz + TLS pin ok',
    '本次自检的是服务器对外地址 {host}:{port}（你填的是 {typed}）。若服务器地址确实已变为 {typed}，请使用「更新对外地址」': 'This check probed the public address on the server {host}:{port} (you entered {typed}). If the server address really changed to {typed}, use "Update the public address"',
    '{pointer}；若没变，按此排查：{hint}': '{pointer}; if it did not change, troubleshoot as follows: {hint}',
    '{pointer}。': '{pointer}.',
    '非破坏性对比快照': 'Non-destructive comparison snapshot',
    '非破坏性对比发现差异：{diff}': 'Non-destructive comparison found differences: {diff}',
    '非破坏性对比通过：既有 systemd 服务 / 端口 / /etc 条目未变化（{summary}）': 'Non-destructive comparison passed: existing systemd services / ports / /etc entries unchanged ({summary})',
    '非破坏性对比快照失败（退出码 {code}），本次无法证明未改动其它服务': 'Non-destructive comparison snapshot failed (exit code {code}); cannot prove other services were untouched',
    '运行时激活隧道（无需重载插件）…': 'Activating the tunnel at runtime (no plugin reload needed)…',
    ' (bridge 端口 {port})': ' (bridge port {port})',
    '（配置未变化，未重连）': ' (config unchanged; not reconnected)',
    '运行时隧道已就绪: {origin}{bridge}{note}': 'Runtime tunnel ready: {origin}{bridge}{note}',
    '无需重载插件：手机可直接扫「服务器配置」二维码配对。': 'No plugin reload needed: phones can scan the App server config QR code to pair.',
    '运行时隧道激活失败: {error}（可点「激活连接」重试；仍失败请重启 DSH）{rolledBack}': 'Runtime tunnel activation failed: {error} (click "Activate connection" to retry; if it still fails, restart DSH){rolledBack}',
    '；已回退到旧隧道配置': '; rolled back to the previous tunnel config',
    '运行时隧道激活异常: {error}（可点「激活连接」重试；仍失败请重启 DSH）': 'Runtime tunnel activation error: {error} (click "Activate connection" to retry; if it still fails, restart DSH)',
    '无运行时隧道接口（headless 模式）：重载插件或重启 DSH 后公网隧道生效。': 'No runtime tunnel API (headless mode): the public tunnel starts after you reload the plugin or restart DSH.',
    'App「服务器配置」（扫码/粘贴）: {config}': 'App server config (scan/paste): {config}',
    '本机 tunnel 配置已写入 {stateFile}，secret 文件 {secretFile}（0600）。': 'This Mac tunnel config written to {stateFile}; secret file {secretFile} (0600).',
    '对外地址已更新为 {host}': 'Public address updated to {host}',
    '已部署新服务 v{version}': 'New relay deployed: v{version}',
    '已升级现有服务到 v{version}': 'Existing relay upgraded to v{version}',
    '已接入现有服务 · 服务器版本更新，未改动': 'Joined the existing relay · server version is newer, unchanged',
    '已接入现有服务 · 服务器零改动': 'Joined the existing relay · zero server changes',
    ' · 当前共 {count} 台 Mac 在线': ' · {count} Mac online',

    // ---- failure / rollback (engine.fail, engine.rollback, addressUpdateResult)
    '恢复未完成：服务器可能停在部分新、部分旧的状态；快照保留在 {dir}，请按快照人工恢复。': 'Restore incomplete: the server may be in a mixed old/new state; the snapshot is kept at {dir} — restore it manually.',
    '部署失败: [{code}] {message}{hint}': 'Deploy failed: [{code}] {message}{hint}',
    '回滚失败: {error}（请人工检查服务器上的 dshm-relay 资源）': 'Rollback failed: {error} (check the dshm-relay resources on the server manually)',
    '更新对外地址失败，且按快照恢复未完成': 'The public address update failed and the snapshot restore did not complete',
    '服务器可能停在部分新、部分旧的状态；快照目录 {dir} 保留在服务器上（仅 root 可读），请按快照人工恢复后再重试。': 'The server may be in a mixed old/new state; the snapshot directory {dir} is kept on the server (root only) — restore it manually, then retry.',
    '原始失败: [{code}] {message}{steps}': 'Original failure: [{code}] {message}{steps}',
    '；恢复步骤: {steps}': '; restore steps: {steps}',
    '[{code}] 恢复未完成 · 快照目录 {dir}': '[{code}] restore incomplete · snapshot directory {dir}',
    '尚未开始安装，无需回滚': 'Installation has not started; no rollback needed',
    '回滚本次新增（只删除本次创建的资源，不动既有服务）': 'Roll back this attempt (remove only what this attempt created; existing services untouched)',
    '回滚完成：本次新增的 unit/文件/用户已清理': 'Rollback complete: the unit/files/user created by this attempt were removed',
    '回滚未完全成功，请查看上方日志': 'Rollback did not fully succeed; check the log above',
    '升级失败：服务器端安装脚本已尝试恢复旧二进制；本次不删除既有配置/证书/secret/state': 'Upgrade failed: the server-side install script tried to restore the previous binary; existing config/certificate/secret/state are not deleted',

    // ---- assets.js (bundled relay binaries)
    'manifest 中没有 {target} 的 relay 二进制；先运行 bash packages/dsh-m-relay/scripts/build-release.sh': 'The manifest has no relay binary for {target}; run bash packages/dsh-m-relay/scripts/build-release.sh first',
    '缺少文件 {path}；先运行 bash packages/dsh-m-relay/scripts/build-release.sh': 'Missing file {path}; run bash packages/dsh-m-relay/scripts/build-release.sh first',
    '二进制校验失败：{path} 的 sha256 {actual} 与清单 {expected} 不一致（重新构建）': 'Binary checksum mismatch: sha256 {actual} of {path} does not match the manifest value {expected} (rebuild)',

    // ---- cli.js (headless runner)
    '[deploy] 服务器主机指纹: {fingerprint} ({keyType})': '[deploy] Server host fingerprint: {fingerprint} ({keyType})',
    '[deploy] 需要确认指纹：重新运行时加 --yes 自动确认（或使用桌面 UI 卡片交互）': '[deploy] Fingerprint confirmation required: rerun with --yes to confirm automatically (or use the desktop UI card)',
    '[deploy] 已确认主机指纹': '[deploy] Host fingerprint confirmed',

    // ---- install.js (bundle upload / installer / rollback labels)
    '写入临时目录 {dir}': 'Create temp directory {dir}',
    '校验远端二进制 sha256': 'Verify remote binary sha256',
    '上传后的 relay 二进制 sha256 与本地清单不一致': 'The uploaded relay binary sha256 does not match the local manifest',
    '网络传输损坏或上传了错误文件；重试部署。': 'The transfer was corrupted or the wrong file was uploaded; retry the deploy.',
    '远端输出: {output}': 'Remote output: {output}',
    '运行服务器端安装脚本': 'Run the server-side install script',
    '读取安装摘要': 'Read the install summary',
    '  (安装摘要含 relay secret，已读入内存，不打印)': '  (the install summary contains the relay secret; read into memory, never printed)',
    '清理远端临时文件': 'Clean up remote temp files',
    '停止并禁用本次创建的 unit': 'Stop and disable the unit created by this attempt',
    '删除本次安装的二进制': 'Delete the binary installed by this attempt',
    '删除本次生成的配置目录': 'Delete the config directory created by this attempt',
    '删除本次生成的数据目录': 'Delete the data directory created by this attempt',
    '删除本次创建的系统用户': 'Delete the system user created by this attempt',
    '回滚: {label}': 'Rollback: {label}',

    // ---- preflight.js (host assessment / plan warnings)
    '{units} 个 systemd 服务 / {ports} 个监听端口 / {etc} 个 /etc 条目 / {root} 个 /root 条目': 'systemd services {units} / listening ports {ports} / /etc entries {etc} / /root entries {root}',
    '服务器上的 dshm-relay 版本未知（极老版本没有 version 命令）：按同版本接入，不改动服务器。': 'The dshm-relay version on the server is unknown (very old builds have no version command): connect as if versions match; server untouched.',
    '目标服务器不是 Linux（检测到 {os}）': 'The target server is not Linux (detected {os})',
    '一键部署只支持 Linux + systemd（已验证 Ubuntu 22.04/24.04）。': 'One-click deploy supports Linux + systemd only (verified on Ubuntu 22.04/24.04).',
    '不支持的 CPU 架构：{arch}': 'Unsupported CPU architecture: {arch}',
    '目前内置 linux-amd64 / linux-arm64 两个版本的 relay 二进制。': 'The plugin currently bundles relay binaries for linux-amd64 and linux-arm64.',
    '插件内缺少 linux-{arch} 的 relay 二进制': 'The plugin is missing the linux-{arch} relay binary',
    '在仓库执行 bash packages/dsh-m-relay/scripts/build-release.sh 后重试。': 'Run bash packages/dsh-m-relay/scripts/build-release.sh in the repo and retry.',
    '服务器没有可用的 systemd': 'The server has no usable systemd',
    '当前只支持 systemd 管理的 Linux 发行版；容器/精简系统请手工部署。': 'Only systemd-managed Linux distributions are supported; deploy manually on containers or minimal systems.',
    '发行版 {distro} 未在验证范围内；只要 systemd + 基础命令可用即可尝试。': 'Distribution {distro} is outside the verified set; as long as systemd and the basic commands work you can try.',
    '登录用户不是 root 且没有免密 sudo 权限': 'The login user is not root and has no passwordless sudo',
    '请使用 root，或给该用户配置 sudo 免密（NOPASSWD）。': 'Use root, or configure passwordless sudo (NOPASSWD) for that user.',
    '服务器内存过小（{memory}MB）': 'Server memory is too small ({memory}MB)',
    'relay 空载约 10–20MB，但建议至少 256MB。': 'The relay uses about 10–20MB idle, but at least 256MB is recommended.',
    '服务器内存 {memory}MB，relay 空载约 10–20MB，可运行但余量偏小。': 'Server memory is {memory}MB; the relay uses about 10–20MB idle, so it runs but with little headroom.',
    '根分区可用空间不足 100MB（当前 {disk}MB）': 'Less than 100MB free on the root partition (currently {disk}MB)',
    '清理磁盘后重试。': 'Free up disk space and retry.',
    '根分区可用空间不足 200MB，建议清理后部署。': 'Less than 200MB free on the root partition; clean up before deploying.',
    '服务器缺少 sha256sum/openssl，无法校验上传的二进制': 'The server lacks sha256sum/openssl; the uploaded binary cannot be verified',
    '安装 coreutils 后重试。': 'Install coreutils and retry.',
    '服务器缺少 curl：本机 healthz 自检将改用 relay 二进制自身的 doctor 命令。': 'The server lacks curl: the local healthz self-check falls back to the relay binary doctor command.',
    '检测到已安装 dshm-relay，但无法读取 /etc/dshm-relay/relay.yaml': 'dshm-relay is installed but /etc/dshm-relay/relay.yaml cannot be read',
    '请用 root 或具备 sudo 的用户重试。': 'Retry with root or a user with sudo.',
    '更新对外地址：{from} → {to}，将重新生成 relay 证书与 secret（pin 变化，所有手机需重新扫码服务器配置，其它 Mac 需更新配置）。': 'Public address update: {from} → {to}; the relay certificate and secret are regenerated (the pin changes; every phone must scan the server config again and other Macs must update their config).',
    '服务器对外地址已经是 {host}，无需更新。': 'The public address on the server is already {host}; no update needed.',
    '你填的是 {input}，服务器对外地址是 {server}': 'You entered {input}; the public address on the server is {server}',
    '{note}：已按服务器对外地址接入，服务器上的服务不改动。若服务器地址确实变了，请使用「更新对外地址」。': '{note}: connecting via the public address on the server; the service on the server is untouched. If the server address really changed, use "Update the public address".',
    '控制端口 {port} 已被其它进程占用，但 dshm-relay 未运行。': 'Control port {port} is in use by another process, but dshm-relay is not running.',
    '检测到已有 dshm-relay（{state}）{online}：更新对外地址会重启 relay。': 'Found an existing dshm-relay ({state}){online}: a public address update restarts the relay.',
    '检测到已有 dshm-relay（{state}）{online}，版本未知：不上传、不安装、不重启，直接接入。': 'Found an existing dshm-relay ({state}){online} with unknown version: nothing is uploaded, installed or restarted; connecting directly.',
    '检测到已有 dshm-relay（{state}）v{version}，与本机版本一致：不上传、不安装、不重启，直接接入。{online}': 'Found an existing dshm-relay ({state}) v{version}, same as this Mac: nothing is uploaded, installed or restarted; connecting directly.{online}',
    '检测到已有 dshm-relay（{state}）v{version}，本机 v{local} 较新：升级服务器（服务会重启，已接入的 Mac 会短暂重连）。{online}': 'Found an existing dshm-relay ({state}) v{version}; this Mac (v{local}) is newer: upgrading the server (the service restarts; connected Macs reconnect briefly).{online}',
    '检测到已有 dshm-relay（{state}）v{version}，比本机（v{local}）新：保持不动，本机直接接入。{online}': 'Found an existing dshm-relay ({state}) v{version}, newer than this Mac (v{local}): leaving it unchanged and connecting this Mac directly.{online}',
    '找不到可用的控制端口（443/8443/9443 及随机高位端口均被占用）': 'No control port is available (443/8443/9443 and random high ports are all in use)',
    '在高级选项里指定一个空闲端口。': 'Specify a free port in the advanced options.',
    '检查高级选项里的端口段。': 'Check the port range in the advanced options.',
    '找不到可用的 bridge 端口段': 'No bridge port range is available',
    '在高级选项里指定一段空闲的 TCP 端口段，并在云安全组放行。': 'Specify a free TCP port range in the advanced options and allow it in the cloud security group.',
    '443 端口被占用，控制端口将使用 {port}；需要在云安全组/防火墙放行 TCP {port}。': 'Port 443 is in use; the control port will be {port}. Allow TCP {port} in the cloud security group / firewall.',
    '控制端口 {port} 需要 CAP_NET_BIND_SERVICE（systemd unit 已声明）。': 'Control port {port} needs CAP_NET_BIND_SERVICE (already declared in the systemd unit).',
    '已有部署的控制端口为 {port}，本次忽略高级选项里的 {option}（升级不换端口）。': 'The existing deployment uses control port {port}; the advanced option {option} is ignored (upgrades keep the port).',

    // ---- selfcheck.js (public reachability + TLS pin)
    'Mac 无法从公网连接到控制端口 TCP {port}': 'This Mac cannot reach control port TCP {port} over the public internet',
    '请在云厂商安全组 / 服务器防火墙放行入站 TCP {port}（以及 bridge 端口段）；若安全组已放行，检查服务器 ufw/iptables。引擎不会自动改云防火墙（需用户手工放行）。': 'Allow inbound TCP {port} (and the bridge port range) in the cloud security group / server firewall; if the security group already allows it, check ufw/iptables on the server. The engine never edits cloud firewalls (allow it manually).',
    '外网 TLS 证书 pin 与服务器上的 pin 不一致': 'The public TLS certificate pin does not match the pin on the server',
    '可能端口上运行的不是本次部署的 relay（或被代理/中间设备替换）。检查端口占用与 CDN/代理设置。': 'The port may be serving a different relay (or a proxy/middlebox replaced it); check port usage and CDN/proxy settings.',
    '期望 {expected}，实际 {actual}': 'Expected {expected}, got {actual}',
    '外网 TLS / healthz 自检失败': 'Public TLS / healthz self-check failed',
    '检查控制端口是否被其它进程占用；查看服务器 journalctl -u dshm-relay。': 'Check whether another process holds the control port; inspect journalctl -u dshm-relay on the server.',

    // ---- ssh.js (transport)
    '服务器地址为空': 'The server address is empty',
    '认证方式为密码，但密码为空': 'Password auth is selected but the password is empty',
    '认证方式为私钥文件，但私钥内容为空': 'Private key auth is selected but the key content is empty',
    '无法读取服务器主机指纹（ssh-keyscan 失败）': 'Cannot read the server host fingerprint (ssh-keyscan failed)',
    '确认服务器地址、SSH 端口正确且网络可达；主机指纹扫描使用 22/自定义端口的 TCP 探测。': 'Check the server address and SSH port and that the network is reachable; the fingerprint scan probes TCP on port 22 or your custom port.',
    '服务器没有返回可用的 SSH 主机公钥': 'The server returned no usable SSH host public key',
    '服务器主机指纹与上次部署记录不一致（可能存在中间人，或服务器重装/换钥）': 'The server host fingerprint does not match the previous deploy record (possible man-in-the-middle, or the server was reinstalled / its key changed)',
    '如确认服务器重装过，请在高级选项里选择「信任新指纹」后重试。': 'If the server was reinstalled, select "Trust new fingerprint" in the advanced options and retry.',
    '旧指纹: {known} / 新指纹: {candidate}': 'Old fingerprint: {known} / new fingerprint: {candidate}',
    'SSH 命令超时（{timeout}ms）': 'SSH command timed out ({timeout}ms)',
    '检查服务器负载与网络；必要时重试部署。': 'Check server load and the network; retry the deploy if needed.',
    'SSH 主机指纹校验失败': 'SSH host fingerprint verification failed',
    '服务器指纹与记录不一致。如确认服务器重装过，请在高级选项信任新指纹后重试。': 'The server fingerprint does not match the record. If the server was reinstalled, trust the new fingerprint in the advanced options and retry.',
    'SSH 认证失败（用户名 / 私钥 / 密码不正确）': 'SSH authentication failed (wrong user / private key / password)',
    '确认登录用户与认证方式；密码认证需要服务器允许 PasswordAuthentication。': 'Check the login user and auth method; password auth requires PasswordAuthentication on the server.',
    '无法连接到服务器 SSH 端口': 'Cannot connect to the server SSH port',
    '确认服务器地址、SSH 端口（默认 22）正确，且服务器安全组/防火墙放行该端口。': 'Check the server address and SSH port (default 22) and that the security group / firewall allows it.',
    '当前用户无法免密 sudo，且引擎没有可用的提权方式': 'The current user has no passwordless sudo and the engine has no other way to elevate',
    '请使用 root 用户，或给该用户配置 sudo 免密（NOPASSWD）。': 'Use the root user, or configure passwordless sudo (NOPASSWD) for that user.',
    '服务器命令执行失败（退出码 {code}）': 'Server command failed (exit code {code})',
    '本机找不到 ssh / scp 可执行文件': 'ssh / scp executables not found on this Mac',
    'macOS 自带 OpenSSH；检查 PATH 是否被裁剪后重试。': 'macOS ships OpenSSH; check whether PATH was trimmed and retry.',
  },
};

/** Languages that have a source-phrase table (zh is the identity table). */
export const TRANSLATED_LANGS = Object.freeze(Object.keys(DEPLOY_TEXT));

/** Fill `{name}` placeholders; missing values keep the placeholder text. */
function interpolate(template, params) {
  return String(template).replace(/\{(\w+)\}/g, (match, name) => {
    const value = params?.[name];
    return value === undefined || value === null ? match : String(value);
  });
}

/**
 * Translate one deploy source phrase (Chinese source → target-language copy).
 *
 * @param {unknown} lang
 * @param {string} sourceZh exact Chinese phrase used at the call site
 * @param {Record<string, unknown>} [params] `{name}` values
 * @returns {string}
 */
export function tr(lang, sourceZh, params = {}) {
  const normalized = normalizeLang(lang);
  const table = normalized === DEFAULT_LANG ? undefined : DEPLOY_TEXT[normalized];
  const template = typeof table?.[sourceZh] === 'string' ? table[sourceZh] : sourceZh;
  return interpolate(template, params);
}

/** Join display names with the language's list separator (zh uses `、`). */
export function joinList(lang, items) {
  const values = Array.isArray(items) ? items.map((item) => String(item)) : [];
  return values.join(normalizeLang(lang) === DEFAULT_LANG ? '、' : ', ');
}

/** Read-only view of the deploy table for one language (tests/tools). */
export function deployTextDictionary(lang) {
  const normalized = normalizeLang(lang);
  return normalized === DEFAULT_LANG ? {} : (DEPLOY_TEXT[normalized] ?? {});
}

/** Localized fallback title for a session push (`blank` rows read 「新会话」). */
export function pushFallbackTitle(lang, blank) {
  return t(lang, blank === true ? 'push.title.blank' : 'push.title.unnamed');
}

/** Localized body for one push kind; `params.count`/`params.toolName` optional. */
export function pushBody(lang, kind, params = {}) {
  if (kind === 'approval') {
    const toolName = typeof params.toolName === 'string' ? params.toolName.trim() : '';
    // Missing tool name keeps the pre-existing body shape with a localized
    // placeholder (`等待审批：未知工具` / `Waiting for approval: unknown tool`).
    const name = toolName.length === 0 ? t(lang, 'push.approval.unknownTool') : toolName;
    return t(lang, 'push.approval.body', { toolName: name });
  }
  if (kind === 'question') {
    const count = Number.isInteger(params.count) && params.count > 0 ? params.count : 0;
    if (count === 0) return t(lang, 'push.question.body.unknown');
    if (count === 1) return t(lang, 'push.question.body.one');
    return t(lang, 'push.question.body.other', { count });
  }
  if (kind === 'turn-end') return t(lang, 'push.turnEnd.body');
  if (kind === 'failure') return t(lang, 'push.failure.body');
  return '';
}
