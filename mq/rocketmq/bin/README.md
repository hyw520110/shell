### Operating system tuning
Before deploying broker servers, it's highly recommended to run **os.sh**, which is to optimize your operating system for better performance.

## Notice
### os.sh should be executed only once with root permission.
### os.sh parameter settings are for reference purpose only. You can tune them according to your target host configurations.


### Start broker
* Unix platform

  `nohup sh mqbroker &`

### Shutdown broker
  sh mqshutdown broker

### Start Nameserver
* Unix platform

  `nohup sh mqnamesrv &`

### Shutdown Nameserver
    sh mqshutdown namesrv

### Update or create Topic
    sh mqadmin updateTopic -b 127.0.0.1:10911 -t TopicA

### Update or create subscription group
    sh mqadmin updateSubGroup -b 127.0.0.1:10911 -g SubGroupA

### 单机旧入口迁移

原 `single-startup.sh`、`single-stop.sh` 的入口统一为 `start.sh -m standalone` 和 `stop.sh`。单机启动自动读取安装目录 `conf/broker.conf`，也可用 `--config FILE` 显式指定；缺少显式配置文件时会在启动任何服务前报错。已有 `brokerIP1` 保持不变，缺少时仅为当前启动补入本机 IP，不改写配置文件。未提供且不存在默认配置时使用开发默认参数。
