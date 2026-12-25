"""Bridge between the CoopSync Lua mod (two append-only files) and the other player.

Lua writes lines to out.log and reads in.log. Most lines are passed through to
the peer as they are; `sendfile|<path>|<name>` sends a whole file, which the
other side writes into the save folder and announces with `savefile|<path>`.
"""
import argparse
import errno
import hashlib
import os
import socket
import sys
import time
import zipfile

from collections import deque

import copies
import keys
import modpack
import report
import saves
import session
import social
import transfer
import update

DEFAULT_SAVEDIR = os.path.join(os.environ.get("LOCALAPPDATA", ""), "Voyage", "Saved", "SaveGames", "Coop")
RESEND_AFTER = 1.0
GUARD_EVERY = 2.0
CHUNKS_PER_LOOP = 200
# Chunks of a file sent and not yet acknowledged (about 160 KB): the transfer
# goes as fast as the acknowledgements come back, so Steam's higher send rate
# (steam.SEND_RATE_MIN) does not flood a slow uplink (meigrafd's fork, 0.3.32).
IN_FLIGHT = 128
LEAVE_WAIT = 60.0       # s at most that the last copy of the world may hold the session open
DISK_FULL = (112, 39)   # Windows: ERROR_DISK_FULL, ERROR_HANDLE_DISK_FULL
KEYS_EVERY = 0.01       # polling every key of the keyboard, not at the loop's 2 ms
# The io files grew without end (40 MB in 15 minutes, GitHub #20). A reader
# that has read all of a file past IO_LIMIT asks the writer with
# iofull|0|<gen>|<n> to drop the first n bytes, and reads nothing more from it
# until it starts with iotrim|0|<gen>; the writer keeps what came after n, so
# nothing is lost.
# While it waits it still picks the other side's iofull out of the new lines,
# or both would wait for each other. net.lua does the same.
IO_LIMIT = 1 << 20


def disk_full(e):
    return getattr(e, "winerror", None) in DISK_FULL or e.errno == errno.ENOSPC


GAME_EXE = "VoyageSteam-Win64-Shipping.exe"


def find_game_pid():
    """PID of the running game, by tasklist: that starts a process of its own, so
    it is asked once and game_alive polls the PID after that."""
    import subprocess
    out = subprocess.run(["tasklist", "/FI", f"IMAGENAME eq {GAME_EXE}", "/NH", "/FO", "CSV"], capture_output=True,
                         encoding="mbcs", errors="replace", text=True, creationflags=0x08000000).stdout  # CREATE_NO_WINDOW
    for line in out.splitlines():
        if GAME_EXE.lower() in line.lower():
            try:
                return int(line.split('","')[1])
            except (IndexError, ValueError):
                return None
    return None


_game_pid = None


def game_alive():
    """Whether the game still runs. tasklist every three seconds cost a process
    each time; the PID found once is polled with OpenProcess instead."""
    global _game_pid
    if _game_pid is not None and process_alive(_game_pid):
        return True
    _game_pid = find_game_pid()
    return _game_pid is not None


def process_alive(pid):
    import ctypes
    k = ctypes.windll.kernel32
    h = k.OpenProcess(0x1000, False, pid)  # PROCESS_QUERY_LIMITED_INFORMATION
    if not h:
        return False
    code = ctypes.c_ulong()
    k.GetExitCodeProcess(h, ctypes.byref(code))
    k.CloseHandle(h)
    return code.value == 259  # STILL_ACTIVE


def claim_dir(io_dir):
    """A named mutex for the io folder, or None when another coopnet has it: the mod
    started 18 for one game, and each of them sent every message and bug report
    (report 20261223-125106-5ca6). Windows drops it when the process ends."""
    import ctypes
    k = ctypes.WinDLL("kernel32", use_last_error=True)
    k.CreateMutexW.restype = ctypes.c_void_p
    key = hashlib.sha256(os.path.normcase(os.path.abspath(io_dir)).encode("utf-8")).hexdigest()[:32]
    h = k.CreateMutexW(None, False, f"Local\\CaretakersCoopnet-{key}")
    if h and ctypes.get_last_error() == 183:  # ERROR_ALREADY_EXISTS
        release_dir(h)
        return None
    return h or 0


def release_dir(handle):
    import ctypes
    if handle:
        ctypes.windll.kernel32.CloseHandle(ctypes.c_void_p(handle))


def write_pulse(path):
    """Written over in place, always ten digits: opened with "w" the file was empty for
    a moment, and the mod read that as no coopnet and started another."""
    beat = str(int(time.time())).encode()
    try:
        f = open(path, "r+b", buffering=0)
    except FileNotFoundError:
        f = open(path, "wb", buffering=0)
    with f:
        f.write(beat)


def open_game(pid=None):
    """Handle to the game, kept open so its exit code can be read after it ends."""
    import ctypes
    if pid is None:
        pid = find_game_pid()
        if pid is None:
            return None
    k = ctypes.windll.kernel32
    k.OpenProcess.restype = ctypes.c_void_p
    return k.OpenProcess(0x1000, False, pid) or None  # PROCESS_QUERY_LIMITED_INFORMATION


