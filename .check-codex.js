const { execSync } = require('child_process');
const run = (cmd) => {
  try { return execSync(cmd, { encoding: 'utf8', stdio: ['pipe', 'pipe', 'pipe'], timeout: 30000 }).toString().trim(); }
  catch (e) { return (e.stdout || '').toString().trim() || (e.stderr || '').toString().trim() || '(err)'; }
};
console.log('codex:', run('codex --version 2>&1 | head -1') || '(不可用)');
console.log('opencode:', run('opencode --version 2>&1 | head -1') || '(不可用)');
