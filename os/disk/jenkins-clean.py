#!/usr/bin/env python3
"""Clean explicitly selected Jenkins jobs through Jenkins APIs, with a dry run."""
import argparse
import base64
import json
import os
from pathlib import Path
import stat
import sys
import urllib.error
import urllib.parse
import urllib.request


GROOVY = r'''
import groovy.json.JsonOutput
import groovy.json.JsonSlurper
import java.nio.file.Files
import java.nio.file.LinkOption
import hudson.FilePath
import hudson.model.Job
import jenkins.model.Jenkins

long directoryBytes(File directory) {
    if (!directory.exists()) return 0L
    def stream = Files.walk(directory.toPath())
    long size = 0L
    try {
        def iterator = stream.iterator()
        while (iterator.hasNext()) {
            def path = iterator.next()
            if (Files.isRegularFile(path, LinkOption.NOFOLLOW_LINKS)) size += Files.size(path)
        }
    } finally { stream.close() }
    return size
}

def controller = Jenkins.get()
def results = []
def cutoff = System.currentTimeMillis() - options.days * 86400000L
for (name in options.jobs) {
    def job = controller.getItemByFullName(name, Job.class)
    if (job == null) throw new IllegalArgumentException('任务不存在: ' + name)
    def entry = [job: name, candidates: [], protectedBuilds: [], skipped: null]
    results.add(entry)
    def busy = { job.builds.any { it.isBuilding() } || controller.queue.items.any { it.task == job } }
    if (busy()) { entry.skipped = '任务正在运行或排队'; continue }
    def runs = job.builds.take(1000)
    def retained = runs.findAll { !it.isBuilding() }.take(options.keep).collect { it.number }
    if (job.lastSuccessfulBuild != null) retained.add(job.lastSuccessfulBuild.number)
    if (job.lastStableBuild != null) retained.add(job.lastStableBuild.number)
    def candidates = []
    for (run in runs) {
        if (run.isBuilding() || run.isKeepLog() || retained.contains(run.number)) {
            entry.protectedBuilds.add(run.number)
            continue
        }
        if (run.timeInMillis > cutoff) continue
        candidates.add([run: run, report: [kind: 'build', number: run.number, bytes: directoryBytes(run.rootDir)]])
    }
    for (candidate in candidates) {
        if (busy()) { entry.skipped = '任务状态变化，停止清理'; break }
        def run = candidate.run
        if (run.isBuilding() || run.isKeepLog() || job.lastSuccessfulBuild?.number == run.number) continue
        if (options.apply) run.delete()
        entry.candidates.add(candidate.report)
    }
    if (entry.skipped != null || busy()) continue
    def workspace = controller.getWorkspaceFor(job)
    if (workspace == null || !workspace.exists()) continue
    def root = new File(workspace.remote).canonicalFile
    def home = controller.rootDir.canonicalFile
    // 只操作 Jenkins 自身管理的工作区，拒绝项目仓库或外部自定义工作区。
    if (!root.path.startsWith(home.path + File.separator) || Files.isSymbolicLink(new File(workspace.remote).toPath())) {
        entry.workspaceSkipped = '工作区不在 Jenkins 数据目录内或为符号链接'
        continue
    }
    def lease = controller.toComputer().workspaceList.allocate(workspace)
    try {
        if (lease.path.remote != workspace.remote) { entry.workspaceSkipped = '工作区被占用'; continue }
        def generated = []
        def staging = new File(root, '.ci-artifacts')
        if (staging.isDirectory() && !Files.isSymbolicLink(staging.toPath())) {
            for (child in (staging.listFiles() ?: [])) {
                if (!(child.name ==~ /[0-9]+/) || !child.isDirectory() || Files.isSymbolicLink(child.toPath())) continue
                if (job.getBuildByNumber(child.name.toInteger())?.isBuilding()) continue
                generated.add(child)
            }
        }
        if (options.generated) {
            def walk = Files.walk(root.toPath(), 5)
            try {
                def iterator = walk.iterator()
                while (iterator.hasNext()) {
                    def path = iterator.next()
                    if (path.fileName?.toString() != 'target' || !Files.isDirectory(path, LinkOption.NOFOLLOW_LINKS)) continue
                    if (!Files.isRegularFile(path.parent.resolve('pom.xml'), LinkOption.NOFOLLOW_LINKS)) continue
                    generated.add(path.toFile())
                }
            } finally { walk.close() }
        }
        def processed = []
        for (directory in generated.sort { it.path.length() }) {
            if (busy()) { entry.skipped = '任务状态变化，停止清理'; break }
            def canonical = directory.canonicalFile
            if (Files.isSymbolicLink(directory.toPath()) || !canonical.path.startsWith(root.path + File.separator)) continue
            if (processed.any { canonical.path.startsWith(it + File.separator) }) continue
            processed.add(canonical.path)
            def relative = root.toPath().relativize(canonical.toPath()).toString()
            def report = [kind: 'generated', path: relative, bytes: directoryBytes(canonical)]
            if (options.apply) new FilePath(canonical).deleteRecursive()
            entry.candidates.add(report)
        }
    } finally { lease.release() }
}
println(JsonOutput.toJson([applied: options.apply, jobs: results]))
return null
'''


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, request, fp, code, message, headers, newurl):
        return None


def private_file(filename):
    path = Path(filename)
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_mode & 0o077:
        raise ValueError('认证文件必须为权限 600 的普通文件')
    return path


