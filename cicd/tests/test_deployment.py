#!/usr/bin/env python3
"""Offline deployment contracts; Docker, SSH and Jenkins are never contacted."""
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class DeploymentContracts(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='deployment-contract-')
        self.addCleanup(self.temp.cleanup)
        self.directory = Path(self.temp.name).resolve()
        self.bin = self.directory / 'bin'
        self.bin.mkdir()
        self.log = self.directory / 'commands'
        self.env = dict(os.environ, HOME=str(self.directory), PATH=str(self.bin) + ':' + os.environ['PATH'], COMMAND_LOG=str(self.log))
        for key in ('REGISTRY_USER', 'REGISTRY_PASSWORD', 'BASH_ENV', 'DEPLOY_BASE_DIR', 'GZ_FILE_DIR'):
            self.env.pop(key, None)
        docker = self.bin / 'docker'
        docker.write_text('''#!/bin/bash
printf '%s\\n' "$*" >> "$COMMAND_LOG"
case "$1 $2" in
  'container inspect') exit 0 ;;
  'run -d') [[ "${FAIL_RUN:-0}" != 1 ]] ;;
  'inspect --format')
    if [[ "$3" == *Health* ]]; then echo 'true healthy'; else echo true; fi ;;
  'compose version') exit 0 ;;
esac
''')
        docker.chmod(0o755)

    def run_container(self, *args, extra=None):
        return subprocess.run(['/bin/bash', str(ROOT / 'cicd/deploy/container.sh'), *args], env=dict(self.env, **(extra or {})), text=True, capture_output=True, timeout=15)

    def test_dry_run_has_no_docker_calls_or_locks(self):
        result = self.run_container('run', '--image', 'example/app:v1', '--dry-run')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.log.exists())
        self.assertFalse((self.directory / '.cache').exists())

    def test_success_pulls_before_stopping_and_removes_only_old_container(self):
        result = self.run_container('run', '--image', 'example/app:v1', '--name', 'app', '--wait', '1')
        self.assertEqual(result.returncode, 0, result.stderr)
        commands = self.log.read_text().splitlines()
        self.assertLess(commands.index('pull example/app:v1'), commands.index('stop app'))
        self.assertTrue(any(line.startswith('rm app.previous-') for line in commands))
        self.assertFalse(any('prune' in line or 'rmi' in line for line in commands))

    def test_run_failure_restores_old_name_and_running_state(self):
        result = self.run_container('run', '--image', 'app:v2', '--name', 'app', extra={'FAIL_RUN': '1'})
        self.assertNotEqual(result.returncode, 0)
        commands = self.log.read_text().splitlines()
        self.assertTrue(any(re.match(r'rename app.previous-\S+ app$', line) for line in commands))
        self.assertIn('start app', commands)
        self.assertFalse(list((self.directory / '.cache/ops/container-locks').iterdir()))

    def test_compose_data_removal_requires_explicit_purge(self):
        (self.directory / 'compose.yaml').write_text('services: {}\n')
        for purge in (False, True):
            args = ['compose', '--dir', str(self.directory), 'down'] + (['--purge'] if purge else [])
            result = self.run_container(*args)
            self.assertEqual(result.returncode, 0, result.stderr)
            last = self.log.read_text().splitlines()[-1]
            self.assertEqual('--volumes' in last, purge)
            self.assertNotIn('prune', last)

    def test_jenkins_embedded_shell_syntax_and_artifact_checksums(self):
        source = (ROOT / 'cicd/jenkins/mng/Jenkinsfile').read_text()
        blocks = re.findall(r"sh '''(.*?)'''", source, re.S)
        self.assertEqual(len(blocks), 3)
        for block in blocks:
            result = subprocess.run(['/bin/bash', '-n'], input=block, text=True, capture_output=True)
            self.assertEqual(result.returncode, 0, result.stderr)
        project = self.directory / 'workspace'
        (project / 'app/target').mkdir(parents=True)
        package = project / 'package.sh'
        package.write_text("#!/bin/bash\nprintf '1\\tapp\\tapp\\tapp\\n'\n")
        (project / 'app/target/app-1-bin.tar.gz').write_text('old')
        newest = project / 'app/target/app-2-bin.tar.gz'
        newest.write_text('new')
        os.utime(project / 'app/target/app-1-bin.tar.gz', (1, 1))
        artifacts = project / '.ci-artifacts/1'
        env = dict(self.env, WORKSPACE=str(project), ARTIFACT_DIRECTORY=str(artifacts), TARGET_REMOTE='fixture', BUILD_SERVICES='')
        result = subprocess.run(['/bin/bash', '-c', blocks[1]], cwd=project, env=env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([p.name for p in artifacts.glob('*.tar.gz')], [newest.name])
        self.assertIn(newest.name, (artifacts / 'SHA256SUMS').read_text())

    def test_jenkins_uninstall_preserves_home_and_scopes_volume_purge(self):
        install = self.directory / 'jenkins'
        (install / 'home').mkdir(parents=True)
        marker = install / 'home/config.xml'
        marker.write_text('fixture configuration')
        (install / 'docker-compose.yml').write_text('services: {}\n')
        code = 'source "$1"; INSTALL_DIR="$2"; jenkins_compose(){ printf "%s\\n" "$*" >> "$COMMAND_LOG"; }; uninstall_jenkins'
        result = subprocess.run(['/bin/bash', '-c', code, 'fixture', str(ROOT / 'cicd/jenkins/install.sh'), str(install)], env=self.env, text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(marker.read_text(), 'fixture configuration')
        self.assertEqual(self.log.read_text().strip(), 'down')
        code = code.replace('; uninstall_jenkins', '; PURGE_MODE=true; uninstall_jenkins')
        result = subprocess.run(['/bin/bash', '-c', code, 'fixture', str(ROOT / 'cicd/jenkins/install.sh'), str(install)], env=self.env, text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(install.exists())
        self.assertEqual(self.log.read_text().splitlines()[-1], 'down --volumes')

    def test_jenkins_backup_failure_blocks_uninstall(self):
        install = self.directory / 'jenkins'
        install.mkdir()
        (install / 'docker-compose.yml').write_text('services: {}\n')
        code = 'source "$1"; INSTALL_DIR="$2"; BACKUP_MODE=true; backup_jenkins(){ return 7; }; jenkins_compose(){ echo changed >> "$COMMAND_LOG"; }; uninstall_jenkins'
        result = subprocess.run(['/bin/bash', '-c', code, 'fixture', str(ROOT / 'cicd/jenkins/install.sh'), str(install)], env=self.env, text=True, capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(install.exists())
        self.assertFalse(self.log.exists())

    def test_jenkins_generates_valid_independent_management_scripts(self):
        installer = str(ROOT / 'cicd/jenkins/install.sh')
        for mode in ('host', 'docker'):
            install = self.directory / mode
            downloads = self.directory / 'downloads'
            downloads.mkdir(exist_ok=True)
            (downloads / 'jenkins.war').write_text('fixture war')
            code = ('source "$1"; INSTALL_DIR="$2"; DOWNLOAD_DIR="$3"; '
                    'find_existing_jenkins_war(){ :; }; find_existing_java_cmd(){ echo /fixture/java; }; '
                    'check_java_version(){ return 0; }; user_exists(){ return 1; }; install_' + mode)
            result = subprocess.run(['/bin/bash', '-c', code, 'fixture', installer, str(install), str(downloads)], env=self.env, text=True, capture_output=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            for path in install.glob('*.sh'):
                result = subprocess.run(['/bin/bash', '-n', str(path)], text=True, capture_output=True)
                self.assertEqual(result.returncode, 0, path.name + result.stderr)
                if mode == 'host':
                    self.assertNotIn(str(install), path.read_text(), path.name)
            if mode == 'docker':
                text = (install / 'docker-compose.yml').read_text()
                self.assertNotRegex(text, r'@[A-Z_]+@')
                self.assertNotIn('docker.sock', text)
                self.assertNotIn('container_name:', text)

    def test_copied_jenkins_installer_does_not_need_operations_repository(self):
        copied = self.directory / 'independent project'
        copied.mkdir()
        shutil.copy2(ROOT / 'cicd/jenkins/install.sh', copied / 'install.sh')
        result = subprocess.run(['/bin/bash', str(copied / 'install.sh'), '--mode', 'host', '--dry-run'], env=self.env, cwd=copied, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse((self.directory / 'jenkins').exists())

    def test_copied_blue_green_requires_explicit_topology_and_supports_preview(self):
        copied = self.directory / 'independent project'
        copied.mkdir()
        entry = copied / 'blue-green.sh'
        shutil.copy2(ROOT / 'java/java-app/blue-green.sh', entry)
        result = subprocess.run(['/bin/bash', str(entry), '--dry-run', 'prepare'], env=self.env, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        env = dict(self.env, BLUE_REMOTE='blue-alias', GREEN_REMOTE='user@green-alias', BLUE_IP='blue.internal', GREEN_IP='green.internal')
        result = subprocess.run(['/bin/bash', str(entry), '--dry-run', 'prepare'], env=env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('blue-alias', result.stdout)
        self.assertFalse(self.log.exists())

    def test_blue_green_prepare_preserves_existing_environment(self):
        remote = self.directory / 'remote-home'
        application = remote / 'custom apps'
        application.mkdir(parents=True)
        original = 'OTHER_SETTING=preserved\nSKYWALKING_ENABLED=false\n'
        (application / '.env').write_text(original)
        ssh = self.bin / 'ssh'
        ssh.write_text('''#!/usr/bin/env python3
import os, shlex, subprocess, sys
args=shlex.split(sys.argv[-1])
result=subprocess.run(args, input=sys.stdin.read(), text=True, env=dict(os.environ, HOME=os.environ['REMOTE_HOME']))
sys.exit(result.returncode)
''')
        ssh.chmod(0o755)
        env = dict(self.env, BLUE_REMOTE='blue', GREEN_REMOTE='green', BLUE_IP='blue.internal', GREEN_IP='green.internal', REMOTE_HOME=str(remote), REMOTE_DEPLOY_DIR='custom apps')
        result = subprocess.run(['/bin/bash', str(ROOT / 'java/java-app/blue-green.sh'), 'prepare'], env=env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        text = (application / '.env').read_text()
        self.assertIn('OTHER_SETTING=preserved', text)
        self.assertIn('SKYWALKING_ENABLED=false', text)
        self.assertIn('DEPLOY_COLOR=green', text)
        self.assertTrue((application / '.env.previous').exists())


if __name__ == '__main__':
    unittest.main()
