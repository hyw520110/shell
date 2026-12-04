#!/usr/bin/env bash
# Qwen Code 卸载入口；按明确的目录命名范围生成清理计划。
set -euo pipefail
umask 077

usage() {
    cat <<'EOF'
用法: qwen.sh uninstall [--purge] [--dry-run] [--yes]
  uninstall   卸载当前 npm 环境的 Qwen Code，并清理 AI Provider 管理的 Qwen wrapper
  --purge     删除 ~/.qwen、~/.qwen-* 及 wrapper 引用的隔离目录（含凭据和会话）
              未指定时单独询问是否删除配置，默认保留
  --dry-run   仅列出范围，不卸载、不修改配置
  --yes       跳过卸载确认；未指定 --purge 时仍需回答配置清理问题
  status      查看安装与主配置是否存在
  -h, --help
会逐项列出 ~/.qwen-*，包括 ~/.qwen-agent；符号链接只移除链接、不删除目标。
不递归扫描项目目录，不清理其他 AI 客户端。
EOF
}
action="${1:---help}"
[[ $# == 0 ]] || shift
purge=0 dry_run="${AI_HUB_DRY_RUN:-0}" assume_yes=0
for arg in "$@"; do
    case "$arg" in
        --purge) purge=1 ;;
        --dry-run) dry_run=1 ;;
        --yes|--force) assume_yes=1 ;;
        *) echo "未知选项: $arg" >&2; exit 2 ;;
    esac
done
case "$action" in
    -h|--help|help) usage; exit 0 ;;
    status)
        command -v qwen || true
        [[ ! -e "$HOME/.qwen" ]] || printf '配置: %s/.qwen\n' "$HOME"
        exit 0 ;;
    uninstall) ;;
    *) usage >&2; exit 2 ;;
esac
command -v python3 >/dev/null || { echo "需要 python3 生成清理计划" >&2; exit 1; }
work=$(mktemp -d "${TMPDIR:-/tmp}/qwen-uninstall.XXXXXX")
trap 'rm -rf "$work"' EXIT
cat > "$work/cleanup.py" <<'PY'
import datetime, hashlib, json, os, re, shlex, shutil, stat, subprocess, sys, tempfile
from pathlib import Path
home=Path.home()
plan=Path(sys.argv[2])
def fingerprint(data): return hashlib.sha256(data).hexdigest()
def resolve(value, variables):
    try: parts=shlex.split(value.strip())
    except ValueError: return None
    if len(parts)!=1: return None
    value=parts[0]
    if value.startswith('$') and '/' not in value:
        name=value.lstrip('$').strip('{}')
        value=variables.get(name,"")
    value=value.replace('${HOME}',str(home)).replace('$HOME',str(home))
    if value.startswith('~/'): value=str(home)+value[1:]
    if '$' in value or '`' in value or not value.startswith('/'): return None
    path=Path(os.path.abspath(value))
    # 不跟随符号链接，不接受 HOME、工作区等宽泛自定义目录。
    if path.parent==home and (path.name=='.qwen' or path.name.startswith('.qwen-')):
        return path
    if path.parent==home/'.config' and re.fullmatch(r'qwen(?:[-_.][a-zA-Z0-9_-]+)?',path.name):
        return path
    return None

if sys.argv[1]=='plan':
    directories={str(home/'.qwen')}
    # 只枚举 HOME 直接子目录和链接，不将未展开的通配符交给删除命令。
    directories.update(str(p) for p in home.iterdir()
                       if p.name.startswith('.qwen-') and (p.is_dir() or p.is_symlink()))
    changes=[]; wrappers=[]
    block=re.compile(r'^# >>> ai-provider: ([a-zA-Z0-9_-]+) >>>\n.*?^# <<< ai-provider: \1 <<<[^\n]*\n?',re.M|re.S)
    function=re.compile(r'^([a-zA-Z_][a-zA-Z0-9_-]*)\(\)[ \t]*\{\n(.*?)^\}[ \t]*(?:\n|$)',re.M|re.S)
    for filename in ('.zshrc','.bashrc'):
        path=home/filename
        if not path.is_file(): continue
        if path.is_symlink(): raise SystemExit("rc 为符号链接，请在真实配置源中清理: "+str(path))
        original=path.read_bytes(); text=original.decode()
        def update(match):
            managed=match[0]; variables={}
            for var,value in re.findall(r'^export ([A-Z_][A-Z0-9_]*)=(.*)$',managed,re.M):
                try:
                    parts=shlex.split(value)
                    if len(parts)==1: variables[var]=parts[0]
                except ValueError: pass
            def remove(fn):
                body=fn[2]
                if not re.search(r'^\s*qwen\s+--auth-type\s+openai\b',body,re.M): return fn[0]
                found=re.search(r'^\s*QWEN_HOME=(.*?)(?:\s*\\)?\s*$',body,re.M)
                if not found: return fn[0]
                directory=resolve(found[1],variables)
                if directory is None:
                    raise SystemExit("wrapper 的 QWEN_HOME 不在可安全自动清理范围，请先处理: "+fn[1])
                directories.add(str(directory)); wrappers.append(fn[1])
                return ''
            updated=function.sub(remove,managed)
            if updated==managed: return managed
            updated=re.sub(r'^export AI_[A-Z0-9_]+_QWEN_(?:HOME|TIMEOUT_MS|MAX_OUTPUT_TOKENS)=.*\n?','',updated,flags=re.M)
            # 仅 Qwen 的管理块删空后移除；混合块保留其他 wrapper 和共享 Key。
            remaining=[line for line in updated.splitlines() if line.strip() and not line.lstrip().startswith('#')]
            return updated if remaining else ''
        result=block.sub(update,text)
        if result!=text:
            changes.append({'path':str(path),'sha256':fingerprint(original),'content':result,
                            'mode':stat.S_IMODE(path.stat().st_mode)})
    existing=[d for d in sorted(directories) if os.path.lexists(d)]
    # 只记录真实 Qwen 进程的 argv 路径，不把包含关键字的诊断脚本误当客户端。
    running=[]
    ps=subprocess.run(['ps','-axo','pid=,args='],capture_output=True,text=True,check=True)
    for row in ps.stdout.splitlines():
        if '/node_modules/@qwen-code/qwen-code/' not in row: continue
        try:
            pid,args=row.strip().split(None,1)
            argv=shlex.split(args)
        except ValueError: continue
        if any(arg.startswith('/') and '/node_modules/@qwen-code/qwen-code/' in arg
               and arg.endswith(('.js','.mjs','.cjs')) for arg in argv):
            running.append(pid)
    data={'changes':changes,'directories':existing,'wrappers':wrappers,'purge':sys.argv[3]=='1','running':running}
    plan.write_text(json.dumps(data))
    print("卸载: 当前 npm 环境的 @qwen-code/qwen-code")
    print("清理 wrapper: "+(', '.join(wrappers) if wrappers else '无'))
    for item in changes: print("更新 shell 配置（先备份）: "+item['path'])
    for directory in existing:
        action="删除配置及会话: " if data['purge'] else "可清理配置及会话: "
        print(("移除链接（保留目标）: " if Path(directory).is_symlink() else action)+directory)
    if not data['purge']: print("未指定 --purge：执行时将单独询问是否删除配置，默认保留")
    if running: print("Qwen 仍在运行，需先退出；PID: "+', '.join(running))
