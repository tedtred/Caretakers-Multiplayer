-- UE4SS 4 names a rotator's pitch "pitch" both out and in, and ignores "Pitch" (3.0.1 used
-- "Pitch"), so since the move to UE4SS 4 every synced pitch was 0. Read and build rotators with these.
-- PITCH_FIX = false behaves as before the fix (control run on the bench, 2026-11-19).
-- Off from 19/11: on, the boat threw itself about when the guest took it over at the
-- quay. That was the stowed anchors (boat.lua restartRaisedAnchors); on again 21/11
-- after the same run with and without it gave the same tilt (11 and 10 degrees at speed).
PITCH_FIX = true
function RotP(r) if not PITCH_FIX then return r and r.Pitch end return r and (r.pitch or r.Pitch) end
function Rot(p, y, r) if not PITCH_FIX then return { Pitch = p, Yaw = y, Roll = r } end return { pitch = p, Pitch = p, Yaw = y, Roll = r } end

-- The mod makes 1.5-3.5 MB of short-lived garbage a second; incremental
-- collection stalled whichever module was running 30-50 ms in most 5 s
-- windows. Generational: 3-4 windows in 30 (bench 2026-11-24).
collectgarbage("generational")

-- How often each hook the mod registers fires (todo 6: what the hooks cost):
-- the busiest are logged once a minute.
local hookCalls, hookLogAt = {}, os.time()
local rawRegisterHook = RegisterHook
RegisterHook = function(name, fn, ...)
    local short = tostring(name):match("([^%.]+)$") or tostring(name)
    return rawRegisterHook(name, function(...)
        hookCalls[short] = (hookCalls[short] or 0) + 1
        return fn(...)
    end, ...)
end

-- A StaticFindObject that misses costs ~21 ms (UE4SS then walks every object), a
-- hit nothing. Kept paths of level actors go stale when a level loads again or the
-- actor goes: the guest lost 30 ms a second to them after the host had been far
-- away, and the host's boat 100 ms a tick (bench 2026-12-12). A level object's
-- miss is remembered for MISS_KEEP s; assets and classes (LoadAsset) are not.
do
    local rawFind, missed, nMissed = StaticFindObject, {}, 0
    local MISS_KEEP = 2
    StaticFindObject = function(path, ...)
        if type(path) ~= "string" or not path:find(":PersistentLevel.", 1, true) then return rawFind(path, ...) end
        local m = missed[path]
        if m and os.clock() - m.t < MISS_KEEP then return m.o end
        local o = rawFind(path, ...)
        if o and o:IsValid() then
            if m then missed[path], nMissed = nil, nMissed - 1 end
            return o
        end
        if not m then
            if nMissed >= 2000 then missed, nMissed = {}, 0 end
            nMissed = nMissed + 1
        end
        missed[path] = { t = os.clock(), o = o }
        return o
    end
end

local UEHelpers = require("UEHelpers")
local net = require("net")
local spy = require("spy")
local doors = require("doors")
local ladders = require("ladders")
local questworld = require("questworld")
local quests = require("quests")
local props = require("props")
local drops = require("drops")
local power = require("power")
local placed = require("placed")
local lobby = require("lobby")
local friends = require("friends")
local hostlost = require("hostlost")
local menu = require("menu")
local death = require("death")
local pausemenu = require("pausemenu")
local prog = require("prog")
local inv = require("inv")
local build = require("build")
local boat = require("boat")
local weather = require("weather")
local ocean = require("ocean")
local swarms = require("swarms")
local npc = require("npc")
local loading = require("loading")
local boxes = require("boxes")
local machines = require("machines")
local repair = require("repair")
local vehicles = require("vehicles")
local lamp = require("lamp")
local phone = require("phone")
local voice = require("voice")
local paint = require("paint")
local gear = require("gear")
local zap = require("zap")
local drone = require("drone")
local anim = require("anim")
local mapicons = require("mapicons")
local terminals = require("terminals")
local peerinv = require("peerinv")
local peerpower = require("peerpower")
local text = require("text")
local bugreport = require("bugreport")
local reportstate = require("reportstate")
local mods = require("mods")
-- Local additions on the developer's machine (not released): lokal\ next to Scripts.
local function localModule(name)
    local f = loadfile("ue4ss/Mods/CoopSync/lokal/" .. name .. ".lua")
    if not f then return nil end
    local ok, m = pcall(f)
    return ok and m or nil
end
local NOOP = function() end
local grafik = localModule("grafik") or { init = NOOP, tick = NOOP, enter = NOOP, leave = NOOP }

local function arg(cmdline, key)
    return cmdline:match("%-" .. key .. "=(%S+)")
end

local cmdline = UEHelpers.GetKismetSystemLibrary():GetCommandLine():ToString()
-- The test bench passes the role on the command line and gives each game its
-- own io folder; a normal start picks the role from the menu and uses "main".
local cmdRole = arg(cmdline, "coopRole")
local slot = arg(cmdline, "coopSlot")
local join = arg(cmdline, "coopJoin")
-- World names may contain spaces, so this one can be quoted.
local hostWorld = cmdline:match('"%-coopHost=([^"]+)"') or cmdline:match('%-coopHost="([^"]+)"') or arg(cmdline, "coopHost")
local ioName = cmdRole or arg(cmdline, "coopIo") or "main"
local role

local logPath = "ue4ss/Mods/CoopSync/coopsync_" .. ioName .. ".log"
-- Each start begins a new log. coopnet copies the last one to reports\<io>\last
-- when the game closes; .prev.log is for a run that ended without that copy.
do
    local prev = logPath:gsub("%.log$", ".prev.log")
    os.remove(prev)
    os.rename(logPath, prev)
end

-- The file stays open: opening it per line cost more than the write itself, and
-- boat.lua logged a line every tick while driving. Flushed per line, so a crash
-- still leaves the last lines for the report.
-- In a block: the main chunk is near Lua's 200-local limit, and more locals
-- there stopped the mod from loading (bench 2026-12-07).
local log
do
    local logFile
    log = function(fmt, ...)
        local line = string.format(fmt, ...)
        print("[CoopSync] " .. line .. "\n")
        if not logFile then logFile = io.open(logPath, "a") end
        if not logFile then return end
        if not logFile:write(os.date("%H:%M:%S "), line, "\n") then
            pcall(logFile.close, logFile)
            logFile = nil
            return
        end
        if not logFile:flush() then pcall(logFile.close, logFile) logFile = nil end
    end
end

-- Since UE4SS 4 calls inside pcall failed silently for days (the hull never
-- found, pitch always 0; 2026-11-15..18). The first error of each kind at each
-- pcall site is logged; the global is replaced, so every module's pcall goes
-- through here. Two errors that differ only in their numbers (addresses,
-- counts) are the same kind, and a site logs at most SITE_MAX kinds: a site
-- that fails every tick must not fill the log.
local rawPcall = pcall
local pcallDone
do
    local errorLine = require("log").errorLine
    local LOG_MAX, SITE_MAX = 300, 5
    local sites, logged = {}, 0
    pcallDone = function(ok, ...)
        if not ok and logged < LOG_MAX then
            local info = debug and debug.getinfo(2, "Sl")
            local site = info and ((info.short_src or "?"):match("[^/\\]+$") .. ":" .. tostring(info.currentline)) or "?"
            local s = sites[site]
            if not s then s = { n = 0, seen = {} } sites[site] = s end
            if s.n < SITE_MAX then
                local why = errorLine((...))
                local kind = why:gsub("0x%x+", "#"):gsub("%d+", "#")
                if not s.seen[kind] then
                    s.seen[kind], s.n, logged = true, s.n + 1, logged + 1
                    rawPcall(log, "pcall-fel %s: %s", site, why)
                end
            end
        end
        return ok, ...
    end
end
function pcall(f, ...) return pcallDone(rawPcall(f, ...)) end


-- UEHelpers.GetPlayerController can return another player's controller, so
-- everything keys off the local one.
-- FindAllOf walks the whole object array, and every module asks for the
-- controller several times a tick (the boat once a frame), so it is cached.
-- The closures are made once: every module asks for the controller several times
-- a tick, and each of these pcall closures was short-lived garbage in the loop.
-- In a block, for the same 200-local limit as log.
local localPC
do
    local cachedPC, cachedPCAt = nil, -100
    local function pcValid(pc) return pc:IsValid() end
    local function pcIsLocal(pc) return pc:IsValid() and pc:IsLocalController() end
    localPC = function()
        local t = os.clock()
        if cachedPC and t - cachedPCAt < 2 then
            local ok, valid = pcall(pcValid, cachedPC)
            if ok and valid then return cachedPC end
        end
        cachedPCAt = t
        for _, pc in ipairs(FindAllOf("PlayerController") or {}) do
            local ok, isLocal = pcall(pcIsLocal, pc)
            if ok and isLocal then cachedPC = pc return pc end
        end
        cachedPC = nil
        return UEHelpers.GetPlayerController()
    end
end

local function levelName()
    return UEHelpers.GetGameplayStatics():GetCurrentLevelName(localPC(), true):ToString()
end

-- The wall clock (os.clock is wall time on Windows). The game's GetRealTimeSeconds
-- adds at most 50 ms a frame: a game below 20 fps fell behind (10 fps: 10 s in 20,
-- bench 2026-11-30), and the guest's stamps drifted 14-40 s a minute from the
-- host's in the game launcher's split screen, the puppet ever more out of step.
local function realTime()
    return os.clock()
end

local function console(cmd)
    UEHelpers.GetKismetSystemLibrary():ExecuteConsoleCommand(localPC(), cmd, nil)
end

-- The other player is shown as a puppet: a second player character placed at
-- the positions they send. It has no controller, so no game systems react to it.
local puppet, target = nil, nil
local PUPPET_FILE = "ue4ss/Mods/CoopSync/io/" .. ioName .. "/puppet.txt"

