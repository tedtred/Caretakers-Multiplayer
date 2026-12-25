"""LAN link for coopnet: game traffic over UDP on the local network, without
Steam, and servers found by broadcast.

A host binds the game port and announces `TLCLAN|<world>|<name>|<version>|<port>`
every ANNOUNCE_EVERY seconds; the first one to send `hello|` becomes its guest,
and nothing from anyone else counts as game traffic. Everyone listens on the
announce port (shared with SO_REUSEADDR, so two copies on one machine work) and
reports servers to the mod as `steam|0|lanserver|<ip:port>|<world>|<name>|<version>`.

UDP loses packets, and most of what the mod sends is said once: a lost drop or door
stayed wrong for the rest of the session. Over Steam those lines are sent reliably; here
they are numbered (`lanr|<run>|<oldest not confirmed>|<number>|<line>`), confirmed
(`lanack|<run>|<next one wanted>`), sent again until they are, and handed on in order.
Only to a coopnet that has said it can (`lanrel|0|1` asks, `lanrel|0|2` answers): an
older one gets the lines as before, and its mod ignores the question. Positions go unnumbered, and files have their own
confirmations (transfer.py).
"""
import socket
import time
import uuid

from collections import deque

GAME_PORT = 47020
ANNOUNCE_PORT = 47021
ANNOUNCE_EVERY = 2.0
# A guest silent this long can be replaced by a new one saying hello (the
# guest restarted its game and comes back from another port).
PEER_QUIET = 10.0
PREFIX = b"TLCLAN|"
ASK, ANSWER = b"lanrel|0|1", b"lanrel|0|2"
ASK_EVERY, ASKS = 2.0, 10
RESEND_AFTER = 0.1      # doubled for each time the same line is sent again
RESEND_MAX = 1.0
WINDOW = 256            # lines sent and not confirmed; the rest wait their turn
LONGEST = 65000         # one datagram holds 65507 bytes, the number included
GONE = 30.0             # s of silence before lines are no longer kept for the other side
UNNUMBERED = (b"hello|", b"file|", b"fileack|", b"copyask|")


def _clean(s):
    return (s or "").replace("|", "/").replace("\n", " ").replace("\r", " ")


class Resend:
    """The numbered lines to and from one other coopnet."""

    def __init__(self):
        self.on = False             # the other side can confirm
        self.asks, self.asked_at = 0, 0.0
        self.start_over()
        self.their_run, self.old_runs = None, set()
        self.wanted = 0
        self.early = {}             # came before one that is still missing
        self.confirm = False

    def start_over(self):
        """Nothing sent before counts any more; the other side sees it by the run."""
        self.run = uuid.uuid4().hex[:8].encode()
        self.next = 0
        self.queue = deque()        # not sent yet
        self.sent = {}              # number -> [line, when last, times], oldest first

    def due(self, now):
        """Packets to send now: lines not confirmed in time, then new ones."""
        out = []
        for i, s in self.sent.items():
            if now - s[1] >= min(RESEND_MAX, RESEND_AFTER * 2 ** min(s[2] - 1, 10)):
                s[1], s[2] = now, s[2] + 1
                out.append(i)
        while self.queue and len(self.sent) < WINDOW:
            self.sent[self.next] = [self.queue.popleft(), now, 1]
            out.append(self.next)
            self.next += 1
        oldest = next(iter(self.sent), self.next)
        return [b"lanr|%s|%d|%d|%s" % (self.run, oldest, i, self.sent[i][0]) for i in out]

    def confirmed(self, run, wanted):
        if run == self.run:
            for i in [i for i in self.sent if i < wanted]:
                del self.sent[i]

    def feed(self, run, oldest, i, line):
        """The lines that can be handed on now, in order."""
        if run in self.old_runs:
            return []               # late, from before the other side started over
        if run != self.their_run:
            self.old_runs.add(self.their_run)
            # The other coopnet (or its session) is a new one: from the oldest it still has.
            self.their_run, self.wanted, self.early = run, oldest, {}
        self.confirm = True
        if self.wanted <= i < self.wanted + 2 * WINDOW:
            self.early[i] = line
        out = []
        while self.wanted in self.early:
            out.append(self.early.pop(self.wanted))
            self.wanted += 1
        return out


