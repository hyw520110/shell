# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What This Is

A collection of Bash automation scripts for ops and dev workflows: dev environment setup, middleware deployment, monitoring, security auditing, CI/CD, and an AI toolchain manager. Everything is Bash, organized into top-level directories by domain (`java/`, `database/`, `docker/`, `network/`, `ai/`, etc.). Scripts target both Linux (CentOS/Ubuntu/Debian/Rocky/Alma/RHEL) and macOS, and must stay compatible with Bash 3.2+ (macOS ships 3.2).

Documentation and user-facing strings are written in Chinese. Match that convention when editing existing scripts.

## Common Commands

There is no central build system, package manifest, or test runner. Scripts are run directly:

```bash
bash <category>/<script>.sh           # run a script
bash java/jdk/install-jdk17.sh        # e.g. install JDK 17
bash java/jdk/switch-java.sh --version 11
```

Linting uses shellcheck (install via your package manager, e.g. `brew install shellcheck` or `apt install shellcheck`):

```bash
shellcheck path/to/script.sh
```

Cross-host sync (sky → star machines, auto-detects direction by user/hostname):

```bash
bash sync_and_run.sh
```

There is no automated test suite. Validate changes by running scripts in a disposable environment; the project convention is to verify compatibility on both CentOS and Ubuntu.

## AI Hub (`ai/`)

The most substantial subsystem. `ai/ai-hub.sh` is an interactive lifecycle manager for AI tools (CLI clients, agents, native IDEs, gateways, inference runtimes) plus MCP servers and Skills.

Architecture (control plane vs implementation plane):

- `ai/ai-hub.sh` — main entry point. Sources `ai/lib/loader.sh`.
- `ai/lib/` — core framework. `loader.sh` sources modules in a fixed order (`utils.sh` must load first since it provides logging; then `assoc.sh`, `json.sh`, `proxy.sh`, `cache.sh`, `config.sh`, `config-defaults.sh`, `tools.sh`, `system.sh`, `chrome.sh`, `menu.sh`). When adding a module, register it in `loader.sh`.
- `ai/conf/` — control plane (data only). Tool metadata under `conf/tools/<编号-分类>/<形态>/<tool>.json` (for example `01-agent-AI客户端/01-cli-终端/`); shared config under `conf/mcp/` and `conf/skills/`; `conf/global.json` is the root config.
- `ai/<tool-name>/` — implementation plane. Each tool's own script, README, templates, and runtime resources live in its same-named directory; `ai/gateway/` only keeps resources that need a fuller tree (such as sub2api docker-compose and templates).

Tools are declarative: a tool is defined by a JSON file (see `conf/tools/01-agent-AI客户端/01-cli-终端/antigravity.json` for the shape — `id`, `install.methods[]` with `command`/`check`/`uninstall`, `update`, `config.operations`). To add a tool, add its metadata JSON under the right `conf/tools/<编号-分类>/<NN-key-中文名称>/` dir and put the implementation script in the matching `ai/<tool-id>/<tool-id>.sh`. Bash 3.2 lacks associative arrays, so the code guards them behind `_USE_ASSOC_ARRAY` (see `ai/lib/assoc.sh`).

`ai/lib/utils.sh` is the shared utility layer: logging (`info_log`/`warn_log`/`error_log`/`debug_log`/`success_log`/`success_msg`), safe execution (`run_with_timeout`), predicates (`command_exists`, `file_exists`), path/time helpers (`expand_path`, `get_timestamp`), and exit cleanup (`cleanup`, `handle_interrupt`, `_init_temp_files`). Reuse these rather than reimplementing.

## Script Conventions

Standard structure for middleware/tool directories:

```
<name>/
├── install-<name>.sh / uninstall-<name>.sh
├── config-<name>.sh / start-<name>.sh / stop-<name>.sh / status-<name>.sh
├── backup-<name>.sh / restore-<name>.sh / upgrade-<name>.sh
├── monitor-<name>.sh / health-<name>.sh
├── conf/      # config templates
├── docker/    # Dockerfile, docker-compose.yml
└── README.md
```

Required patterns (see `readme.md` "脚本编写规范" for the full spec):

- Header comment block with Script Name / Description / Author / Date / Version.
- `set -euo pipefail` plus an `error_exit` helper and `trap '...' ERR`.
- Timestamped logging: `log_info`/`log_warn`/`log_error`/`log_debug` (debug gated by `DEBUG=1`).
- Standard checks: `check_root`, `check_os`, `check_port` before acting.
- Idempotency, rollback on failure, version pinning for key components, and a post-install health check.
- Resolve the script's own dir via `BASH_SOURCE` (and follow symlinks where needed — see `git/giter.sh` `resolve_script_path`) rather than assuming `pwd`.

Install modes a script may support: `binary`, `package`, `source`, `docker`, `docker-compose`, `k8s`, `helm`, `standalone`.

## Naming & Commits

- Directories: lowercase kebab-case. Every tool dir must have a `README.md`.
- Scripts: `install-<name>.sh`, `uninstall-<name>.sh`, `config-<name>.sh`.
- Exception (match the directory's existing style): when sibling scripts are unprefixed, the installer follows — tool collections (`ide/`, `brew/`, `network/`, `network/tools/`, `tts/`, `ai/vllm/`) and single-file tool dirs (only one script in the dir: `sqlfluff/`, `browser/`, `playwright/`, `go/`, `web-server/*/`, `bigdata/*/`, `cicd/*/bin/`, etc.) use `<name>.sh`; verb-name dirs (`database/tidb/` with backup/export/startup…) use `install.sh`; service deploy dirs whose installer sits beside `start.sh`/`stop.sh`/`startup.sh`, and paired `install-<name>.sh` / `uninstall-<name>.sh` deploy dirs (e.g. `docker/harbor/bin/`, `java/xxl-job/`, `sonarqube/bin/`) keep the `install-` prefix, since install and run are different layers.
- Commit messages use Conventional Commits prefixes: `feat:`, `fix:`, `docs:`, `style:`, `refactor:`, `test:`, `chore:` (Chinese subject lines are common).

## Secrets

Never hardcode passwords or credentials. Read from environment variables with prompts as fallback, e.g. `DB_PASSWORD="${DB_PASSWORD:-...}"`. Set restrictive file permissions on generated config (`chmod 600`). Create temp files with `mktemp` and clean them up via `trap ... EXIT`.