-- The puppet is a second player character (Not The Last Caretaker's way, bench
-- 2026-12-06): the game's own anim blueprint moves its legs, upper body and
-- montages. The earlier mesh puppet (a SkeletalMeshActor, io/gammal_docka.txt)
-- was removed once the character puppet was chosen.
local PP = {
    class = "/Game/Blueprints/BP_FirstPersonCharacter_New.BP_FirstPersonCharacter_New_C",
    -- Taken off the spawned character: it must not be saved, stream the world
    -- around itself, be seen by the AI or lay its post process over the view.
    strip = {
        "/Script/Voyage.VoyagePersistentActorComponent", "/Script/Engine.WorldPartitionStreamingSourceComponent",
        "/Script/AIModule.AIPerceptionStimuliSourceComponent", "/Script/Engine.PostProcessComponent",
    },
    spawnedAt = -100,
    STREAM = "/Script/Engine.WorldPartitionStreamingSourceComponent",
    -- Host only: a helper actor with a streaming source, kept at the puppet's
    -- place, loads the world around a guest far from the host (on beyond
    -- FAR_ON, off again within FAR_OFF). Not the puppet's own component: a
    -- save made while that one was on put the host at the guest's place when
    -- the world was loaded again (bench 2026-12-09).
    FAR_ON = 20000, FAR_OFF = 12000, helper = nil, streamAt = -100,
}

-- Positions carry the sender's time and the puppet is placed every frame,
-- interpolated PUPPET_DELAY behind (like boat.lua and npc.lua). Placed per
-- tick, halfway toward the newest position, it jumped 15 times a second and
-- trailed behind.
local POS_INTERVAL = 1 / 30
-- 0.12 ran out when a position arrived 0.10-0.13 s after the last one (seen
-- in the docka log line) and the guest's puppet stopped for a moment.
-- Over Steam between two homes the arrival times vary more than on one computer, and
-- players "teleported from place to place" (player report 2026-11-22): the delay grows
-- with the jitter seen in the last seconds (how much later than the quickest a position
-- arrived), from PUPPET_DELAY up to PUPPET_DELAY_MAX.
local PUPPET_DELAY = 0.16
local PUPPET_DELAY_MAX = 0.5
local JITTER_DECAY = 0.98   -- per position (30 a second): the peak fades over a few seconds
local jitterPeak = 0
local MAX_EXTRAPOLATE = 0.2
local posBuf, posOffset, lastPosSent, posReady = {}, nil, -100, false
local posRelaxedAt
-- How far behind the receiver's clock the puppet is shown (offset + delay),
-- eased toward its target: set at once, a grown delay put the puppet back
-- in one jump. Up at most 10 % of real time (it slows down), down 5 %.
local playLag, playLagAt
local LAG_UP, LAG_DOWN = 0.10, 0.05
local puppetDelay = PUPPET_DELAY

-- Gaps over 0.1 s, for the log: in the arrival times (transport) and in the
-- sender's stamps (the sender itself was late).
local posGap = { at = 0, n = 0, recvMax = 0, sendMax = 0, lastRecv = nil, lastSt = nil }

local function notePosGap(st)
    local r = realTime()
    local g = posGap
    if g.lastRecv then
        local dr, ds = r - g.lastRecv, st - g.lastSt
        if dr > 0.1 or ds > 0.1 then g.n = g.n + 1 end
        g.recvMax, g.sendMax = math.max(g.recvMax, dr), math.max(g.sendMax, ds)
    end
    g.lastRecv, g.lastSt = r, st
    if r - g.at >= 5 then
        if g.n > 0 then log("docka: %d luckor över 0,1 s, längsta ankomst %.0f ms, längsta avsändning %.0f ms, jitter %.0f ms", g.n, g.recvMax * 1000, g.sendMax * 1000, jitterPeak * 1000) end
        g.at, g.n, g.recvMax, g.sendMax = r, 0, 0, 0
    end
end

-- The puppet's extrapolation and its bench diagnosis (see PX.raw below).
-- One local: the chunk is at Lua's limit of 200.
local PX = { TAU = 0.05, CORR_TAU = 0.12, CORR_MAX = 100 }

