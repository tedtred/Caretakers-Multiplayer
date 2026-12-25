-- Multiplayer sessions: which world the host plays, handing it to the guest,
-- and keeping singleplayer saves untouched. Worlds are in SaveGames\Coop only
-- during a session; coopnet lists, imports, moves and transfers the files and
-- guards the singleplayer saves (see coopnet/saves.py).
local M = {}
local T = require("text")
local modsync = require("modsync")

M.VERSION = "0.4"
-- The game autosaves after 5 min without a save (AutoSaveInterval, into the
-- singleplayer slot). Saving every 4 min to stay ahead stalled the game too often
-- (user 2026-11-27): every 10 min now, with the game's interval set to 15 in memory
-- during the session (never written to the ini) and the guard putting singleplayer
-- files back if the game autosaves anyway. The interval is a multiplayer option
-- the host chooses (options.lua, user 2026-12-07); the game's own then waits 5 min longer.
local SAVE_EVERY = 600
local options = require("options")
-- The ten slots are written only by the player's own Save (user 2026-11-30); the
-- periodic saves and the save before sending the world to a guest go to
-- autosaves, Auto-<world>-<time>, of which the newest AUTOSAVES of all worlds are kept.
local AUTOSAVES = 5
-- RequestSaveGame answered true for a save from the Esc menu that was never
-- written (user 2026-11-30, the player left the world 4 s later): every save is
-- watched until the game says it is done, asked once more if not, and reported.
local SAVE_CHECK_AFTER, SAVE_TRIES = 6, 2
-- A host that played half an hour and left without Save lost it: the slot was older than
-- the autosaves and nothing said so (report 20261224-123811-e985). Leaving saves first.
local LEAVE_SAVE_GAP, LEAVE_SAVE_WAIT = 30, 8
local NEWER_BY = 60              -- s an autosave must be newer than its slot to be offered
local SESSION_AUTOSAVE = 15
local NEVER_AUTOSAVE = 1440      -- the game's own interval while the option says never (minutes)
local HELLO_EVERY = 3
local MAP = "VoyageWorld2"
local CLIENT = "_klient"

local net, log, levelName, setRole
local UEHelpers = require("UEHelpers")

local role, world
local home                       -- the world the autosaves belong to (the slot it came from)
local firstSave = false          -- a new world: its first save fills its own slot
local saveWatch                  -- the save asked for last, until the game has written it
local afterSave                  -- what waits for the save before leaving: { fn, at }
local inWorldSince, lastSave = nil, 0
local hostSaved = false          -- guest: the host saved (hsaved), save too
-- The guest's copy of the host's world, "<host name>-<world>", saved each time the host
-- saves: either player can host it later and each keeps their own things (user
-- 2026-12-05, a player wanted to swap host). In the guest's copy the guest is the player.
local hostCopy
local function namePart(n) return ((n or ""):gsub("[%c\\/:*?\"<>|%.%s]", "_")) end
local function copyPrefix(n) local p = namePart(n) return (p ~= "" and p or "Host") .. "-" end
-- The world's id (coopnet/worlds.py), the same on both computers whatever the slot is
-- called there. foreign: the loaded save is the host's own file, so the player in it is
-- the other one until inv.lua has put our things back. freshSlot: a slot that held
-- something else until this world was saved there.
local worldId, foreign, freshSlot = nil, false, nil
local guestWaiting, sendState = false, nil   -- host: nil | "saving" | "sending"
local sentSinceHello = false   -- host: the guest that said hello already has a world
-- Host: the save made for the guest, and how often one has been tried for it. One the
-- game had not written yet used to be sent anyway: coopnet found no file, and the guest
-- waited for a world that never came.
local guestSave
local SEND_TRIES, SEND_RETRY = 3, 5
local sendTries, sendAgainAt = 0, 0
local joining, lastHello, joinPeer = false, 0, nil
local rejoinPeer
local hostWorld              -- the host's world name, sent before the world file
local pendingLoad                -- slot name to load once on the title screen
local pendingNew                 -- world name to create once on the title screen

-- What the menu shows.
M.worlds, M.spSlots = {}, {}
-- Set by friends.lua: a host we joined, and Steam's "Join game"; by main.lua:
-- the multiplayer session ended (back on the title screen).
M.onJoinedHost, M.onJoinRequest, M.onLeave = nil, nil, nil
-- The player's own name (menu, hello/welcome, LAN) and the other player's.
M.playerName, M.peerName = "", nil
-- "online" (Steam) or "lan" while hosting.
M.hostMode = nil
-- LAN servers heard recently: addr -> { addr, world, name, version, t }.
M.lanServers = {}
local LAN_SECONDS = 6
local LEAVE_SECONDS = 5
local wasInMp, onTitleSince = false, nil
-- The host leaving its world (Load in the Esc menu, back to the title to play
-- another slot) tells the guest, which goes to the title and joins again: the
-- host's next world comes over the usual join. Loading it inside the old
-- world crashed the guest (2026-11-17), so the way goes through the title.
local moveSent = false          -- host: told the guest about this departure
local followHost = false        -- guest: the host left, follow once settled ("exit": to the menu, not back in)
local FOLLOW_AFTER = 10         -- s in the world before the guest leaves it
-- A world being loaded from the title screen: the title shows ("Empty") for
-- the whole load, and the session must not count as over meanwhile.
local travelingSince
local TRAVEL_LIMIT = 300
-- 2026-11-22: the guest's TravelToWorldWithSaveGame answered true but the game
-- never left the title (9 min, Spelstartare). A load normally leaves "Empty"
-- within 10 s, so a stuck one is asked again.
local travelSlot, travelRetries = nil, 0
local TRAVEL_RETRY_AFTER, TRAVEL_RETRIES = 45, 2
-- A new world left the map once more before it settled (2026-11-21: the
-- session ended 15 s after "New world"); for a while after creating one,
-- leaving the map counts as part of the load.
local CREATE_SECONDS = 90
local creatingUntil = 0
local lastLevel
-- Our name goes to the other player during a session (pname), again when it
-- changes and now and then, so it arrives whatever the timing of hello.
local sentName, lastNameSent = nil, 0
local namePath
-- io\main normally; -coopIo=<name> gives a copy its own (two copies on one PC).
local ioDir = [[ue4ss\Mods\CoopSync\io\main\]]
M.status, M.me, M.code, M.modWarning = "", nil, nil, nil

