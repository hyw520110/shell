# RocketMQ 运维脚本

本目录保存安装、启停与公共运维代码。发行包配套工具使用实际安装目录中该版本提供的脚本。

默认安装目录为 `~/rocketmq`，下载目录为 `~/Downloads`。安装、启动和停止拒绝运维仓库内部及危险目录；`cluster-startup.sh` 仅转发到 `start.sh`，不再把仓库当作安装目录。

```bash
bash mq/rocketmq/bin/start.sh --dir ~/rocketmq --mode standalone
bash mq/rocketmq/bin/start.sh --dir ~/rocketmq --mode 2 --broker a
bash mq/rocketmq/bin/stop.sh --dir ~/rocketmq
```

单机启动复用安装目录中的 `conf/broker.conf`，也可通过 `--config FILE` 指定。已有 brokerIP1 保持不变，缺少时只为当前启动补入本机 IP。

## 缓存运维

统一使用 `os/utils/cachemanager.sh`，先预览：

```bash
bash os/utils/cachemanager.sh clean --dry-run
bash os/utils/cachemanager.sh monitor zone 1 --dry-run
bash os/utils/cachemanager.sh config --extra-kbytes 3000000 --min-kbytes 1000000 --swappiness 0 --dry-run
```

zone 模式检查 Normal zone 水位，先清类型 3 再清类型 1；MemAvailable 是独立模式。`config GB` 使用二进制换算，指定 kB 数值时使用 `--extra-kbytes/--min-kbytes`，并明确设置目标参数。整机调优按发行包说明单独评估，不在启动时隐式应用。