def game_exit_code(handle):
    """The game's exit code, and its handle is closed: it is read once, at the end."""
    import ctypes
    code = ctypes.c_ulong()
    ok = ctypes.windll.kernel32.GetExitCodeProcess(ctypes.c_void_p(handle), ctypes.byref(code))
    ctypes.windll.kernel32.CloseHandle(ctypes.c_void_p(handle))
    if not ok or code.value == 259:
        return None
    return code.value


def left_mouse_down():
    import ctypes
    # Bit 0 = pressed since the last call: catches clicks shorter than one poll
    # (remote desktop tools send down and up together).
    return bool(ctypes.windll.user32.GetAsyncKeyState(0x01) & 0x8001)



def lan_addresses():
    """This computer's IPv4 addresses on its networks, the default route first.
    The UDP connect sends nothing; it only picks the outgoing interface."""
    import socket
    out = []
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.connect(("192.0.2.1", 9))
            out.append(s.getsockname()[0])
    except OSError:
        pass
    try:
        for ip in socket.gethostbyname_ex(socket.gethostname())[2]:
            if ip not in out and not ip.startswith("127."):
                out.append(ip)
    except OSError:
        pass
    return [ip for ip in out if not ip.startswith("0.")]

class UdpLink:
    """Test bench link. Friend-list traffic (channel 1 on Steam) travels as
    lines starting with q|, addressed udp:<port> on the peer's host."""

    def __init__(self, listen, peer):
        host, port = peer.rsplit(":", 1)
        self.peer = (host, int(port))
        self.my_id = f"udp:{listen}"
        self.q = []
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.bind(("0.0.0.0", listen))
        self.sock.setblocking(False)

    def peer_id(self):
        return f"udp:{self.peer[1]}"

    def hello_lines(self):
        return [f"steam|0|me|{self.my_id}|".encode()]

    def send(self, data, reliable=True):
        self.sock.sendto(data, self.peer)

    def send_q(self, to_id, data):
        try:
            port = int(str(to_id).split(":", 1)[1])
        except (IndexError, ValueError):
            return
        self.sock.sendto(b"q|" + data, (self.peer[0], port))

    def receive(self):
        out = []
        while True:
            try:
                pkt, addr = self.sock.recvfrom(65535)
            except BlockingIOError:
                return out
            except ConnectionResetError:
                continue
            if pkt.startswith(b"q|"):
                self.q.append((f"udp:{addr[1]}", pkt[2:]))
            else:
                out.append(pkt)

    def receive_q(self):
        q, self.q = self.q, []
        return q

    def tick(self):
        pass


class NoSteamLink:
    """Stands in for Steam when it cannot start (no Steam client, a game copy
    without it): coopnet keeps running for LAN play, saves and bug reports
    instead of exiting. The mod is told with steam|0|nosteam and offers LAN only."""

    def __init__(self, reason):
        self.reason = str(reason).replace("|", "/").replace("\n", " ")
        self.my_id = ""

    def hello_lines(self):
        return [b"steam|0|me||", f"steam|0|nosteam|{self.reason}".encode("utf-8")]

    def send(self, data, reliable=True):
        pass

    def send_q(self, to_id, data):
        pass

    def receive(self):
        return []

    def receive_q(self):
        return []

    def tick(self):
        pass


class Outgoing:
    """One file being sent; chunks are resent until the peer acks them."""

    def __init__(self, path, name, data=None):
        self.lines = transfer.chunks(path, name) if data is None else transfer.chunk_data(data, name)
        self.name = name
        self.window = None      # chunks in flight, IN_FLIGHT unless set
        self.tid, _, self.n = transfer.parse(self.lines[0])
        self.sent_at = {}
        # The chunks still to send or confirm, rotated instead of rescanned: with
        # a save cut into a few thousand chunks, walking the whole list in every
        # 2 ms loop cost more than sending them once.
        self.queue = deque(range(len(self.lines)))
        self.acked = 0
        self.in_flight = {}     # index -> when sent, until acknowledged or due again

    def due(self, now, limit):
        """(index, line) pairs that are due now, at most `limit` of them looked at."""
        out, q = [], self.queue
        looks, limit = 0, min(limit, len(q))    # one lap: a file of a few chunks went out over and over
        for i, at in list(self.in_flight.items()):
            if now - at >= RESEND_AFTER:
                del self.in_flight[i]
        while q and looks < limit and len(self.in_flight) + len(out) < (self.window or IN_FLIGHT):
            i = q.popleft()
            looks += 1
            if self.lines[i] is None:
                continue          # acknowledged: never needed again
            q.append(i)
            if now - self.sent_at.get(i, -RESEND_AFTER) >= RESEND_AFTER:
                out.append((i, self.lines[i]))
        return out

    def ack(self, i):
        self.in_flight.pop(i, None)
        if self.lines[i] is not None:
            self.lines[i] = None
            self.acked += 1

    def done(self):
        return self.acked >= len(self.lines)