-- One-off messages ("Deleted x", "Invite copied") fade after a few seconds;
-- progress messages stay until something replaces them.
local STATUS_SECONDS = 6
local STICKY = { disk_full = true, joining = true, reconnecting = true, waiting = true, receiving = true, loading = true, loading_host = true, creating = true, restart_to_switch = true }
local statusAt, statusSticky = 0, false

local function status(key, ...)
    M.status = T(key, ...)
    statusAt, statusSticky = os.time(), STICKY[key] or false
end

function M.statusText()
    if M.status == "" then return "" end
    if statusSticky or os.time() - statusAt < STATUS_SECONDS then return M.status end
    return ""
end
M.progress = nil
M.guestSaves = true

local function coopDir()
    return (os.getenv("LOCALAPPDATA") or "") .. "\\Voyage\\Saved\\SaveGames\\Coop\\"
end

-- Looked up every tick in a world: FindAllOf walks every object (0.7 ms a
-- tick, 2026-11-21), so the path is kept and the search only made again when
-- it no longer names a live subsystem (a new world).
local subPath
local function subsystem()
    if subPath then
        local s = StaticFindObject(subPath)
        if s and s:IsValid() then return s end
        subPath = nil
    end
    for _, s in ipairs(FindAllOf("VoyageGameStateSubsystem") or {}) do
        if s:IsValid() then
            subPath = s:GetFullName():match("%S+%s+(%S+)")
            return s
        end
    end
end

-- When the mod last asked for a save (pausemenu hides the save notice then).
function M.lastSaveAt() return lastSave end

local function originOf(name)
    return name and (name:match("^Auto%-(.+)%-%d%d%d%d%d%d%d%d%-%d%d%d%d%d%d$") or name)
end
function M.isAuto(name) return name ~= nil and originOf(name) ~= name end

-- "Slot3" as the menus write slots, an autosave as its world and time.
function M.displayName(name)
    if not M.isAuto(name) then
        local n = tonumber((name or ""):match("^[Ss]lot(%d+)$"))
        return n and T("slot_name", n) or tostring(name)
    end
    local d, t = name:match("(%d%d%d%d%d%d%d%d)%-(%d%d%d%d%d%d)$")
    local when = string.format("%s-%s-%s %s:%s", d:sub(1, 4), d:sub(5, 6), d:sub(7, 8), t:sub(1, 2), t:sub(3, 4))
    return T("autosave_entry", M.displayName(originOf(name)), when)
end

-- "2026-12-25 10:11 · Host": when a world was saved, and by which role here.
function M.savedLine(w)
    return os.date("%Y-%m-%d %H:%M", w.time or 0) .. "  ·  " .. T(w.role == "guest" and "role_guest" or "role_host")
end

