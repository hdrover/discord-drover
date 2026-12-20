"""A SOCKS5 server for the tests: UDP ASSOCIATE, and CONNECT to a built-in echo.

Datagrams to 192.0.2.x, a network reserved for documentation, are echoed by the server itself as if
they had been there, so the checks that need a routable address do not need the internet. All others
are really sent.
"""
import argparse
import socket
import struct
import threading
import time

LOCK = threading.Lock()


def log(*a):
    with LOCK:
        print(time.strftime('%H:%M:%S'), *a, flush=True)


def recv_exact(conn, n):
    buf = b''
    while len(buf) < n:
        chunk = conn.recv(n - len(buf))
        if not chunk:
            raise ConnectionError('eof')
        buf += chunk
    return buf


def address(ip, port, mapped):  # ATYP, address, port; mapped: as an IPv4-mapped IPv6 address
    prefix = b'\x04' + bytes(10) + b'\xff\xff' if mapped else b'\x01'
    return prefix + socket.inet_aton(ip) + struct.pack('!H', port)


def recv_loop(sock, handler):
    """Calls handler(data, sender) for every datagram until the socket is closed."""
    while True:
        try:
            data, sender = sock.recvfrom(65535)
        except ConnectionResetError:
            continue  # Windows reports an earlier datagram that reached a closed port
        except OSError:
            return
        handler(data, sender)


class Relay:
    """One UDP association: a socket facing the client and one facing the destinations."""
    count = 0

    def __init__(self, args, control):
        self.args = args
        self.control = control
        self.client = None
        self.received = 0
        self.replies = 0
        Relay.count += 1
        self.kill_after = args.kill_relay_after if Relay.count == 1 else 0
        self.inner = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.inner.bind(('127.0.0.1', 0))
        self.outer = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.outer.bind(('0.0.0.0', 0))
        self.port = self.inner.getsockname()[1]
        threading.Thread(target=recv_loop, args=(self.inner, self.from_client), daemon=True).start()
        threading.Thread(target=recv_loop, args=(self.outer, self.to_client), daemon=True).start()

    def close(self):
        self.inner.close()
        self.outer.close()

    def from_client(self, data, sender):
        if len(data) < 10 or data[:4] != b'\x00\x00\x00\x01':
            log('relay: malformed datagram', data[:12].hex())
            return
        self.client = sender
        dst = (socket.inet_ntoa(data[4:8]), struct.unpack('!H', data[8:10])[0])
        payload = data[10:]
        if payload == b'KILLCTRL':
            log('relay: KILLCTRL received, closing the control connection')
            self.control.shutdown(socket.SHUT_RDWR)
            return
        if dst[0].startswith('192.0.2.'):
            self.to_client(payload, dst)
        else:
            try:
                self.outer.sendto(payload, dst)
            except OSError as e:
                log('relay: sending to', dst, 'failed:', e)
        self.received += 1
        if self.received == self.kill_after:
            log('relay: closed after', self.received, 'datagrams, the control connection stays open')
            self.inner.close()

    def to_client(self, data, src):
        if self.client is None:
            return
        header = address(*src, self.args.atyp4)
        try:
            if self.args.bad_frames and self.replies == self.args.bad_frames:
                self.inner.sendto(b'\x00\x00\x01' + header + data, self.client)  # FRAG = 1
            self.inner.sendto(b'\x00\x00\x00' + header + data, self.client)
            self.replies += 1
        except OSError:
            pass  # closed meanwhile


def associate(conn, args):
    relay = Relay(args, conn)
    try:
        log('UDP ASSOCIATE -> relay port', relay.port)
        time.sleep(args.slow_associate / 1000)
        if args.bnd_v6any:
            bound = b'\x04' + bytes(16) + struct.pack('!H', relay.port)
        else:
            bound = address('0.0.0.0' if args.bnd_zero else '127.0.0.1', relay.port, args.atyp4)
        conn.sendall(b'\x05\x00\x00' + bound)
        if not args.close_after_associate:
            while conn.recv(1):  # until the client closes it
                pass
    finally:
        relay.close()


def handle(conn, args):
    try:
        ver, n = recv_exact(conn, 2)
        if ver != 5 or 0 not in recv_exact(conn, n):
            conn.sendall(b'\x05\xff')
            return
        conn.sendall(b'\x05\x00')
        _, cmd, _, atyp = recv_exact(conn, 4)
        host = recv_exact(conn, {1: 4, 3: None, 4: 16}[atyp] or recv_exact(conn, 1)[0])
        recv_exact(conn, 2)
        if cmd == 3 and args.refuse:
            log('UDP refused')
            conn.sendall(b'\x05\x07\x00' + address('127.0.0.1', args.echo_port, False))
        elif cmd == 3:
            associate(conn, args)
        else:
            log('CONNECT', host)
            conn.sendall(b'\x05\x00\x00\x01' + bytes(6))
            while data := conn.recv(4096):
                conn.sendall(data)
    except OSError as e:
        log('client error', e)
    finally:
        conn.close()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--port', type=int, default=1085)
    ap.add_argument('--echo-port', type=int, default=40100, help='a UDP echo service on 127.0.0.1')
    ap.add_argument('--bnd-zero', action='store_true', help='announce the relay as 0.0.0.0')
    ap.add_argument('--bnd-v6any', action='store_true', help='announce the relay as ::')
    ap.add_argument('--atyp4', action='store_true', help='write every IPv4 address as IPv4-mapped IPv6')
    ap.add_argument('--refuse', action='store_true',
                    help='refuse UDP ASSOCIATE, as an Xray inbound without "udp": true does')
    ap.add_argument('--slow-associate', type=int, default=0, metavar='MS', help='delay the answer to UDP ASSOCIATE')
    ap.add_argument('--close-after-associate', action='store_true', help='drop every association once it is made')
    ap.add_argument('--kill-relay-after', type=int, default=0, metavar='N',
                    help='close the first relay after N datagrams, but not its control connection')
    ap.add_argument('--bad-frames', type=int, default=0, metavar='N',
                    help='after N replies of a relay, send one datagram with an unreadable header')
    args = ap.parse_args()

    echo = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    echo.bind(('127.0.0.1', args.echo_port))
    threading.Thread(target=recv_loop, args=(echo, echo.sendto), daemon=True).start()

    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    # No SO_REUSEADDR: on Windows a second server could then take the port of a running one.
    srv.bind(('127.0.0.1', args.port))
    srv.listen(16)
    log('SOCKS5 listening on port', args.port)
    while True:
        conn, _ = srv.accept()
        threading.Thread(target=handle, args=(conn, args), daemon=True).start()


if __name__ == '__main__':
    main()
