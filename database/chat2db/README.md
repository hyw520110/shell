# Chat2DB

Chat2DB 数据库管理客户端（macOS DMG）安装/状态/卸载脚本。

## 依赖

- macOS
- `hdiutil`（系统自带）、`unzip`（zip 包兜底）
- 下载：`adl`（可用时优先）或 `curl`

## 用法

```bash
bash chat2db.sh               # 安装（默认 5.3.8）
bash chat2db.sh --status      # 查看安装状态与版本
bash chat2db.sh --uninstall   # 卸载
bash chat2db.sh --print-url   # 打印下载地址
CHAT2DB_VERSION=5.3.8 bash chat2db.sh
```

## 验证

```bash
ls /Applications/Chat2DB\ Community.app
```

## 卸载

```bash
bash chat2db.sh --uninstall
```
