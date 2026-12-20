#!/usr/bin/env bash
# Appium 环境通用管理脚本：一键安装、更新、卸载、校验、迁移。
# 从 javaAppTest/bin/run-appium.sh 的扩展维护逻辑提取并通用化：
#   - 不依赖任何项目目录（APPIUM_HOME 默认 ~/.appium）
#   - 不启动服务（服务启动属于各项目的启动脚本职责）
# 用法:
#   bash appium.sh check          # 校验 Appium CLI 与扩展（成功静默）
#   bash appium.sh install       # 安装缺失扩展；旧依赖自动迁移
#   bash appium.sh update [--allow-major]   # 更新扩展，默认不跨主版本
#   bash appium.sh uninstall [--yes]        # 卸载扩展；--yes 连带卸载全局 appium
#   bash appium.sh migrate         # 迁移旧 APPIUM_HOME 依赖到当前 appium 版本
# 可选环境变量:
#   APPIUM_HOME                 扩展目录（默认 ~/.appium）
#   APPIUM_UIAUTOMATOR2_VERSION  精确锁定 uiautomator2 驱动版本
#   APPIUM_IMAGES_PLUGIN_VERSION 精确锁定 images 插件版本
#   APPIUM_USE_IMAGES_PLUGIN    true 时安装 images 插件
#   APPIUM_COMMAND               指定 appium CLI 路径（默认 which appium）
set -o pipefail

case "${1:-}" in
    -h|--help)
        sed -n '2,12p' "$0" | sed 's/^# \?//'
        exit 0
        ;;
esac

