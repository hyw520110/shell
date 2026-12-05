#!/usr/bin/env python3
"""Offline contract tests: all projects, tools and service commands are fixtures."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import unittest

SCRIPTS = Path(__file__).resolve().parents[1]


class ScriptContracts(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='java-contract-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.project = self.root / 'project with spaces'
        self.project.mkdir()
        self.home = self.root / 'home'
        self.home.mkdir()
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        for name in ('package.sh', 'start.sh', 'stop.sh', 'status.sh', 'deploy.sh'):
            shutil.copy2(SCRIPTS / name, self.project / name)
        shutil.copy2(SCRIPTS / 'skywalking-agent.sh', self.project / 'skywalking-agent.sh')
        self.env = dict(os.environ, HOME=str(self.home), PATH=str(self.bin) + ':' + os.environ['PATH'])
        for key in ('BASH_ENV', 'MAVEN_COMMAND', 'JAVA_HOME', 'JAVA_BIN', 'MAVEN_HOME', 'MVND_HOME', 'USE_MVND', 'GIT_PREVIOUS_SUCCESSFUL_COMMIT', 'SKYWALKING_AGENT_HOME', 'SKYWALKING_ENABLED', 'JAVA_RUNTIME_SCRIPTS_DIR', 'LOG_HOME', 'APP_HOME', 'SERVICES_BASE_DIR'):
            self.env.pop(key, None)
        self.env['FIXTURE_ROOT'] = str(self.project)
        self.env['MAVEN_COMMAND'] = str(self.bin / 'mvn')
        self.tool('java', '#!/bin/bash\necho \'openjdk version "21.0.2"\' >&2\n')
        self.tool('mvn', '''#!/usr/bin/env python3
import json, os, pathlib, sys, xml.etree.ElementTree as E
root=pathlib.Path(os.environ['FIXTURE_ROOT'])
with (root/'calls.jsonl').open('a') as stream: stream.write(json.dumps(sys.argv[1:])+'\\n')
if os.environ.get('FAIL_BUILD') == '1': sys.exit(7)
for pom in root.rglob('pom.xml'):
    if 'target' in pom.parts: continue
    tree=E.parse(pom).getroot()
    if tree.find('modules') is not None: continue
    name=tree.findtext('artifactId')
    target=pom.parent/'target'
    (target/'classes').mkdir(parents=True, exist_ok=True)
    (target/(name+'-1.jar')).write_text('fixture '+name)
print('[INFO] BUILD SUCCESS')
''')

    def tool(self, name, code):
        path = self.bin / name
        path.write_text(code)
        path.chmod(0o755)
        return path

    def module(self, relative, artifact, deps=(), boot=True):
        directory = self.project / relative
        directory.mkdir(parents=True, exist_ok=True)
        dependencies = ''.join('<dependency><artifactId>' + item + '</artifactId></dependency>' for item in deps)
        plugin = '<build><plugins><plugin><artifactId>spring-boot-maven-plugin</artifactId><configuration><mainClass>demo.AppApplication</mainClass></configuration></plugin></plugins></build>' if boot else ''
        (directory / 'pom.xml').write_text('<project><artifactId>' + artifact + '</artifactId><dependencies>' + dependencies + '</dependencies>' + plugin + '</project>\n')
        source = directory / 'src/main/java/demo/AppApplication.java'
        source.parent.mkdir(parents=True, exist_ok=True)
        source.write_text('class AppApplication {}')

    def reactor(self, modules):
        (self.project / 'pom.xml').write_text('<project>\n<artifactId>fixture</artifactId>\n<packaging>pom</packaging>\n<modules>\n' + ''.join('<module>' + item + '</module>\n' for item in modules) + '</modules>\n</project>\n')

    def invoke(self, script='package.sh', *args, extra=None, check=True):
        result = subprocess.run(['/bin/bash', str(self.project / script), *args], env=dict(self.env, **(extra or {})), cwd=self.root, text=True, errors='replace', capture_output=True, timeout=25)
        if check:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def calls(self):
        path = self.project / 'calls.jsonl'
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def single(self):
        self.module('.', 'app')

    def test_help_and_preview_do_not_write_cache(self):
        self.single()
        self.invoke('package.sh', '--help')
        self.invoke('package.sh', '--dry-run')
        self.assertFalse((self.home / '.cache').exists())
        self.assertEqual(self.calls(), [])

    def test_relocated_bundle_does_not_reference_operations_paths(self):
        self.single()
        for path in self.project.glob('*.sh'):
            text = path.read_text()
            self.assertNotIn('/Users/mac/', text, path.name)
            self.assertNotIn('workspace/shell', text, path.name)
            self.assertNotIn('../../apm/', text, path.name)
        self.invoke('package.sh', '--list-modules', '--format=tsv')
        self.invoke('deploy.sh', '--dry-run')
        for name in ('start.sh', 'stop.sh', 'status.sh'):
            self.invoke(name, '--help')

    def test_remote_alias_keeps_ssh_user_configuration(self):
        code = 'source "$1"; is_local_remote(){ return 1; }; normalize_remotes app-test; printf "%s" "$REMOTES_STR"'
        result = subprocess.run(['/bin/bash', '-c', code, 'fixture', str(self.project / 'deploy.sh')], env=self.env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, 'app-test')

    def test_project_path_with_regex_characters_and_single_line_modules(self):
        renamed = self.root / 'project [copy]|test'
        self.project.rename(renamed)
        self.project = renamed
        self.env['FIXTURE_ROOT'] = str(renamed)
        self.reactor(['app', 'other'])
        pom = self.project / 'pom.xml'
        pom.write_text(pom.read_text().replace('<module>app</module>\n<module>other</module>', '<module>app</module><module>other</module>'))
        self.module('app', 'app')
        self.module('other', 'other')
        result = self.invoke('package.sh', '--list-modules', '--format=tsv')
        self.assertIn('\tapp\tapp\tapp', result.stdout)
        self.assertIn('\tother\tother\tother', result.stdout)

    def test_failure_retry_and_success_cache(self):
        self.single()
        result = self.invoke('package.sh', '--local-run', extra={'FAIL_BUILD': '1'}, check=False)
        self.assertEqual(result.returncode, 7)
        self.assertFalse((self.home / '.cache').exists())
        self.invoke('package.sh', '--local-run')
        self.invoke('package.sh', '--local-run')
        self.assertEqual(len(self.calls()), 2)

    def test_missing_artifact_and_pom_change_rebuild(self):
        self.single()
        self.invoke('package.sh', '--local-run')
        (self.project / 'target/app-1.jar').unlink()
        self.invoke('package.sh', '--local-run')
        with (self.project / 'pom.xml').open('a') as stream:
            stream.write('<!-- changed -->\n')
        self.invoke('package.sh', '--local-run')
        self.assertEqual(len(self.calls()), 3)

    def test_profile_and_explicit_force(self):
        self.single()
        self.invoke('package.sh', '--local-run')
        self.invoke('package.sh', '--local-run', '-P', 'prod')
        self.invoke('package.sh', '--local-run', '-P', 'prod', '--force-build')
        self.assertEqual(len(self.calls()), 3)

    def test_java_home_overrides_older_java_on_path(self):
        self.single()
        pom = self.project / 'pom.xml'
        pom.write_text(pom.read_text().replace('</project>', '<properties><java.version>21</java.version></properties></project>'))
        self.tool('java', '#!/bin/bash\necho \'openjdk version "11.0.1"\' >&2\n')
        home = self.root / 'jdk21'
        (home / 'bin').mkdir(parents=True)
        java = home / 'bin/java'
        java.write_text('#!/bin/bash\necho \'openjdk version "21.0.2"\' >&2\n')
        java.chmod(0o755)
        self.invoke('package.sh', '--local-run', extra={'JAVA_HOME': str(home)})

    def test_preview_never_installs_mvnd(self):
        self.single()
        self.tool('mvnd', '#!/bin/bash\nexit 1\n')
        installer = self.tool('installer', '#!/bin/bash\ntouch "$FIXTURE_ROOT/unexpected-install"\nexit 1\n')
        self.invoke('package.sh', '--dry-run', extra={'MAVEN_COMMAND': 'auto', 'USE_MVND': 'true', 'MVND_INSTALL_SCRIPT': str(installer)})
        self.assertFalse((self.project / 'unexpected-install').exists())

    def test_positional_profile_is_preserved_and_unknown_option_fails(self):
        self.single()
        self.invoke('package.sh', '--local-run', 'prod')
        self.assertIn('-Pprod', self.calls()[-1])
        self.assertNotEqual(self.invoke('package.sh', '--unrecognized', check=False).returncode, 0)

    def test_nested_entry_and_java8_pom_keep_global_settings(self):
        self.single()
        pom = self.project / 'pom.xml'
        pom.write_text(pom.read_text().replace('</project>', '<properties><java.version>1.8</java.version></properties></project>'))
        nested = self.project / 'scripts/java-app'
        nested.mkdir(parents=True)
        shutil.copy2(self.project / 'package.sh', nested / 'package.sh')
        settings = self.project / 'settings.xml'
        settings.write_text('<settings/>')
        result = subprocess.run(['/bin/bash', str(nested / 'package.sh'), '--local-run'], env=dict(self.env, MAVEN_GLOBAL_SETTINGS=str(settings)), capture_output=True, text=True, timeout=25)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('--global-settings', self.calls()[-1])
        self.assertIn(str(settings), self.calls()[-1])

    def test_nested_dependency_change_expands_transitively(self):
        self.reactor(['common', 'group'])
        self.module('common', 'common', boot=False)
        self.module('group/middle', 'middle', ['common'], boot=False)
        self.module('group/app', 'app', ['middle'])
        (self.project / 'group/pom.xml').write_text('<project><artifactId>group</artifactId><packaging>pom</packaging><modules>\n<module>middle</module>\n<module>app</module>\n</modules></project>')
        self.invoke('package.sh', '--local-run')
        (self.project / 'common/src/main/java/demo/AppApplication.java').write_text('changed')
        self.invoke('package.sh', '--local-run')
        args = self.calls()[-1]
        self.assertIn('-pl', args)
        self.assertEqual(set(args[args.index('-pl') + 1].split(',')), {'common', 'group/middle', 'group/app'})
        self.assertIn('install', args)

    def test_reactor_with_assembly_configuration_lists_child_services(self):
        self.reactor(['app'])
        self.module('app', 'app')
        pom = self.project / 'pom.xml'
        pom.write_text(pom.read_text().replace('</project>', '<build><plugins><plugin><artifactId>maven-assembly-plugin</artifactId></plugin></plugins></build></project>'))
        result = self.invoke('package.sh', '--list-modules', '--format=tsv')
        self.assertEqual(result.stdout.strip(), '1\tapp\tapp\tapp')

    def test_missing_jar_stops_startup_before_java_launch(self):
        self.single()
        result = self.invoke('start.sh', '--timeout', '1', check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('无法确定可启动 JAR', result.stderr)
        self.assertFalse(list(self.project.glob('*.pid')))

    def test_batch_start_uses_root_startup_entry(self):
        app = self.home / 'webapps/app'
        app.mkdir(parents=True)
        (app / 'startup.sh').write_text('#!/bin/bash\nprintf started > started-marker\n')
        self.invoke('start.sh', '--all')
        self.assertEqual((app / 'started-marker').read_text(), 'started')

    def test_single_service_package_contains_runtime_and_yaml(self):
        self.single()
        self.invoke('package.sh')
        archives = list((self.project / 'target').glob('*.tar.gz'))
        self.assertEqual(len(archives), 1)
        with tarfile.open(archives[0]) as archive:
            names = archive.getnames()
        for script in ('start.sh', 'stop.sh', 'status.sh', 'skywalking-agent.sh'):
            self.assertTrue(any(name.endswith('/bin/' + script) for name in names), script)

    def test_status_failure_propagates(self):
        app = self.home / 'webapps/app/bin'
        app.mkdir(parents=True)
        for name in ('start.sh', 'stop.sh'):
            path = app / name
            path.write_text('#!/bin/bash\nexit 7\n')
            path.chmod(0o755)
        self.tool('timeout', '#!/bin/bash\nshift\nexec "$@"\n')
        for command in ('start', 'stop'):
            result = self.invoke('status.sh', command, 'app', check=False)
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_package_receipt_reuses_archive_and_refreshes_changed_runtime(self):
        self.single()
        self.invoke('package.sh')
        archive = next((self.project / 'target').glob('*-bin.tar.gz'))
        before = archive.stat().st_mtime_ns
        self.invoke('package.sh')
        self.assertEqual(archive.stat().st_mtime_ns, before)
        with (self.project / 'start.sh').open('a') as stream:
            stream.write('\n# fixture runtime change\n')
        self.invoke('package.sh')
        self.assertNotEqual(archive.stat().st_mtime_ns, before)

    def test_deploy_checksum_rejects_corrupted_package(self):
        manifest = self.project / 'SHA256SUMS'
        manifest.write_text('0' * 64 + '  app.tar.gz\n')
        (self.project / 'app.tar.gz').write_text('corrupt')
        code = 'source "$1"; GZ_FILE_DIR="$2"; verify_package_checksums'
        result = subprocess.run(['/bin/bash', '-c', code, 'fixture', str(self.project / 'deploy.sh'), str(self.project)], env=self.env, text=True, capture_output=True)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_watch_default_parses_without_unbound_variable(self):
        # Execute a snapshot with the display replaced, keeping argument parsing real.
        path = self.project / 'status.sh'
        text = path.read_text()
        text = text.replace('            list_services\n            sleep "$WATCH_INTERVAL"', '            exit 0\n            sleep "$WATCH_INTERVAL"')
        path.write_text(text)
        self.invoke('status.sh', '--watch')
        self.assertNotEqual(self.invoke('status.sh', '--watch', '0', check=False).returncode, 0)

    def test_agent_disabled_and_explicit_backend(self):
        helper = self.project / 'skywalking-agent.sh'
        code = 'source "$1"; log_warn(){ :; }; log_info(){ :; }; SKYWALKING_ENABLED=false; configure_skywalking_jvm_opts -Xmx256m'
        result = subprocess.run(['/bin/bash', '-c', code, 'fixture', str(helper)], env=self.env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), '-Xmx256m')
        code = 'source "$1"; log_warn(){ :; }; SW_AGENT_COLLECTOR_BACKEND_SERVICES=custom-host:11800; resolve_skywalking_backend_service'
        result = subprocess.run(['/bin/bash', '-c', code, 'fixture', str(helper)], env=self.env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), 'custom-host:11800')


if __name__ == '__main__':
    unittest.main()
