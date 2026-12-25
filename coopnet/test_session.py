"""A locked file does not end coopnet, and one started again in the same game run goes on
with the session instead of ending it."""
import os
import time

import coopnet
import lan
import session

GAME = 4711


class Link(coopnet.NoSteamLink):
    def __init__(self):
        super().__init__("test")


def _bridge(tmp_path, who, game_port, listen, other):
    d = tmp_path / who
    d.mkdir(exist_ok=True)
    b = coopnet.Bridge(str(d), Link(), str(tmp_path / who / "Saved" / "SaveGames" / "Coop"),
                       lan=lan.LanLink(game_port=game_port, listen_port=listen, announce_to=("127.0.0.1", other)))
    b.mouse_down = lambda: False
    state = session.load(str(d), GAME)
    if state:
        b.resume(state)
    b.session = session.Session(str(d), GAME)
    return b


def _lua(b, line):
    with open(b.out_path, "ab") as f:
        f.write(line.encode("utf-8") + b"\n")


def _in(b):
    with open(b.in_path, "rb") as f:
        return f.read().decode("utf-8")


def _run(bridges, until, seconds=5):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        for b in bridges:
            b.step()
        if until():
            return True
        time.sleep(0.002)
    return False


def _end(*bridges):
    for b in bridges:
        b.lan.close()
        if b.out_file:
            b.out_file.close()


def test_lan_session_goes_on_after_a_restart_on_either_side(tmp_path):
    def host():
        return _bridge(tmp_path, "h", 47310, 47321, 47322)

    def guest():
        return _bridge(tmp_path, "g", 0, 47322, 47321)

    a, b = host(), guest()
    try:
        _lua(a, "save|1|guard|on")
        _lua(a, "steam|2|lanhost|W|Host|0.4")
        a.step()
        _lua(b, "steam|1|join|lan:127.0.0.1:47310")
        _lua(b, "hello|2|0.4||Gast")
        assert _run([a, b], lambda: "hello|2|" in _in(a))
        world = os.path.join(a.saves.coop, "Slot1.sav")
        os.makedirs(a.saves.coop, exist_ok=True)
        with open(world, "wb") as f:
            f.write(b"x")

        _end(a)                         # killed: nothing is said or moved
        a = host()
        assert a.guarding and a.saves.in_session and os.path.exists(world)
        _lua(b, "door|3|x")
        assert _run([a, b], lambda: "door|3|x" in _in(a))
        _lua(a, "door|4|y")
        assert _run([a, b], lambda: "door|4|y" in _in(b))

        _end(b)
        b = guest()
        _lua(b, "door|5|z")
        assert _run([a, b], lambda: "door|5|z" in _in(a))
        _lua(a, "door|6|w")
        assert _run([a, b], lambda: "door|6|w" in _in(b))

        for x in (a, b):
            _lua(x, "save|8|guard|off")
            _lua(x, "steam|9|leave")
        assert _run([a, b], lambda: not any(os.path.exists(x.session.path) for x in (a, b)))
        assert not os.path.exists(world)
    finally:
        _end(a, b)


def test_another_run_of_the_game_starts_afresh(tmp_path):
    s = session.Session(str(tmp_path), GAME)
    s.note({"guard": True, "lan": None, "steam": 7, "copy": None})
    assert session.load(str(tmp_path), GAME)["steam"] == 7
    assert session.load(str(tmp_path), GAME + 1) is None
    assert session.load(str(tmp_path), None) is None
    (tmp_path / session.NAME).write_text("{half")
    assert session.load(str(tmp_path), GAME) is None


def test_steam_peer_and_world_copy_are_taken_up_again(tmp_path):
    class Steam(Link):
        peer = None

        def join(self, sid):
            self.peer = sid

    b = coopnet.Bridge(str(tmp_path), Steam(), str(tmp_path / "Saved" / "SaveGames" / "Coop"))
    b.link.join(76561190000000001)
    b.copies.wanted, b.copies.headers_only = True, False
    state = b.state()
    c = coopnet.Bridge(str(tmp_path), Steam(), str(tmp_path / "Saved" / "SaveGames" / "Coop"))
    c.resume(state)
    assert c.link.peer == 76561190000000001 and c.copies.wanted and not c.copies.headers_only


def test_guard_off_waits_for_a_locked_save(tmp_path, monkeypatch):
    monkeypatch.setattr(coopnet, "GUARD_EVERY", 0)
    b = _bridge(tmp_path, "h", 47330, 47331, 47332)
    try:
        _lua(b, "save|1|guard|on")
        b.step()
        real, locked = b.saves.guard_check, [True]

        def check():
            if locked[0]:
                raise PermissionError(13, "locked")
            return real()

        monkeypatch.setattr(b.saves, "guard_check", check)
        _lua(b, "save|2|guard|off")
        b.step()
        b.step()
        assert b.saves.in_session and b.guard_due == "off"
        locked[0] = False
        b.step()
        assert not b.saves.in_session and b.guard_due is None
    finally:
        _end(b)


def test_lines_for_lua_wait_while_the_file_is_held(tmp_path):
    b = _bridge(tmp_path, "h", 47340, 47341, 47342)
    try:
        path, b.in_path = b.in_path, str(tmp_path / "finns" / "inte.log")
        b.to_lua([b"a|1"])
        _lua(b, "iofull|0|1|0")
        b.step()
        assert b.trim_due
        b.in_path = path
        b.to_lua([b"b|2"])
        b.step()
        assert _in(b) == "iotrim|0|1\na|1\nb|2\n" and b.trim_due is None
    finally:
        _end(b)
