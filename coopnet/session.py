"""What coopnet was doing, in io/<name>/session.json, so that one started again while the
game still runs (the mod does that when the heartbeat is gone, lobby.lua watchCoopnet)
goes on with it. It used to begin from nothing: the worlds were moved out of SaveGames in
the middle of the session, the singleplayer saves were no longer guarded, and a LAN link
stayed closed. Only for the same run of the game: its PID is in the file."""
import json
import os

NAME = "session.json"


def load(io_dir, game_pid):
    """What the last coopnet of this game run was doing, or None."""
    try:
        with open(os.path.join(io_dir, NAME), encoding="utf-8") as f:
            state = json.load(f)
        if game_pid and state["game"] == game_pid:
            return state
    except (OSError, ValueError, KeyError, TypeError):
        pass
    return None


class Session:
    def __init__(self, io_dir, game_pid):
        self.path = os.path.join(io_dir, NAME)
        self.pid = game_pid
        self.written = None

    def note(self, state):
        """Written when it changed; an empty state takes the file away."""
        if not self.pid or state == self.written:
            return
        try:
            if any(state.values()):
                tmp = self.path + ".part"
                with open(tmp, "w", encoding="utf-8") as f:
                    json.dump(dict(state, game=self.pid), f)
                os.replace(tmp, self.path)
            else:
                self.clear()
            self.written = state
        except OSError:
            pass  # tried again at the next step

    def clear(self):
        try:
            os.remove(self.path)
        except FileNotFoundError:
            pass