class LanLink:
    def __init__(self, game_port=GAME_PORT, listen_port=ANNOUNCE_PORT, announce_to=("255.255.255.255", ANNOUNCE_PORT)):
        self.game_port = game_port
        self.announce_to = announce_to
        self.sock = None
        self.peer = None
        self.peer_heard = 0.0
        self.resend = Resend()
        self.hosting = None
        self.last_announce = 0.0
        self.events = []
        self.disc = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.disc.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.disc.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        self.disc.bind(("", listen_port))
        self.disc.setblocking(False)

    def _bind(self, port):
        if self.sock:
            return
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        # A second copy on the same machine takes the next free port.
        for p in ([port + i for i in range(10)] if port else [0]):
            try:
                self.sock.bind(("0.0.0.0", p))
                break
            except OSError:
                continue
        self.sock.setblocking(False)

    def port(self):
        return self.sock.getsockname()[1] if self.sock else None

    def host(self, world, name, version):
        self._bind(self.game_port)
        self.peer = None
        self.resend = Resend()
        self.hosting = (_clean(world), _clean(name), _clean(version))
        self.last_announce = 0.0

    def join(self, addr):
        ip, port = addr.rsplit(":", 1)
        # A name (Tailscale's MagicDNS) is resolved once: the host's packets
        # are matched on its address.
        try:
            ip = socket.gethostbyname(ip)
        except OSError:
            self.events.append(f"steam|0|joinfail|{_clean(addr)}")
            return
        self._bind(0)
        self.hosting = None
        # Asked again with every hello while the host does not answer.
        if self.peer != (ip, int(port)):
            self.resend, self.peer_heard = Resend(), 0.0
        self.peer = (ip, int(port))

    def leave(self):
        self.hosting = None
        self.peer = None
        self.resend = Resend()
        if self.sock:
            self.sock.close()
            self.sock = None

    def peer_id(self):
        return None if self.peer is None else f"lan:{self.peer[0]}:{self.peer[1]}"

    def send(self, data, reliable=True):
        if reliable and self.resend.on and self.peer and len(data) <= LONGEST and not data.startswith(UNNUMBERED):
            self.resend.queue.append(data)
            self._pump()
        else:
            self._put(data)

    def _pump(self):
        now, r = time.monotonic(), self.resend
        if (r.sent or r.queue) and now - self.peer_heard > GONE:
            r.start_over()
        for pkt in r.due(now):
            self._put(pkt)

    def _take(self, pkt):
        """What a packet from the other player holds for the mod."""
        r = self.resend
        try:
            if pkt in (ASK, ANSWER):
                r.on = True
                if pkt == ASK:
                    self._put(ANSWER)
                return []
            if pkt.startswith(b"lanack|"):
                _, run, wanted = pkt.split(b"|")
                r.confirmed(run, int(wanted))
                return []
            if pkt.startswith(b"lanr|"):
                _, run, oldest, i, line = pkt.split(b"|", 4)
                return r.feed(run, int(oldest), int(i), line)
        except ValueError:
            return []
        return [pkt]

    def _put(self, data):
        if self.sock and self.peer:
            try:
                self.sock.sendto(data, self.peer)
            except OSError:
                pass

    def receive(self):
        out = []
        while self.sock:
            try:
                pkt, addr = self.sock.recvfrom(65535)
            except BlockingIOError:
                break
            except (ConnectionResetError, OSError):
                continue
            now = time.monotonic()
            if (self.hosting and pkt.startswith(b"hello|") and addr != self.peer
                    and (self.peer is None or now - self.peer_heard > PEER_QUIET)):
                self.peer = addr
                self.resend = Resend()
                self.events.append(f"steam|0|peer|lan:{addr[0]}:{addr[1]}")
            if addr == self.peer:
                self.peer_heard = now
                out.extend(self._take(pkt))
        # One confirmation for all that came at once.
        r = self.resend
        if r.confirm:
            r.confirm = False
            self._put(b"lanack|%s|%d" % (r.their_run, r.wanted))
        return out

    def receive_q(self):
        return []

    def tick(self):
        now = time.monotonic()
        r = self.resend
        if self.peer and self.peer_heard and not r.on and r.asks < ASKS and now - r.asked_at >= ASK_EVERY:
            r.asks, r.asked_at = r.asks + 1, now
            self._put(ASK)
        self._pump()
        if self.hosting and self.sock and now - self.last_announce >= ANNOUNCE_EVERY:
            self.last_announce = now
            world, name, version = self.hosting
            msg = PREFIX + f"{world}|{name}|{version}|{self.port()}".encode("utf-8")
            try:
                self.disc.sendto(msg, self.announce_to)
            except OSError:
                pass
        while True:
            try:
                pkt, addr = self.disc.recvfrom(2048)
            except BlockingIOError:
                return
            except (ConnectionResetError, OSError):
                continue
            if not pkt.startswith(PREFIX):
                continue
            parts = pkt[len(PREFIX):].decode("utf-8", "replace").split("|")
            if len(parts) != 4 or not parts[3].isdigit():
                continue
            world, name, version, port = (_clean(p) for p in parts)
            self.events.append(f"steam|0|lanserver|{addr[0]}:{port}|{world}|{name}|{version}")

    def take_events(self):
        ev, self.events = self.events, []
        return ev

    def close(self):
        self.leave()
        self.disc.close()
