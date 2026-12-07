#!/usr/bin/env python3
"""
前端代理 — TCP 级转发，支持 HTTP/SOCKS mixed-port，后端不可用自动切换
后端列表按优先级排列，健康检查周期探测，连接时转发到当前健康的后端。
"""
import asyncio
import socket
import sys

LISTEN_HOST = "127.0.0.1"
LISTEN_PORT = 7890

# 后端列表（优先级从高到低）
BACKENDS = [
    ("127.0.0.1", 7891, "Clash Verge Rev"),
    ("127.0.0.1", 7892, "Clash Meta"),
]

HEALTH_INTERVAL = 15   # 健康检查间隔（秒）
CONNECT_TIMEOUT = 5    # 后端连接超时（秒）
HEALTH_TIMEOUT = 3     # 健康检查超时（秒）

healthy_backend = 0     # 当前使用的后端索引


async def check_backend(host: str, port: int) -> bool:
    """检查后端 TCP 是否可连接"""
    try:
        _, writer = await asyncio.wait_for(
            asyncio.open_connection(host, port), timeout=HEALTH_TIMEOUT
        )
        writer.close()
        await writer.wait_closed()
        return True
    except Exception:
        return False


async def health_check():
    """周期健康检查，自动切换到可用的后端"""
    global healthy_backend
    while True:
        found = False
        for i, (host, port, name) in enumerate(BACKENDS):
            if await check_backend(host, port):
                if i != healthy_backend:
                    healthy_backend = i
                    print(f"[SWITCH] → {name} ({host}:{port})", flush=True)
                else:
                    print(f"[HEALTH] {name} ({host}:{port}) 正常", flush=True)
                found = True
                break
        if not found:
            print(f"[WARN] 所有后端不可用", flush=True)
        await asyncio.sleep(HEALTH_INTERVAL)


async def handle_client(client_reader, client_writer):
    """转发客户端连接到当前健康后端"""
    global healthy_backend
    backend = BACKENDS[healthy_backend]
    try:
        backend_reader, backend_writer = await asyncio.wait_for(
            asyncio.open_connection(backend[0], backend[1]),
            timeout=CONNECT_TIMEOUT,
        )
    except Exception:
        # 当前后端不可用，尝试其他后端
        for i, (host, port, name) in enumerate(BACKENDS):
            if i == healthy_backend:
                continue
            try:
                backend_reader, backend_writer = await asyncio.wait_for(
                    asyncio.open_connection(host, port),
                    timeout=CONNECT_TIMEOUT,
                )
                healthy_backend = i
                print(f"[SWITCH] 连接时切换 → {name} ({host}:{port})", flush=True)
                break
            except Exception:
                continue
        else:
            client_writer.close()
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

    await asyncio.gather(
        pump(client_reader, backend_writer),
        pump(backend_reader, client_writer),
    )


async def main():
    global healthy_backend
    # 初始健康检查
    for i, (host, port, name) in enumerate(BACKENDS):
        if await check_backend(host, port):
            healthy_backend = i
            print(f"[INIT] 主后端: {name} ({host}:{port})", flush=True)
            break
    else:
        print(f"[WARN] 无可用后端，等待恢复...", flush=True)

    server = await asyncio.start_server(handle_client, LISTEN_HOST, LISTEN_PORT)
    print(f"[START] 前端代理监听 {LISTEN_HOST}:{LISTEN_PORT}", flush=True)
    print(f"[BACKENDS] {BACKENDS}", flush=True)

    asyncio.create_task(health_check())
    await server.serve_forever()


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        print("\n[STOP] 前端代理已停止", flush=True)