def auth_headers(url):
    headers = {}
    if os.environ.get('JENKINS_AUTH_FILE'):
        auth = private_file(os.environ['JENKINS_AUTH_FILE']).read_text().strip()
        if ':' not in auth or '\n' in auth or '\r' in auth:
            raise ValueError('认证文件格式须为 user:token')
        headers['Authorization'] = 'Basic ' + base64.b64encode(auth.encode()).decode()
    elif os.environ.get('JENKINS_USER') and os.environ.get('JENKINS_API_TOKEN'):
        auth = os.environ['JENKINS_USER'] + ':' + os.environ['JENKINS_API_TOKEN']
        headers['Authorization'] = 'Basic ' + base64.b64encode(auth.encode()).decode()
    elif os.environ.get('JENKINS_SESSION_FILE'):
        state = json.loads(private_file(os.environ['JENKINS_SESSION_FILE']).read_text())
        target = urllib.parse.urlsplit(url)
        cookies = [c for c in state.get('cookies', [])
                   if c.get('domain', '').lstrip('.') == target.hostname
                   and (not c.get('secure') or target.scheme == 'https')
                   and (target.path or '/').startswith(c.get('path', '/'))]
        if not cookies:
            raise ValueError('会话文件中没有目标 Jenkins 的有效 Cookie')
        if any(any(c in value for c in '\r\n;') for cookie in cookies for value in (cookie['name'], cookie['value'])):
            raise ValueError('会话 Cookie 格式无效')
        headers['Cookie'] = '; '.join(c['name'] + '=' + c['value'] for c in cookies)
    return headers


def clean(args):
    parsed = urllib.parse.urlsplit(args.url)
    if parsed.scheme not in ('http', 'https') or not parsed.hostname or parsed.username or parsed.password or parsed.query or parsed.fragment:
        raise ValueError('Jenkins URL 必须是无认证信息、查询参数和片段的 HTTP(S) 地址')
    url = args.url.rstrip('/') + '/'
    headers = auth_headers(url)
    opener = urllib.request.build_opener(NoRedirect())

    def request(endpoint, form=None):
        body = urllib.parse.urlencode(form).encode('utf-8') if form is not None else None
        req_headers = dict(headers)
        if body is not None:
            req_headers['Content-Type'] = 'application/x-www-form-urlencoded; charset=UTF-8'
        req = urllib.request.Request(url + endpoint, data=body, headers=req_headers)
        with opener.open(req, timeout=60) as response:
            return response.read().decode('utf-8')

    crumb = json.loads(request('crumbIssuer/api/json'))
    headers[crumb['crumbRequestField']] = crumb['crumb']
    options = json.dumps(dict(jobs=args.jobs.split(','), keep=args.keep, days=args.days,
                             generated=args.generated, apply=args.apply), ensure_ascii=True)
    literal = options.replace('\\', '\\\\').replace("'", "\\'")
    declaration = "def options = new groovy.json.JsonSlurper().parseText('" + literal + "')\n"
    script = GROOVY.replace('def controller =', declaration + 'def controller =', 1)
    try:
        return json.loads(request('scriptText', dict(script=script)))
    except json.JSONDecodeError as exc:
        raise ValueError('Jenkins 未返回清理结果；请检查管理员权限和服务日志') from exc


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--url', default=os.environ.get('JENKINS_URL', 'http://localhost:8080'))
    parser.add_argument('--jobs', required=True, help='明确的任务全名，多个用逗号分隔')
    parser.add_argument('--keep', type=int, default=2)
    parser.add_argument('--days', type=int, default=7)
    parser.add_argument('--generated', action='store_true', help='同时清理闲置 Jenkins 工作区内的 Maven target')
    action = parser.add_mutually_exclusive_group()
    action.add_argument('--apply', action='store_true')
    action.add_argument('--dry-run', action='store_true')
    parser.add_argument('--summary', action='store_true')
    args = parser.parse_args()
    args.jobs = ','.join(x.strip() for x in args.jobs.split(',') if x.strip())
    if not args.jobs or any(x in ('.', '..', '') for name in args.jobs.split(',') for x in name.split('/')) or args.keep < 1 or args.days < 0:
        parser.error('任务全名无效、keep 小于 1 或 days 小于 0')
    try:
        result = clean(args)
        size = sum(c['bytes'] for job in result['jobs'] for c in job['candidates'])
        if args.summary:
            print(f'{size / 1024 / 1024:.1f}MB')
        else:
            for job in result['jobs']:
                print(f"任务 {job['job']}；保留构建 {job['protectedBuilds']}")
                if job.get('skipped') or job.get('workspaceSkipped'):
                    print('  跳过: ' + str(job.get('skipped') or job.get('workspaceSkipped')))
                for item in job['candidates']:
                    target = '#' + str(item['number']) if item['kind'] == 'build' else item['path']
                    print(f"  {'清理' if args.apply else '预演'} {item['kind']} {target}: {item['bytes'] / 1048576:.1f} MiB")
            print(f"{'已处理' if args.apply else '预计可清理'}: {size / 1048576:.1f} MiB")
        return 0
    except (OSError, ValueError, urllib.error.HTTPError) as exc:
        message = f'HTTP {exc.code}，检查 URL、认证及管理员权限' if isinstance(exc, urllib.error.HTTPError) else str(exc)
        print('Jenkins 清理失败: ' + message, file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
