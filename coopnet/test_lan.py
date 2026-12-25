import random
import time

import lan


def _pair():
    # Two copies on one machine: separate listen ports, announcements sent
    # straight to the other's listen port instead of broadcast.
    host = lan.LanLink(game_port=47220, listen_port=47231, announce_to=("127.0.0.1", 47232))
    guest = lan.LanLink(game_port=0, listen_port=47232, announce_to=("127.0.0.1", 47231))
    return host, guest


def _until(cond, links, seconds=5):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        for l in links:
            l.tick()
        if cond():
            return True
        time.sleep(0.01)
    return False


def _close(*links):
    for l in links:
        l.close()


def test_guest_sees_host_and_traffic_flows():
    host, guest = _pair()
    try:
        host.host("testvard", "Bemno", "0.3")
        seen = []
        assert _until(lambda: seen.extend(guest.take_events()) or any("lanserver|" in s for s in seen), [host, guest])
        line = next(s for s in seen if "lanserver|" in s)
        _, _, _, addr, world, name, version = line.split("|")
        assert (world, name, version) == ("testvard", "Bemno", "0.3")
        assert addr.endswith(":47220")
        guest.join(addr)
        guest.send(b"hello|1|0.3||Gast")
        got = []
        assert _until(lambda: got.extend(host.receive()) or got, [host, guest])
        assert got == [b"hello|1|0.3||Gast"]
        host.send(b"welcome|1")
        back = []
        assert _until(lambda: back.extend(guest.receive()) or back, [host, guest])
        assert back == [b"welcome|1"]
    finally:
        _close(host, guest)


def test_stranger_is_not_game_traffic():
    host, guest = _pair()
    stranger = lan.LanLink(game_port=0, listen_port=47233, announce_to=("127.0.0.1", 47299))
    try:
        host.host("w", "H", "0.3")
        guest.join("127.0.0.1:47220")
        guest.send(b"hello|1")
        assert _until(lambda: host.receive() == [b"hello|1"], [host])
        stranger.join("127.0.0.1:47220")
        stranger.send(b"door|1|x")
        stranger.send(b"hello|2")
        time.sleep(0.2)
        assert host.receive() == []
    finally:
        _close(host, guest, stranger)


def test_leave_stops_announcing_and_drops_peer():
    host, guest = _pair()
    try:
        host.host("w", "H", "0.3")
        guest.join("127.0.0.1:47220")
        guest.send(b"hello|1")
        assert _until(lambda: host.receive() == [b"hello|1"], [host])
        host.leave()
        assert host.peer is None
        time.sleep(0.1)
        guest.tick()  # announcements already on the way are drained first
        guest.take_events()
        assert not _until(lambda: any("lanserver|" in s for s in guest.take_events()), [host, guest], seconds=2.5)
    finally:
        _close(host, guest)


def test_new_guest_after_old_went_quiet(monkeypatch):
    host, guest = _pair()
    second = lan.LanLink(game_port=0, listen_port=47234, announce_to=("127.0.0.1", 47299))
    try:
        host.host("w", "H", "0.3")
        guest.join("127.0.0.1:47220")
        guest.send(b"hello|1")
        assert _until(lambda: host.receive() == [b"hello|1"], [host])
        second.join("127.0.0.1:47220")
        second.send(b"hello|1")
        time.sleep(0.2)
        assert host.receive() == []  # the first guest is still the one
        monkeypatch.setattr(lan, "PEER_QUIET", 0.1)
        time.sleep(0.2)
        second.send(b"hello|2")
        assert _until(lambda: host.receive() == [b"hello|2"], [host])
    finally:
        _close(host, guest, second)


