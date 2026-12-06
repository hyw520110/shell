// 手动构建验收：复制当前工作树到独立稳定工作区，不发布、不启动应用。
// 各任务只替换此默认值映射；运行不依赖运维仓库。
def validationDefaults = [project: '', arguments: '', module: '', artifact: '{artifactId}-{version}.jar', javaHome: '']

pipeline {
    agent any
    options {
        timestamps()
        skipDefaultCheckout(true)
        disableConcurrentBuilds()
        timeout(time: 30, unit: 'MINUTES')
        buildDiscarder(logRotator(numToKeepStr: '5', artifactNumToKeepStr: '5'))
    }
    parameters {
        string(name: 'project_directory', defaultValue: validationDefaults.project, description: 'Agent 上的项目目录；复制当前工作树进行验收')
        text(name: 'build_arguments', defaultValue: validationDefaults.arguments, description: 'package.sh 参数，每行一个；不执行 Shell 表达式')
        string(name: 'artifact_module', defaultValue: validationDefaults.module, description: '主制品所在的 Maven 模块相对路径')
        string(name: 'artifact_name', defaultValue: validationDefaults.artifact, description: '精确 JAR 名，可用 {artifactId}/{version} 占位，不使用通配符')
        string(name: 'java_home', defaultValue: validationDefaults.javaHome, description: '可选 JDK 目录，留空沿用 Agent 环境')
    }
    stages {
        stage('准备与源码快照') {
            steps {
                script {
                    env.VALIDATION_SOURCE = params.project_directory ?: validationDefaults.project
                    env.VALIDATION_ARGUMENTS = params.build_arguments ?: validationDefaults.arguments
                    env.VALIDATION_MODULE = params.artifact_module ?: validationDefaults.module
                    env.VALIDATION_ARTIFACT = params.artifact_name ?: validationDefaults.artifact
                    env.VALIDATION_RUN = "validation/${env.BUILD_NUMBER}"
                    env.LOG_HOME = "${env.WORKSPACE}/${env.VALIDATION_RUN}/maven"
                    def javaHome = params.java_home?.trim() ?: validationDefaults.javaHome ?: env.JAVA_HOME
                    if (javaHome) {
                        env.JAVA_HOME = javaHome
                        env.PATH = "${javaHome}/bin:${env.PATH}"
                    }
                    env.MVND_HOME = env.MVND_HOME ?: "${env.HOME}/.mvnd"
                    env.PATH = "${env.MVND_HOME}/bin:${env.PATH}"
                    env.MAVEN_COMMAND = env.MAVEN_COMMAND ?: 'auto'
                    currentBuild.description = '仅构建与归档；当前工作树快照；不发布'
                }
                sh '''#!/usr/bin/env bash
set -euo pipefail
command -v python3 >/dev/null
command -v rsync >/dev/null
command -v java >/dev/null
mkdir -p "$VALIDATION_RUN"
python3 - <<'PY'
import json
import os
from pathlib import Path
import subprocess

raw = os.environ['VALIDATION_SOURCE'].strip()
if not raw:
    raise SystemExit('必须配置项目目录')
source = Path(raw).expanduser().resolve()
workspace = Path(os.environ['WORKSPACE']).resolve()
target = (workspace / 'project').resolve()
if source in (Path('/'), Path.home().resolve()) or source == target or source in target.parents or target in source.parents:
    raise SystemExit('项目目录与验收工作区必须独立，拒绝复制根目录或用户主目录')
if not (source / 'pom.xml').is_file() or not (source / 'package.sh').is_file():
    raise SystemExit('项目缺少 pom.xml 或 package.sh')
head = subprocess.run(['git', '-C', str(source), 'rev-parse', 'HEAD'], capture_output=True, text=True)
data = {'mode': 'local-working-tree-snapshot', 'source': str(source), 'git_head': head.stdout.strip() if head.returncode == 0 else None, 'original_project_modified': False}
Path(os.environ['VALIDATION_RUN'], 'source.json').write_text(json.dumps(data, ensure_ascii=False, indent=2) + chr(10))
PY
# 不复制 Git、运行日志和本地构建状态；保留验收工作区自己的 target 用于重复构建。
rsync -a --delete --exclude='.git/' --exclude='target/' --exclude='node_modules/' \
    --exclude='.venv/' --exclude='venv/' --exclude='__pycache__/' --exclude='.DS_Store' \
    --exclude='/.maven_build_hash' --exclude='/logs/' --exclude='/.tools/' --exclude='/.cache/' \
    "$VALIDATION_SOURCE/" project/
java -version > "$VALIDATION_RUN/java-version.txt" 2>&1
'''
            }
        }
        stage('项目构建') {
            steps {
                sh '''#!/usr/bin/env bash
set -euo pipefail
args=()
while IFS= read -r argument || [[ -n "$argument" ]]; do
    [[ -z "$argument" ]] || args+=("$argument")
done <<< "$VALIDATION_ARGUMENTS"
cd project
set +e
bash ./package.sh "${args[@]}" 2>&1 | tee "../$VALIDATION_RUN/build.log"
statuses=("${PIPESTATUS[@]}")
set -e
[[ "${statuses[0]}" == 0 ]] || exit "${statuses[0]}"
[[ "${statuses[1]}" == 0 ]] || exit "${statuses[1]}"
'''
            }
        }
        stage('制品核对与归档') {
            steps {
                sh '''#!/usr/bin/env bash
set -euo pipefail
python3 - <<'PY'
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import xml.etree.ElementTree as ET
import zipfile

project = Path('project').resolve()
module = Path(os.environ['VALIDATION_MODULE'])
if not str(module) or module.is_absolute() or '..' in module.parts:
    raise SystemExit('制品模块必须是项目内相对路径')
target = (project / module / 'target').resolve()
if project not in target.parents:
    raise SystemExit('制品模块越界')
properties = target / 'maven-archiver/pom.properties'
if properties.is_file():
    coordinates = dict(line.split('=', 1) for line in properties.read_text().splitlines() if line and not line.startswith('#') and '=' in line)
else:
    # 有些项目关闭 Maven 描述文件；只接受模块 POM 中明确的坐标及父坐标。
    # 属性替换和 Profile 计算留给 Maven，不根据文件名猜测版本。
    pom = ET.parse(project / module / 'pom.xml').getroot()
    ns = {'m': 'http://maven.apache.org/POM/4.0.0'}
    coordinates = {key: (pom.findtext('m:' + key, namespaces=ns) or (pom.findtext('m:parent/m:' + key, namespaces=ns) if key != 'artifactId' else '') or '').strip() for key in ('groupId', 'artifactId', 'version')}
    if any(not value or '${' in value for value in coordinates.values()):
        raise SystemExit('缺少 Maven 元数据且 POM 坐标含未解析属性，拒绝猜测制品')
name = os.environ['VALIDATION_ARTIFACT'].replace('{artifactId}', coordinates.get('artifactId', '')).replace('{version}', coordinates.get('version', ''))
if not coordinates.get('artifactId') or not coordinates.get('version') or not re.fullmatch(r'[A-Za-z0-9_][A-Za-z0-9_.-]*[.]jar', name):
    raise SystemExit('制品名称或 Maven 坐标无效')
artifact = target / name
if not artifact.is_file() or artifact.is_symlink():
    raise SystemExit('指定的当前 JAR 不存在或不是独立文件: ' + name)
with zipfile.ZipFile(artifact) as archive:
    if 'META-INF/MANIFEST.MF' not in archive.namelist() or not any(n.endswith('.class') for n in archive.namelist()):
        raise SystemExit('JAR 缺少清单或 class 文件')
digest = hashlib.sha256(artifact.read_bytes()).hexdigest()
previous = {}
baseline = Path('validation/last-success.json')
if baseline.is_file():
    previous = json.loads(baseline.read_text())
run = Path(os.environ['VALIDATION_RUN'])
output = run / 'artifacts'
output.mkdir()
shutil.copy2(artifact, output / name)
(output / 'SHA256SUMS').write_text(digest + '  ' + name + chr(10))
log = (run / 'build.log').read_text(errors='replace')
data = {'artifact': name, 'module': str(module), 'coordinates': coordinates, 'size': artifact.stat().st_size, 'sha256': digest, 'same_as_previous_success': previous.get('sha256') == digest, 'script_reported_maven_skip': '源码无变更模块，跳过 Maven 构建' in log, 'tests_requested': '--with-tests' in os.environ['VALIDATION_ARGUMENTS'].splitlines(), 'deployment_enabled': False}
(run / 'result.json').write_text(json.dumps(data, ensure_ascii=False, indent=2) + chr(10))
print('制品验证通过: ' + name)
print('与上次成功制品一致: ' + str(data['same_as_previous_success']))
print('脚本报告跳过 Maven: ' + str(data['script_reported_maven_skip']))
PY
'''
                archiveArtifacts artifacts: "${env.VALIDATION_RUN}/artifacts/**", fingerprint: true, allowEmptyArchive: false
            }
        }
    }
    post {
        success {
            sh 'cp "$VALIDATION_RUN/result.json" validation/last-success.json'
        }
        always {
            archiveArtifacts artifacts: "validation/${env.BUILD_NUMBER}/**", allowEmptyArchive: true
        }
    }
}
