# TiDB 运维入口

程序默认安装在 `/opt/tidb`，数据默认位于 `/data/tidb`；安装、启停入口拒绝运维仓库内部、仓库祖先目录、根目录和用户主目录作为操作目标。官方程序从发行包取得，不放入本运维目录。

## 逻辑备份与导出

`backup.sh` 为统一备份/导出脚本（支持 `backup|export` 模式，省略模式时默认 backup）；`export.sh` 转发为 `backup.sh export ...`，参数逐个传递。连接密码优先从 `MYSQL_PWD` 环境变量读取，兼容 `TIDB_PASSWORD` 和 `-p`。未提供密码且在交互终端执行时隐藏输入；dry-run 不询问密码。不输出密码、不把密码放进 mysql/mysqldump 子进程参数。

```bash
# 只预览；不连接数据库、不创建目录
bash database/tidb/backup.sh -b ~/tidb-backups -D app --dry-run
bash database/tidb/export.sh -b ~/tidb-exports -D app -t users --no-compress --dry-run
```

backup 固定压缩为 `.sql.gz`；export 可指定表及 `--no-compress`。保留 `tidb_backup_`、`tidb_export_` 两种文件名前缀，默认只清理当前模式 7 天前的文件；可用 `--retention-days N` 或 `--no-cleanup` 调整。失败时删除本次未完成输出；文件权限为 600。`-D all` 枚举用户数据库，跳过系统数据库；表导出必须指定数据库。输出目录必须在运维仓库外，缺少客户端命令时直接报错，不安装依赖。

`import.sh` 仍是独立导入功能，不与只读导出引擎混用。