def _joined(loss=0.0, seed=1):
    """A host and a guest whose packets are lost, doubled and swapped."""
    host, guest = _pair()
    host.host("w", "H", "0.4")
    guest.join("127.0.0.1:47220")
    for link, s in ((host, seed), (guest, seed + 1)):
        rng, put, held = random.Random(s), link._put, []

        def lossy(data, rng=rng, put=put, held=held):
            if rng.random() < loss:
                return
            if loss and rng.random() < 0.2:
                held.append(data)
                return
            put(data)
            if loss and rng.random() < 0.1:
                put(data)
            while held:
                put(held.pop())

        link._put = lossy
    got = {host: [], guest: []}

    def turn():
        for l in (host, guest):
            got[l].extend(l.receive())
            l.tick()

    def until(cond, seconds=15):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            turn()
            if cond():
                return True
            time.sleep(0.001)
        return False

    said = time.monotonic()
    guest.send(b"hello|1")
    while not (host.peer and host.resend.on and guest.resend.on) and time.monotonic() < said + 20:
        if not guest.peer_heard:
            guest.send(b"hello|1")
        until(lambda: host.resend.on and guest.resend.on, 0.2)
    got[host].clear()
    got[guest].clear()
    return host, guest, got, until


def test_every_line_arrives_once_and_in_order_over_a_bad_network(monkeypatch):
    monkeypatch.setattr(lan, "ASK_EVERY", 0.05)
    monkeypatch.setattr(lan, "RESEND_AFTER", 0.01)
    monkeypatch.setattr(lan, "RESEND_MAX", 0.05)
    host, guest, got, until = _joined(loss=0.3)
    try:
        lines = [b"drop|%d|a|b" % i for i in range(1000)]
        for line in lines:
            host.send(line)
            guest.send(line)
        assert until(lambda: len(got[host]) >= 1000 and len(got[guest]) >= 1000)
        until(lambda: not host.resend.sent and not guest.resend.sent, 2)
        assert got[host] == lines and got[guest] == lines
        assert not host.resend.sent and not guest.resend.sent
    finally:
        _close(host, guest)


def test_positions_and_files_go_unnumbered():
    host, guest, got, until = _joined()
    try:
        sent, put = [], host._put
        host._put = lambda d: (sent.append(d), put(d))
        host.send(b"pos|1|x", reliable=False)
        host.send(b"file|a|0|1|h|n|")
        host.send(b"door|2|x")
        assert [s.split(b"|")[0] for s in sent] == [b"pos", b"file", b"lanr"]
        assert until(lambda: len(got[guest]) == 3)
    finally:
        _close(host, guest)


def test_an_older_coopnet_gets_the_lines_as_before(monkeypatch):
    monkeypatch.setattr(lan, "ASK_EVERY", 0.01)
    host, old = _pair()
    old._take = lambda pkt: [pkt]           # knows nothing of numbers
    old.tick = lambda: None
    try:
        host.host("w", "H", "0.4")
        old.join("127.0.0.1:47220")
        old.send(b"hello|1")
        assert _until(lambda: b"hello|1" in host.receive(), [host])
        host.send(b"door|1|x")
        got = []
        _until(lambda: got.extend(old.receive()), [host], seconds=0.5)
        assert b"door|1|x" in got
        assert got.count(lan.ASK) == lan.ASKS and set(got) == {b"door|1|x", lan.ASK}
    finally:
        _close(host, old)


def test_a_restarted_side_is_followed_and_late_lines_are_not():
    host, guest, got, until = _joined()
    try:
        host.send(b"door|1|x")
        assert until(lambda: got[guest] == [b"door|1|x"])
        old = host.resend.run
        host.resend = lan.Resend()          # a new coopnet on the same address
        assert until(lambda: host.resend.on, 5)
        host.send(b"door|2|x")
        assert until(lambda: got[guest] == [b"door|1|x", b"door|2|x"])
        assert guest.resend.feed(old, 0, 0, b"door|1|x") == []
    finally:
        _close(host, guest)


def test_lines_are_not_kept_for_one_that_is_gone(monkeypatch):
    host, guest, got, until = _joined()
    try:
        guest.sock.close()
        guest.sock = None
        host.send(b"door|1|x")
        assert host.resend.sent
        monkeypatch.setattr(lan, "GONE", 0.05)
        time.sleep(0.1)
        host.tick()
        assert not host.resend.sent and not host.resend.queue
    finally:
        _close(host, guest)