class Bridge:
    def __init__(self, io_dir, link, savedir, lan=None):
        self.link = link
        # Game traffic goes over Steam (or the bench's UDP) unless the mod
        # hosts or joins on the LAN; friend-list traffic always uses link.
        self.lan = lan
        self.game = link
        self.out_path = os.path.join(io_dir, "out.log")
        self.in_path = os.path.join(io_dir, "in.log")
        for p in (self.out_path, self.in_path):
            open(p, "wb").close()
        self.out_offset = 0
        self.out_file = None
        self.out_wait = None
        self.out_gen = 0
        self.in_trimmed = None
        self.rx = transfer.Receiver(savedir)
        # io_dir is ue4ss/Mods/CoopSync/io/<name>: Mods is three levels up from it.
        self.mods_dir = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(io_dir))))
        self.mod_stage = os.path.join(self.mods_dir, modpack.DOWNLOAD)
        self.rx_mods = None            # made by modpack|want, after the click
        self.mod_received = None
        os.makedirs(savedir, exist_ok=True)
        self.saves = saves.Saves(savedir)
        self.guarding = False
        self.last_guard = 0.0
        self.guard_due = None   # "on" or "off" that a locked file stopped, tried again
        self.session = None     # session.Session, set by main
        self.in_pending = []    # lines for Lua while in.log could not be opened
        self.trim_due = None
        self.outgoing = []
        self.copies = copies.Copies(self)
        self.leave_by = None    # the session is over, but a copy of the world is on its way
        self.reported = {}
        self.sent = self.received = 0
        # The mod's menu buttons swallow clicks before the game sees them, so
        # the mouse button is read here and the mod pairs it with hover.
        self.mouse_down = left_mouse_down
        self.mouse_was = False
        self.last_keys = 0.0
        self.typing = keys.Typing()
        self.social = social.Social()
        self.social.peer_fn = lambda: self.game.peer_id() if hasattr(self.game, "peer_id") else None
        self.updater = None
        kinds = {"SteamLink": "steam", "LanLink": "lan", "UdpLink": "udp", "NoSteamLink": "none"}
        self.reporter = report.Sender(report.load_webhook(), report.Paths(io_dir, os.environ.get("LOCALAPPDATA", "")), time.time(),
                                      transport=lambda: kinds.get(type(self.game).__name__, type(self.game).__name__))

    def send_data(self, data, name):
        self.outgoing.append(Outgoing(None, name, data))

    def to_lua(self, lines):
        waiting = bool(self.in_pending)
        self.in_pending.extend(lines)
        try:
            with open(self.in_path, "ab") as f:
                f.write(b"".join(line + b"\n" for line in self.in_pending))
            self.in_pending = []
        except OSError as e:
            # Held by another program (a virus scanner, a backup): sent at the next step.
            if not waiting:
                print(f"coopnet: in.log gick inte att skriva, försöker igen: {e}", flush=True)

    def read_lua(self):
        # The size comes from an open handle: os.path.getsize reads the
        # directory entry, which Windows updates late while the game holds the
        # file open, and messages waited up to 2 s.
        if self.out_file is None:
            try:
                self.out_file = open(self.out_path, "rb")
            except OSError:
                return []       # held by another program: read at the next step
        f = self.out_file
        size = f.seek(0, os.SEEK_END)
        if self.out_wait is not None:
            f.seek(0)
            # Smaller than when it asked: emptied (or coopnet's own restart).
            if size >= self.out_wait and f.readline() != b"iotrim|0|%d\n" % self.out_gen:
                f.seek(self.out_wait)
                data = f.read(size - self.out_wait)
                for line in data[:max(data.rfind(b"\n"), 0)].split(b"\n"):
                    if line.startswith(b"iofull|0|"):
                        self.trim_in(line)
                return []
            self.out_wait = None
            self.out_offset = 0
        if size < self.out_offset:
            self.out_offset = 0
        if size <= self.out_offset:
            return []
        f.seek(self.out_offset)
        data = f.read(size - self.out_offset)
        end = data.rfind(b"\n") + 1
        self.out_offset += end
        lines = []
        # Line feeds only: splitlines also cuts at a lone \r, and a field a peer
        # sent that the mod passes on became a local command of its own
        # (meigrafd's fork, 0.3.32: "\rsave|0|delete|<world>").
        for line in data[:end - 1].split(b"\n") if end else ():
            if line.startswith(b"iofull|0|"):
                self.trim_in(line)
            elif not line.startswith(b"iotrim|0|"):
                lines.append(line)
        if self.out_offset >= IO_LIMIT and self.out_offset == size:
            self.out_wait = self.out_offset
            self.out_gen += 1
            self.to_lua([b"iofull|0|%d|%d" % (self.out_gen, self.out_offset)])
        return lines

    def trim_in(self, line):
        _, _, gen, n = line.split(b"|")
        if gen == self.in_trimmed:
            return
        try:
            self.drop_read(gen, int(n))
        except OSError as e:
            # Lua asks once and reads nothing more until it is done, so it is tried again.
            if not self.trim_due:
                print(f"coopnet: in.log gick inte att tömma, försöker igen: {e}", flush=True)
            self.trim_due = line
            return
        self.in_trimmed, self.trim_due = gen, None

    def drop_read(self, gen, n):
        with open(self.in_path, "rb") as f:
            if f.seek(0, os.SEEK_END) < n:
                return
            f.seek(n)
            tail = f.read()
        with open(self.in_path, "wb") as f:
            f.write(b"iotrim|0|" + gen + b"\n" + tail)

    def control(self, args):
        """steam|<seq>|<cmd>|... from Lua; returns lines for Lua."""
        link, cmd = self.link, args[0]
        if cmd in ("join", "lanhost") and self.leave_by:
            self.leave()
        # The multiplayer window's Host tab shows the LAN address to give a friend.
        if cmd == "lanip":
            return [f"steam|0|lanip|{','.join(lan_addresses())}"]
        if cmd == "cliptext":
            import clip
            clip.write(args[1] if len(args) > 1 else "")
            return [f"steam|0|clipped|{args[1] if len(args) > 1 else ''}"]
        # Join tab: a Steam id, profile link or invite code typed or pasted.
        if cmd == "joinid":
            sid = social.parse_id(args[1] if len(args) > 1 else "")
            return [f"steam|0|joinid|{sid}"] if sid else ["steam|0|joinbad"]
        if cmd == "lanhost" and self.lan:
            self.lan.host(*(args[1:4] + ["", "", ""])[:3])
            self.game = self.lan
            return []
        if cmd == "join" and len(args) > 1 and args[1].startswith("lan:") and self.lan:
            self.lan.join(args[1][4:])
            self.game = self.lan
            return []
        if cmd == "leave":
            self.end_session()
            return []
        if cmd == "join" and self.game is self.lan:
            self.game = link
        if cmd in ("approved", "state", "ask", "qsend"):
            packets, lines = self.social.command(args)
            for to_id, data in packets:
                link.send_q(to_id, data)
            return lines
        if cmd == "whoami":
            return [l.decode("utf-8") for l in link.hello_lines()]
        if cmd == "resolve":
            text = args[1] if len(args) > 1 else ""
            return [f"steam|0|resolved|{social.parse_id(text) or ''}|{text}"]
        if cmd == "clipid":
            import clip
            clip.write(link.my_id)
            return [f"steam|0|clippedid|{link.my_id}"]
        if cmd == "presence":
            if hasattr(link, "presence"):
                link.presence(args[1] if len(args) > 1 else "", args[2] if len(args) > 2 else "")
            return []
        if cmd == "name":
            name = link.name(args[1]) if hasattr(link, "name") else ""
            return [f"steam|0|name|{args[1]}|{(name or '').replace('|', '/')}"]
        if cmd in ("clip", "readclip"):
            import clip
            import steam
            if cmd == "clip":
                code = steam.encode_code(link.me) if hasattr(link, "me") else ""
                clip.write(code)
                return [f"steam|0|clipped|{code}"]
            sid = steam.decode_code(clip.read())
            return [f"steam|0|clipcode|{sid}"] if sid else ["steam|0|clipbad"]
        if not hasattr(link, "friends"):
            return [f"steam|0|error|{cmd} kräver Steam"]
        if cmd == "friends":
            return [f"steam|0|friend|{fid}|{name.replace('|', '/')}" for fid, name in link.friends()] + ["steam|0|friendsdone"]
        if cmd == "invite":
            ok = link.invite(int(args[1]), f"-coopJoin={link.me}")
            return [f"steam|0|invited|{args[1]}|{1 if ok else 0}"]
        if cmd == "join":
            link.join(int(args[1]))
            return []
        if cmd == "status":
            out = []
            for sid in filter(None, args[1].split(",")):
                name, online = link.status(int(sid))
                out.append(f"steam|0|status|{sid}|{name.replace('|', '/')}|{1 if online else 0}")
            return out
        return [f"steam|0|error|okänt kommando {cmd}"]

    def end_session(self):
        now = time.monotonic()
        self.copies.leaving(now)
        self.leave_by = now + LEAVE_WAIT
        self.leave_when_done(now)

    def leave_when_done(self, now):
        if self.leave_by and (now >= self.leave_by or not self.copies.busy(now)):
            self.leave()

    def leave(self):
        self.leave_by = None
        self.copies.reset()
        if self.lan:
            self.lan.leave()
        # The bench's UDP peer is fixed; Steam's is whoever comes next.
        if not isinstance(self.link, UdpLink) and hasattr(self.link, "peer"):
            self.link.peer = None
        self.game = self.link

    def save_command(self, args):
        cmd = args[0]
        if cmd == "list":
            return [f"save|0|world|{n}|{int(t)}|{wid}|{role}" for n, t, wid, role in self.copies.worlds.listing()] + ["save|0|listdone"]
        if cmd == "copy":
            # save|copy|<world>|<1: our own player is in it>|<1: the slot held another world>
            try:
                return [f"save|0|worldid|{self.copies.saved(args[1], args[2] == '1', args[3] == '1')}"]
            except OSError as e:
                print(f"coopnet: {args[1]} gick inte att läsa för kopian: {e}", flush=True)
                return []
        if cmd == "splist":
            return [f"save|0|sp|{n}|{int(t)}" for n, t in self.saves.sp_slots()] + ["save|0|spdone"]
        if cmd == "import":
            try:
                return [f"save|0|imported|{self.saves.import_slot(int(args[1]))}"]
            except (OSError, ValueError) as e:
                return [f"save|0|error|{e}"]
        if cmd == "delete":
            try:
                self.saves.delete(args[1])
                self.copies.worlds.removed(args[1])
                return [f"save|0|deleted|{args[1]}"]
            except (OSError, ValueError) as e:
                return [f"save|0|error|{e}"]
        if cmd == "prune":
            try:
                gone = self.saves.prune_autosaves(int(args[1]))
                for n in gone:
                    self.copies.worlds.removed(n)
                return [f"save|0|pruned|{n}" for n in gone]
            except (OSError, ValueError) as e:
                return [f"save|0|error|{e}"]
        if cmd == "rename":
            try:
                self.saves.rename(args[1], args[2])
                self.copies.worlds.renamed(args[1], args[2].strip())
                return [f"save|0|renamed|{args[1]}|{args[2].strip()}"]
            except (OSError, ValueError) as e:
                return [f"save|0|error|{e}"]
        if cmd == "guard":
            self.guarding = args[1] == "on"
            if self.guarding:
                if self.leave_by:
                    self.leave()
                try:
                    self.saves.guard_on()
                except OSError as e:
                    self.guarding = False
                    print(f"coopnet: vakten kunde inte slås på: {e}", flush=True)
                    return [f"save|0|guardfail|{'disk' if disk_full(e) else 'other'}|{str(e).replace('|', '/')}"]
                self.guard_due = None
            else:
                self.guard_retry("off")
            return [f"save|0|guard|{args[1]}"]
        return [f"save|0|error|okänt kommando {cmd}"]

    def guard_retry(self, what):
        """Turns the guard on or off. A file the game or a virus scanner holds just then
        stopped coopnet; now it is tried again every GUARD_EVERY."""
        try:
            if what == "on":
                self.saves.guard_on()
                self.guarding = True
            else:
                self.saves.guard_check()
                self.saves.guard_off()
            self.guard_due = None
        except OSError as e:
            if self.guard_due != what:
                print(f"coopnet: vakten {what} väntar: {e}", flush=True)
            self.guard_due = what

    def check_guard(self, now, lua_lines):
        if not (self.guarding or self.guard_due) or now - self.last_guard < GUARD_EVERY:
            return
        self.last_guard = now
        if self.guard_due:
            self.guard_retry(self.guard_due)
            return
        try:
            touched = self.saves.guard_check()
        except OSError as e:
            # The game may still be writing; the next check gets it.
            print(f"coopnet: vakt väntar: {e}", flush=True)
            return
        if touched:
            print(f"coopnet: vakten återställde {touched}", flush=True)
            lua_lines.append(f"save|0|guarded|{len(touched)}".encode())

    def state(self):
        """What a coopnet started again needs to go on with (session.py)."""
        lan = peer = None
        if not self.leave_by:
            if self.lan and self.game is self.lan:
                lan = self.lan.state()
            elif not isinstance(self.link, UdpLink):
                peer = getattr(self.link, "peer", None)
        copy = [self.copies.headers_only] if self.copies.wanted else None
        return {"guard": self.guarding or self.guard_due == "on", "lan": lan, "steam": peer, "copy": copy}

    def resume(self, state):
        if state.get("guard"):
            self.guard_retry("on")
        if state.get("lan") and self.lan:
            self.lan.resume(state["lan"])
            self.game = self.lan
        elif state.get("steam") and hasattr(self.link, "peer") and hasattr(self.link, "join"):
            self.link.join(state["steam"])
        if state.get("copy"):
            self.copies.wanted, self.copies.headers_only = True, state["copy"][0]
        print(f"coopnet: fortsätter sessionen: {state}", flush=True)

    def mod_command(self, args):
        """modpack|<cmd>|... from Lua; a guest says modpack|want first."""
        cmd = args[0] if args else ""
        if cmd == "manifest":
            try:
                man = modpack.manifest(self.mods_dir)
            except OSError as e:
                return [f"modpack|0|error|{e}"]
            return [f"modpack|0|manifest|{modpack.encode(man)}"]
        if cmd == "want":
            # Only from here on may a pack arrive; before this it is dropped.
            self.rx_mods = transfer.Receiver(self.mod_stage)
            print("coopnet: mod pack accepted", flush=True)
            return ["modpack|0|wanted"]
        if cmd == "pack":
            names = [n for n in (args[1] if len(args) > 1 else "").split(",") if n]
            try:
                path, total = modpack.pack(self.mods_dir, names, self.mod_stage)
            except (OSError, ValueError) as e:
                return [f"modpack|0|error|{e}"]
            self.outgoing.append(Outgoing(path, modpack.STAGE))
            print(f"coopnet: skickar modpack {total} bytes", flush=True)
            return [f"modpack|0|packed|{modpack.sha256_file(path)[:16]}|{total}"]
        if cmd == "install":
            if not self.mod_received:
                return ["modpack|0|error|no pack received"]
            try:
                names, backup = modpack.install(self.mods_dir, self.mod_received,
                                                expect=args[1] if len(args) > 1 else None)
            except (OSError, ValueError, zipfile.BadZipFile) as e:
                self.mod_received, self.rx_mods = None, None
                return [f"modpack|0|error|{e}"]
            self.mod_received, self.rx_mods = None, None
            print(f"coopnet: installerade moddar {names} (backup: {backup})", flush=True)
            return [f"modpack|0|installed|{len(names)}|{','.join(names)}"]
        if cmd == "list":
            return [f"modpack|0|list|{modpack.encode_catalog(modpack.catalog(self.mods_dir), self.mods_dir)}"]
        if cmd == "apply":
            names = [n for n in (args[1] if len(args) > 1 else "").split(",") if n]
            changed = modpack.set_enabled(self.mods_dir, names)
            print(f"coopnet: moddar på/av ändrade: {changed}", flush=True)
            return [f"modpack|0|applied|{','.join(changed)}"]
        return [f"modpack|0|error|unknown command {cmd}"]

    def from_lua(self, line):
        if line.startswith(b"update|"):
            if self.updater:
                self.updater.command(line.decode("utf-8").split("|")[2:])
            return
        if line.startswith(b"typing|"):
            self.typing.set(line.endswith(b"|1"))
            return
        if line.startswith(b"report|"):
            self.reporter.command(line.decode("utf-8").split("|")[2:])
            return
        if line.startswith(b"save|"):
            self.to_lua([r.encode("utf-8") for r in self.save_command(line.decode("utf-8").split("|")[2:])])
            return
        if line.startswith(b"steam|"):
            reply = self.control(line.decode("utf-8").split("|")[2:])
            if reply:
                self.to_lua([r.encode("utf-8") for r in reply])
            return
        if line.startswith(b"modpack|"):
            reply = self.mod_command(line.decode("utf-8").split("|")[2:])
            if reply:
                self.to_lua([r.encode("utf-8") for r in reply])
            return
        if line.startswith(b"sendfile|"):
            _, _, path, name = line.decode("utf-8").split("|", 3)
            try:
                self.outgoing.append(Outgoing(path, name))
                print(f"coopnet: skickar {path} som {name}", flush=True)
            except OSError as e:
                self.to_lua([f"fileerror|0|{e}".encode("utf-8")])
            return
        self.game.send(line, reliable=not line.startswith(b"pos|"))
        self.sent += 1

    def from_peer(self, pkt, lua_lines):
        if pkt.startswith(b"file|"):
            tid, i, n = transfer.parse(pkt)
            parts = pkt.split(b"|", 6)
            name = parts[5].decode("utf-8", "replace") if len(parts) == 7 else ""
            is_mods = name.lower().startswith(modpack.PREFIX)
            self.game.send(f"fileack|{tid}|{i}".encode())
            if name == copies.NAME:
                lua_lines.extend(l.encode("utf-8") for l in self.copies.feed(pkt, time.monotonic()))
                return
            if is_mods and self.rx_mods is None:
                # No yes from the guest: acknowledge so the host stops
                # resending, and write nothing.
                return
            rx = self.rx_mods if is_mods else self.rx
            done = rx.feed(pkt)
            # A chunk the host sends again after the pack was whole finished it
            # again: three "received" in one second, and the second install found
            # the zip gone (user 2026-12-20).
            if done and is_mods and self.mod_received == done:
                return
            if done and is_mods:
                self.reported.pop(tid, None)
                self.mod_received = done
                lua_lines.append(f"modpack|0|received|{done}|{n}".encode("utf-8"))
                print(f"coopnet: mod pack received in {done}", flush=True)
                return
            if done:
                self.reported.pop(tid, None)
                if os.path.basename(done) == saves.CLIENT + ".sav":
                    self.copies.joined(done)
                lua_lines.append(f"savefile|0|{done}".encode("utf-8"))
                print(f"coopnet: tog emot {done}", flush=True)
                return
            got = rx.progress(tid)
            if got:
                step = max(1, got[1] // 20)
                if got[0] // step != self.reported.get(tid, -1):
                    self.reported[tid] = got[0] // step
                    kind = "modpack|0|progress" if is_mods else "fileprogress|0"
                    lua_lines.append(f"{kind}|{got[0]}|{got[1]}".encode())
            return
        if pkt.startswith(b"fileack|"):
            _, tid, i = pkt.decode().split("|")
            for o in self.outgoing:
                if o.tid == tid:
                    o.ack(int(i))
                    if o.name == copies.NAME:
                        self.copies.heard = time.monotonic()
            return
        if pkt.startswith(b"copyask|"):
            self.copies.asked(pkt)
            return
        if self.leave_by:
            return
        if pkt.startswith(b"hello|"):
            self.copies.wanted = False      # until this guest asks
        if b"\n" in pkt or b"\r" in pkt:
            print(f"coopnet: rad med radbrytning från nätet kastad: {pkt[:60]!r}", flush=True)
            return
        lua_lines.append(pkt)
        self.received += 1

    def pump_files(self, now, lua_lines):
        budget = CHUNKS_PER_LOOP
        for o in list(self.outgoing):
            if o.done():
                self.outgoing.remove(o)
                self.reported.pop(o.tid, None)
                if o.name != copies.NAME:
                    lua_lines.append(f"filesent|0|{o.name}".encode("utf-8"))
                continue
            if o.name == copies.NAME:
                o.window = None if self.leave_by else copies.SLOWLY
            if budget <= 0:
                return
            for i, line in o.due(now, budget):
                self.game.send(line)
                o.sent_at[i] = now
                o.in_flight[i] = now
                budget -= 1

    def step(self):
        now = time.monotonic()
        if self.trim_due:
            self.trim_in(self.trim_due)
        if self.in_pending:
            self.to_lua([])
        for line in self.read_lua():
            try:
                self.from_lua(line)
            except (OSError, ValueError, IndexError) as e:
                print(f"coopnet: rad från moden hoppades över ({e}): {line[:80]!r}", flush=True)
        lua_lines = []
        if self.game is not self.link:
            self.link.receive()  # Steam's channel 0 is drained, not used
        for pkt in self.game.receive():
            try:
                self.from_peer(pkt, lua_lines)
            except (OSError, ValueError, IndexError) as e:
                print(f"coopnet: rad från nätet hoppades över ({e}): {pkt[:60]!r}", flush=True)
        self.copies.tick(now)
        for sender, data in self.link.receive_q():
            packets, lines = self.social.incoming(sender, data)
            for to_id, reply in packets:
                self.link.send_q(to_id, reply)
            lua_lines.extend(line.encode("utf-8") for line in lines)
        self.pump_files(now, lua_lines)
        self.leave_when_done(now)
        self.check_guard(now, lua_lines)
        down = self.mouse_down()
        if down != self.mouse_was:
            self.mouse_was = down
            lua_lines.append(b"mouse|0|1" if down else b"mouse|0|0")
        # At most every 10 ms: each poll reads every key of the keyboard, and the
        # loop runs at 500 Hz.
        if self.typing.on and now - self.last_keys >= KEYS_EVERY:
            self.last_keys = now
            lua_lines.extend(f"key|0|{cp}".encode() for cp in self.typing.poll())
        if hasattr(self.link, "take_events"):
            lua_lines.extend(self.link.take_events())
        if self.updater:
            lua_lines.extend(self.updater.take_events())
        lua_lines.extend(self.reporter.take_events())
        if self.lan:
            self.lan.tick()
            lua_lines.extend(e.encode("utf-8") for e in self.lan.take_events())
        if lua_lines:
            self.to_lua(lua_lines)
        self.link.tick()
        if self.session:
            self.session.note(self.state())


def finish_copies(bridge, game_back):
    """The game has closed: the last copy of the world still goes over, unless a game is
    started again, which needs a coopnet of its own."""
    bridge.guarding = False
    bridge.end_session()
    looked = time.monotonic()
    while bridge.leave_by:
        bridge.step()
        if time.monotonic() - looked > 2:
            looked = time.monotonic()
            if game_back():
                return
        time.sleep(0.002)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dir", required=True, help="CoopSync io folder")
    ap.add_argument("--savedir", default=DEFAULT_SAVEDIR)
    ap.add_argument("--udp", action="store_true", help="plain UDP (test bench) instead of Steam")
    ap.add_argument("--listen", type=int)
    ap.add_argument("--peer", help="host:port of the other coopnet (UDP)")
    ap.add_argument("--dll", help="steam_api64.dll (Steam)")
    ap.add_argument("--gamepid", type=int, help="exit when this process ends")
    ap.add_argument("--watchgame", action="store_true", help="exit when no game process is left")
    args = ap.parse_args()
    args.dir, args.savedir = os.path.abspath(args.dir), os.path.abspath(args.savedir)
    if args.dll:
        args.dll = os.path.abspath(args.dll)

    os.makedirs(args.dir, exist_ok=True)
    claim = claim_dir(args.dir)
    if claim is None:
        return  # before the log is touched: it belongs to the one that runs
    if not args.udp:
        # Started with start /B its output went nowhere; the bench redirects it itself.
        log_path = os.path.join(args.dir, "coopnet.log")
        try:
            if os.path.exists(log_path):
                os.replace(log_path, os.path.join(args.dir, "coopnet.prev.log"))
            sys.stdout = sys.stderr = open(log_path, "w", encoding="utf-8", buffering=1)
        except OSError:
            pass  # held by a coopnet that has not quit yet; the log is a help, not a need
    game, pid = None, args.gamepid
    try:
        pid = pid or find_game_pid()
        game = open_game(pid) if pid else None
    except (OSError, ValueError, IndexError):
        pass
    with open(os.path.join(args.dir, "coopnet.pid"), "w") as f:
        f.write(str(os.getpid()))
    resumed = session.load(args.dir, pid)
    leftover, locked = [], False
    if os.path.isdir(args.savedir) and not (resumed and resumed.get("guard")):
        try:
            leftover = saves.Saves(args.savedir).recover_leftover()
        except OSError as e:
            locked = True
            print(f"coopnet: förra sessionens filer är låsta, försöker igen: {e}", flush=True)
    if leftover:
        print(f"coopnet: återställde singleplayer-filer från förra sessionen: {leftover}", flush=True)
    if args.udp:
        link = UdpLink(args.listen, args.peer)
    else:
        import steam
        try:
            link = steam.SteamLink(args.dll, args.dir)
        except steam.SteamUnavailable as e:
            # LAN works without Steam (user 2026-12-07): coopnet used to exit here.
            print(f"coopnet: Steam saknas, bara LAN: {e}", flush=True)
            link = NoSteamLink(e)
    import lan
    try:
        lan_link = lan.LanLink()
    except OSError as e:
        lan_link = None
        print(f"coopnet: LAN saknas: {e}", flush=True)
    bridge = Bridge(args.dir, link, args.savedir, lan=lan_link)
    if locked:
        bridge.guard_due = "off"
    if resumed:
        bridge.resume(resumed)
    bridge.session = session.Session(args.dir, pid)
    bridge.to_lua(link.hello_lines())
    try:
        if report.recover_unsaved(bridge.reporter.paths):
            print("coopnet: förra körningen sparades aldrig, last byggd av prev-loggarna", flush=True)
        removed = report.prune(bridge.reporter.paths)
        if removed:
            print(f"coopnet: {removed} gamla kraschfiler borttagna (de 2 senaste behålls)", flush=True)
    except OSError as e:
        print(f"coopnet: förra körningens loggar gick inte att spara: {e}", flush=True)
    pending = bridge.reporter.pending() if bridge.reporter.webhook else b"report|0|disabled"
    if pending:
        bridge.to_lua([pending])
    # Next to the built exe: <mod>\coopnet\coopnet.exe; the source folder has no update.ini.
    # UDP is the bench and Spelstartare's split screen, where player 2 runs from a
    # mirror (H:\TLC-sp2): an update there would install into the mirror.
    mod_dir = None if args.udp else os.path.dirname(os.path.dirname(os.path.abspath(sys.argv[0])))
    bridge.updater = update.Updater(mod_dir)
    bridge.updater.check()
    print(f"coopnet: {args.dir} ({'udp' if args.udp else 'steam'})", flush=True)

    last_report = last_alive = time.monotonic()
    while True:
        bridge.step()
        now = time.monotonic()
        if now - last_alive > 3:
            last_alive = now
            write_pulse(os.path.join(args.dir, "coopnet.alive"))
            gone = (args.gamepid and not process_alive(args.gamepid)) or (args.watchgame and not game_alive())
            if gone:
                bridge.session.clear()
                bridge.session = None
                code = game_exit_code(game) if game else None
                r = bridge.reporter
                try:
                    report.keep_older(r.paths)
                    info = report.snapshot(r.paths, r.paths.last_dir, r.session_start, code, sorted(r.names))
                    print(f"coopnet: sessionen sparad i {r.paths.last_dir} (krasch: {'ja' if info['crashed'] else 'nej'}, exitkod {code})", flush=True)
                except OSError as e:
                    print(f"coopnet: sessionen gick inte att spara: {e}", flush=True)
                bridge.guard_retry("off")
                finish_copies(bridge, lambda: args.watchgame and find_game_pid() is not None)
                # A game started again meanwhile needs a coopnet of its own.
                release_dir(claim)
                r.wait(60)
                print("coopnet: spelet har stängts, avslutar", flush=True)
                bridge.updater.install()
                return
        if now - last_report > 10:
            print(f"coopnet: skickat {bridge.sent}, mottaget {bridge.received}", flush=True)
            last_report = now
        # Each loop is a file seek and a socket poll; 2 ms keeps the wait
        # between the game and the link short without busy-looping.
        time.sleep(0.002)


if __name__ == "__main__":
    main()
