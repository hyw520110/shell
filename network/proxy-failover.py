#!/usr/bin/env python3
"""
前端代理 — TCP 级转发，支持 HTTP/SOCKS mixed-port，后端不可用自动切换
后端列表按优先级排列，健康检查周期探测，连接时转发到当前健康的后端。
"""
import asyncio
import argparse
import os
import shutil
import sys
import time
from urllib.parse import urlsplit

LISTEN_HOST = "127.0.0.1"
LISTEN_PORT = 7890

# 后端列表（优先级从高到低）
BACKENDS = [
    ("127.0.0.1", 7891, "Clash Verge Rev"),
    ("127.0.0.1", 7894, "Clash Meta"),
    ("127.0.0.1", 7892, "ClashX Meta"),
]

HEALTH_INTERVAL = 15   # 健康检查间隔（秒）
CONNECT_TIMEOUT = 5    # 后端连接超时（秒）
HEALTH_TIMEOUT = 3     # 健康检查超时（秒）

# 健康检查 URL 列表：所有 URL 都通才算后端健康
HEALTH_URLS = [
    ("https://www.google.com/generate_204", "204"),
    ("https://chatgpt.com", "200"),
]

# 显式设置地址时替换默认目标；状态码由 CLI 校验，避免导入时报 traceback。
if "PROXY_HEALTH_URL" in os.environ or "PROXY_HEALTH_STATUS" in os.environ:
    HEALTH_URLS = [(os.environ.get("PROXY_HEALTH_URL", HEALTH_URLS[0][0]),
                    os.environ.get("PROXY_HEALTH_STATUS", "204"))]
healthy_backend = None
healthy_backends = []
last_health_check = 0.0
health_lock = asyncio.Lock()


async def check_backend(host: str, port: int) -> bool:
    """通过代理完成 HTTP(S) 请求；所有健康检查 URL 都通才算健康。"""
    for url, expected_status in HEALTH_URLS:
        process = None
        try:
            process = await asyncio.create_subprocess_exec(
                "curl", "--disable", "--silent", "--show-error", "--noproxy", "",
                "--proxy", f"http://{host}:{port}",
                "--connect-timeout", str(HEALTH_TIMEOUT), "--max-time", str(HEALTH_TIMEOUT),
                "--output", os.devnull, "--write-out", "%{http_code}", url,
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL,
            )
            output, _ = await asyncio.wait_for(process.communicate(), timeout=HEALTH_TIMEOUT + 1)
            if process.returncode != 0 or output.decode("ascii", errors="replace") != expected_status:
                return False
        except (OSError, asyncio.TimeoutError):
            return False
        finally:
            if process is not None and process.returncode is None:
                try:
                    process.kill()
                except ProcessLookupError:
                    pass
                await process.communicate()
    return True


async def refresh_backends(force=False):
    global healthy_backend, healthy_backends, last_health_check
    async with health_lock:
        if not force and time.monotonic() - last_health_check < HEALTH_INTERVAL:
            return
        results = await asyncio.gather(*(check_backend(host, port) for host, port, _ in BACKENDS))
        healthy_backends = [index for index, result in enumerate(results) if result]
        selected = healthy_backends[0] if healthy_backends else None
        if selected is None or selected != healthy_backend:
            if selected is None:
                print("[WARN] 所有后端代理请求检查失败", flush=True)
            else:
                host, port, name = BACKENDS[selected]
                print(f"[SWITCH] → {name} ({host}:{port})", flush=True)
        healthy_backend = selected
        last_health_check = time.monotonic()


async def health_check():
    """周期健康检查，自动切换到可用的后端"""
    while True:
        await asyncio.sleep(HEALTH_INTERVAL)
        await refresh_backends(force=True)


async def handle_client(client_reader, client_writer):
    """转发客户端连接到当前健康后端"""
    global healthy_backend, healthy_backends
    await refresh_backends()
    backend_writer = None
    # 只连接实际代理请求检查通过的后端，避免退回到仅能接受 TCP 的坏内核。
    candidates = list(healthy_backends)
    if healthy_backend in candidates:
        candidates.remove(healthy_backend)
        candidates.insert(0, healthy_backend)
    for index in candidates:
        host, port, name = BACKENDS[index]
        try:
            backend_reader, backend_writer = await asyncio.wait_for(
                asyncio.open_connection(host, port), timeout=CONNECT_TIMEOUT,
            )
            healthy_backend = index
            break
        except (OSError, asyncio.TimeoutError):
            healthy_backends = [item for item in healthy_backends if item != index]
            continue
    if backend_writer is None:
        client_writer.close()
        await client_writer.wait_closed()
        return

    async def pump(src, dst):
        try:
            while True:
                data = await src.read(65536)
                if not data:
                    break
                dst.write(data)
                await dst.drain()
        except Exception:
            pass
        finally:
            try:
                dst.close()
            except Exception:
                pass

    try:
        await asyncio.gather(
            pump(client_reader, backend_writer),
            pump(backend_reader, client_writer),
        )
    finally:
        backend_writer.close()
        client_writer.close()


async def main():
    await refresh_backends(force=True)
    server = await asyncio.start_server(handle_client, LISTEN_HOST, LISTEN_PORT)
    print(f"[START] 前端代理监听 {LISTEN_HOST}:{LISTEN_PORT}", flush=True)
    print(f"[BACKENDS] {BACKENDS}", flush=True)

    health_task = asyncio.create_task(health_check())
    try:
        async with server:
            await server.serve_forever()
    finally:
        health_task.cancel()
        await asyncio.gather(health_task, return_exceptions=True)


def cli():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", nargs=2, metavar=("HOST", "PORT"), help="仅检查指定后端的真实代理请求")
    args = parser.parse_args()
    for url, status in HEALTH_URLS:
        parsed = urlsplit(url)
        if parsed.scheme not in ("http", "https") or not parsed.hostname or parsed.username or parsed.password:
            parser.error(f"健康检查 URL 无效: {url}")
        if not status.isascii() or not status.isdigit() or not 100 <= int(status) <= 599:
            parser.error("健康检查 HTTP 状态码必须为 100–599")
    if not shutil.which("curl"):
        parser.error("需要 curl 执行代理请求检查")
    if args.check:
        try:
            port = int(args.check[1])
            if not 1 <= port <= 65535:
                raise ValueError()
        except ValueError:
            parser.error("代理端口必须为 1–65535")
        return 0 if asyncio.run(check_backend(args.check[0], port)) else 1
    asyncio.run(main())
    return 0


if __name__ == "__main__":
    try:
        sys.exit(cli())
    except KeyboardInterrupt:
        print("\n[STOP] 前端代理已停止", flush=True)