-- Newest first, from coopnet's list.
function M.autosaves()
    local out = {}
    for _, w in ipairs(M.worlds) do if M.isAuto(w.name) then out[#out + 1] = w end end
    table.sort(out, function(a, b) return (a.time or 0) > (b.time or 0) end)
    return out
end

-- The newest autosave of a slot's world, when it holds more than the slot does.
function M.newerAutosave(name)
    local slot
    for _, w in ipairs(M.worlds) do if w.name == name then slot = w end end
    if not slot or M.isAuto(name) then return nil end
    for _, w in ipairs(M.autosaves()) do
        if originOf(w.name):lower() == name:lower() then
            return (w.time or 0) - (slot.time or 0) >= NEWER_BY and w or nil
        end
    end
end

-- The bench's own world keeps saving into itself.
local function nextSaveName()
    if firstSave or world == "testbank" then
        firstSave = false
        return world
    end
    return "Auto-" .. home .. "-" .. os.date("%Y%m%d-%H%M%S")
end

local function setWorld(name)
    local was = home
    world, home = name, originOf(name)
    -- The guest keeps its inventory per world name: told only at join, it went
    -- on writing the old name after the host saved into another slot and
    -- started empty there next time (user 2026-12-01).
    if role == "host" and was and home ~= was then pcall(net.send, "worldname", home) end
end

-- UE4SS's own mods: a guest with them on was told its mods differed while the
-- modpack check, which compares what is loaded, said the same (report 2026-12-18).
local UE4SS_OWN = { ActorDumperMod = true, BPML_GenericFunctions = true, BPModLoaderMod = true,
    CheatManagerEnablerMod = true, ConsoleCommandsMod = true, ConsoleEnablerMod = true, Keybinds = true,
    LineTraceMod = true, SplitScreenMod = true, jsbLuaProfilerMod = true, shared = true }

local function loads(name)
    for _, p in ipairs({ "/Scripts/main.lua", "/dlls/main.dll" }) do
        local f = io.open("ue4ss/Mods/" .. name .. p, "r")
        if f then f:close() return true end
    end
    return false
end

local function readModList()
    local f = io.open("ue4ss/Mods/mods.txt", "r")
    if not f then return "" end
    local mods = {}
    for line in f:lines() do
        local name, on = line:match("^%s*([^;:%s][^:]-)%s*:%s*(%d)")
        -- Vortex lists CoopSync in mods.txt, the installers use enabled.txt (GitHub #17); its version is compared on its own.
        if name and name ~= "CoopSync" and on == "1" and not UE4SS_OWN[name] and loads(name) then
            mods[#mods + 1] = name .. ":" .. on
        end
    end
    f:close()
    table.sort(mods)
    return table.concat(mods, ",")
end

local function compareMods(theirs, theirVersion)
    local mine, other = {}, {}
    for e in readModList():gmatch("[^,]+") do mine[e] = true end
    for e in (theirs or ""):gmatch("[^,]+") do other[e] = true end
    local diff = {}
    for e in pairs(mine) do if not other[e] then diff[#diff + 1] = T("only_here", e) end end
    for e in pairs(other) do if not mine[e] then diff[#diff + 1] = T("only_there", e) end end
    if theirVersion ~= M.VERSION then diff[#diff + 1] = T("version", M.VERSION, tostring(theirVersion)) end
    table.sort(diff)
    M.modWarning = #diff > 0 and table.concat(diff, "; ") or nil
    if M.modWarning then log("moddar skiljer sig: %s", M.modWarning) end
end

-- The Multiplayer window is the game's Options window, and a travel started while it
-- is open is undone when it closes: back on the title screen after a few seconds
-- (GitHub #16, 2026-12-14). Closed first, the way its Close button does it.
local function closeOptions()
    local gi = UEHelpers.GetGameInstance()
    local okS, st = pcall(function() return gi:GetCurrentState():ToString() end)
    if not (okS and tostring(st):find("Options", 1, true)) then return end
    for _, d in ipairs(FindAllOf("BP_Options_Dialog_C") or {}) do
        pcall(function() if d:IsInViewport() then d.BackBtn:Click() end end)
    end
    local okA, after = pcall(function() return gi:GetCurrentState():ToString() end)
    log("stänger Options före resan: %s -> %s", tostring(st), okA and tostring(after) or "?")
end

local function loadSlot(slot)
    closeOptions()
    local save = UEHelpers.GetGameplayStatics():LoadGameFromSlot(slot, 0)
    if not (save and save:IsValid()) then
        log("LoadGameFromSlot(%s): finns inte", slot)
        status("not_found", slot)
        return false
    end
    local gi = UEHelpers.GetGameInstance()
    local okS, st = pcall(function() return gi:GetCurrentState():ToString() end)
    local ok = gi:TravelToWorldWithSaveGame(MAP, save, slot, { InternalId = 0 })
    log("laddar %s: %s (tillstånd %s)", slot, tostring(ok), okS and tostring(st) or "?")
    if ok then
        travelingSince = os.time()
        if travelSlot ~= slot then travelSlot, travelRetries = slot, 0 end
    end
    return ok
end

-- coopnet moves the worlds into SaveGames\Coop when the guard goes on (they live
-- outside SaveGames between sessions, out of singleplayer's reach); a world is
-- loaded once that is done, or after GUARD_WAIT if coopnet does not answer.
-- coopnet empties out.log when it starts, so a question sent before that is lost:
-- on the bench coopnet came up 22 s after the mod and the world was loaded
-- without the guard and not found (2026-11-30). The question is repeated.
local GUARD_WAIT, GUARD_ASK_AGAIN = 30, 3
local guardReady, guardAskedAt, guardLastAsk = false, nil, 0
local function sendGuard()
    guardLastAsk = os.time()
    M.refresh()          -- whose save the world is must be known when it loads
    net.send("save", "guard", "on")
end
local function askGuard()
    guardReady, guardAskedAt = false, os.time()
    sendGuard()
end

-- The other role in the same game run crashed the game as soon as the new guest's
-- world settled, on both sides (report 2026-12-18, bench rollbyte.lua 2026-12-19):
-- something from the first session stays behind. A restart is asked for instead;
-- a join that never reached the world does not count.
local ranAs
local function switchBlocked(r)
    if ranAs and ranAs ~= r then
        log("%s nekad: spelet har redan kört som %s, starta om", r, ranAs)
        status("restart_to_switch")
        return true
    end
    return false
end

local function becomeRole(r, w)
    -- A guest that followed the host to the title and then hosted itself still had its
    -- rejoin open; closing the window cancelled it and ended the new session (bench 2026-12-19).
    if r == "host" then joining, rejoinPeer, joinPeer = false, nil, nil end
    role = r
    setWorld(w)
    firstSave, saveWatch = false, nil
    setRole(r)
    askGuard()
end

function M.init(netModule, logFn, levelNameFn, setRoleFn, ioName)
    net, log, levelName, setRole = netModule, logFn, levelNameFn, setRoleFn
    namePath = "ue4ss/Mods/CoopSync/io/" .. ioName .. "/spelarnamn.txt"
    ioDir = [[ue4ss\Mods\CoopSync\io\]] .. ioName .. [[\]]
    local f = io.open(namePath, "r")
    if f then
        M.playerName = (f:read("*l") or ""):gsub("[|\r\n]", "")
        f:close()
    end
end

function M.setPlayerName(name)
    name = (name or ""):gsub("[|\r\n]", ""):gsub("^%s+", ""):gsub("%s+$", "")
    if name == "" then return false end
    M.playerName = name
    local f = io.open(namePath, "w")
    if f then f:write(name) f:close() end
    return true
end

-- Joining a LAN host by address (another network over Tailscale carries no
-- broadcast, so the host is never found by itself). The last address is kept.
M.lastIp = ""
local LAN_PORT = 47020
local function ipPath() return ioDir .. "senaste_ip.txt" end
function M.loadLastIp()
    local f = io.open(ipPath(), "r")
    if f then M.lastIp = (f:read("*l") or ""):gsub("%s", "") f:close() end
    return M.lastIp
end
function M.joinIp(text)
    local addr = (text or ""):gsub("%s", "")
    if not (addr:match("^[%w%.%-]+$") or addr:match("^[%w%.%-]+:%d+$")) then
        status("bad_ip")
        return false
    end
    M.lastIp = addr
    local f = io.open(ipPath(), "w")
    if f then f:write(addr) f:close() end
    if not addr:find(":", 1, true) then addr = addr .. ":" .. LAN_PORT end
    M.join("lan:" .. addr)
    return levelName() ~= MAP
end

-- The Join tab's one box takes an IP or host name, a Steam id or profile link, or an
-- invite code; coopnet tells the Steam forms apart and a host name falls back to LAN.
local typedJoin
function M.joinText(text)
    local t = (text or ""):gsub("|", ""):gsub("^%s+", ""):gsub("%s+$", "")
    if t == "" then return end
    local steamish = t:find("/", 1, true) or (t:match("^%d+$") and #t >= 15) or not t:find("[%.:]")
    if M.noSteam or not steamish then return M.joinIp(t) end
    typedJoin = t
    net.send("steam", "joinid", t)
end

-- This computer's LAN addresses (comma separated), for the Host tab's invite row.
M.lanIps = ""

function M.lanList()
    local out = {}
    for _, s in pairs(M.lanServers) do
        if os.time() - s.t <= LAN_SECONDS then out[#out + 1] = s end
    end
    table.sort(out, function(a, b) return a.world < b.world end)
    return out
end

function M.deleteWorld(name) net.send("save", "delete", name) end

function M.role() return role end
function M.world() return world end
function M.home() return home end
-- A guest in a world copied from one it hosted itself ("<own name>-<world>"): the
-- world it came from, whose host file holds its things (user 2026-12-05).
function M.ownOrigin()
    if role ~= "guest" or not hostWorld then return nil end
    local p = copyPrefix(M.playerName)
    if hostWorld:sub(1, #p) == p and #hostWorld > #p then return hostWorld:sub(#p + 1) end
end
function M.hostCopy() return hostCopy end
function M.worldId() return worldId end
function M.foreign() return foreign end
function M.ownPlayer() foreign = false end
-- The same host's world by its player name: the key above follows the way in (Steam
-- id, LAN address, which changes), and a friend coming back another way started empty.
function M.guestNameKey()
    if role ~= "guest" or not hostWorld or not M.peerName or M.peerName == "" then return nil end
    return "namn_" .. namePart(M.peerName) .. "_" .. hostWorld:gsub("[^%w_-]", "_")
end
-- The guest keeps its own inventory per host and world.
function M.guestKey()
    if role ~= "guest" or not hostWorld then return nil end
    return ((joinPeer or "okand"):gsub("[^%w_-]", "_")) .. "_" .. hostWorld:gsub("[^%w_-]", "_")
end

local COOPNET = [[ue4ss\Mods\CoopSync\coopnet\coopnet.exe]]
local STEAM_DLL = [[..\..\..\Engine\Binaries\ThirdParty\Steamworks\Steamv164\Win64\steam_api64.dll]]

-- A read that finds the file empty or held keeps the last heartbeat: one such read
-- used to count as a dead coopnet, and a guest got 18 of them (report 20261223-125106-5ca6).
local lastBeat
local function coopnetAlive(within)
    local f = io.open(ioDir .. "coopnet.alive", "r")
    if f then
        lastBeat = tonumber(f:read("*l") or "") or lastBeat
        f:close()
    end
    return lastBeat ~= nil and os.time() - lastBeat < (within or 10)
end

-- A normal start (no test bench) runs coopnet.exe next to the mod; it quits
-- by itself when the game closes.
local watchFrom             -- set once a normal start asked for coopnet
function M.startCoopnet()
    watchFrom = os.time() + 20
    if coopnetAlive() then log("coopnet körs redan") return end
    local f = io.open(COOPNET, "rb")
    if not f then log("coopnet.exe saknas") status("no_coopnet") return end
    f:close()
    local cmd = string.format('start "" /B "%s" --watchgame --dir "%s" --dll "%s"', COOPNET, ioDir:sub(1, -2), STEAM_DLL)
    local ok, err = pcall(os.execute, cmd)
    log("startar coopnet: %s", ok and "ok" or tostring(err))
end

-- Command line (test bench): -coopRole=host -coopSlot=<slot> loads directly,
-- -coopJoin=<steamid|udp> joins as soon as the title screen is up.
-- -coopHost=<world> (Spelstartare's split screen) hosts that multiplayer world
-- as soon as the title screen is up, without clicking through the menu.
function M.fromCommandLine(cmdRole, cmdSlot, cmdJoin, cmdHost)
    if cmdHost then
        becomeRole("host", cmdHost)
        M.hostMode = "online"
        status("loading", cmdHost)
        pendingLoad = "Coop/" .. cmdHost
    elseif cmdJoin then
        M.join(cmdJoin)
    elseif cmdRole == "host" and cmdSlot then
        becomeRole("host", cmdSlot:match("^Coop/(.+)$") or cmdSlot)
        pendingLoad = cmdSlot
    elseif cmdRole then
        role = cmdRole
        setRole(cmdRole)
        pendingLoad = cmdSlot
    end
end

function M.refresh()
    M.worlds, M.spSlots = {}, {}
    net.send("save", "list")
    net.send("save", "splist")
end

local function startHosting(name, mode)
    -- Without Steam (coopnet runs on its LAN link only) every host is a LAN host.
    M.hostMode = M.noSteam and "lan" or mode or "online"
    if M.hostMode == "lan" then net.send("steam", "lanhost", name, M.playerName, M.VERSION) end
end

function M.host(name, mode)
    if switchBlocked("host") then return end
    becomeRole("host", name)
    startHosting(name, mode)
    status("loading", name)
    pendingLoad = "Coop/" .. name
end

-- A world name becomes a file name in SaveGames\Coop and travels in the
-- "|"-separated lines to coopnet, so those characters are refused.
local function cleanName(name)
    name = (name or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if name == "" or name == CLIENT or name:find('[\\/:*?"<>|]') or name:sub(1, 1) == "." then
        status("bad_name")
        return nil
    end
    return name
end

-- From coopnet's list: between sessions the files are outside SaveGames.
local function worldExists(name)
    for _, w in ipairs(M.worlds) do
        if w.name:lower() == name:lower() then return true end
    end
    return false
end

function M.renameWorld(old, new)
    new = cleanName(new)
    if not new then return false end
    if new == old then return true end
    if worldExists(new) then status("name_taken", new) return false end
    net.send("save", "rename", old, new)
    return true
end

-- Returns false (and says why) when the name cannot be used.
function M.newWorld(name, mode)
    name = cleanName(name)
    if not name then return false end
    if worldExists(name) then status("name_taken", name) return false end
    if switchBlocked("host") then return false end
    becomeRole("host", name)
    startHosting(name, mode)
    status("creating", name)
    -- An empty save game starts the game from the beginning. Passing a Lua
    -- table as FGameProgress to TravelToWorldWithGameProgess crashes the game.
    local slot = "Coop/" .. name
    closeOptions()
    local ok, res = pcall(function()
        local save = UEHelpers.GetGameplayStatics():CreateSaveGameObject(StaticFindObject("/Script/Voyage.VoyageSaveGame"))
        save:SetToDefaults()
        save:SetSlotName(slot)
        return UEHelpers.GetGameInstance():TravelToWorldWithSaveGame(MAP, save, slot, { InternalId = 0 })
    end)
    log("ny värld %s: %s", name, tostring(res))
    if res then creatingUntil = os.time() + CREATE_SECONDS end
    worldId, foreign, freshSlot = nil, false, name
    -- The first periodic save writes Coop/<name>.sav.
    lastSave = -SAVE_EVERY
    firstSave = true
    return true
end

local function requestSave(sub, name, why)
    local slot = "Coop/" .. name
    local okT, since = pcall(function() return sub:GetTimeSinceLastSave() end)
    local ok, res = pcall(function() return sub:RequestSaveGame(slot) end)
    log("sparar %s%s: %s", slot, why, tostring(res))
    if ok and res then
        if originOf(name):lower() ~= home:lower() then freshSlot = originOf(name) end
        saveWatch = { slot = slot, name = name, at = os.clock(), tries = 1, menu = why == " (meny)", since = okT and since or 1e9 }
    end
    return ok and res
end

-- The host's Save in the Esc menu: into one of the ten slots, which from then
-- on is the world being played.
function M.saveNow(name)
    if role ~= "host" or not world or pendingLoad then return false end
    local sub = subsystem()
    if not sub then return false end
    lastSave = os.time()
    if not requestSave(sub, name, " (meny)") then
        M.saveResult = "failed"
        return false
    end
    M.saveResult = "saving"
    setWorld(name)
    -- The guest's copy follows the host's own saves too.
    hostSaved = false
    net.send("hsaved", M.playerName or "", home or "")
    return true
end

-- Host: an autosave before the world is left, unless one was just made or the player
-- turned autosaves off. leaveResult: "saving", then "saved" or "failed".
function M.leaveSave()
    M.leaveResult = nil
    if role ~= "host" or not world or pendingLoad or pendingNew or levelName() ~= MAP then return false end
    if options.get("autosave", false) == 0 or not inWorldSince or os.time() - inWorldSince <= 60 then return false end
    if saveWatch then
        saveWatch.leave = true
        M.leaveResult = "saving"
        return true
    end
    if os.time() - lastSave < LEAVE_SAVE_GAP then return false end
    local sub = subsystem()
    if not sub then return false end
    lastSave = os.time()
    if not requestSave(sub, nextSaveName(), " innan världen lämnas") then
        M.leaveResult = "failed"
        return false
    end
    saveWatch.leave = true
    M.leaveResult = "saving"
    net.send("hsaved", M.playerName or "", home or "")
    return true
end

-- Leaving through the mod's own Esc menu: fn runs once the save is written.
function M.saveThen(fn)
    if afterSave then return end
    if M.leaveSave() then afterSave = { fn = fn, at = os.clock() } else fn() end
end

-- coopnet notes which world the save holds and sends it to the guest.
local function announce(name)
    local fresh = freshSlot == originOf(name)
    if fresh then freshSlot = nil end
    net.send("save", "copy", name, foreign and 0 or 1, fresh and 1 or 0)
end

-- Done when the game has no save pending and has saved since the request;
-- otherwise asked again, and in the end reported as failed.
local function checkSave(sub)
    local w = saveWatch
    if not w then return end
    local okP, pending = pcall(function() return sub:HasPendingSaveGame() end)
    local okT, since = pcall(function() return sub:GetTimeSinceLastSave() end)
    local waited = os.clock() - w.at
    if okP and not pending and okT and since < waited + 0.5 and since < w.since then
        saveWatch, w.result = nil, "saved"
        log("sparat %s efter %.1f s", w.slot, waited - since)
        announce(w.name)
        if w.menu then M.saveResult = "saved" end
        if w.leave then M.leaveResult = "saved" end
        if M.isAuto(w.name) then net.send("save", "prune", AUTOSAVES) end
        M.refresh()
        return
    end
    if waited < SAVE_CHECK_AFTER then return end
    if w.tries < SAVE_TRIES then
        local ok, res = pcall(function() return sub:RequestSaveGame(w.slot) end)
        log("sparningen av %s kom inte (väntar %s), ber igen: %s", w.slot, tostring(pending), tostring(res))
        w.at, w.tries, w.since = os.clock(), w.tries + 1, okT and since or w.since
        -- What happened until now is in the save asked for just now.
        if w == guestSave then net.send("worldsnap") end
        return
    end
    saveWatch, w.result = nil, "failed"
    log("sparningen av %s skrevs aldrig", w.slot)
    if w.menu then M.saveResult = "failed" end
    if w.leave then M.leaveResult = "failed" end
end

function M.import(index)
    status("importing", index)
    net.send("save", "import", index)
end

function M.copyInvite() net.send("steam", "clip") end

-- The guest waits for a host that went away: once back on the title screen
-- (leave), the same join again; it repeats its hello until the host answers.
function M.rejoinFromTitle()
    rejoinPeer = joinPeer
end

-- Host: load a multiplayer world from its last save (the Esc menu's list, the
-- current world too). Through the title screen like the guest, so every
-- module starts over from the save; the guest follows (hostmove).
function M.loadWorld(name)
    name = name or world
    if role ~= "host" or not name or levelName() ~= MAP then return false end
    log("laddar %s från senaste sparningen (spelade %s)", name, tostring(world))
    status("loading", name)
    -- What the teardown removes is not news for the guest.
    pcall(function() require("props").pause() require("drops").pause() end)
    -- world changes on the title screen (tick): until then the old world's
    -- player and saves must not be written under the new name.
    pendingLoad = "Coop/" .. name
    pcall(function() UEHelpers.GetGameInstance():GotoInitialState() end)
    return true
end

function M.reloadWorld() return M.loadWorld(world) end

-- The game loaded a save over the running world by itself (main.lua): the host
-- loads its multiplayer world again, the guest joins again.
function M.worldRestarted()
    if role == "host" then return M.reloadWorld() end
    M.rejoinFromTitle()
    status("joining")
    pcall(function() require("props").pause() require("drops").pause() end)
    pcall(function() UEHelpers.GetGameInstance():GotoInitialState() end)
end

-- Host: a new world from the Esc menu's empty slot, through the title screen
-- like loadWorld; the guest follows (hostmove).
function M.newWorldFromGame(name)
    if role ~= "host" or levelName() ~= MAP or pendingLoad or pendingNew then return false end
    name = cleanName(name)
    if not name then return false end
    if worldExists(name) then status("name_taken", name) return false end
    log("ny värld %s från spelet", name)
    status("creating", name)
    pcall(function() require("props").pause() require("drops").pause() end)
    pendingNew = name
    pcall(function() UEHelpers.GetGameInstance():GotoInitialState() end)
    return true
end

function M.isJoining() return joining end
-- A guest on the title screen on its way into the host's world: joining,
-- waiting for or receiving the world, or loading it.
function M.isConnecting()
    return joining or (role == "guest" and levelName() ~= MAP)
end
-- Cancel works until the world starts loading; loaded then it would open the
-- host's world as a singleplayer game.
function M.canCancel()
    return joining or (role == "guest" and levelName() == "Empty" and not pendingLoad
        and not (travelingSince and os.time() - travelingSince < TRAVEL_LIMIT))
end

function M.join(peer)
    -- Joining from inside a running world loaded the host's world on top of
    -- it, and the guest crashed on objects of the old world (2026-11-17): a
    -- join (Steam's "Join game" too) only starts from the title screen.
    if levelName() == MAP then
        log("anslutning till %s nekad: inne i en värld", tostring(peer))
        status("join_in_world")
        return
    end
    if switchBlocked("guest") then return end
    -- On the test bench a friend's id is udp:<port>; the link is fixed there.
    if tostring(peer):match("^udp") then peer = "udp" end
    role = "guest"
    worldId, foreign, freshSlot = nil, false, nil
    setWorld(CLIENT)
    setRole("guest")
    joining, lastHello, joinPeer = true, 0, peer
    status("joining")
end

local function hostSend(sendName)
    local path = coopDir() .. sendName .. ".sav"
    -- The guest loads this save, where everything carries its plain save id: the
    -- host's pairings and "made here" marks from before would name things the
    -- guest's new world does not know (issue #4 point 5, 2026-12-05).
    if M.onSendWorld then pcall(M.onSendWorld) end
    net.send("worldname", home)
    announce(sendName)
    net.send("sendfile", path, CLIENT .. ".sav")
    sendState, sentSinceHello = "sending", true
    log("skickar världen %s till gästen", path)
end

-- The save for the guest was not written, or could not be read: another one is made in
-- a while. After SEND_TRIES the guest is told, instead of waiting for ever.
local function sendFailed(why)
    sendState, guestSave, sentSinceHello = nil, nil, false
    if sendTries < SEND_TRIES then
        log("världen till gästen: %s, försöker igen om %d s (försök %d av %d)", why, SEND_RETRY, sendTries, SEND_TRIES)
        guestWaiting, sendAgainAt = true, os.time() + SEND_RETRY
        return
    end
    log("världen till gästen: %s, ger upp efter %d försök", why, sendTries)
    net.send("worldfail")
end

-- Back on the title screen after a multiplayer world: the session is over.
-- The guard puts singleplayer files back one last time and stops, so
-- singleplayer can be played and saved in the same run.
local autosaveWas            -- the player's own interval, put back when the session ends
local function userSettings()
    for _, o in ipairs(FindAllOf("VoyageGameUserSettings") or {}) do
        if o:IsValid() and not o:GetFullName():find("Default__", 1, true) then return o end
    end
end
local function saveEvery()
    return options.get("autosave", role == "guest") * 60
end
local function holdAutosave(on)
    pcall(function()
        local gus = userSettings()
        if not gus then return end
        local want = saveEvery() == 0 and NEVER_AUTOSAVE or math.max(SESSION_AUTOSAVE, saveEvery() // 60 + 5)
        if on and (not autosaveWas or gus.CustomSettings.AutoSaveInterval ~= want) then
            if not autosaveWas then autosaveWas = gus.CustomSettings.AutoSaveInterval end
            gus.CustomSettings.AutoSaveInterval = want
            log("spelets autosparning: %s -> %d min under sessionen", tostring(autosaveWas), want)
        elseif not on and autosaveWas then
            gus.CustomSettings.AutoSaveInterval = autosaveWas
            log("spelets autosparning tillbaka till %s min", tostring(autosaveWas))
            autosaveWas = nil
        end
    end)
end

local function leave()
    log("multiplayer slut: vakten av, roll %s nollställd", tostring(role))
    holdAutosave(false)
    if role == "host" then
        if saveWatch then announce(saveWatch.name) end
        net.send("hostbye")
    end
    net.send("save", "guard", "off")
    net.send("steam", "leave")
    role, world, home, hostWorld, joinPeer, M.peerName, M.hostMode, hostCopy = nil, nil, nil, nil, nil, nil, nil, nil
    firstSave, saveWatch, M.saveResult, afterSave, M.leaveResult = false, nil, nil, nil, nil
    guestWaiting, sendState, wasInMp, onTitleSince, sentName, sentSinceHello = false, nil, false, nil, nil, false
    guestSave, sendTries, sendAgainAt = nil, 0, 0
    followHost = false
    worldId, foreign, freshSlot = nil, false, nil
    if M.onLeave then M.onLeave() end
    if rejoinPeer then
        local p = rejoinPeer
        rejoinPeer = nil
        log("ansluter igen till %s", tostring(p))
        M.join(p)
        if joining then status("reconnecting") end
    end
end

-- Waiting to join (again) on the title screen: the game's PRESS ANY KEY is
-- passed by itself, so the menu with the status and Cancel shows at once
-- (user 2026-11-21). Same as the key would do: log the player in, go to the
-- main menu state (tried on the bench).
local lastWelcomeSkip = 0
local function skipWelcome()
    if os.time() - lastWelcomeSkip < 2 then return end
    lastWelcomeSkip = os.time()
    local gi = UEHelpers.GetGameInstance()
    local okS, st = pcall(function() return gi:GetCurrentState():ToString() end)
    if not (okS and st == "Welcome") then return end
    pcall(function() gi:RequestPrimaryLocalPlayerLogin(false) end)
    local ok, err = pcall(function() gi:GotoState(FName("MainMenu")) end)
    log("titel: PRESS ANY KEY förbi medan vi ansluter: %s", ok and "ok" or tostring(err))
end

-- The guest stops waiting for a host (menu): the session ends here.
function M.cancelJoin()
    if not M.canCancel() then return end
    log("anslutning avbruten")
    joining, rejoinPeer, pendingLoad, pendingNew = false, nil, nil, nil
    leave()
    M.status = ""
end

-- modsync: the guest answered, so the world may go out now.
-- A world that already went out (coopnet listed the host's mods late, so the
-- question came after it) is not sent again: the guest reloaded it mid-play
-- and crashed (user report 2026-12-17).
function M.guestReadyNow()
    if role == "host" and not sendState and not sentSinceHello then guestWaiting = true end
end

-- The coopnet seen at start can be the one of the game that just closed (an update's
-- restart): it quit a moment later and none ran for the whole session, so reports
-- said "no answer from coopnet" (NosYaMx, Linux, 0.2.78). Started again once its
-- heartbeat is gone.
local function watchCoopnet()
    -- 30 s, not 10: a long pack or transfer may hold up its heartbeat, and two coopnets would fight.
    if not watchFrom or os.time() < watchFrom or coopnetAlive(30) then return end
    log("coopnet svarar inte (ingen puls), startas igen")
    watchFrom = nil
    M.startCoopnet()
end

function M.tick()
    pcall(watchCoopnet)
    local level = levelName()
    if role and M.playerName ~= "" and (M.playerName ~= sentName or os.time() - lastNameSent >= 30) then
        sentName, lastNameSent = M.playerName, os.time()
        net.send("pname", M.playerName)
    end
    if level ~= lastLevel then
        log("nivå: %s -> %s", tostring(lastLevel), tostring(level))
        lastLevel = level
        -- Arrived: the "Loading <world>" line is not left in the menu for later.
        if level == MAP and statusSticky then M.status, statusSticky = "", false end
    end
    if role and level == MAP then wasInMp, ranAs = true, ranAs or role end
    -- creatingUntil too: left standing, a world loaded soon after making a new one never told
    -- the guest to follow, and it stayed behind and wrote its things under the new name (2026-12-23).
    if level == MAP then travelingSince, travelSlot, creatingUntil = nil, nil, 0 end
    if travelSlot and travelingSince and level == "Empty" and not pendingLoad
        and travelRetries < TRAVEL_RETRIES and os.time() - travelingSince >= TRAVEL_RETRY_AFTER then
        travelRetries = travelRetries + 1
        log("laddningen kom aldrig igång (%d s på titeln), försök %d", os.time() - travelingSince, travelRetries)
        loadSlot(travelSlot)
    end
    local traveling = (travelingSince and os.time() - travelingSince < TRAVEL_LIMIT) or os.time() < creatingUntil
    if level == MAP then
        moveSent = false
    elseif role == "host" and wasInMp and not moveSent and not traveling then
        -- Another world picked in the Esc menu: the guest follows. Out to the menu: the
        -- guest's session ends too (user 2026-12-25; it used to wait there for the host).
        moveSent = true
        local toWorld = pendingLoad or pendingNew
        net.send(toWorld and "hostmove" or "hostexit")
        log("värden lämnar världen: gästen %s", toWorld and "följer med" or "går till menyn")
    end
    if followHost and role == "guest" and level == MAP and inWorldSince and os.time() - inWorldSince > FOLLOW_AFTER then
        if followHost == "exit" then
            log("värden avslutade: till huvudmenyn")
            status("host_lost_title")
        else
            log("följer värden: till titelskärmen och ansluter igen")
            M.rejoinFromTitle()
            status("joining")
        end
        followHost = false
        pcall(function() require("props").pause() require("drops").pause() end)
        pcall(function() UEHelpers.GetGameInstance():GotoInitialState() end)
    end
    if wasInMp and level == "Empty" and not pendingLoad and not pendingNew and not joining and not sendState and not traveling then
        onTitleSince = onTitleSince or os.time()
        if os.time() - onTitleSince >= LEAVE_SECONDS then leave() end
    else
        onTitleSince = nil
    end
    local guardWait = pendingLoad and pendingLoad ~= "Coop/" .. CLIENT and not guardReady
        and guardAskedAt and os.time() - guardAskedAt < GUARD_WAIT
    if guardWait and os.time() - guardLastAsk >= GUARD_ASK_AGAIN then
        sendGuard()
    end
    if pendingNew and level == "Empty" then
        local name = pendingNew
        pendingNew = nil
        M.newWorld(name, M.hostMode)
    end
    if pendingLoad and level == "Empty" and not guardWait then
        if not guardReady and pendingLoad ~= "Coop/" .. CLIENT then log("vakten svarade inte, laddar ändå") end
        local slot = pendingLoad
        pendingLoad = nil
        if role == "host" then
            setWorld(slot:match("^Coop/(.+)$") or world)
            worldId, foreign, freshSlot = nil, false, nil
            for _, w in ipairs(M.worlds) do
                if w.name == world then worldId, foreign = w.id, w.role == "guest" end
            end
            log("värld %s: id %s, %s", tostring(world), tostring(worldId), foreign and "värdens kopia" or "egen")
        end
        loadSlot(slot)
    end
    if level == MAP then
        inWorldSince = inWorldSince or os.time()
    else
        inWorldSince = nil
    end

    if joining and level == "Empty" then skipWelcome() end
    if joining and os.time() - lastHello >= HELLO_EVERY then
        lastHello = os.time()
        -- Repeated with every hello: coopnet may have started after the first one.
        if joinPeer ~= "udp" then net.send("steam", "join", joinPeer) end
        net.send("hello", M.VERSION, readModList(), M.playerName)
    end

    if not (role and inWorldSince and os.time() - inWorldSince > 10) then return end
    -- Leaving for another world (loadWorld): world already names the next one,
    -- and a save now would write the old world's state into its file.
    if pendingLoad then return end
    local sub = subsystem()
    if not sub then return end
    holdAutosave(true)
    checkSave(sub)
    if afterSave and (not saveWatch or os.clock() - afterSave.at > LEAVE_SAVE_WAIT) then
        local fn = afterSave.fn
        afterSave = nil
        fn()
        return
    end

    -- Not while another save is being written: only one is watched at a time.
    if role == "host" and guestWaiting and not sendState and not saveWatch and os.time() >= sendAgainAt then
        guestWaiting = false
        sendState, sendTries = "saving", sendTries + 1
        lastSave = os.time()
        -- What happened before this moment is in the save the guest gets (main.lua).
        net.send("worldsnap")
        if requestSave(sub, nextSaveName(), " inför överföring") then guestSave = saveWatch
        else sendFailed("spelet sparade inte") end
    elseif sendState == "saving" and guestSave then
        if guestSave.result == "saved" then
            local name = guestSave.name
            guestSave = nil
            hostSend(name)
        elseif guestSave.result == "failed" then
            sendFailed("sparningen skrevs aldrig")
        elseif saveWatch ~= guestSave then
            -- The player saved meanwhile, and that save is the one watched now.
            sendTries = sendTries - 1
            sendFailed("en annan sparning kom emellan")
        end
    end

    -- Saving while a large world is still streaming in crashed the game.
    -- The guest's copy is never used (each join brings the host's world), but saving it
    -- holds the game's autosave off the singleplayer slots: without it the guest's game
    -- autosaved into them 5 min after loading (bench 2026-11-19, the guard put them back).
    -- Each save stalls its game 100-500 ms; host and guest saving on their
    -- own clocks gave a stall about every other minute (bench 2026-11-27, the saves at
    -- the measured stalls). The guest saves when the host has (hsaved), so both stall
    -- at once, and on its own only if the host's word does not come.
    if role == "guest" and not M.guestSaves then return end
    local since = os.time() - lastSave
    local due = since >= saveEvery()
    if role == "guest" then
        due = (hostSaved and since >= 60) or since >= saveEvery() + 30
    end
    if saveEvery() == 0 then due = false end
    if due and os.time() - inWorldSince > 60 then
        lastSave, hostSaved = os.time(), false
        if role == "host" then
            requestSave(sub, nextSaveName(), "")
            net.send("hsaved", M.playerName or "", home or "")
        else
            -- A host that sends its own save needs no copy made here.
            local slot = not worldId and hostCopy or CLIENT
            local ok, res = pcall(function() return sub:RequestSaveGame("Coop/" .. slot) end)
            log("sparar Coop/%s: %s", slot, ok and tostring(res) or tostring(res))
        end
    end
end

function M.handle(msg)
    local kind = msg[1]
    if kind == "hsaved" then
        hostSaved = true
        if role == "guest" and msg[4] and msg[4] ~= "" then hostCopy = copyPrefix(msg[3] ~= "" and msg[3] or M.peerName) .. msg[4] end
        return true
    elseif kind == "hello" then
        if role == "host" then
            sentSinceHello = false
            compareMods(msg[4], msg[3])
            M.peerName = msg[5] ~= "" and msg[5] or nil
            net.send("welcome", M.VERSION, readModList(), M.playerName)
            options.send()
            -- The mods come before the world: a world saved with a mod the
            -- guest does not have breaks there.
            modsync.hostHello()
            if not sendState then sendTries, sendAgainAt = 0, 0 end
            if not sendState and modsync.guestReady() then guestWaiting = true end
        end
        return true
    elseif kind == "welcome" then
        if joining then
            joining = false
            M.peerName = msg[5] ~= "" and msg[5] or nil
            if joinPeer:match("^%d+$") and M.onJoinedHost then M.onJoinedHost(joinPeer) end
            compareMods(msg[4], msg[3])
            status("waiting")
        end
        return true
    elseif kind == "hostmove" then
        -- Only a guest playing in a world follows; one still joining gets the
        -- host's next world over the join it is already in.
        if role == "guest" and not joining then
            followHost = true
            log("värden byter värld")
        end
        return true
    elseif kind == "hostexit" then
        if role == "guest" and not joining then
            followHost = "exit"
            log("värden lämnade till menyn")
        end
        return true
    elseif kind == "pname" then
        M.peerName = msg[3] ~= "" and msg[3] or M.peerName
        return true
    elseif kind == "worldname" then
        hostWorld = msg[3]
        return true
    elseif kind == "fileprogress" then
        M.progress = math.floor(100 * tonumber(msg[3]) / tonumber(msg[4]))
        status("receiving", M.progress)
        return true
    elseif kind == "savefile" then
        log("världen mottagen: %s", msg[3])
        M.progress = nil
        if role == "guest" then
            askGuard()
            status("loading_host")
            pendingLoad = "Coop/" .. CLIENT
            if levelName() ~= "Empty" then
                -- Already in a world: loading straight away travels from there.
                pendingLoad = nil
                loadSlot("Coop/" .. CLIENT)
            end
        end
        return true
    elseif kind == "filesent" then
        log("världen skickad: %s", msg[3])
        sendState = nil
        return true
    elseif kind == "fileerror" then
        log("filfel: %s", msg[3])
        sendFailed("filen gick inte att läsa")
        return true
    elseif kind == "worldfail" then
        -- Only while waiting for it: a guest already playing keeps its world.
        if role == "guest" and M.canCancel() then
            log("värden kunde inte spara världen åt oss")
            M.cancelJoin()
            status("error", "the host's game could not save the world. Try joining again")
        end
        return true
    elseif kind == "save" then
        local what = msg[3]
        if what == "world" then M.worlds[#M.worlds + 1] = { name = msg[4], time = tonumber(msg[5]), id = msg[6] ~= "" and msg[6] or nil, role = msg[7] }
        elseif what == "worldid" then
            if role and worldId ~= msg[4] then
                worldId = msg[4]
                log("världens id %s", worldId)
            end
        elseif what == "copied" then
            local kept = msg[6] ~= "" and msg[6] or nil
            log("värdens värld sparad här som %s (%s, undanlagd %s)", msg[4], msg[5], tostring(kept))
            if kept then require("notice").worldKept(kept)
            elseif msg[5] == "new" then require("notice").worldCopied(M.displayName(msg[4])) end
            M.refresh()
        elseif what == "sp" then M.spSlots[#M.spSlots + 1] = { index = tonumber(msg[4]), time = tonumber(msg[5]) }
        elseif what == "imported" then
            status("imported", msg[4])
            M.refresh()
        elseif what == "renamed" then
            status("renamed", msg[5])
            M.refresh()
        elseif what == "pruned" then log("autosparning %s borttagen (de %d senaste behålls)", tostring(msg[4]), AUTOSAVES)
        elseif what == "deleted" then
            status("deleted", msg[4])
            M.refresh()
        elseif what == "error" then status("error", tostring(msg[4])) log("spar-fel: %s", tostring(msg[4]))
        elseif what == "guarded" then log("vakten återställde %s singleplayer-filer", tostring(msg[4]))
        elseif what == "guardfail" then
            -- Without the guard the game's autosave could write over singleplayer
            -- saves, so the session does not start (full disk, user report 2026-11-26).
            log("vakten kunde inte slås på: %s", tostring(msg[5]))
            pendingLoad, pendingNew = nil, nil
            if role then leave() end
            status(msg[4] == "disk" and "disk_full" or "error", tostring(msg[5]))
        elseif what == "guard" then
            guardReady = msg[4] == "on"
            log("vakten %s, världarna %s", msg[4], guardReady and "inne i SaveGames" or "flyttade ut")
        end
        return true
    elseif kind == "steam" then
        local what = msg[3]
        if what == "me" then M.me, M.code = msg[4], msg[5]
        elseif what == "clipped" then status("copied", tostring(msg[4]))
        elseif what == "clipcode" then M.join(msg[4])
        elseif what == "clipbad" then status("no_invite")
        elseif what == "lanip" then M.lanIps = msg[4] or ""
        elseif what == "joinid" then
            typedJoin = nil
            M.join(msg[4])
        elseif what == "joinbad" then
            local t = typedJoin
            typedJoin = nil
            if t then M.joinIp(t) end
        elseif what == "lanserver" then
            M.lanServers[msg[4]] = { addr = msg[4], world = msg[5] or "", name = msg[6] or "", version = msg[7] or "", t = os.time() }
        elseif what == "joinrequest" then
            log("Steam: gå med i %s", tostring(msg[4]))
            if M.onJoinRequest then M.onJoinRequest(msg[4]) end
        elseif what == "peer" then log("ansluten till %s", tostring(msg[4]))
        elseif what == "joinfail" then
            log("anslutning: hittar inte %s", tostring(msg[4]))
            joining = false
            leave()
            status("ip_unknown", tostring(msg[4]))
        elseif what == "error" then status("no_steam", tostring(msg[4])) log("steam-fel: %s", tostring(msg[4]))
        elseif what == "nosteam" then
            M.noSteam = true
            status("no_steam", tostring(msg[4]))
            log("utan Steam: bara LAN (%s)", tostring(msg[4]))
        end
        return true
    end
    return false
end

return M
