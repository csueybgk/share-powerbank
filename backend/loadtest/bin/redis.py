#!/usr/bin/env python3
"""无 redis-cli 环境下的极简 Redis 客户端（RESP 协议）。

只实现压测需要用到的命令，避免为了跑 S2 去装一个 Redis。
cache.sh 会在找不到 redis-cli 时自动调用它。

用法（除 scan 外，其余命令按 Redis 原生语义透传，参数顺序与 redis-cli 一致）:
  python redis.py --host 127.0.0.1 --port 6379 --db 3 scan 'share:feeRule:*'
  python redis.py --host 127.0.0.1 --port 6379 --db 3 DEL share:feeRule:1
  python redis.py --host 127.0.0.1 --port 6379 --db 3 EXPIRE share:feeRule:1 5
  python redis.py --host 127.0.0.1 --port 6379 --db 3 TTL share:feeRule:1
  python redis.py --host 127.0.0.1 --port 6379 --db 3 PING
  python redis.py --host 127.0.0.1 --port 6379 --db 3 INFO stats
"""

import argparse
import socket
import sys


class Redis:
    def __init__(self, host, port, db, timeout=5.0):
        self.sock = socket.create_connection((host, port), timeout)
        self.sock.settimeout(timeout)
        self.reader = self.sock.makefile("rb")
        if db:
            self.cmd("SELECT", db)

    def cmd(self, *args):
        payload = [b"*%d\r\n" % len(args)]
        for arg in args:
            raw = str(arg).encode("utf-8")
            payload.append(b"$%d\r\n%s\r\n" % (len(raw), raw))
        self.sock.sendall(b"".join(payload))
        return self._read()

    def _read(self):
        line = self.reader.readline()
        if not line:
            raise RuntimeError("连接被关闭")
        kind, rest = line[:1], line[1:-2]
        if kind == b"+":
            return rest.decode("utf-8", "replace")
        if kind == b"-":
            raise RuntimeError(rest.decode("utf-8", "replace"))
        if kind == b":":
            return int(rest)
        if kind == b"$":
            size = int(rest)
            if size == -1:
                return None
            return self.reader.read(size + 2)[:-2].decode("utf-8", "replace")
        if kind == b"*":
            size = int(rest)
            if size == -1:
                return None
            return [self._read() for _ in range(size)]
        raise RuntimeError("无法解析的响应: %r" % line)

    def scan(self, pattern):
        cursor, found = "0", []
        while True:
            cursor, keys = self.cmd("SCAN", cursor, "MATCH", pattern, "COUNT", 500)
            found.extend(keys or [])
            if cursor == "0":
                return found

    def close(self):
        try:
            self.reader.close()
            self.sock.close()
        except OSError:
            pass


def main():
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")

    parser = argparse.ArgumentParser()
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=6379)
    parser.add_argument("--db", type=int, default=0)
    parser.add_argument("command")
    parser.add_argument("args", nargs="*")
    opts = parser.parse_args()

    try:
        client = Redis(opts.host, opts.port, opts.db)
    except OSError as exc:
        print("连接 Redis %s:%s 失败: %s" % (opts.host, opts.port, exc))
        return 1

    try:
        if opts.command.lower() == "scan":
            pattern = opts.args[0] if opts.args else "*"
            for key in client.scan(pattern):
                print(key)
        else:
            # 其余命令按 Redis 原生语义透传，和 redis-cli 的参数顺序保持一致
            reply = client.cmd(opts.command.upper(), *opts.args)
            if isinstance(reply, list):
                for item in reply:
                    print(item)
            elif reply is not None:
                print(reply)
    finally:
        client.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
