# Locust 性能测试

> Locust 分布式负载测试工具

## 📋 目录说明

| 脚本文件 | 说明 | 版本检测 | 帮助函数 |
|---------|------|---------|---------|
| `run_bench.py` | Locust 性能测试运行器 | ❌ | ❌ |
| `distributedbench.py` | 分布式性能测试 | ❌ | ❌ |
| `config.py` | 配置管理 | ❌ | ❌ |
| `docker-compose.yml` | Docker 部署配置 | - | - |
| `Dockerfile` | Docker 镜像构建 | - | - |

## 🚀 快速开始

### 从旧 webTest 入口迁移

统一使用本目录的 `distributedbench.sh` 和 `distributedbench.py`，不再保留第二份同名脚本。测试目标必须是已授权系统；以下地址为占位示例。

```bash
# 自定义 GET 路由（要求返回 200），兼容 LOCUST_ADDITIONAL_PATHS 环境变量
bash locust/distributedbench.sh -H http://test-host:8080 -u 1 -r 1 -t 10 -A '/about,关于;/health,健康'

# master：等待 2 个远端 worker，通信端口默认 5557
bash locust/distributedbench.sh -H http://test-host:8080 -u 1 -r 1 -t 10 -M 2 -P 5557
# 每台 worker：填写 master 地址；自定义路由需在 worker 同样传入
bash locust/distributedbench.sh -W master-host -P 5557 -A '/about,关于;/health,健康'
```

`-d` 保留为本机多核分布式模式。`-W` 只启动 worker，不创建 master 报告；远端模式不自动 SSH 部署或修改防火墙。脚本只回收自己启动的本地 worker，不按名称终止其他测试进程。

### 使用 Docker 部署

```bash
cd locust
docker-compose up -d
```

### 运行性能测试

```bash
cd locust
python3 run_bench.py
```

## 🔧 详细说明

### 功能特性

**性能测试**:
- HTTP/HTTPS 协议支持
- 分布式执行
- 实时监控
- 报告生成

**测试场景**:
- 负载测试
- 压力测试
- 稳定性测试
- 容量测试

**监控指标**:
- RPS (每秒请求数)
- 响应时间
- 错误率
- 用户并发数

### 访问界面

- **Locust 控制台**: http://localhost:8089
- **测试报告**: 自动生成 HTML 报告

## 🔗 相关链接

- [Locust 官方网站](https://locust.io/)
- [Locust 文档](https://docs.locust.io/)

## 📝 使用场景

- **负载测试**: 测试系统承载能力
- **压力测试**: 发现系统性能瓶颈
- **稳定性测试**: 长时间运行测试
- **性能优化**: 优化系统性能
