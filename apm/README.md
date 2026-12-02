# APM 应用性能管理

> 应用性能监控和管理工具

## 📋 目录说明

| 目录 | 说明 | 功能 |
|------|------|------|
| `skywalking/` | SkyWalking | 分布式追踪和监控 |
| `pours/` | SigNoz 遥测部署 | OpenTelemetry 采集 + ClickHouse 遥测存储栈 (docker-compose) |

## 🚀 快速开始

### 使用 SkyWalking

```bash
cd apm/skywalking
# 根据具体部署方式启动
```

## 🔧 详细说明

### SkyWalking - 分布式追踪

**功能特性**:
- 分布式追踪
- 服务拓扑图
- 性能指标监控
- 告警和通知

**监控能力**:
- 服务调用链
- 数据库调用
- 缓存访问
- 消息队列
- 外部接口

**分析功能**:
- 慢查询分析
- 异常分析
- 性能瓶颈定位
- 资源使用分析

## 🔗 相关链接

- [SkyWalking 官方网站](https://skywalking.apache.org/)
- [SkyWalking 文档](https://skywalking.apache.org/docs/)

## 📝 使用场景

- **性能监控**: 应用性能实时监控
- **问题定位**: 快速定位性能问题
- **容量规划**: 系统容量评估和规划
- **服务治理**: 微服务治理和优化