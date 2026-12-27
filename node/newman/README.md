# Newman

Postman 集合的命令行执行器（newman），用于 CI 中跑接口测试。

## 依赖

- Node.js（含 npm）

## 用法

```bash
bash newman.sh                # 安装（默认 6.2.1）
bash newman.sh --check        # 检查版本与路径
bash newman.sh --uninstall --yes
newman run collection.json
```

## 验证

```bash
newman --version
```

## 卸载

```bash
bash newman.sh --uninstall --yes
```
