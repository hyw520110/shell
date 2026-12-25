## MaxKB

### 用途

MaxKB 是一个本地知识库工具，用于存储和检索信息。此脚本用于自动化 MaxKB 的安装和配置过程。

### 用法

1.  **安装 MaxKB**: 
    ```bash
    bash ai/maxkb/maxkb.sh install
    ```
2.  **检查 MaxKB 状态**: 
    ```bash
    bash ai/maxkb/maxkb.sh check
    ```
3.  **卸载 MaxKB**: 
    ```bash
    bash ai/maxkb/maxkb.sh uninstall
    ```

### 环境变量

*   `INSTALL_DIR`: 指定 MaxKB 的安装目录。如果未设置，默认为 `/usr/local/maxkb`。
*   `MAXKB_PORT`: 指定 MaxKB 运行的端口。如果未设置，默认为 `8080`。

### 验证方式

安装完成后，可以通过访问 `http://<服务器IP>:<MaxKB_PORT>` 来验证 MaxKB 是否正常运行。同时，可以运行 `bash ai/maxkb/maxkb.sh check` 命令来检查 MaxKB 的运行状态。