manage_appium_extensions() {
    APPIUM_COMMAND="${APPIUM_CMD_PATH:-${APPIUM_COMMAND:-}}" node - "$@" <<'APPIUM_EXTENSION_NODE'
'use strict';

// 通用 Appium 扩展维护：正常 check 不改依赖；install/migrate/update/uninstall 显式执行。
// 迁移与失败恢复逻辑源自 javaAppTest/bin/run-appium.sh（真机验证过的实现）。
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const {createRequire} = require('node:module');
const {execFileSync} = require('node:child_process');

function main() {
  let action = process.argv[2] || 'check';
  const flags = process.argv.slice(3);
  const validActions = ['check', 'prepare', 'install', 'migrate', 'update', 'uninstall'];
  const validFlags = ['--allow-major', '--dry-run', '--yes'];
  if (!validActions.includes(action) ||
      flags.length > 1 || flags.some(x => !validFlags.includes(x)) ||
      (flags.includes('--allow-major') && action !== 'update') ||
      (flags.includes('--dry-run') && !['prepare', 'migrate'].includes(action)) ||
      (flags.includes('--yes') && action !== 'uninstall')) {
    throw new Error(`Invalid arguments. Usage: bash appium.sh ${validActions.join('|')} [${validFlags.join('|')}]`);
  }
  const home = path.resolve(process.env.APPIUM_HOME || path.join(os.homedir(), '.appium'));
  if (home === path.parse(home).root || home === os.homedir()) throw new Error('Unsafe APPIUM_HOME.');
  if (fs.existsSync(home) && fs.lstatSync(home).isSymbolicLink()) throw new Error('Maintenance home must not be a symlink.');
  process.env.APPIUM_HOME = home;
  const cli = process.env.APPIUM_COMMAND || execFileSync('which', ['appium'], {encoding: 'utf8'}).trim();
  let appiumRoot = path.dirname(fs.realpathSync(cli));
  while (true) {
    const file = path.join(appiumRoot, 'package.json');
    if (fs.existsSync(file) && JSON.parse(fs.readFileSync(file, 'utf8')).name === 'appium') break;
    const parent = path.dirname(appiumRoot);
    if (parent === appiumRoot) throw new Error('Cannot locate the selected Appium package.');
    appiumRoot = parent;
  }
  const appium = JSON.parse(fs.readFileSync(path.join(appiumRoot, 'package.json'), 'utf8'));
  const semver = createRequire(path.join(appiumRoot, 'package.json'))('semver');
  if (appium.engines?.node && !semver.satisfies(process.version, appium.engines.node)) {
    throw new Error(`Appium ${appium.version} requires Node ${appium.engines.node}; current ${process.version}.`);
  }
  const specs = [{kind: 'driver', name: 'uiautomator2',
    wanted: process.env.APPIUM_UIAUTOMATOR2_VERSION || ''}];
  if (process.env.APPIUM_USE_IMAGES_PLUGIN === 'true') specs.push({kind: 'plugin', name: 'images',
    wanted: process.env.APPIUM_IMAGES_PLUGIN_VERSION || ''});
  for (const spec of specs) {
    if (spec.wanted && !semver.valid(spec.wanted)) throw new Error(`${spec.name}: version pin must be an exact semver.`);
  }
  const invoke = args => execFileSync(cli, args, {stdio: 'inherit', env: process.env, timeout: 600000});
  const uninstallGlobal = action === 'uninstall' && flags.includes('--yes');
  const inventory = new Map();
  function installed(kind, refresh = false) {
    if (refresh || !inventory.has(kind)) inventory.set(kind, JSON.parse(execFileSync(cli,
      [kind, 'list', '--installed', '--json'], {encoding: 'utf8', timeout: 130000, env: process.env})));
    return inventory.get(kind);
  }
  function validate(spec, entry) {
    if (!entry) throw new Error(`Missing ${spec.kind} ${spec.name}. Run: bash appium.sh install (APPIUM_HOME=${home})`);
    const folder = entry.installPath || path.join(home, 'node_modules', entry.pkgName ||
      (spec.kind === 'driver' ? 'appium-uiautomator2-driver' : '@appium/images-plugin'));
    const pkg = JSON.parse(fs.readFileSync(path.join(folder, 'package.json'), 'utf8'));
    if (entry.version !== pkg.version) throw new Error(`${spec.name}: manifest/package version mismatch.`);
    if (spec.wanted && pkg.version !== spec.wanted) throw new Error(`${spec.name}: installed ${pkg.version}, expected ${spec.wanted}. Use explicit maintenance.`);
    const peer = pkg.peerDependencies?.appium;
    if (!peer || !semver.satisfies(appium.version, peer)) throw new Error(`${spec.name}@${pkg.version} is incompatible with Appium ${appium.version} (requires ${peer || 'unknown'}).`);
    if (pkg.engines?.node && !semver.satisfies(process.version, pkg.engines.node)) throw new Error(`${spec.name}: Node ${process.version} does not satisfy ${pkg.engines.node}.`);
    return pkg.version;
  }
  if (process.env.APPIUM_EXPECTED_VERSION && appium.version !== process.env.APPIUM_EXPECTED_VERSION) {
    throw new Error(`Expected Appium ${process.env.APPIUM_EXPECTED_VERSION}, selected ${appium.version}.`);
  }
  if (action === 'check' && process.env.APPIUM_SERVER_PID) {
    const pid = process.env.APPIUM_SERVER_PID;
    if (!/^\d+$/.test(pid)) throw new Error('Invalid Appium server PID.');
    const environment = execFileSync('ps', ['eww', '-p', pid, '-o', 'command='], {encoding: 'utf8'});
    const runningHome = environment.match(/(?:^|\s)APPIUM_HOME=(.*?)(?=\s+[A-Za-z_][A-Za-z_0-9]*=|$)/)?.[1] || path.join(os.homedir(), '.appium');
    if (path.resolve(runningHome.trim()) !== home) {
      throw new Error(`Running Appium pid ${pid} uses a different APPIUM_HOME. Restart it with ${home} after confirming the phone is idle; no process was stopped.`);
    }
  }
  if (action === 'check') {
    for (const spec of specs) validate(spec, installed(spec.kind)[spec.name]);
    console.log(`Appium ${appium.version}, Node ${process.version}, extensions OK: ${specs.map(s => s.name).join(', ')} (home=${home})`);
    return;
  }
  const lock = `${home}.maintenance.lock`;
  const locked = !flags.includes('--dry-run');
  if (locked) {
    fs.mkdirSync(path.dirname(home), {recursive: true, mode: 0o700});
    fs.mkdirSync(lock, {mode: 0o700}); // Fail closed: never steal another maintenance lock.
  }
  try {
    const homeManifest = path.join(home, 'package.json');
    const homePkg = fs.existsSync(homeManifest) ? JSON.parse(fs.readFileSync(homeManifest, 'utf8')) : {};
    const declaredAppium = homePkg.dependencies?.appium || homePkg.devDependencies?.appium;
    const oldHome = declaredAppium && !semver.satisfies(appium.version, declaredAppium);
    if (oldHome && !['prepare', 'migrate'].includes(action) && action !== 'uninstall') {
      throw new Error(`APPIUM_HOME declares Appium ${declaredAppium}, selected CLI is ${appium.version}. Run bash appium.sh prepare to migrate its old dependencies; nothing was changed.`);
    }
    if (['prepare', 'migrate'].includes(action)) {
      // Preserve all registered extensions, including currently disabled plugins.
      for (const kind of ['driver', 'plugin']) {
        for (const [name, entry] of Object.entries(installed(kind))) {
          if (!specs.some(s => s.kind === kind && s.name === name)) specs.push({kind, name, wanted: '', pkgName: entry.pkgName});
        }
      }
    }
    const before = specs.map(spec => ({spec, entry: installed(spec.kind)[spec.name]}));
    if (action === 'prepare') {
      let incompatible = Boolean(oldHome);
      for (const {spec, entry} of before) {
        if (entry) { try { validate(spec, entry); } catch { incompatible = true; } }
      }
      action = incompatible ? 'migrate' : 'install';
    }
    if (action === 'migrate') {
      const known = new Set(['appium', 'uiautomator2', 'appium-uiautomator2-driver', '@appium/images-plugin',
        ...before.map(x => x.entry?.pkgName).filter(Boolean)]);
      const unknown = Object.keys({...homePkg.dependencies, ...homePkg.devDependencies}).filter(n => !known.has(n));
      if (unknown.length) throw new Error(`Unregistered dependencies in APPIUM_HOME: ${unknown.join(', ')}. Refusing to discard them; review manually.`);
      if (before.some(x => x.entry?.installType && x.entry.installType !== 'npm')) {
        throw new Error('Non-npm extension found; preserve its local/git source with manual migration.');
      }
    }
    if (flags.includes('--dry-run')) {
      const plan = action === 'install' && before.every(x => x.entry) ? 'reuse' : action;
      console.log(`Plan: ${plan}; Appium=${appium.version}; APPIUM_HOME=${home}`);
      console.log(`Extensions: ${specs.map(s => `${s.kind}:${s.name}${s.wanted ? '@'+s.wanted : ''}`).join(', ')}`);
      console.log('No changes made. Migration preserves registered extensions and backs up the entire home.');
      return;
    }
    if (action === 'uninstall') {
      // Check all local Appium servers; never stop a process here.
      const processes = execFileSync('ps', ['-axo', 'pid=,command='], {encoding: 'utf8'});
      for (const line of processes.split('\n')) {
        if (!/\bappium(?:\.js)?\s+(?:server\b|--)/.test(line)) continue;
        const pid = line.trim().split(/\s+/)[0];
        if (!/^\d+$/.test(pid)) throw new Error('Cannot identify Appium process.');
        const environment = execFileSync('ps', ['eww', '-p', pid, '-o', 'command='], {encoding: 'utf8'});
        const selectedHome = environment.match(/(?:^|\s)APPIUM_HOME=(.*?)(?=\s+[A-Za-z_][A-Za-z_0-9]*=|$)/)?.[1] || path.join(os.homedir(), '.appium');
        if (path.resolve(selectedHome.trim()) === home) throw new Error(`Appium pid ${pid} uses this APPIUM_HOME. Stop it before uninstall; no process was stopped.`);
      }
      fs.mkdirSync(home, {recursive: true, mode: 0o700});
      const backupRoot = `${home}.backups`;
      if (fs.existsSync(backupRoot) && fs.lstatSync(backupRoot).isSymbolicLink()) throw new Error('Unsafe backup directory.');
      fs.mkdirSync(backupRoot, {recursive: true, mode: 0o700});
      const backup = fs.mkdtempSync(path.join(backupRoot, 'uninstall-'));
      fs.chmodSync(backup, 0o700);
      const snapshot = path.join(backup, 'home');
      fs.cpSync(home, snapshot, {recursive: true, preserveTimestamps: true, mode: fs.constants.COPYFILE_FICLONE});
      console.log(`Appium extension backup: ${backup}`);
      for (const {spec, entry} of before) {
        if (entry) {
          invoke([spec.kind, 'uninstall', spec.name]);
          console.log(`Uninstalled ${spec.kind} ${spec.name}@${entry.version}`);
        }
      }
      if (uninstallGlobal) {
        execFileSync('npm', ['uninstall', '-g', 'appium'], {stdio: 'inherit', env: process.env});
        console.log('Uninstalled global appium package.');
      } else {
        console.log('Global appium package kept; pass --yes to uninstall it together.');
      }
      console.log(`Uninstall complete. Restore from backup: mv "${snapshot}" "${home}"`);
      return;
    }
    // `install` never silently replaces an existing extension or crosses versions.
    for (const {spec, entry} of before) if (action === 'install' && entry) validate(spec, entry);
    if (action === 'install' && before.every(x => x.entry)) {
      console.log(`Extensions already compatible; no installation or migration needed. Appium=${appium.version}; APPIUM_HOME=${home}`);
      return;
    }
    // Check all local Appium servers, not just one port; never stop a process here.
    const processes = execFileSync('ps', ['-axo', 'pid=,command='], {encoding: 'utf8'});
    for (const line of processes.split('\n')) {
      if (!/\bappium(?:\.js)?\s+(?:server\b|--)/.test(line)) continue;
      const pid = line.trim().split(/\s+/)[0];
      if (!/^\d+$/.test(pid)) throw new Error('Cannot identify Appium process.');
      const environment = execFileSync('ps', ['eww', '-p', pid, '-o', 'command='], {encoding: 'utf8'});
      const selectedHome = environment.match(/(?:^|\s)APPIUM_HOME=(.*?)(?=\s+[A-Za-z_][A-Za-z_0-9]*=|$)/)?.[1] || path.join(os.homedir(), '.appium');
      if (path.resolve(selectedHome.trim()) === home) throw new Error(`Appium pid ${pid} uses this APPIUM_HOME. Stop it before maintenance; no process was stopped.`);
    }
    fs.mkdirSync(home, {recursive: true, mode: 0o700});
    const space = fs.statfsSync(home);
    if (Number(space.bavail) * Number(space.bsize) < 512 * 1024 ** 2) throw new Error('Less than 512 MiB free; maintenance cancelled.');
    const backupRoot = `${home}.backups`;
    if (fs.existsSync(backupRoot) && fs.lstatSync(backupRoot).isSymbolicLink()) throw new Error('Unsafe backup directory.');
    fs.mkdirSync(backupRoot, {recursive: true, mode: 0o700});
    const backup = fs.mkdtempSync(path.join(backupRoot, 'extensions-'));
    fs.chmodSync(backup, 0o700);
    const snapshot = path.join(backup, 'home');
    fs.cpSync(home, snapshot, {recursive: true, preserveTimestamps: true, mode: fs.constants.COPYFILE_FICLONE});
    console.log(`Appium extension backup: ${backup}`);
    try {
      if (action === 'migrate') {
        // Keep custom files (e.g. chromedriver/) in place. Only rebuild npm-managed files.
        const legacy = path.join(backup, 'legacy');
        fs.mkdirSync(legacy, {mode: 0o700});
        for (const name of ['node_modules', 'package.json', 'package-lock.json', 'npm-shrinkwrap.json']) {
          if (fs.existsSync(path.join(home, name))) fs.renameSync(path.join(home, name), path.join(legacy, name));
        }
        console.log(`Migrating extension dependencies to Appium ${appium.version}; registered plugins remain installed but are not enabled automatically.`);
      }
      for (const {spec, entry} of before) {
        if (!entry || action === 'migrate') {
          const external = entry?.pkgName && !['uiautomator2', 'images'].includes(spec.name);
          invoke([spec.kind, 'install', ...(external ? ['--source=npm'] : []),
            (external ? entry.pkgName : spec.name) + (spec.wanted ? `@${spec.wanted}` : '')]);
        } else if (action === 'update') invoke([spec.kind, 'update', spec.name, ...flags.filter(f => f === '--allow-major').map(() => '--unsafe')]);
        validate(spec, installed(spec.kind, true)[spec.name]);
      }
      console.log(`Extensions verified for Appium ${appium.version}, Node ${process.version}, APPIUM_HOME=${home}`);
    } catch (error) {
      // Same-filesystem rename preserves the failed installation for diagnosis and
      // restores the complete prior dependency tree, not only extensions.yaml.
      fs.renameSync(home, path.join(backup, 'failed-home'));
      fs.renameSync(snapshot, home);
      console.error(`Extension maintenance failed; previous home restored. Backup retained: ${backup}`);
      throw error;
    }
  } finally {
    if (locked) fs.rmdirSync(lock);
  }
}

try { main(); } catch (error) {
  console.error(`Appium extension check/maintenance failed: ${error.message}`);
  process.exitCode = 1;
}
APPIUM_EXTENSION_NODE
}

if [ "${1:-}" = check ] && command -v node >/dev/null 2>&1 && command -v appium >/dev/null 2>&1; then
    manage_appium_extensions "$@"
    exit $?
fi

# Node/Appium 缺失时给出可执行安装指引，不自动改全局环境（安装需显式 install）。
if ! command -v node >/dev/null 2>&1; then
    echo "错误: 未找到 Node.js；请先安装 Node（推荐 fnm 或 nvm 管理 Node 24+）。" >&2
    exit 1
fi
if ! command -v appium >/dev/null 2>&1; then
    echo "错误: 未找到 Appium CLI；请先执行: npm install -g appium" >&2
    exit 1
fi

manage_appium_extensions "$@"
exit $?
