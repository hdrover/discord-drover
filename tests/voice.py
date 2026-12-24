"""Run on Win64 with Python 3 after build-dll.ps1. Optional argument: local Xray mixed port."""
from concurrent.futures import ThreadPoolExecutor
import ctypes as c
import os
from pathlib import Path
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time

HOST = "127.0.0.1"
DISCOVERY = bytes.fromhex("00010046") + bytes(70)


def udp():
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.bind((HOST, 0))
    sock.settimeout(4)
    return sock


class Buffer(c.Structure):
    _fields_ = [("length", c.c_ulong), ("data", c.c_char_p)]


def scatter(sock, data, target):
    addr = struct.pack("<H", socket.AF_INET) + struct.pack("!H", target[1]) + socket.inet_aton(HOST) + bytes(8)
    buffers = (Buffer * 2)(Buffer(2, data[:2]), Buffer(len(data) - 2, data[2:]))
    sent = c.c_ulong()
    rc = c.windll.ws2_32.WSASendTo(c.c_size_t(sock.fileno()), buffers, 2, c.byref(sent), 0,
                                  addr, len(addr), None, None)
    assert rc == 0 and sent.value == len(data), c.windll.ws2_32.WSAGetLastError()


def exercise(mode, target, duration):
    with udp() as client:
        if mode == "connected":
            client.connect(target)
        print(mode, client.getsockname(), flush=True)
        started = time.monotonic()
        index = 0
        while index < 3 or time.monotonic() - started < duration:
            data = DISCOVERY if index == 0 else struct.pack("!Q", index)
            if mode == "connected":
                client.send(data)
            elif mode == "scatter":
                scatter(client, data, target)
            else:
                client.sendto(data, target)
            response, peer = client.recvfrom(1024)
            assert peer == target and response == b"R" + data, (peer, response)
            index += 1
            time.sleep(0.05)
        print(index, "responses", flush=True)


def worker(port, duration):
    # The launcher loads the DLL on a short-lived thread. Exercise the
    # relay after that thread exits, from a thread that predates the DLL.
    loaded = []

    def load():
        loaded.append(c.WinDLL(str(Path(sys.executable).with_name("version.dll"))))

    loader = threading.Thread(target=load)
    loader.start()
    loader.join()
    dll = loaded[0]
    assert dll.GetFileVersionInfoSizeW("C:/Windows/System32/kernel32.dll", None)
    proxy = c.create_unicode_buffer(256)
    c.windll.kernel32.GetEnvironmentVariableW("http_proxy", proxy, 256)
    assert proxy.value == "http://127.0.0.1:1080"
    target = (HOST, port)
    exercise("scatter", target, 0)
    exercise("connected", target, 0)
    exercise("sendto", target, duration)
    if not duration:
        with ThreadPoolExecutor(max_workers=8) as pool:
            jobs = [pool.submit(exercise, "sendto", target, 0) for _ in range(8)]
            for job in jobs:
                job.result()
    time.sleep(0.5)


def mock_proxy(listener, target):
    def serve(conn, association, count):
        header = bytes.fromhex("000000017f000001") + struct.pack("!H", target[1])
        with conn, udp() as relay:
            conn.settimeout(5)
            stream = conn.makefile("rb")
            assert stream.read(3) == bytes.fromhex("050100")
            conn.sendall(bytes.fromhex("0500"))
            assert stream.read(10) == bytes.fromhex("05030001000000000000")
            conn.sendall(bytes.fromhex("0500000100000000"))
            conn.sendall(struct.pack("!H", relay.getsockname()[1]))
            for i in range(count):
                packet, addr = relay.recvfrom(1024)
                assert packet.startswith(header)
                if i == 0 and association != 3:
                    assert packet[10:] == DISCOVERY
                    relay.sendto(b"bad", addr)
                    relay.sendto(header[:2] + b"\x01" + packet[3:], addr)
                relay.sendto(header + b"R" + packet[10:], addr)
            stream.close()

    with ThreadPoolExecutor(max_workers=8) as pool:
        jobs = []
        for association, count in enumerate([3, 3, 1, 2] + [3] * 8):
            conn, _ = listener.accept()
            jobs.append(pool.submit(serve, conn, association, count))
        for job in jobs:
            job.result()


def run(port):
    with tempfile.TemporaryDirectory() as tmp, udp() as server, socket.socket() as listener:
        folder = Path(tmp)
        # Exercise the production process-name check in an isolated Python child.
        shutil.copy(sys.executable, folder / "Discord.exe")
        shutil.copy(Path(__file__).resolve().parents[1] / "Win64/version.dll", folder)
        if not port:
            listener.bind((HOST, 0))
            listener.listen()
            listener.settimeout(6)
            proxy_port = listener.getsockname()[1]
        else:
            proxy_port = port
        (folder / "drover.ini").write_text(
            f"[drover]\nproxy = http://127.0.0.1:1080\nvoice = socks5://{HOST}:{proxy_port}\n")
        env = dict(os.environ, PYTHONHOME=sys.base_prefix,
                   PATH=sys.base_prefix + os.pathsep + os.environ["PATH"])
        args = [folder / "Discord.exe", Path(__file__).resolve(), "--worker",
                str(server.getsockname()[1]), "16" if port else "0"]
        with subprocess.Popen(args, env=env, stdout=subprocess.PIPE, text=True) as child:
            try:
                if not port:
                    mock_proxy(listener, server.getsockname())
                else:
                    server.settimeout(0.2)
                    peer = None
                    sources = set()
                    while child.poll() is None:
                        try:
                            data, source = server.recvfrom(1024)
                        except socket.timeout:
                            continue
                        if data == DISCOVERY:
                            peer = source
                            sources.add(source)
                        assert peer == source
                        server.sendto(b"R" + data, source)
                output, _ = child.communicate(timeout=6)
                print(output)
                assert child.returncode == 0
                if port:
                    assert len(sources) == 3 and all(str(src) not in output for src in sources)
            finally:
                if child.poll() is None:
                    child.kill()


if __name__ == "__main__":
    if sys.argv[1:2] == ["--worker"]:
        worker(int(sys.argv[2]), int(sys.argv[3]))
    else:
        run(int(sys.argv[1]) if len(sys.argv) > 1 else None)