elif sys.argv[1]=='purge':
    data=json.loads(plan.read_text()); data['purge']=True
    plan.write_text(json.dumps(data))
elif sys.argv[1] in ('check','apply'):
    data=json.loads(plan.read_text())
    if data['running']: raise SystemExit("请先退出运行中的 Qwen，再重新执行卸载。")
    for item in data['changes']:
        path=Path(item['path'])
        if path.is_symlink() or fingerprint(path.read_bytes())!=item['sha256']:
            raise SystemExit("shell 配置已变化，请重新预览: "+str(path))
    if sys.argv[1]=='check': sys.exit(0)
    for item in data['changes']:
        path=Path(item['path'])
        backup=path.with_name(path.name+'.backup.qwen-uninstall.'+datetime.datetime.now().strftime('%Y%m%d-%H%M%S-%f'))
        with open(os.open(str(backup),os.O_WRONLY|os.O_CREAT|os.O_EXCL,0o600),'wb') as out: out.write(path.read_bytes())
        fd,tmp=tempfile.mkstemp(prefix='.qwen-uninstall-',dir=path.parent)
        try:
            with os.fdopen(fd,'w') as out: out.write(item['content'])
            os.chmod(tmp,item['mode']); os.replace(tmp,path)
        finally:
            if os.path.exists(tmp): os.unlink(tmp)
        print("shell 配置备份: "+str(backup))
    if data['purge']:
        for directory in data['directories']:
            path=Path(directory)
            assert resolve(shlex.quote(directory),{})==path, "不安全的清理路径"
            if path.is_symlink(): path.unlink()
            elif path.is_dir(): shutil.rmtree(path)
            elif path.exists(): raise SystemExit("配置路径不是目录，保留: "+directory)
else: raise SystemExit("unknown operation")
PY
python3 "$work/cleanup.py" plan "$work/plan.json" "$purge"
[[ "$dry_run" != 1 ]] || exit 0
python3 "$work/cleanup.py" check "$work/plan.json"
if [[ "$purge" != 1 ]]; then
    printf '是否删除以上配置目录及会话（包括 ~/.qwen-*，不可恢复）? [y/N]: '
    if ! read -r delete_config; then
        echo "未收到配置清理选择，已取消；非交互完整清理请使用 --purge --yes" >&2
        exit 1
    fi
    case "$delete_config" in
        y|Y)
            purge=1
            python3 "$work/cleanup.py" purge "$work/plan.json"
            ;;
        n|N|"") ;;
        *) echo "无效选择，已取消卸载" >&2; exit 2 ;;
    esac
fi
if [[ "$assume_yes" != 1 ]]; then
    [[ -t 0 ]] || { echo "非交互卸载需要 --yes；建议先 --dry-run" >&2; exit 1; }
    if [[ "$purge" == 1 ]]; then
        printf '确认卸载并删除上述配置及会话（目录删除不可恢复）? [y/N]: '
    else printf '确认卸载并移除上述 wrapper? [y/N]: '; fi
    read -r answer
    [[ "$answer" == y || "$answer" == Y ]] || { echo "已取消"; exit 0; }
fi
command -v npm >/dev/null || { echo "缺少 npm，配置未清理" >&2; exit 1; }
npm uninstall -g @qwen-code/qwen-code --ignore-scripts --offline
python3 "$work/cleanup.py" apply "$work/plan.json"
echo "Qwen Code 卸载完成。已有终端中的旧函数可通过新开终端清除。"