local function addPosSample(t)
    -- The other game loaded a world and its clock started over.
    if #posBuf > 0 and t.st < posBuf[#posBuf].st - 1 then posBuf, posOffset, jitterPeak, playLag = {}, nil, 0, nil posGap.lastRecv = nil end
    notePosGap(t.st)
    local off = realTime() - t.st
    -- The smallest offset is the one with the least delay; a much larger one
    -- means the other game restarted and its clock with it.
    if not posOffset or off < posOffset or off - posOffset > 1 then posOffset = off end
    t.off = off
    jitterPeak = math.max(jitterPeak * JITTER_DECAY, off - posOffset)
    -- Positions go unreliable: one arriving after a newer one is dropped. Appended in
    -- arrival order, it put the puppet back and forth.
    if #posBuf > 0 and t.st <= posBuf[#posBuf].st and posBuf[#posBuf].boat == t.boat then return end
    if #posBuf > 0 and posBuf[#posBuf].boat ~= t.boat then posBuf = {} end
    local pv = posBuf[#posBuf]
    if PX.jumps and pv and pv.boat == t.boat and #PX.jumps < 40 then
        local d = math.sqrt((t.x - pv.x) ^ 2 + (t.y - pv.y) ^ 2)
        if d / math.max(t.st - pv.st, 0.001) > 700 then
            PX.jumps[#PX.jumps + 1] = string.format("mottaget %.0f cm på %.0f ms stämpel, %.0f ms ankomst", d, (t.st - pv.st) * 1000, (off - (pv.off or off)) * 1000 + (t.st - pv.st) * 1000)
        end
    end
    posBuf[#posBuf + 1] = t
    if #posBuf > 30 then table.remove(posBuf, 1) end
end

local function wrapYaw(a) return (a + 180) % 360 - 180 end

-- Past the newest position the puppet goes on, slowing (PX.TAU), so a late
-- position after a sharp turn puts it back only a little, and that difference
-- fades over PX.CORR_TAU. Straight on for up to 0.2 s, it could go 60 cm past
-- at 300 cm/s and step back in one frame. PX.off gives the old way (A/B).

function PX.raw(renderT)
    local n = #posBuf
    for i = n - 1, 1, -1 do
        local a, b = posBuf[i], posBuf[i + 1]
        if a.st <= renderT and renderT <= b.st then
            local k = (renderT - a.st) / math.max(b.st - a.st, 0.001)
            return { x = a.x + (b.x - a.x) * k, y = a.y + (b.y - a.y) * k, z = a.z + (b.z - a.z) * k,
                yaw = a.yaw + wrapYaw(b.yaw - a.yaw) * k, boat = b.boat, a = a.a }
        end
    end
    local last = posBuf[n]
    if n >= 2 and renderT > last.st then
        local prev = posBuf[n - 1]
        local ahead = math.min(renderT - last.st, MAX_EXTRAPOLATE)
        PX.n = (PX.n or 0) + 1
        local k = (PX.off and ahead or PX.TAU * (1 - math.exp(-ahead / PX.TAU))) / math.max(last.st - prev.st, 0.001)
        return { x = last.x + (last.x - prev.x) * k, y = last.y + (last.y - prev.y) * k, z = last.z + (last.z - prev.z) * k,
            yaw = last.yaw, boat = last.boat, a = last.a, ex = true }
    end
    return renderT < posBuf[1].st and posBuf[1] or last
end

function PX.smooth(s, t)
    if not s or PX.off then return s end
    local p = PX.shown
    if PX.ex and not s.ex and p and (p.boat or false) == (s.boat or false) then
        local dx, dy, dz = p.x - s.x, p.y - s.y, p.z - s.z
        if dx * dx + dy * dy + dz * dz < PX.CORR_MAX * PX.CORR_MAX then PX.corr = { x = dx, y = dy, z = dz, t = t, boat = s.boat or false } end
    end
    PX.ex = s.ex
    local c = PX.corr
    if c then
        local f = math.exp(-(t - c.t) / PX.CORR_TAU)
        if f < 0.02 or c.boat ~= (s.boat or false) then
            PX.corr = nil
        else
            s = { x = s.x + c.x * f, y = s.y + c.y * f, z = s.z + c.z * f, yaw = s.yaw, boat = s.boat, a = s.a }
        end
    end
    PX.shown = s
    return s
end

local function puppetSample()
    local n = #posBuf
    if n == 0 or not posOffset then return target end
    -- The frame's time, not the clock at the call: a frame is drawn for its own time.
    local t = boat.frameNow()
    posOffset = boat.relaxOffset(posOffset, posBuf, t - (posRelaxedAt or t))
    posRelaxedAt = t
    local delay = math.min(PUPPET_DELAY_MAX, math.max(PUPPET_DELAY, jitterPeak + 0.06))
    local want = posOffset + delay
    local dt = playLagAt and math.max(0, t - playLagAt) or 0
    playLagAt = t
    if not playLag or math.abs(want - playLag) > 1 then
        playLag = want
    elseif want > playLag then
        playLag = playLag + math.min(want - playLag, LAG_UP * dt)
    else
        playLag = playLag - math.min(playLag - want, LAG_DOWN * dt)
    end
    puppetDelay = playLag - posOffset
    local out = PX.smooth(PX.raw(t - playLag), t)
    -- Bench diagnosis (gubbjamn.lua sets PX.jumps): what changed in a frame where the puppet hopped.
    local q = PX.last
    if PX.jumps and q and out and (out.boat or false) == (q.boat or false) then
        local d = math.sqrt((out.x - q.x) ^ 2 + (out.y - q.y) ^ 2)
        if d > 20 then
            PX.jumps[#PX.jumps + 1] = string.format("%.0f cm: t +%.0f ms, renderT +%.0f ms, offset %+.0f ms, lag %+.0f ms, buf %d, nyast %.0f ms före",
                d, (t - q.t) * 1000, (t - playLag - q.rt) * 1000, (posOffset - q.off) * 1000, (playLag - q.lag) * 1000, n,
                (posBuf[n].st - (t - playLag)) * 1000)
        end
    end
    if out and PX.jumps then PX.last = { x = out.x, y = out.y, boat = out.boat, t = t, rt = t - playLag, off = posOffset, lag = playLag } end
    return out
end

local puppetVel                 -- the puppet's own movement, in its own frame (cm/s)
local function animatePuppet()
    anim.applyPawn(puppet, puppetVel, puppetDelay)
end

-- The other player's name above the puppet, through walls (user 2026-11-18, 2026-12-20):
-- a locator component like the boat's. The HUD leaves out types Player and Unit,
-- so it is a Waypoint. Its label shows UNKNOWN/NEW, so the name box of the
-- indicator widget is written each second: the player's name, twice the size,
-- black by day and white by night. Option "names" registers or unregisters it.
local LOCATOR_CLASS = "/Script/Voyage.VoyageLocatorComponent"
local MARKER_INDICATOR = "/Game/Data/Indicator/DA_Indicator_Basic.DA_Indicator_Basic"
local MARKER_RANGE = 1e9       -- cm: no limit (user 2026-12-20)
local MARKER_HEIGHT = 125       -- cm above the puppet's middle, about a head over its head
local MARKER_SCALE = 2
local marker = { comp = nil, on = false, widget = nil, text = nil, shade = nil, at = -100 }
local function addMarker(actor)
    marker.comp, marker.on, marker.widget = nil, false, nil
    local ok, locs = pcall(FindObjects, 0, "VoyageLocatorComponent", "", 0, 0x10, false)
    local src
    for _, l in ipairs((ok and locs) or {}) do
        local okN, name = pcall(function() return l.properties.Name:ToString() end)
        if okN and name == "Mainboat" then
            local owner = l:GetOwner()
            if owner and owner:IsValid() then src = l break end
        end
    end
    if not src then log("markör: hittar ingen förlaga") return end
    local comp = actor:AddComponentByClass(StaticFindObject(LOCATOR_CLASS), false,
        { Translation = { X = 0, Y = 0, Z = MARKER_HEIGHT }, Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Scale3D = { X = 1, Y = 1, Z = 1 } }, false)
    comp.properties = src.properties
    comp.properties.Name = "Kompis"
    comp.properties.Group = "Kompis"
    comp.properties.DisplayName = FText(lobby.peerName or "")
    comp.LocationAsset = src.LocationAsset
    local okI, errI = pcall(function()
        local ind = StaticFindObject(MARKER_INDICATOR)
        if not (ind and ind:IsValid()) then ind = LoadAsset(MARKER_INDICATOR) end
        if ind and ind:IsValid() then comp.OverrideIndicator = ind end
        local p = comp.properties
        p.bUseConfigAsset = false
        local c = p.Config
        c.VisibilityRange = { X = 0, Y = MARKER_RANGE }
        -- EVoyageLocatorStateFlag: 0 always, 1 never.
        c.Type = 3   -- EVoyageLocatorType::Waypoint
        c.ShowInHud, c.ShowIconInHud, c.ShowNameInHud, c.ShowDistanceInHud = 0, 0, 0, 0
        c.ShowInMap, c.ShowIconInMap, c.ShowNameInMap = 0, 0, 0
        c.ShowGroupInHud, c.ShowGroupInMap = 1, 1
    end)
    if not okI then log("markör: pricken gick inte att sätta: %s", tostring(errI)) end
    comp:SetHashKey("CoopKompis")
    marker.comp = comp
    log("markör på dockan")
end

local function isDay()
    local sky = marker.sky
    if not (sky and sky:IsValid()) then sky = FindFirstOf("Ultra_Dynamic_Sky_C") marker.sky = sky end
    if not (sky and sky:IsValid()) then return true end
    local t = sky["Time of Day"]
    return t >= sky["Dawn Time"] and t < sky["Dusk Time"]
end

local function markerWidget()
    local w = marker.widget
    if w and w:IsValid() then
        local lc = w:GetLocatorComponent()
        if lc:IsValid() and lc:GetHashKey():ToString() == "CoopKompis" then return w end
    end
    marker.widget, marker.text, marker.shade = nil, nil, nil
    for _, c in ipairs(FindAllOf("BP_LocatorWidget_Simple_Large_C") or {}) do
        if c:IsValid() then
            local lc = c:GetLocatorComponent()
            if lc:IsValid() and lc:GetHashKey():ToString() == "CoopKompis" then
                marker.widget = c
                return c
            end
        end
    end
end

local function markerTick(now)
    if now - marker.at < 1 then return end
    marker.at = now
    local comp = marker.comp
    if not (comp and comp:IsValid()) then return end
    local want = require("options").get("names") == 1
    if want ~= marker.on then
        if want then comp:BPRegisterLocator() else comp:BPUnregisterLocator() end
        marker.on, marker.widget = want, nil
        log("markör %s", want and "på" or "av")
    end
    if not want then return end
    -- The HUD makes an indicator only for a Selected locator (flag 32, bench 2026-12-20);
    -- picking a place on the map may take it off another, so it is put back.
    local sub = marker.sub
    if not (sub and sub:IsValid()) then sub = FindFirstOf("VoyageLocatorSubsystem") marker.sub = sub end
    if sub and sub:IsValid() and not sub:TestLocatorFlag(comp, 32) then sub:SetLocatorFlag(comp, 32) end
    local name = lobby.peerName or ""
    if comp.properties.DisplayName:ToString() ~= name then comp.properties.DisplayName = FText(name) end
    local w = markerWidget()
    if not w then return end
    local tb = w.LocatorNameTB
    if not (tb and tb:IsValid()) then return end
    local shade = isDay() and 0 or 1
    if tb:GetText():ToString() ~= name then tb:SetText(FText(name)) end
    if marker.shade ~= shade then
        tb:SetColorAndOpacity({ SpecifiedColor = { R = shade, G = shade, B = shade, A = 1 }, ColorUseRule = 0 })
        tb:SetRenderScale({ X = MARKER_SCALE, Y = MARKER_SCALE })
        marker.shade = shade
    end
end

function PP.save(actor)
    local f = io.open(PUPPET_FILE, "w")
    if f then
        f:write(actor:GetFullName():match("%S+%s+(%S+)") or "")
        f:close()
    end
end

-- The character's capsule answers only Pawn, as the mesh puppet's own capsule
-- did: the players block each other, the boat, crates and the E trace pass.
-- Its movement component does not tick (the puppet is placed, the component
-- only holds the velocity the anim blueprint reads).
function PP.spawn()
    local cls = StaticFindObject(PP.class)
    local me = localPC().Pawn
    if not (cls and cls:IsValid() and me and me:IsValid()) then return end
    local l = me:K2_GetActorLocation()
    local a = me:GetWorld():SpawnActor(cls, { X = l.X, Y = l.Y, Z = l.Z + 400 }, { Pitch = 0, Yaw = 0, Roll = 0 })
    if not (a and a:IsValid()) then log("docka: spelarkaraktären gick inte att skapa") return end
    require("persist").keepWhole(a)
    for _, path in ipairs(PP.strip) do
        pcall(function()
            local c = a:GetComponentByClass(StaticFindObject(path))
            if c and c:IsValid() then c:K2_DestroyComponent(c) end
        end)
    end
    -- The hidden head, arm and shoe meshes still animated every frame: about
    -- 1.2 ms a frame for the host, 50 fps against 54 (bench 2026-12-06, dockdelar.lua).
    local body = a.Mesh:GetAddress()
    for _, e in ipairs(a:K2_GetComponentsByClass(StaticFindObject("/Script/Engine.SkeletalMeshComponent")) or {}) do
        pcall(function()
            local c = e.get and e:get() or e
            if c:GetAddress() ~= body and not c:IsVisible() then c:SetComponentTickEnabled(false) end
        end)
    end
    pcall(function() a.bCanBeDamaged = false end)
    pcall(function() a.SurvivalComponent:SetComponentTickEnabled(false) end)
    pcall(function() a.CharacterMovement:SetComponentTickEnabled(false) end)
    pcall(function() a.CharacterMovement:SetMovementMode(1, 0) end)
    pcall(function()
        local cap = a.RootComponent
        cap:SetCollisionResponseToAllChannels(0)
        cap:SetCollisionResponseToChannel(2, 2)
        cap:SetGenerateOverlapEvents(false)
        a.Mesh:SetCollisionEnabled(0)
    end)
    puppet = a
    anim.resetPawn()
    local okM, errM = pcall(addMarker, a)
    if not okM then log("markör-fel: %s", tostring(errM)) end
    PP.save(a)
    log("docka skapad som spelarkaraktär: %s", a:GetFullName())
end

-- Host: the world around a guest far from the host is loaded here too.
-- Without it the host's game has nothing there: a boat the guest sailed off
-- with is saved where it left the host's reach, and what the guest does out
-- there never reaches the host's world.
function PP.dropHelper()
    local h = PP.helper
    PP.helper = nil
    if h and h:IsValid() then pcall(function() h:K2_DestroyActor() end) end
end

function PP.streamTick()
    if role ~= "host" or realTime() - PP.streamAt < 1 then return end
    PP.streamAt = realTime()
    local ok, err = pcall(function()
        if not (puppet and puppet:IsValid()) then PP.dropHelper() return end
        local me = localPC().Pawn
        if not (me and me:IsValid()) then return end
        local a, b = me:K2_GetActorLocation(), puppet:K2_GetActorLocation()
        local d = math.sqrt((a.X - b.X) ^ 2 + (a.Y - b.Y) ^ 2)
        local on = PP.helper ~= nil and PP.helper:IsValid()
        local farOn = Coop and Coop.streamFarOn or PP.FAR_ON
        local want = on and d > math.min(PP.FAR_OFF, farOn) or d > farOn
        if want and not on then
            local h = puppet:GetWorld():SpawnActor(StaticFindObject("/Script/Engine.TargetPoint"), b, { Pitch = 0, Yaw = 0, Roll = 0 })
            local c = h:AddComponentByClass(StaticFindObject(PP.STREAM), false,
                { Translation = { X = 0, Y = 0, Z = 0 }, Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Scale3D = { X = 1, Y = 1, Z = 1 } }, false)
            c:EnableStreamingSource()
            PP.helper = h
            log("docka: gästen är %d m bort, världen runt den laddas här också", math.floor(d / 100))
        elseif want then
            PP.helper:K2_SetActorLocation(b, false, {}, true)
        elseif on then
            PP.dropHelper()
            log("docka: gästen är %d m bort, världen runt den laddas inte längre här", math.floor(d / 100))
        end
    end)
    if not ok then
        PP.dropHelper()
        PP.streamAt = realTime() + 30
        log("docka: streaming-källan: %s", tostring(err))
    end
end

-- Not The Last Caretaker rebuilds its character puppet when it died, fell into
-- ragdoll or ended up away from where it was placed; the same here.
function PP.broken()
    local bad
    pcall(function()
        if not puppet:IsAlive() then bad = "död" return end
        if puppet.Mesh:IsSimulatingPhysics(FName("None")) then bad = "ragdoll" return end
        local m, l = puppet.Mesh:K2_GetComponentLocation(), puppet:K2_GetActorLocation()
        if (m.X - l.X) ^ 2 + (m.Y - l.Y) ^ 2 + (m.Z - l.Z) ^ 2 > 450 * 450 then bad = "kroppen långt bort" end
    end)
    return bad
end

-- A hot reload starts a fresh Lua state, so the previous puppet is found by
-- the name saved when it was adopted and removed.
local function removeOldPuppet()
    local f = io.open(PUPPET_FILE, "r")
    if not f then return end
    local path = f:read("*l")
    f:close()
    os.remove(PUPPET_FILE)
    if not path or path == "" then return end
    local old = StaticFindObject(path)
    if old and old:IsValid() then
        old:K2_DestroyActor()
        log("gammal docka borttagen: %s", path)
    end
end

-- Every frame (boat.lua's frame hook) and every tick: the puppet where the
-- interpolated sample says, in the boat's frame when it is attached to one.
-- What it is attached to is decided in the tick (puppetOn: boat key or
-- false); a pose equal to the last one placed is not placed again.
local puppetOn, puppetPlaced = false, nil

-- The legs follow the puppet's shown movement (sample to sample, in the frame
-- it is placed in), smoothed over VEL_TAU; a jump (respawn, new world) is not
-- movement.
local VEL_TAU, VEL_MAX = 0.08, 3000
local velPrev, velWorld = nil, { x = 0, y = 0, z = 0 }

local function trackPuppetVel(s)
    local t = realTime()
    local p = velPrev
    if p and p.boat == (s.boat or false) then
        local dt = t - p.t
        if dt < 0.002 then return end
        local vx, vy, vz = (s.x - p.x) / dt, (s.y - p.y) / dt, (s.z - p.z) / dt
        if vx * vx + vy * vy > VEL_MAX * VEL_MAX then
            velWorld = { x = 0, y = 0, z = 0 }
        else
            local k = 1 - math.exp(-dt / VEL_TAU)
            velWorld = { x = velWorld.x + (vx - velWorld.x) * k, y = velWorld.y + (vy - velWorld.y) * k, z = velWorld.z + (vz - velWorld.z) * k }
        end
    else
        velWorld = { x = 0, y = 0, z = 0 }
    end
    velPrev = { x = s.x, y = s.y, z = s.z, t = t, boat = s.boat or false }
    local r = math.rad(s.yaw)
    local c, sn = math.cos(r), math.sin(r)
    puppetVel = { fwd = velWorld.x * c + velWorld.y * sn, right = -velWorld.x * sn + velWorld.y * c, up = velWorld.z }
end

local function placePuppet()
    if not (puppet and puppet:IsValid()) or (Coop and Coop.freezePuppet) then return end
    local s = puppetSample()
    if not s or (s.boat or false) ~= puppetOn then return end
    trackPuppetVel(s)
    if s.a then anim.stamped(s.a) end
    -- A player standing on a bobbing boat sends positions that wobble by
    -- hundredths of a centimetre; placing (about 85 µs) is skipped for those.
    local q = puppetPlaced
    -- Something else lifted a standing puppet about 4 m/s (bench 2026-12-17, cause not
    -- found: not its attached actors, mantle, buoyancy, AI or physical animation):
    -- skipped only while it is still where it was put.
    -- Still in an elevator the place is the same while the floor moves.
    local inLift = s.boat and s.boat:sub(1, 5) == "lift:"
    if q and not inLift and math.abs(q.x - s.x) < 0.3 and math.abs(q.y - s.y) < 0.3 and math.abs(q.z - s.z) < 0.3
        and math.abs(wrapYaw(q.yaw - s.yaw)) < 0.3 then
        local r, w = puppet.RootComponent.RelativeLocation, PP.rel
        local drift = w and math.max(math.abs(r.X - w.X), math.abs(r.Y - w.Y), math.abs(r.Z - w.Z)) or 0
        if drift < 5 then return end
        if realTime() - (PP.driftLogAt or -100) > 30 then
            PP.driftLogAt = realTime()
            log("docka: flyttad %.0f cm av något annat medan den stod still, läggs tillbaka", drift)
        end
    end
    puppetPlaced = s
    -- The character stands where the other player's character stood (the capsule centre).
    local rot = Rot(0, s.yaw, 0)
    local loc = { X = s.x, Y = s.y, Z = s.z }
    local lift = s.boat and PP.liftPlace(s.boat)
    if lift then
        loc = { X = lift.X + s.x, Y = lift.Y + s.y, Z = lift.Z + s.z }
    elseif s.boat then
        -- Placed in the world from the boat's pose (the attachment stays): the
        -- relative setter has a hit result out parameter that leaks in UE4SS.
        local b = boat.find(s.boat)
        if not b then return end
        local kml = UEHelpers.GetKismetMathLibrary()
        loc = kml:TransformLocation(b:GetTransform(), loc)
        rot = kml:ComposeRotators(rot, b:K2_GetActorRotation())
    end
    boat.moveActor(puppet, loc, rot)
    local r = puppet.RootComponent.RelativeLocation
    PP.rel = { X = r.X, Y = r.Y, Z = r.Z }
end

local lastAnimAt = -100
local function animateFrame()
    if not (puppet and puppet:IsValid()) or (Coop and Coop.freezePuppet) then return end
    lastAnimAt = realTime()
    local okA, errA = pcall(animatePuppet)
    if not okA then log("anim-fel: %s", tostring(errA)) end
end

local function updatePuppet()
    if not target or (Coop and Coop.freezePuppet) then return end
    PP.streamTick()
    if puppet and puppet:IsValid() then
        local bad = PP.broken()
        if bad and os.time() - PP.spawnedAt >= 5 then
            log("docka: %s, byggs om", bad)
            puppet:K2_DestroyActor()
            puppet = nil
        end
    end
    if not (puppet and puppet:IsValid()) then
        puppet = nil
        if os.time() - PP.spawnedAt >= 5 then
            PP.spawnedAt = os.time()
            local okP, errP = pcall(PP.spawn)
            if not okP then log("docka: %s", tostring(errP)) end
        end
        if not puppet then return end
        puppetOn, puppetPlaced = false, nil
    end
    -- On a boat the puppet is attached to it and placed in the boat's frame,
    -- so it moves with the boat every frame and only deck movement animates.
    local deck = target.boat and boat.find(target.boat)
    local root = puppet.RootComponent
    local parent = root:GetAttachParent()
    local attachedTo = parent and parent:IsValid() and parent:GetOwner()
    if deck then
        if not (attachedTo and attachedTo:IsValid() and attachedTo:GetAddress() == deck:GetAddress()) then
            puppet:K2_AttachToActor(deck, FName("None"), 1, 1, 1, false)
            log("docka fäst på båten %s", target.boat)
        end
    elseif attachedTo and attachedTo:IsValid() then
        puppet:K2_DetachFromActor(1, 1, 1)
        log("docka lossad från båten")
    end
    local on = (deck or PP.liftPlace(target.boat)) and target.boat or false
    if on ~= puppetOn then puppetOn, puppetPlaced = on, nil end
    placePuppet()
    if realTime() - lastAnimAt > 0.2 then animateFrame() end
end

-- In an elevator the place is sent from its platform: each game rides its own, and the
-- world place, shown some 0.3 s late, hung 1.4 m under or over the floor (user 2026-12-24).
function PP.liftOf(owner)
    for _ = 1, 3 do
        if not (owner and owner:IsValid()) then return nil end
        if owner:GetClass():GetFName():ToString():find("MovingPlatform", 1, true) then
            return "lift:" .. owner:GetFullName():match("%S+%s+(%S+)")
        end
        owner = owner:GetAttachParentActor()
    end
end

function PP.liftPlace(key)
    local path = key and key:match("^lift:(.+)$")
    local a = path and StaticFindObject(path)
    if not (a and a:IsValid()) then return nil end
    local p = a.Platform
    if p and p:IsValid() then return p:K2_GetComponentLocation() end
end

local lastPosSeq, lastPosLog = 0, 0
local lastBaseName, lastStanding
local BOAT_HALF = { X = 2500, Y = 1200 }   -- measured on first use from the boat's bounds
local boatHalfMeasured = false
local onDeck   -- last position on a boat deck: { key, x, y, z, yaw } in the boat's frame

local function f1(v) return string.format("%.1f", v) end

-- Standing on a boat: the position in the boat's frame. While driving, the
-- pawn is the boat itself and the character stays where it stood, at the helm.
local function measureBoat()
    if boatHalfMeasured then return end
    for key, b in pairs(boat.list()) do
        if b:IsValid() then
            -- World-aligned bounds, so the longer side is used both ways.
            local okR, r = pcall(function()
                local o, e = {}, {}
                b:GetActorBounds(true, o, e, false)
                return (e.X and e) or e.BoxExtent
            end)
            if okR and r and r.X and r.X > 100 then
                BOAT_HALF = { X = math.max(r.X, r.Y), Y = math.min(r.X, r.Y) }
                boatHalfMeasured = true
                log("båtens gränser %s: %.0f x %.0f x %.0f", key, r.X, r.Y, r.Z)
                return
            end
        end
    end
end

local function deckPosition(pawn)
    pcall(measureBoat)
    if boat.isBoat(pawn) then
        if onDeck and onDeck.key == boat.keyOf(pawn) then return onDeck end
        return nil
    end
    -- pawn:GetMovementBase() is not callable here (UE4SS), so the base was
    -- never seen and the bounds below decided alone (2026-11-16).
    local okB, base = pcall(function() return pawn.CharacterMovement:GetMovementBase() end)
    local owner = okB and base and base:IsValid() and base:GetOwner()
    local okLi, lift = pcall(PP.liftOf, owner)
    if okLi and lift then
        PP.lift, PP.liftAt = lift, realTime()
    elseif owner and owner:IsValid() or realTime() - (PP.liftAt or -100) > 1.5 then
        PP.lift = nil
    end
    local baseName = owner and owner:IsValid() and (owner:GetClass():GetFName():ToString() .. "/" .. base:GetFName():ToString()) or "-"
    -- The deck may be a module actor attached to the boat.
    for _ = 1, 5 do
        if not (owner and owner:IsValid()) or boat.isBoat(owner) then break end
        owner = owner:GetAttachParentActor()
    end
    local l = pawn:K2_GetActorLocation()
    local how = "underlag"
    -- Standing on something that is not part of a boat (ground, the quay, its
    -- mooring socket) is never on board: next to a moored boat the puppets
    -- were inside its bounds and swayed with the waves on land (2026-11-16).
    -- The bounds below only count with nothing underfoot (jumping).
    local onLand = okB and base and base:IsValid() and not (owner and owner:IsValid() and boat.isBoat(owner))
    if onLand then owner = nil end
    if not onLand and not (owner and owner:IsValid() and boat.isBoat(owner)) then
        -- Otherwise: inside a boat's bounds counts as on board.
        owner = nil
        for _, b in pairs(boat.list()) do
            if b:IsValid() then
                local rel = UEHelpers.GetKismetMathLibrary():InverseTransformLocation(b:GetTransform(), l)
                local ax, ay = math.abs(rel.X), math.abs(rel.Y)
                local inside = (ax < BOAT_HALF.X and ay < BOAT_HALF.Y) or (ax < BOAT_HALF.Y and ay < BOAT_HALF.X)
                if inside and math.min(ax, ay) < BOAT_HALF.Y and rel.Z > -300 and rel.Z < 1500 then
                    owner, how = b, "inom båten"
                    break
                end
            end
        end
    end
    -- Logged when the boat (or none) changes, not every step between stairs and floors.
    local standing = owner and (boat.keyOf(owner) .. " (" .. how .. ")") or "ingen båt"
    if baseName ~= lastBaseName then
        lastBaseName = baseName
        if standing ~= lastStanding then log("står på %s -> %s", baseName, standing) end
        lastStanding = standing
    end
    if not owner then onDeck = nil return nil end
    local rel = UEHelpers.GetKismetMathLibrary():InverseTransformLocation(owner:GetTransform(), l)
    local yaw = pawn:K2_GetActorRotation().Yaw - owner:K2_GetActorRotation().Yaw
    onDeck = { key = boat.keyOf(owner), x = rel.X, y = rel.Y, z = rel.Z, yaw = yaw }
    return onDeck
end

-- Which boat the local player is on is decided in the tick (deckPosition
-- makes many game calls); each send only works out the place on that boat.
local deckKey, deckDriving = nil, false

local function refreshDeck()
    local pawn = localPC().Pawn
    if not (pawn and pawn:IsValid()) then return end
    local okD, d = pcall(deckPosition, pawn)
    if not okD then log("däck-fel: %s", tostring(d)) end
    deckKey = okD and d and d.key or nil
    deckDriving = boat.isBoat(pawn)
end

-- Coop.deckMeasure (test bench): how much each way of finding the player's place on the
-- deck jumps between sends, and how far apart the two are, logged every 5 s.
local deckM = { at = 0, n = 0, jumpOld = 0, jumpBased = 0, apart = 0, noBase = 0 }
local function measureDeck(old, based)
    local m = deckM
    local function d(a, b) return math.sqrt((a.X - b.X) ^ 2 + (a.Y - b.Y) ^ 2 + (a.Z - b.Z) ^ 2) end
    m.n = m.n + 1
    if m.lastOld then m.jumpOld = math.max(m.jumpOld, d(old, m.lastOld)) end
    m.lastOld = old
    if based then
        if m.lastBased then m.jumpBased = math.max(m.jumpBased, d(based, m.lastBased)) end
        m.lastBased = based
        m.apart = math.max(m.apart, d(old, based))
    else
        m.noBase, m.lastBased = m.noBase + 1, nil
    end
    if realTime() - m.at >= 5 then
        log("däck-mätning: %d prov, största hopp gammal %.1f cm, via bas %.1f cm, isär högst %.1f cm, utan bas %d",
            m.n, m.jumpOld, m.jumpBased, m.apart, m.noBase)
        deckM = { at = realTime(), n = 0, jumpOld = 0, jumpBased = 0, apart = 0, noBase = 0, lastOld = m.lastOld, lastBased = m.lastBased }
    end
end

local function onDeckNow(pawn, l, r)
    if not deckKey then
        local p = PP.lift and PP.liftPlace(PP.lift)
        if not p then return nil end
        return { key = PP.lift, x = l.X - p.X, y = l.Y - p.Y, z = l.Z - p.Z, yaw = r.Yaw }
    end
    if deckDriving then return onDeck end
    local b = boat.find(deckKey)
    if not b then return nil end
    local kml = UEHelpers.GetKismetMathLibrary()
    local rel = kml:InverseTransformLocation(b:GetTransform(), l)
    -- The character's location can be a frame behind the boat's (whichever moved last
    -- this frame), so at speed the puppet slid back and forth (user 2026-11-18). The
    -- location relative to the deck it stands on is saved together with the character.
    local okB, based = pcall(function()
        local bm = pawn.BasedMovement
        local base = bm.MovementBase
        if not (base and base:IsValid() and base:GetOwner():GetAddress() == b:GetAddress()) then return nil end
        -- Location is in the deck's frame without its scale, and a NetQuantize vector
        -- UE4SS will not pass on as a Vector.
        local frame = kml:MakeTransform(base:K2_GetComponentLocation(), base:K2_GetComponentRotation(), { X = 1, Y = 1, Z = 1 })
        local q = bm.Location
        return kml:InverseTransformLocation(b:GetTransform(), kml:TransformLocation(frame, { X = q.X, Y = q.Y, Z = q.Z }))
    end)
    if okB and based and math.abs(based.X - rel.X) + math.abs(based.Y - rel.Y) + math.abs(based.Z - rel.Z) > 100 then based = nil end
    if Coop and Coop.deckMeasure then measureDeck(rel, okB and based or nil) end
    if okB and based then rel = based end
    return { key = deckKey, x = rel.X, y = rel.Y, z = rel.Z, yaw = r.Yaw - b:K2_GetActorRotation().Yaw }
end

-- Flying the photo drone possesses the drone: its position was sent and the
-- puppet flew around (2026-11-18). The body stays where it stood, so for any
-- pawn that is neither the character nor a vehicle the character is sent.
local ownCharPath, bodyFor, bodyIsPawn, pawnIsChar
local function ownBody(pawn)
    local addr = pawn:GetAddress()
    if bodyFor ~= addr then
        bodyFor = addr
        local cls = pawn:GetClass():GetFName():ToString()
        pawnIsChar = cls:find("FirstPersonCharacter", 1, true) ~= nil
        if pawnIsChar then
            ownCharPath = pawn:GetFullName():match("%S+%s+(%S+)")
            bodyIsPawn = true
        else
            local veh = StaticFindObject("/Script/Voyage.VoyageVehiclePawn")
            -- The camera drone is a vehicle pawn too, but the body stays behind.
            bodyIsPawn = not cls:find("Drone", 1, true) and (boat.isBoat(pawn) or (veh and pawn:IsA(veh)) or not ownCharPath)
            if not bodyIsPawn then log("egen pawn %s: skickar gubbens läge i stället", cls) end
        end
    end
    -- At the wheel the boat is the pawn and the character rides mounted on it
    -- (bMountCharacterWithVehicle): the boat's own place was sent and the other
    -- saw the driver standing mid-deck (user 2026-11-21).
    -- The same for every vehicle: in the gyro the puppet sat mid-rear, at the
    -- vehicle's own place, for the other player (user 2026-12-01).
    if bodyIsPawn and not pawnIsChar then
        local okD, d = pcall(function() return pawn:GetDriver() end)
        if okD and d and d:IsValid() then return d, true end
    end
    if bodyIsPawn then return pawn end
    local c = StaticFindObject(ownCharPath)
    if c and c:IsValid() then return c end
    return pawn
end

local function sendOwnPosition()
    local pawn = localPC().Pawn
    if not (pawn and pawn:IsValid()) then return end
    local own = pawn
    local driver
    pawn, driver = ownBody(pawn)
    if own ~= pawn and drone.isDrone(own) then
        local okDr, errDr = pcall(drone.send, own)
        if not okDr then log("drönare-sändfel: %s", tostring(errDr)) end
    else
        drone.stopped()
    end
    local l = pawn:K2_GetActorLocation()
    local r = pawn:K2_GetActorRotation()
    local okD, d = pcall(onDeckNow, pawn, l, r)
    lastPosSent = realTime()
    -- The pawn moves in its own tick after the frame hook, so what is read here is
    -- where it was at the previous frame; stamped with the clock at the call, the
    -- puppet moved unevenly for the other player (bench 2026-12-06, gubbjamn.lua).
    local st = string.format("%.3f", boat.prevFrameNow())
    -- At the wheel the sent body is the boat, which has no mesh: the error
    -- was logged every frame (2026-11-18).
    local isChar = pawnIsChar or not bodyIsPawn or driver
    -- The gait goes with the position (fields 13-17), stamped like it.
    local okF, a1, a2, a3, a4, a5, a6, a7 = false
    if isChar then okF, a1, a2, a3, a4, a5, a6, a7 = pcall(anim.fields, pawn) end
    if not (okF and a1) then okF = false end
    if okD and d then
        if okF then
            net.send("pos", st, f1(l.X), f1(l.Y), f1(l.Z), f1(r.Yaw), d.key, f1(d.x), f1(d.y), f1(d.z), f1(d.yaw), a1, a2, a3, a4, a5, a6, a7)
        else
            net.send("pos", st, f1(l.X), f1(l.Y), f1(l.Z), f1(r.Yaw), d.key, f1(d.x), f1(d.y), f1(d.z), f1(d.yaw))
        end
    else
        if not okD then log("däck-fel: %s", tostring(d)) end
        if okF then
            net.send("pos", st, f1(l.X), f1(l.Y), f1(l.Z), f1(r.Yaw), "", "", "", "", "", a1, a2, a3, a4, a5, a6, a7)
        else
            net.send("pos", st, f1(l.X), f1(l.Y), f1(l.Z), f1(r.Yaw))
        end
    end
    if isChar then
        local okN, errN = pcall(anim.send, pawn, lastPosSent)
        if not okN then log("anim-sändfel: %s", tostring(errN)) end
    end
    zap.frame()
    local okDf, errDf = pcall(drone.frame, puppet)
    if not okDf then log("drönare-fel: %s", tostring(errDf)) end
    local now = os.time()
    if now - lastPosLog >= 5 then
        lastPosLog = now
        local p = puppet and puppet:IsValid() and puppet:K2_GetActorLocation()
        log("jag %.0f %.0f %.0f | docka %s", l.X, l.Y, l.Z, p and string.format("%.0f %.0f %.0f", p.X, p.Y, p.Z) or "-")
    end
end

-- Echo test: the host pings, the guest answers, the host reports round trips.
local pingSent, pongs, rttSum, rttMax, lastPing = 0, 0, 0, 0, 0
local rttLast

local worldSince
-- The guest keeps the host's world messages until its own world has settled
-- (the same 30 s the modules wait). Handled while the world was still loading,
-- the host's first burst (boat, weather, swarms) crashed the guest inside
-- UE4SS a few seconds later, every time the guest joined a world the host had
-- just made (LAN, 2026-11-17). Positions are dropped, the rest is replayed.
local early = {}
local EARLY_MAX = 20000
-- The world counts as settled once it has run calmly: at least SETTLE_MIN s in,
-- the own pawn there, and no tick later than HITCH for CALM_SECONDS (a world
-- still streaming in stalls the game). Never later than SETTLE_MAX, the fixed
-- 30 s used before (2026-11-21): a fast computer gets in sooner, a slow one
-- still waiting on streaming waits as before.
local SETTLE_MIN, SETTLE_MAX, CALM_SECONDS, HITCH = 15, 30, 5, 0.15
local settledAt, calmSince, lastTickAt
local function updateSettle()
    if settledAt then return end
    local t = realTime()
    if lastTickAt and t - lastTickAt > HITCH then calmSince = nil end
    lastTickAt = t
    calmSince = calmSince or t
    local since = t - worldSince
    local p = localPC().Pawn
    local pawnOk = p ~= nil and p:IsValid()
    if since >= SETTLE_MAX or (since >= SETTLE_MIN and pawnOk and t - calmSince >= CALM_SECONDS) then
        settledAt = t
        log("världen satt sig efter %.1f s (%s)", since, since >= SETTLE_MAX and "längsta väntan" or "lugnt i " .. CALM_SECONDS .. " s")
        -- The Multiplayer window's mouse could stay over the game after a join: the
        -- cursor showed and the mouse did not turn the view (user 2026-12-20).
        pcall(function()
            local pc = localPC()
            if pc.bShowMouseCursor then
                pc.bShowMouseCursor = false
                StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary"):SetInputMode_GameOnly(pc, false)
                log("muspekaren låg kvar från menyn, spelläge satt")
            end
        end)
    end
end

-- The tick's level name, so a message does not make a game call of its own: the
-- guest asks this for every message it receives.
local curLevel

local function guestSettled()
    return worldSince ~= nil and settledAt ~= nil and curLevel == "VoyageWorld2"
end

local function handle(msg)
    if msg[1] == "mouse" then pcall(death.mouse, msg) pcall(pausemenu.mouse, msg) end
    if msg[1] == "key" then pcall(pausemenu.key, msg) return end
    -- coopnet's own lines carry sequence 0; anything else came from the other game.
    if msg[2] ~= "0" then hostlost.heard() end
    if msg[1] == "hostbye" then hostlost.hostBye() return end
    if bugreport.handle(msg) or menu.handle(msg) or friends.handle(msg) or lobby.handle(msg) or require("options").handle(msg) or require("modsync").handle(msg) then return end
    if not role then return end
    -- The host saves the world for this guest now: what was kept from before is in it,
    -- and drops from before came once more (bench 2026-12-24: 3 parts twice after a rejoin).
    if msg[1] == "worldsnap" then
        if role == "guest" then
            log("gäst: %d meddelanden från före världens sparning slängs", #early)
            early = {}
        end
        return
    end
    if role == "guest" and not guestSettled() then
        if msg[1] ~= "pos" and #early < EARLY_MAX then early[#early + 1] = msg end
        return
    end
    -- The host has left its world: what the guest sent while the title screen loaded is
    -- about things the game has freed. The battery it carried was moved, and the host's
    -- game crashed (report 2026-12-24, bench 2026-12-25).
    if curLevel ~= "VoyageWorld2" then return end
    -- Positions, pings and pongs are what the two games send most (30 positions a
    -- second), and they used to be looked for only after 28 module handlers had
    -- been asked. No module handles these three kinds.
    local kind = msg[1]
    if kind == "pos" then
        local s = tonumber(msg[2])
        if s and s > lastPosSeq or (s and s < lastPosSeq - 50) then
            lastPosSeq = s
            local st = tonumber(msg[3])
            local t = { x = tonumber(msg[4]), y = tonumber(msg[5]), z = tonumber(msg[6]), yaw = tonumber(msg[7]) }
            local rel = { x = tonumber(msg[9]), y = tonumber(msg[10]), z = tonumber(msg[11]), yaw = tonumber(msg[12]) }
            if msg[8] and msg[8] ~= "" and rel.x and rel.y and rel.z and rel.yaw and (boat.find(msg[8]) or PP.liftPlace(msg[8])) then
                rel.boat = msg[8]
                t = rel
            end
            if st and t.x and t.y and t.z and t.yaw then
                t.st = st
                if msg[16] and msg[16] ~= "" then
                    t.a = { fwd = tonumber(msg[13]) or 0, right = tonumber(msg[14]) or 0, up = tonumber(msg[15]) or 0,
                        flags = msg[16], ladder = tonumber(msg[17]) or 0, pitch = tonumber(msg[18]),
                        pose = msg[19] ~= "-" and msg[19] or nil }
                end
                target = t
                addPosSample(t)
            end
        end
        return
    end
    if kind == "ping" then
        if role == "guest" then net.send("pong", msg[3], msg[4]) end
        return
    end
    if kind == "pong" then
        if role == "host" then
            local rtt = (realTime() - tonumber(msg[4])) * 1000
            pongs = pongs + 1
            rttSum = rttSum + rtt
            if rtt > rttMax then rttMax = rtt end
            if pongs % 20 == 0 then
                log("eko: %d skickade, %d svar, snitt %.0f ms, max %.0f ms (senaste 20)", pingSent, pongs, rttSum / 20, rttMax)
                rttLast = { avg = rttSum / 20, max = rttMax }
                rttSum, rttMax = 0, 0
            end
        end
        return
    end
    if doors.handle(msg) or ladders.handle(msg) or questworld.handle(msg) or quests.handle(msg) or swarms.handle(msg) or props.handle(msg) or drops.handle(msg) or paint.handle(msg) or gear.handle(msg) or zap.handle(msg, puppet) or drone.handle(msg) or power.handle(msg) or mods.handle(msg) or prog.handle(msg) or build.handle(msg) or boat.handle(msg) or weather.handle(msg) or npc.handle(msg) or require("bear").handle(msg) or boxes.handle(msg) or machines.handle(msg) or repair.handle(msg) or vehicles.handle(msg) or lamp.handle(msg) or phone.handle(msg) or voice.handle(msg) or mapicons.handle(msg) or terminals.handle(msg) or peerinv.handle(msg) or peerpower.handle(msg) or anim.handle(msg) or ocean.handle(msg) or placed.handle(msg) or require("fornet").handle(msg) then return end
end

local sectionCost, sectionAt = {}, os.time()
local function timed(name, fn, ...)
    local c0 = os.clock()
    local ok, err = pcall(fn, ...)
    local ms = (os.clock() - c0) * 1000
    local e = sectionCost[name] or { sum = 0, max = 0 }
    e.sum, e.max = e.sum + ms, math.max(e.max, ms)
    sectionCost[name] = e
    return ok, err
end

-- Messages are read every rendered frame once the world runs (boat.lua's
-- frame hook) and every tick otherwise; read only per tick they waited up to
-- 50 ms in each game. The frame hook runs inside an actor's tick, where a
-- handler's LoadAsset flushed async loading and the guest died with "Loading
-- is stuck, flush will never finish" (a drop of unloaded loot). There only
-- the timing-critical kinds are handled; the rest wait for the tick, which
-- UE4SS runs at the top of the engine tick.
local FRAME_KINDS = { pos = true, prop = true, boat = true, bctl = true, npc = true, bear = true, doorpos = true, veh = true, ping = true, pong = true }
local backlog = {}
local NET_BUDGET = 6

local function pumpNet(fromFrame)
    local c0 = os.clock()
    local msgs = net.receive()
    local e = sectionCost["läsa"] or { sum = 0, max = 0 }
    local ms0 = (os.clock() - c0) * 1000
    e.sum, e.max = e.sum + ms0, math.max(e.max, ms0)
    sectionCost["läsa"] = e
    if fromFrame then
        local fast = {}
        for _, msg in ipairs(msgs) do
            if FRAME_KINDS[msg[1]] then fast[#fast + 1] = msg else backlog[#backlog + 1] = msg end
        end
        msgs = fast
    elseif #backlog > 0 then
        for _, msg in ipairs(msgs) do backlog[#backlog + 1] = msg end
        msgs, backlog = backlog, {}
    end
    -- Per tick the handling stops after NET_BUDGET ms and the rest waits for
    -- the next: a burst of messages took 51 ms in one tick (2026-11-17).
    for i, msg in ipairs(msgs) do
        if not fromFrame and i > 1 and (os.clock() - c0) * 1000 > NET_BUDGET then
            -- Put back in one pass: inserted one by one at the front, a backlog of
            -- thousands (loose items of a new area) cost 300 ms a tick and never
            -- drained, only for the guest (2026-11-21).
            local rest = {}
            for j = i, #msgs do rest[#rest + 1] = msgs[j] end
            for _, m in ipairs(backlog) do rest[#rest + 1] = m end
            backlog = rest
            break
        end
        local c1 = os.clock()
        local ok, err = pcall(handle, msg)
        if not ok then log("fel i %s: %s", msg[1], tostring(err)) end
        local name = "m:" .. tostring(msg[1])
        local k = sectionCost[name] or { sum = 0, max = 0 }
        local ms = (os.clock() - c1) * 1000
        k.sum, k.max = k.sum + ms, math.max(k.max, ms)
        sectionCost[name] = k
    end
end

-- Guest: the boat is placed by the mod every frame, and in high waves the
-- guest bounced on the deck and died (2026-11-15). Fall damage while the
-- guest stands on a boat is cancelled (impact velocity set to zero) and logged.
local FALL_HOOK = "/Script/Voyage.VoyageCombatBlueprintFunctionLibrary:ApplyCharacterFalldamage"
local fallGuarded = false
local function armFallGuard()
    if fallGuarded or role ~= "guest" then return end
    fallGuarded = true
    local ok, err = pcall(RegisterHook, FALL_HOOK, function(_, character, velocity)
        pcall(function()
            local c = character:get()
            local p = localPC().Pawn
            if not (c and c:IsValid() and p and p:IsValid() and c:GetAddress() == p:GetAddress()) then return end
            local v = velocity:get()
            local onBoat = props.onBoat(c:K2_GetActorLocation())
            if onBoat then velocity:set({ X = 0, Y = 0, Z = 0 }) end
            log("fallskada: fart %.0f %.0f %.0f, på båten %s%s", v.X or 0, v.Y or 0, v.Z or 0, tostring(onBoat), onBoat and ", nollad" or "")
        end)
    end)
    log("fallskydd på båten: %s", ok and "ok" or tostring(err))
end

-- name, function, error label, takes the time
local worldModules = {
    { "death", function() return death.tick() end, "död-fel" },
    { "pausemenu", function() return pausemenu.tick() end, "pausmeny-fel" },
    { "prog", function() return prog.tick() end, "progressions-fel" },
    { "inv", function(t) return inv.tick(t) end, "inventarie-fel", true },
    { "build", function() return build.tick() end, "bygge-fel" },
    { "weather", function() return weather.tick() end, "väder-fel" },
    { "ocean", function() return ocean.tick() end, "hav-fel" },
    { "anim", function() return anim.load() end, "anim-fel" },
    { "npc", function() return npc.tick() end, "npc-fel" },
    { "bear", function() return require("bear").tick() end, "björn-fel" },
    { "swarms", function() return swarms.tick() end, "svärm-fel" },
    { "boxes", function() return boxes.tick() end, "lådor-fel" },
    { "machines", function() return machines.tick() end, "maskin-fel" },
    { "repair", function() return repair.tick() end, "lagnings-fel" },
    { "vehicles", function() return vehicles.tick() end, "fordons-fel" },
    { "lamp", function() return lamp.tick() end, "lamp-fel" },
    { "phone", function() return phone.tick() end, "telefon-fel" },
    { "voice", function() return voice.tick() end, "röst-fel" },
    { "paint", function() return paint.tick() end, "färg-fel" },
    { "gear", function() return gear.tick() end, "utrustning-fel" },
    { "mapicons", function() return mapicons.tick() end, "karta-fel" },
    { "terminals", function() return terminals.tick() end, "terminal-fel" },
    { "peerinv", function() return peerinv.tick() end, "ryggsäck-fel" },
    { "peerpower", function() return peerpower.tick() end, "ström-fel" },
    { "placed", function() require("native").pump() return placed.tick() end, "placerat-fel" },
    -- Code locks, portals, map marks and signal modules (meigrafd's modules).
    { "fornet", function() return require("fornet").tick() end, "fork-fel" },
}
local WORLD_BUDGET = 4
local worldTurn, worldNext = 0, 0

local function tick()
    local guard = require("nullguard")
    if not guard.done then guard.arm() end
    -- Once per tick: GetCurrentLevelName is a game call that makes a string, and
    -- this loop asked for it five to ten times (plus once per message, see
    -- guestSettled).
    local okLevel, level = timed("nivånamn", levelName)
    level = okLevel and level or nil
    curLevel = level
    boat.inWorld = level == "VoyageWorld2"
    timed("lobby", lobby.tick)
    timed("grafik", grafik.tick)
    timed("vänner", friends.tick)
    if level == "Empty" then
        local okMenu, errMenu = pcall(menu.tick)
        if not okMenu then log("meny-fel: %s", tostring(errMenu)) end
    else
        friends.setActive(false)
    end
    spy.tick()
    -- Same map loaded again: every module still holds the old world, so nothing runs
    -- or is sent until the title screen has reset them.
    if role and boat.restarted and level ~= "Empty" then
        if boat.restarted == true then
            boat.restarted = "handled"
            log("världen laddades om utan titelskärmen, går dit och börjar om")
            lobby.worldRestarted()
        end
        return
    end
    timed("nät", pumpNet)
    if not role then return end
    if level == "Empty" and worldSince then
        -- Left a world (the guest follows the host to a reload or another world):
        -- nothing of the old world carries over into the next one.
        early = {}
        props.reset() power.reset() drops.reset() doors.reset() ladders.reset() questworld.reset() prog.reset() quests.reset()
    end
    if level == "Empty" then settledAt, calmSince, lastTickAt = nil, nil, nil end
    -- GetRealTimeSeconds starts over with each world: with the old stamps kept, no own
    -- position was sent and the other's new ones were dropped as older (user 2026-11-27).
    if level == "Empty" then lastPosSent, posOffset, jitterPeak, posRelaxedAt = -100, nil, 0, nil posGap.lastRecv, posGap.lastSt = nil, nil end
    -- Freed with its world, but still held here and asked every frame on the title screen.
    if level == "Empty" then puppet, target, PP.helper, puppetOn, puppetPlaced = nil, nil, nil, false, nil end
    if level == "Empty" then worldSince = nil posReady, posBuf = false, {} death.reset() inv.reset() build.reset() boat.reset() weather.reset() ocean.reset() swarms.reset() npc.reset() require("bear").reset() require("deckcarry").reset() loading.reset() boxes.reset() machines.reset() repair.reset() vehicles.reset() lamp.reset() phone.reset() voice.reset() paint.reset() gear.reset() zap.reset() drone.reset() mapicons.reset() terminals.reset() peerinv.reset() peerpower.reset() placed.reset() require("fornet").reset() hostlost.reset() require("alone").reset() return end
    worldSince = worldSince or realTime()
    updateSettle()
    timed("rapportnot", reportstate.tick)
    if role == "guest" and level == "VoyageWorld2" then
        local since = realTime() - worldSince
        local p = localPC().Pawn
        -- Six seconds after settling (was a fixed 36 s), with the host's position in.
        local ready = (settledAt ~= nil and realTime() - settledAt >= 6 and target ~= nil and p ~= nil and p:IsValid()) or since >= 120
        local okL, errL = timed("laddvy", loading.tick, realTime(), ready)
        if not okL then log("laddvy-fel: %s", tostring(errL)) end
    end
    if not settledAt then
        if role == "guest" and level == "VoyageWorld2" then machines.beforeSettle() end
        return
    end
    timed("värdkoll", hostlost.tick, true)
    if #early > 0 then
        log("gäst: %d meddelanden från laddningen hanteras nu", #early)
        for _, msg in ipairs(early) do backlog[#backlog + 1] = msg end
        early = {}
    end
    props.arm()
    boat.arm()
    pcall(build.arm)
    armFallGuard()
    doors.flush()
    timed("stegar", ladders.tick, realTime())
    timed("markör", markerTick, realTime())
    timed("uppdragsvärld", questworld.tick, realTime())
    timed("uppdrag", quests.tick, realTime())
    timed("moddar", mods.tick)
    timed("modds", require("modsync").tick)
    timed("däck", refreshDeck)
    posReady = true
    -- Sent from the frame hook; here only when that has stopped running.
    if realTime() - lastPosSent > 0.1 then timed("pos", sendOwnPosition) end
    local okProps, errProps = timed("props", props.tick)
    if not okProps then log("props-fel: %s", tostring(errProps)) end
    local okDrops, errDrops = true, nil
    if level == "VoyageWorld2" then okDrops, errDrops = timed("drops", drops.tick) end
    if not okDrops then log("drops-fel: %s", tostring(errDrops)) end
    local okPower, errPower = true, nil
    if level == "VoyageWorld2" then okPower, errPower = timed("power", power.tick) end
    if not okPower then log("power-fel: %s", tostring(errPower)) end
    timed("docka", updatePuppet)
    if level == "VoyageWorld2" then
        -- The world modules run in turn, as many as fit in WORLD_BUDGET ms
        -- this tick, starting where the last tick stopped. All in one tick,
        -- their scans coincided and the guest's frame stood still for 20-57 ms
        -- several times every 5 s (2026-11-17); now each waits a tick or two.
        -- The boat's state goes out every tick.
        local okBoat, errBoat = timed("boat", boat.tick)
        if not okBoat then log("båt-fel: %s", tostring(errBoat)) end
        local t0 = os.clock()
        local n = #worldModules
        for k = 0, n - 1 do
            if k > 0 and (os.clock() - t0) * 1000 > WORLD_BUDGET then break end
            local m = worldModules[(worldTurn + k) % n + 1]
            local ok, err = timed(m[1], m[2], m[4] and realTime() or nil)
            if not ok then log("%s: %s", m[3], tostring(err)) end
            worldNext = (worldTurn + k + 1) % n
        end
        worldTurn = worldNext
    end
    if role == "host" then
        local now = realTime()
        if now - lastPing >= 0.5 then
            lastPing = now
            pingSent = pingSent + 1
            net.send("ping", pingSent, string.format("%.3f", now))
        end
    end
end

net.init(ioName)
mods.init(net, log, props, ioName)
-- log.lua is meigrafd's (native.lua and the modules from his fork write through it).
require("log").sink = function(level, fmt, ...)
    if level == "info" then return log(fmt, ...) end
    return log(require("log").TAG[level] .. fmt, ...)
end
require("nullguard").init(log)
log("native: DLL %s", require("native").liveOn and "laddad" or "saknas, ren Lua")
log("laddad (%s), roll %s, sparplats %s, ansluter %s", ioName, tostring(cmdRole), tostring(slot), tostring(join))
doors.init(net, log)
ladders.init(net, log)
questworld.init(net, log)
quests.init(net, log, localPC)
props.init(net, log, localPC, realTime)
props.ioName = ioName
drops.init(net, log, localPC, realTime, props)
local npcFrameAdded = false
local function setRole(r)
    role = r
    grafik.enter()
    bugreport.inWorld = true
    props.isHost = r == "host"
    mods.setRole(r)
    require("modsync").setRole(r)
    power.init(net, log, localPC, realTime, props, console, r == "host", function() return puppet end)
    placed.init(net, log, localPC)
    boat.init(net, log, localPC, realTime, r == "host")
    vehicles.init(net, log, localPC, realTime, boat)
    if not npcFrameAdded then npcFrameAdded = true boat.addFrame(function() timed("nät", pumpNet, true) end) boat.addFrame(function()
        if posReady and realTime() - lastPosSent >= POS_INTERVAL then timed("pos", sendOwnPosition) end
        placePuppet()
        animateFrame()
    end) boat.addFrame(npc.frame) boat.addFrame(require("bear").frame) boat.addFrame(props.frame) boat.addFrame(vehicles.frame) boat.addFrame(power.frame) boat.addFrame(require("deckcarry").frame) boat.addFrame(machines.frame) end
    require("deckcarry").init(log, realTime, boat, props, npc)
    weather.init(net, log, localPC, realTime, props, console, r == "host")
    ocean.init(net, log, localPC, realTime, props, r == "host")
    swarms.init(net, log, localPC, realTime, r == "host", function() return puppet end)
    doors.host = r == "host"
    npc.init(net, log, localPC, realTime, console, r == "host")
    require("bear").init(net, log, localPC, realTime, props, lobby, r == "host", ioName)
    boxes.init(net, log, localPC, realTime, props, r == "host")
    machines.init(net, log, localPC, realTime, props, boxes, r == "host")
    drops.machines = machines
    repair.init(net, log, localPC, realTime, props, boxes)
    terminals.init(net, log, realTime, boxes, props)
    -- Recording (F7) is a test bench tool: only with a role from the command line.
    log("roll: %s", r)
end
grafik.init(log, cmdline)
require("options").init(net, log, ioName)
require("modsync").init(net, log)
lobby.init(net, log, levelName, setRole, ioName)
boat.levelName = levelName
require("modsync").onReady = function() lobby.guestReadyNow() end
require("modsync").onDone = function() pcall(lobby.cancelJoin) end
-- Back on the title screen after a session: the sync stops (a guest role left
-- on would, among other things, stop the swarm spawners in a singleplayer world).
lobby.onLeave = function() role = nil grafik.leave() mods.setRole(nil) require("options").forgetHost() require("modsync").forget() end
lobby.onSendWorld = function() require("bear").peerJoined() props.peerJoined() power.reset() boat.peerJoined() machines.peerJoined() end
-- A boat jump drags every cable on it: they are held still for a moment.
boat.onJump = function() pcall(power.boatJump) end
friends.init(net, log, lobby, ioName)
hostlost.init(log, localPC, lobby)
menu.init(lobby, log, localPC, friends)
death.init(log, localPC, function() return puppet end)
pausemenu.init(log, localPC, lobby)
bugreport.init(log)
reportstate.init(localPC, function() return puppet end, function() return role end, levelName, function() return rttLast end)
prog.init(net, log, localPC, realTime)
inv.init(log, localPC, lobby, ioName, props)
build.init(net, log, realTime, props, console, localPC)
build.peerLocation = function() return puppet and puppet:IsValid() and puppet:K2_GetActorLocation() or nil end
npc.peer = function() return puppet end
npc.friendlyFire = function() return require("options").get("friendlyfire", role == "guest") == 1 end
require("alone").init(log, localPC, function() return role end, function() return puppet end)
npc.boats = boat.list
loading.init(log, localPC, console)
mapicons.init(net, log, realTime)
require("fornet").init(net, lobby, log, localPC)
peerinv.init(net, log, localPC, realTime, boxes, console, function() return puppet end)
boxes.skip = peerinv.isPuppetBox
peerpower.init(net, log, localPC, realTime, function() return puppet end, peerinv, text, console)
lamp.init(net, log, localPC, realTime, console, function() return puppet end)
phone.init(net, log, realTime, function() return role == "host" end)
voice.init(net, log, realTime, localPC)
phone.voice = voice
anim.init(net, log)
anim.seated = function() return vehicles.peerSeated() end
paint.init(net, log, realTime, function() return role == "host" end)
gear.init(net, log, localPC, realTime, function() return puppet end)
-- The character even while driving: from the boat pawn the paint and gear came out
-- empty and the list was sent anew at every turn at the helm (pcall log 2026-11-19).
gear.body = function()
    local p = localPC().Pawn
    if not (p and p:IsValid()) then return p end
    ownBody(p)
    local c = ownCharPath and StaticFindObject(ownCharPath)
    return (c and c:IsValid()) and c or p
end
zap.init(net, log, localPC, realTime)
drone.init(net, log, localPC, realTime)
power.setPuppetSocket(peerpower.socketPath)
ExecuteInGameThread(function() pcall(removeOldPuppet) end)

-- Test bench hook: Mods/CoopSync/test_<role>.lua runs once per (re)load on the
-- game thread with access to the helpers below.
Coop = {
    log = log, net = net, localPC = localPC, console = console,
    puppet = function() return puppet end,
    px = PX,
    -- For timing tests (testbank/motor/mikro.lua).
    sendOwnPosition = sendOwnPosition, placePuppet = placePuppet, refreshDeck = refreshDeck,
    spy = spy,
    props = props,
    drops = drops,
    power = power,
    lobby = lobby,
    death = death,
    boat = boat,
    world = function() return localPC():GetWorld() end,
    boxes = boxes,
    machines = machines,
    repair = repair,
    vehicles = vehicles,
    lamp = lamp,
    phone = phone,
    peerpower = peerpower,
    grafik = grafik,
}
-- Test engine: testbank2.ps1 kör drops io/<role>/cmd.lua into the running game
-- and waits for io/<role>/svar.txt. Runs in the live Lua state instead of
-- reloading the mod, which crashes once global hooks are registered.
local CMD_FILE = "ue4ss/Mods/CoopSync/io/" .. ioName .. "/cmd.lua"
local REPLY_FILE = "ue4ss/Mods/CoopSync/io/" .. ioName .. "/svar.txt"
local cmd = nil
local cmdCheck = 0
function Coop.say(fmt, ...)
    if not cmd then return end
    local line = select("#", ...) > 0 and string.format(fmt, ...) or tostring(fmt)
    cmd.out[#cmd.out + 1] = line
    log("kör: %s", line)
end
function Coop.done(err)
    if not cmd then return end
    cmd.out[#cmd.out + 1] = err and ("KLAR fel: " .. tostring(err)) or "KLAR ok"
    local tmp = REPLY_FILE .. ".tmp"
    local f = io.open(tmp, "w")
    if f then
        f:write(table.concat(cmd.out, "\n"), "\n")
        f:close()
        os.remove(REPLY_FILE)
        os.rename(tmp, REPLY_FILE)
    end
    cmd = nil
end
function Coop.wait(ms)
    if cmd then cmd.waiting, cmd.deadline = true, os.clock() + (ms or 120000) / 1000 end
end
function Coop.after(ms, fn)
    local token = cmd
    ExecuteInGameThreadWithDelay(ms, function()
        if cmd ~= token then return end
        local ok, err = pcall(fn)
        if not ok then Coop.done(err) end
    end)
end
local function pollCommand()
    if cmd then
        if cmd.waiting and os.clock() > cmd.deadline then Coop.done("tidsgräns") end
        return
    end
    local f = io.open(CMD_FILE, "r")
    if not f then return end
    local src = f:read("a")
    f:close()
    os.remove(CMD_FILE)
    cmd = { out = {} }
    local chunk, err = load(src, "=cmd")
    local ok, res = false, err
    if chunk then ok, res = pcall(chunk) end
    if not ok then Coop.done(res)
    elseif cmd and not cmd.waiting then
        if res ~= nil then Coop.say("retur: %s", tostring(res)) end
        Coop.done()
    end
end

ExecuteInGameThreadWithDelay(3000, function()
    local path = "ue4ss/Mods/CoopSync/test_" .. ioName .. ".lua"
    local f = io.open(path, "r")
    if not f then return end
    f:close()
    local ok, err = pcall(dofile, path)
    log("test_%s.lua: %s", ioName, ok and "ok" or tostring(err))
end)

local tickErrors = 0
-- The whole loop runs on the game thread: LoopAsync touched the Lua state from
-- its own thread while game-thread hooks ran in it, and the Lua GC crashed.
local tickCost = { at = os.time(), n = 0, sum = 0, max = 0 }
LoopInGameThreadWithDelay(50, function()
    cmdCheck = cmdCheck + 1
    if cmdCheck >= 10 then
        cmdCheck = 0
        local okc, errc = pcall(pollCommand)
        if not okc then log("kör-fel: %s", tostring(errc)) cmd = nil end
    end
    local c0 = os.clock()
    local ok, err = pcall(tick)
    local ms = (os.clock() - c0) * 1000
    tickCost.n, tickCost.sum = tickCost.n + 1, tickCost.sum + ms
    if ms > tickCost.max then tickCost.max = ms end
    if os.time() - tickCost.at >= 5 then
        local parts = {}
        for name, e in pairs(sectionCost) do
            if e.sum / tickCost.n > 0.3 or e.max > 5 then parts[#parts + 1] = string.format("%s %.1f/%.0f", name, e.sum / tickCost.n, e.max) end
        end
        sectionCost = {}
        log("diagnos: modens tick %.1f ms snitt, %.1f ms max (%d tick) %s", tickCost.sum / tickCost.n, tickCost.max, tickCost.n, table.concat(parts, ", "))
        local okL, slowFinds = pcall(require("native").lookupReport)
        if okL and slowFinds then log("diagnos: långsamma uppslag: %s", slowFinds) end
        tickCost = { at = os.time(), n = 0, sum = 0, max = 0 }
        if os.time() - hookLogAt >= 60 then
            local list = {}
            for name, n in pairs(hookCalls) do list[#list + 1] = { name = name, n = n } end
            table.sort(list, function(a, b) return a.n > b.n end)
            local top = {}
            for i = 1, math.min(8, #list) do top[i] = string.format("%s %d", list[i].name, list[i].n) end
            if #top > 0 then log("diagnos: krokar senaste %d s: %s", os.time() - hookLogAt, table.concat(top, ", ")) end
            hookCalls, hookLogAt = {}, os.time()
        end
    end
    if not ok then
        tickErrors = tickErrors + 1
        if tickErrors <= 5 or tickErrors % 1000 == 0 then log("tick-fel #%d: %s", tickErrors, tostring(err)) end
    end
end)

if not cmdRole then lobby.startCoopnet() end
lobby.fromCommandLine(cmdRole, slot, join, hostWorld)
