--[[
  MyLooper bridge
  ---------------
  Links the iPad web UI (served by REAPER's web interface) with the MyLooper JSFX.

    iPad  --HTTP-->  REAPER web server  --ExtState "MyLooper/cmd"-->  this script
    this script  --gmem "MyLooper"-->  MyLooper.jsfx (one per track)
    MyLooper.jsfx  --gmem-->  this script  --ExtState "MyLooper/state" (JSON)-->  iPad

  - Every track that contains a MyLooper JSFX becomes a "looper"; IDs 1..16 follow
    track order (this is also the swipe order on the iPad).
  - Run it once per session (Actions > Load ReaScript), or add it to __startup.lua.
  - Memories: 8 slots saved in <project folder>/MyLooper/mem<N>/ as one float WAV per
    section + mem.txt (tempo, lengths, volume/pan/mute). Audio goes through gmem
    (XF area) in chunks, see the header of MyLooper.jsfx.
]]

local NS            = "MyLooper"   -- gmem namespace (must match the JSFX)
local EXT           = "MyLooper"   -- ExtState section (must match the web app)
local MAX_LOOPERS   = 16
local AUTO_TRANSPORT = true        -- start REAPER playback when a rec/play command arrives
local SCAN_EVERY    = 1.0          -- seconds between track scans
local PROTO         = 15            -- must match MyLooper.jsfx (gmem +11) and the web app

-- Drum machine: the "Drum" button on the iPad mutes / unmutes these tracks at the end of
-- the bar, so the machine keeps running on the MIDI clock and comes back perfectly in sync.
local DRUM_NAME     = "drum"       -- any track whose name contains this (case insensitive)
local DRUM_TRACKS   = { 4, 5 }     -- fallback if no track name matches: track numbers (1-based)
local DRUM_GRACE    = 0.15         -- as in the JSFX: a press just after the bar line still counts
-- Pattern changes go to the drum machine as SysEx on its MIDI output (IK UNO Drum:
-- F0 00 21 1A 02 02 35 00 <pattern> F7, the same port REAPER already sends the clock to)
local UNO_NAME      = "uno"        -- MIDI output whose name contains this (case insensitive)
local GATE_FX       = { "JS:MyLooper/MyLooper_gate.jsfx", "JS:MyLooper/MyLooper_gate", "GL-8 Gate", "MyLooper Gate" }

reaper.gmem_attach(NS)

local loopers   = {}
local lastScan  = -1
local lastSess  = ""
local lastSeq   = 0
local tick      = 0
local hbSeen    = {}   -- id -> {hb, time}
local drums     = { tracks = {}, mute = 0, want = -1, target = nil }

---------------------------------------------------------------- helpers
-- No backslashes ever reach the JSON (REAPER's web API escapes them in ExtState
-- values), so quotes become apostrophes and control chars become spaces.
local function jsonStr(s)
  s = s:gsub('"', "'"):gsub('\\', '/'):gsub('%c', ' ')
  return '"' .. s .. '"'
end

local function num(v)
  if v ~= v or v == math.huge or v == -math.huge then return "0" end
  if v == math.floor(v) then return string.format("%d", math.floor(v)) end
  return string.format("%.4f", v)
end

local function trackColor(tr)
  local c = reaper.GetTrackColor(tr)
  if c == 0 then return "" end
  local r, g, b = reaper.ColorFromNative(c)
  return string.format("#%02x%02x%02x", r, g, b)
end

---------------------------------------------------------------- scanning
local function scan()
  local list = {}
  for t = 0, reaper.CountTracks(0) - 1 do
    local tr = reaper.GetTrack(0, t)
    for f = 0, reaper.TrackFX_GetCount(tr) - 1 do
      local _, fxname = reaper.TrackFX_GetFXName(tr, f, "")
      local low = fxname:lower()
      -- the JSFX is "GL-8" (it was "MyLooper"; the file is still MyLooper.jsfx); only JS, so a
      -- GL-8 VST3 on the same track is not taken for it
      local isGate = low:find("gl-8 gate", 1, true) or low:find("mylooper gate", 1, true) or low:find("mylooper_gate", 1, true)
      local okT, typ = false, nil
      if reaper.TrackFX_GetNamedConfigParm then okT, typ = reaper.TrackFX_GetNamedConfigParm(tr, f, "fx_type") end   -- REAPER 6.37+
      local isJS = (okT and typ == "JS") or (not okT and low:find("^js") ~= nil)
      local isLooper = isJS and (low:find("gl-8", 1, true) or low:find("mylooper", 1, true))
      if isLooper and not isGate and #list < MAX_LOOPERS then
        list[#list + 1] = { track = tr, fx = f }
        break -- one looper per track
      end
    end
  end

  for i, l in ipairs(list) do
    l.id = i
    local cur = reaper.TrackFX_GetParam(l.track, l.fx, 0) -- slider1 = Looper ID
    if math.floor(cur + 0.5) ~= i then
      reaper.TrackFX_SetParam(l.track, l.fx, 0, i)
    end
    local _, name = reaper.GetSetMediaTrackInfo_String(l.track, "P_NAME", "", false)
    if name == "" then
      name = "Traccia " .. math.floor(reaper.GetMediaTrackInfo_Value(l.track, "IP_TRACKNUMBER"))
    end
    l.name  = name
    l.color = trackColor(l.track)
  end
  loopers = list
end

---------------------------------------------------------------- commands
local function push(id, code, arg)
  local gb = id * 1024
  local w  = reaper.gmem_read(gb + 512)
  local k  = (math.floor(w) % 64) * 4
  reaper.gmem_write(gb + 520 + k, code)
  reaper.gmem_write(gb + 521 + k, arg)
  reaper.gmem_write(gb + 512, w + 1)   -- publish last
end

---------------------------------------------------------------- master FX
-- "Generale" in the FX mixer and in the scaletta: a DJ filter + 3 band kill on top of the
-- FX of every track (it does not move them). It lives in every MyLooper.jsfx (they all get
-- the same commands: 32 with target 9, 27 with 10), so its transitions run on the beat.
local function hasMaster(id) return reaper.gmem_read(id * 1024 + 174) == 1 end
-- 32 = filter / EQ transition: t + 16 * (kind + 4 * (val + 256 * (dur4 + 1024 * beat4)))
local function masterSet(kind, val)
  for _, l in ipairs(loopers) do push(l.id, 32, 9 + 16 * (kind + 4 * math.max(0, math.min(200, val)))) end
end

local function isPlaying()
  return (reaper.GetPlayState() & 1) == 1
end

---------------------------------------------------------------- volumes
-- The "Volumi" page of the mixer: REAPER's own track faders (the whole instrument: what
-- you play live and its loops), the master for "Generale", and the drum machine tracks.
local function okTrack(tr) return tr and (not reaper.ValidatePtr or reaper.ValidatePtr(tr, "MediaTrack*")) end
local function looperTrack(id)
  for _, l in ipairs(loopers) do if l.id == id and okTrack(l.track) then return l.track end end
end
local function volState()
  local parts, dparts = {}, {}
  for _, l in ipairs(loopers) do
    if okTrack(l.track) then
      parts[#parts + 1] = string.format('{"id":%d,"g":%s,"m":%d}', l.id,
        num(reaper.GetMediaTrackInfo_Value(l.track, "D_VOL")),
        reaper.GetMediaTrackInfo_Value(l.track, "B_MUTE") >= 0.5 and 1 or 0)
    end
  end
  for i, tr in ipairs(drums.tracks) do
    if okTrack(tr) then
      local _, n = reaper.GetSetMediaTrackInfo_String(tr, "P_NAME", "", false)
      dparts[#dparts + 1] = string.format('{"i":%d,"name":%s,"g":%s}', i, jsonStr(n ~= "" and n or ("Drum " .. i)),
        num(reaper.GetMediaTrackInfo_Value(tr, "D_VOL")))
    end
  end
  local m = reaper.GetMasterTrack(0)
  return string.format('{"m":%s,"l":[%s],"d":[%s]}', num(reaper.GetMediaTrackInfo_Value(m, "D_VOL")),
    table.concat(parts, ","), table.concat(dparts, ","))
end

---------------------------------------------------------------- transport + tempo
-- The drum machine follows REAPER's MIDI clock by COUNTING its ticks: it does not know
-- where the bar is. So:
-- 1. play always starts on a bar line, or the machine starts its pattern mid bar;
-- 2. a tempo change while playing becomes a tempo marker on a bar line. Without it REAPER
--    keeps the time and moves the beats under it: the click and the loops jump to the new
--    grid, the machine (counting ticks) does not, and from there on it is off.
--    The markers only live while it plays: when the transport stops they are removed and
--    the tempo you were playing at becomes the project tempo.
local tempoLive = { added = false, cur = nil, wasPlaying = false }

local function playFromBar()
  if isPlaying() then return end
  local pos = reaper.GetCursorPosition()
  local _, measures = reaper.TimeMap2_timeToBeats(0, pos)
  local t0 = reaper.TimeMap2_beatsToTime(0, 0, measures)
  if pos - t0 > 0.001 then reaper.SetEditCurPos(t0, false, false) end
  reaper.OnPlayButton()
end

-- atQN: the bar it has to happen on (quarter notes from the start), nil = the next bar
local function setTempo(bpm, atQN)
  if not bpm or bpm <= 0 then return end
  if not isPlaying() then reaper.SetCurrentBPM(0, bpm, false) return end
  if reaper.CountTempoTimeSigMarkers(0) > 0 and not tempoLive.added then
    reaper.SetCurrentBPM(0, bpm, false)       -- the project has its own tempo map: leave it alone
    return
  end
  local t
  if atQN then
    t = reaper.TimeMap2_beatsToTime(0, atQN)
  else
    local _, measures = reaper.TimeMap2_timeToBeats(0, reaper.GetPlayPosition())
    t = reaper.TimeMap2_beatsToTime(0, 0, measures + 1)
  end
  local idx = -1                               -- already a marker there? change that one
  for i = 0, reaper.CountTempoTimeSigMarkers(0) - 1 do
    local _, tp = reaper.GetTempoTimeSigMarker(0, i)
    if math.abs(tp - t) < 0.001 then idx = i break end
  end
  reaper.SetTempoTimeSigMarker(0, idx, t, -1, -1, bpm, 0, 0, false)
  reaper.UpdateTimeline()
  tempoLive.added = true
  tempoLive.cur = tempoLive.cur or reaper.Master_GetTempo()
end

local function runTempo()
  local playing = isPlaying()
  if playing and tempoLive.added then
    tempoLive.cur = reaper.TimeMap_GetDividedBpmAtTime(reaper.GetPlayPosition())
  end
  if tempoLive.wasPlaying and not playing and tempoLive.added then
    local bpm = tempoLive.cur
    for i = reaper.CountTempoTimeSigMarkers(0) - 1, 0, -1 do reaper.DeleteTempoTimeSigMarker(0, i) end
    tempoLive.added, tempoLive.cur = false, nil
    if bpm and bpm > 0 then reaper.SetCurrentBPM(0, bpm, false) end
    reaper.UpdateTimeline()
  end
  tempoLive.wasPlaying = playing
end

---------------------------------------------------------------- drum machine
-- The machine follows REAPER's MIDI clock, so it can't be "paused" on its own without
-- losing the sync: instead its tracks are muted at the end of the bar. It keeps turning,
-- and when it comes back it is exactly where the loops expect it.
local function scanDrums()
  local list = {}
  for t = 0, reaper.CountTracks(0) - 1 do
    local tr = reaper.GetTrack(0, t)
    local _, name = reaper.GetSetMediaTrackInfo_String(tr, "P_NAME", "", false)
    if name ~= "" and name:lower():find(DRUM_NAME, 1, true) then list[#list + 1] = tr end
  end
  if #list == 0 then
    for _, n in ipairs(DRUM_TRACKS) do
      local tr = reaper.GetTrack(0, n - 1)
      if tr then list[#list + 1] = tr end
    end
  end
  drums.tracks = list
  -- follow the real state, so muting from REAPER keeps the iPad in sync
  -- "Drum" off = every drum track muted (each one can also be switched on its own)
  if list[1] then
    local all = true
    for _, tr in ipairs(list) do
      if reaper.GetMediaTrackInfo_Value(tr, "B_MUTE") < 0.5 then all = false end
    end
    drums.mute = all and 1 or 0
  end
end

-- each drum track is a machine of its own (id = its place among the drum tracks, 1 = the
-- first): on / off at the end of the bar, from the page and from its row in the scaletta
local mach = {}                 -- [id] = { want = -1 | 0 on | 1 off, target = measure }

local function setDrums(v)
  for _, tr in ipairs(drums.tracks) do
    reaper.SetMediaTrackInfo_Value(tr, "B_MUTE", v)
  end
  drums.mute   = v >= 0.5 and 1 or 0
  drums.want   = -1
  drums.target = nil
  mach = {}
end

-- current measure index + how far we are into it (seconds)
local function measureAt(pos)
  local _, measures = reaper.TimeMap2_timeToBeats(0, pos)
  local mstart = reaper.TimeMap2_beatsToTime(0, 0, measures)
  return measures, pos - mstart
end

local function toggleDrums()
  if #drums.tracks == 0 then return end
  if drums.want >= 0 then drums.want = -1; drums.target = nil; return end  -- a second press cancels
  local want = drums.mute == 1 and 0 or 1
  if not isPlaying() then setDrums(want) return end
  local m, into = measureAt(reaper.GetPlayPosition())
  if into < DRUM_GRACE then setDrums(want) return end                     -- pressed just after the bar line
  drums.want   = want
  drums.target = m + 1
end

local function machMuted(id)
  local tr = drums.tracks[id]
  return tr and reaper.GetMediaTrackInfo_Value(tr, "B_MUTE") >= 0.5
end
local function machSet(id, v)                  -- v: 1 = off (muted), 0 = on
  local tr = drums.tracks[id]
  if not tr then return end
  reaper.SetMediaTrackInfo_Value(tr, "B_MUTE", v)
  mach[id] = nil
  local all = true
  for _, t in ipairs(drums.tracks) do if reaper.GetMediaTrackInfo_Value(t, "B_MUTE") < 0.5 then all = false end end
  drums.mute = all and 1 or 0
end
-- mode: 0 off, 1 on, 2 switch (a second switch before the bar cancels)
local function machOnOff(id, mode)
  local tr = drums.tracks[id]
  if not tr then return end
  local m = mach[id]
  if mode == 2 and m then mach[id] = nil return end
  local want
  if mode == 2 then want = machMuted(id) and 0 or 1 else want = (mode == 1) and 0 or 1 end
  if (want == 1) == machMuted(id) then mach[id] = nil return end    -- already like that
  if not isPlaying() then machSet(id, want) return end
  local meas, into = measureAt(reaper.GetPlayPosition())
  if into < DRUM_GRACE then machSet(id, want) return end            -- just after the bar line
  mach[id] = { want = want, target = meas + 1 }
end

-- every drum track to v (1 = off, 0 = on), at the end of the bar: what "Ferma / Fai partire la
-- drum" of the scaletta means, whatever each machine is doing now
local function drumsTo(v)
  if #drums.tracks == 0 then return end
  local done = true
  for _, tr in ipairs(drums.tracks) do
    if (reaper.GetMediaTrackInfo_Value(tr, "B_MUTE") >= 0.5 and 1 or 0) ~= v then done = false end
  end
  if done then drums.want = -1; drums.target = nil; mach = {} return end
  if not isPlaying() then setDrums(v) return end
  local meas, into = measureAt(reaper.GetPlayPosition())
  if into < DRUM_GRACE then setDrums(v) return end
  drums.want, drums.target = v, meas + 1
end

local function runDrums()
  if next(mach) then
    local meas = isPlaying() and measureAt(reaper.GetPlayPosition()) or nil
    for id, m in pairs(mach) do
      if not meas or meas >= (m.target or meas) then machSet(id, m.want) end
    end
  end
  if drums.want < 0 then return end
  if not isPlaying() then setDrums(drums.want) return end
  local m = measureAt(reaper.GetPlayPosition())
  if m >= (drums.target or m) then setDrums(drums.want) end
end


---------------------------------------------------------------- drum machine: pattern
-- Settings from the iPad, kept by REAPER between sessions:
--   uno_ofs  0 = byte sent = pattern number, 1 = pattern number - 1
--   uno_lead how early the change is sent, in eighths (0 = on the bar line): useful if
--            the machine waits for the end of its pattern before switching
local uno = { dev = -1, name = "", last = 0, sent = 0, err = "" }

local function unoSetting(key, def)
  local v = tonumber(reaper.GetExtState(EXT, key))
  return v or def
end

local function scanUno()
  uno.dev, uno.name = -1, ""
  if not reaper.GetNumMIDIOutputs then return end
  for i = 0, reaper.GetNumMIDIOutputs() - 1 do
    local ok, name = reaper.GetMIDIOutputName(i, "")
    if ok and name and name:lower():find(UNO_NAME, 1, true) then
      uno.dev, uno.name = i, name
      return
    end
  end
end

local sendPattern   -- below, after the gate (it can go through it)

---------------------------------------------------------------- drum machine: stacchi
-- A stacco on the drum needs to be sample accurate, so it is done by MyLooper_gate.jsfx
-- on the drum tracks (the bridge muting the tracks would be ~30 ms late). The gate reads
-- up to 4 windows from gmem 66..73 and beats 64.
local GATE = 64
local gateSeen = { hb = -1, time = -100 }

local function gateAlive(now)
  local hb = reaper.gmem_read(GATE)
  if hb ~= gateSeen.hb then gateSeen.hb, gateSeen.time = hb, now end
  return now - gateSeen.time < 1.0
end

local function hasGate(tr)
  for f = 0, reaper.TrackFX_GetCount(tr) - 1 do
    local _, n = reaper.TrackFX_GetFXName(tr, f, "")
    n = n:lower()
    if n:find("gl-8 gate", 1, true) or n:find("mylooper gate", 1, true) or n:find("mylooper_gate", 1, true) then return true end
  end
  return false
end

local function ensureGate()
  if not reaper.TrackFX_AddByName then return end
  for _, tr in ipairs(drums.tracks) do
    if not hasGate(tr) then
      for _, name in ipairs(GATE_FX) do
        if reaper.TrackFX_AddByName(tr, name, false, -1) >= 0 then break end   -- -1 = add a new one
      end
    end
  end
end

local function gateWindow(a, b)
  local now = 0
  local _, _, _, fb = reaper.TimeMap2_timeToBeats(0, reaper.GetPlayPosition())
  now = fb or 0
  local best, bestEnd = 0, math.huge
  for k = 0, 3 do
    local e = reaper.gmem_read(GATE + 3 + 2 * k)
    if e <= now then best = k break end                     -- free
    if e < bestEnd then best, bestEnd = k, e end            -- all busy: the one ending first
  end
  reaper.gmem_write(GATE + 3 + 2 * best, 0)                 -- end last: never half written
  reaper.gmem_write(GATE + 2 + 2 * best, a)
  reaper.gmem_write(GATE + 3 + 2 * best, b)
end

local function gateClear()
  for k = 0, 3 do reaper.gmem_write(GATE + 3 + 2 * k, 0) end
end

---------------------------------------------------------------- drum machine: resync
-- If REAPER hiccups (an audio dropout), the machine can lose MIDI clock ticks and end up
-- off the bar. A resync sends Stop + Start to it half a clock tick before a bar line
-- (MyLooper_gate.jsfx does it, sample accurate, through the MIDI output of the first drum
-- track), so it restarts its pattern exactly on the 1. On a multiple of the pattern length,
-- counted from the start of the project. Automatic after every dropout REAPER reports,
-- or by hand (long press on Drum).
--   drum_sync_auto  1 = after a dropout, 0 = only by hand (default: the UNO has to be tried first)
--   drum_patlen     length of the machine's pattern in bars (1, 2, 4, 8)
local sync = { beat = 0, bar = 0, seq = 0, n = 0, miss = 0, xruns = 0, lastX = nil, prepared = {} }

local function syncSetting(key, def)
  local v = tonumber(reaper.GetExtState(EXT, key))
  return v or def
end

-- gate on the drum tracks + MIDI output of the first one to the machine (only if it had none)
local function prepareDrumSync(force)
  local tr = drums.tracks[1]
  if not tr then return end
  local key = tostring(tr)
  if sync.prepared[key] and not force then return end
  sync.prepared[key] = true
  ensureGate()
  if uno.dev < 0 then scanUno() end
  if uno.dev >= 0 and reaper.GetMediaTrackInfo_Value(tr, "I_MIDIHWOUT") < 0 then
    reaper.SetMediaTrackInfo_Value(tr, "I_MIDIHWOUT", uno.dev * 32)   -- device, all channels
  end
end

local function midiOutOk()
  local tr = drums.tracks[1]
  return tr and reaper.GetMediaTrackInfo_Value(tr, "I_MIDIHWOUT") >= 0
end

-- An older version pointed the drum track's MIDI output to the machine on its own, before
-- anyone asked for a resync: undo that, until the resync is used by hand at least once.
local cleanedMidiOut = false
local function cleanDrumMidiOut()
  if cleanedMidiOut or reaper.GetExtState(EXT, "drum_sync_used") == "1" then return end
  local tr = drums.tracks[1]
  if not tr or uno.dev < 0 then return end
  cleanedMidiOut = true
  if reaper.GetMediaTrackInfo_Value(tr, "I_MIDIHWOUT") == uno.dev * 32 then
    reaper.SetMediaTrackInfo_Value(tr, "I_MIDIHWOUT", -1)
  end
end

-- Pattern change. Two ways to the machine:
--  SendMIDIMessageToHardware, straight to its MIDI output (needs REAPER 7). The route through
--  the gate's track MIDI output was tried in the rehearsal room and did not reach the UNO
--  (a Program Change sent that way did nothing, the same one sent directly worked).
-- beat: when it has to arrive (quarter notes), nil = now.
local function gateMidiReady() return false end   -- the gate route does not reach the UNO

local sxSeq = 0
sendPattern = function(n, beat)
  n = math.floor(n or 0)
  if n < 1 or n > 100 then return end
  if uno.dev < 0 then scanUno() end
  if uno.dev < 0 then uno.err = "UNO Drum non trovata tra le uscite MIDI" return end
  if not reaper.SendMIDIMessageToHardware then
    -- REAPER 6.x: the gate route was tried and does not reach the UNO
    uno.err = "Per il cambio pattern serve REAPER 7 (la 6 non manda SysEx all'hardware)"
    return
  end
  local b = math.max(0, math.min(127, n - unoSetting("uno_ofs", 0)))
  reaper.SendMIDIMessageToHardware(uno.dev,
    string.char(0xF0, 0x00, 0x21, 0x1A, 0x02, 0x02, 0x35, 0x00, b, 0xF7))
  uno.route = "api"
  uno.last, uno.sent, uno.err = n, uno.sent + 1, ""
end

-- A drum machine's own pattern (its row in the scaletta, Suoni, "Vai adesso"):
--  - a plug-in on the drum track with a parameter called "Pattern" (PASSO-16: P1..P8): the
--    bridge sets it, the plug-in switches at the end of its loop
--  - the first drum track without one = the UNO: SysEx, as the Generale pattern
local machLast = {}     -- [id] = last pattern sent
local machWrite = {}    -- [id] = { tr, fx, param, value }: the second write (see machPattern)
local machCache = {}    -- [id] = { at, tr, fx, p }: the search, again every 2 s
local function machParam(id)
  local tr = drums.tracks[id]
  if not tr or not reaper.TrackFX_GetCount then return nil end
  local now = reaper.time_precise()
  local c = machCache[id]
  if c and c.tr == tr and now - c.at < 2 then
    if c.fx then return tr, c.fx, c.p end
    return nil
  end
  c = { at = now, tr = tr }
  machCache[id] = c
  for fx = 0, reaper.TrackFX_GetCount(tr) - 1 do
    for p = 0, reaper.TrackFX_GetNumParams(tr, fx) - 1 do
      local _, name = reaper.TrackFX_GetParamName(tr, fx, p, "")
      if name == "Pattern" then c.fx, c.p = fx, p; return tr, fx, p end
    end
  end
  return nil
end
local function machPatCount(id)
  if machParam(id) then return 8 end
  if id == 1 and uno.dev >= 0 then return 100 end
  return 0
end
local function machPattern(id, n)
  local tr, fx, p = machParam(id)
  if tr then
    n = math.max(1, math.min(8, n))
    local v = (n - 1) / 7
    -- set another value first and this one right after (next run): the plug-in switches even if
    -- the parameter was already on it (the knob or its page may have changed the pattern since)
    reaper.TrackFX_SetParamNormalized(tr, fx, p, n == 1 and 1 / 7 or (n - 2) / 7)
    machWrite[id] = { tr = tr, fx = fx, param = p, value = v }
    machLast[id] = n
  elseif id == 1 then
    sendPattern(n)
    machLast[id] = n
  end
end
-- A drum machine's bank (PASSO-16: its "Banca" parameter, 0 = Interna, then its bank folders):
-- the bridge sets it, PASSO-16 reads the bank in the background and puts it in at the end of its
-- loop. The names come from the plug-in (the parameter's value shown as text).
local BANK_STEPS = 63
local bankCache = {}    -- [id] = { at, tr, fx, p }: the "Banca" parameter, again every 2 s
local bankNames = {}    -- [id] = { at, list }: its banks, again every 3 s
local function machBankParam(id)
  local tr = drums.tracks[id]
  if not tr or not reaper.TrackFX_GetCount then return nil end
  local now = reaper.time_precise()
  local c = bankCache[id]
  if c and c.tr == tr and now - c.at < 2 then
    if c.fx then return tr, c.fx, c.p end
    return nil
  end
  c = { at = now, tr = tr }
  bankCache[id] = c
  for fx = 0, reaper.TrackFX_GetCount(tr) - 1 do
    for p = 0, reaper.TrackFX_GetNumParams(tr, fx) - 1 do
      local _, name = reaper.TrackFX_GetParamName(tr, fx, p, "")
      if name == "Banca" then c.fx, c.p = fx, p; return tr, fx, p end
    end
  end
  return nil
end
local function machBanks(id)
  local tr, fx, p = machBankParam(id)
  if not tr or not reaper.TrackFX_FormatParamValueNormalized then return nil end
  local now = reaper.time_precise()
  local c = bankNames[id]
  if c and now - c.at < 3 then return c.list end
  local list = {}
  for i = 0, BANK_STEPS do
    local ok, name = reaper.TrackFX_FormatParamValueNormalized(tr, fx, p, i / BANK_STEPS, "")
    if not ok or name == "" or name == "\226\128\148" or name == "-" then break end   -- "—" = past the last one
    list[#list + 1] = name
  end
  bankNames[id] = { at = now, list = list }
  return list
end
local function machBankCur(id)
  local tr, fx, p = machBankParam(id)
  if not tr then return -1 end
  return math.floor(reaper.TrackFX_GetParamNormalized(tr, fx, p) * BANK_STEPS + 0.5)
end
local function machBank(id, n)
  local tr, fx, p = machBankParam(id)
  if not tr then return end
  n = math.max(0, math.min(BANK_STEPS, math.floor(n or 0)))
  reaper.TrackFX_SetParamNormalized(tr, fx, p, n / BANK_STEPS)
end

local function runMachWrites()
  for id, w in pairs(machWrite) do
    reaper.TrackFX_SetParamNormalized(w.tr, w.fx, w.param, w.value)
    machWrite[id] = nil
  end
end

local function machinesJson()
  local parts = {}
  for id, tr in ipairs(drums.tracks) do
    local _, n = reaper.GetSetMediaTrackInfo_String(tr, "P_NAME", "", false)
    local m = mach[id]
    local banks, bankJson = machBanks(id), ""
    if banks then
      local q = {}
      for i, b in ipairs(banks) do q[i] = jsonStr(b) end
      bankJson = string.format(',"banks":[%s],"bank":%d', table.concat(q, ","), machBankCur(id))
    end
    parts[#parts + 1] = string.format('{"id":%d,"name":%s,"mute":%d,"pend":%d,"gates":1,"pat":%d,"last":%d%s}', id,
      jsonStr(n ~= "" and n or ("Drum " .. id)), machMuted(id) and 1 or 0, m and m.want or -1,
      machPatCount(id), machLast[id] or 0, bankJson)
  end
  return "[" .. table.concat(parts, ",") .. "]"
end

local function requestResync()
  if #drums.tracks == 0 or not isPlaying() then return end
  reaper.SetExtState(EXT, "drum_sync_used", "1", true)
  prepareDrumSync(true)
  local len = math.max(1, math.floor(syncSetting("drum_patlen", 1)))
  local pos = reaper.GetPlayPosition()
  local _, measures = reaper.TimeMap2_timeToBeats(0, pos)
  local _, _, cml, nowFull = reaper.TimeMap2_timeToBeats(0, pos)
  local barLen = (cml and cml > 0) and cml or 4
  local m = measures + 1
  for _ = 1, 64 do
    local t = reaper.TimeMap2_beatsToTime(0, 0, m)
    local _, _, _, fb = reaper.TimeMap2_timeToBeats(0, t)
    if m % len == 0 and fb - nowFull >= barLen * 0.25 then
      sync.seq = (math.floor(reaper.time_precise() * 1000) % 1000000) + 1
      sync.beat, sync.bar = fb, m + 1
      reaper.gmem_write(GATE + 10, 0)
      reaper.gmem_write(GATE + 11, sync.seq)
      reaper.gmem_write(GATE + 10, fb)      -- beat last: never half written
      return
    end
    m = m + 1
  end
end

local function runSync()
  -- a dropout reported by REAPER? (audio or media xrun)
  if reaper.GetUnderrunTime then
    local a, md = reaper.GetUnderrunTime()
    local key = tostring(a) .. ":" .. tostring(md)
    if sync.lastX and key ~= sync.lastX and isPlaying() then
      sync.xruns = sync.xruns + 1
      if syncSetting("drum_sync_auto", 0) == 1 and sync.beat == 0 and drums.mute == 0 then requestResync() end
    end
    sync.lastX = key
  end
  if sync.beat > 0 then
    local _, _, _, fb = reaper.TimeMap2_timeToBeats(0, reaper.GetPlayPosition())
    if not isPlaying() then
      sync.beat, sync.bar = 0, 0
      reaper.gmem_write(GATE + 10, 0)
    elseif (fb or 0) > sync.beat + 0.5 then
      if reaper.gmem_read(GATE + 12) == sync.seq then sync.n = sync.n + 1 else sync.miss = sync.miss + 1 end
      sync.beat, sync.bar = 0, 0
      reaper.gmem_write(GATE + 10, 0)
    end
  end
end

---------------------------------------------------------------- synth: sounds
-- The sounds of the synth (Splice INSTRUMENT / LABS) are REAPER presets of the plugin:
-- "Salva suono" on the iPad copies the current state of the plugin into REAPER's preset
-- file (the same format REAPER writes: hex of the state + 1 byte checksum = sum of the
-- bytes), with the instrument name read from the state itself. Changing sound is then
-- TrackFX_SetPreset: only that plugin changes, the looper on the same track is untouched.
-- Every sound gets a stable id (kept in Scripts/MyLooper/suoni.txt), used by the scaletta.
local SYNTH_TRACK   = "synth"      -- track whose name contains this (case insensitive)
local SYNTH_FX      = { "splice instrument", "labs" }   -- which plugin on it, in this order

local synth = { track = nil, fx = -1, fxname = "", file = "", list = {}, cur = "", msg = "",
                listAt = -100, ids = nil }

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local B64I = {}
for i = 1, 64 do B64I[B64:byte(i)] = i - 1 end
local function b64decode(s)
  local out, n, bits = {}, 0, 0
  for i = 1, #s do
    local v = B64I[s:byte(i)]
    if v then
      bits = bits * 64 + v
      n = n + 6
      if n >= 8 then
        n = n - 8
        local b = math.floor(bits / 2 ^ n) % 256
        out[#out + 1] = string.char(b)
        bits = bits % (2 ^ n)
      end
    end
  end
  return table.concat(out)
end

local function presetFileFor(fxname)
  -- "VST3i: Splice INSTRUMENT (Splice)" -> presets/vst3-Splice INSTRUMENT.ini
  local kind, rest = fxname:match("^(%w+)i?:%s*(.-)$")
  if not kind then return "" end
  kind = kind:lower():gsub("i$", "")
  rest = rest:gsub("%s*%b()%s*$", "")
  return reaper.GetResourcePath() .. "/presets/" .. kind .. "-" .. rest .. ".ini"
end

local function scanSynth()
  synth.track, synth.fx = nil, -1
  for t = 0, reaper.CountTracks(0) - 1 do
    local tr = reaper.GetTrack(0, t)
    local _, name = reaper.GetSetMediaTrackInfo_String(tr, "P_NAME", "", false)
    if name:lower():find(SYNTH_TRACK, 1, true) then
      for _, want in ipairs(SYNTH_FX) do
        for f = 0, reaper.TrackFX_GetCount(tr) - 1 do
          local _, fxn = reaper.TrackFX_GetFXName(tr, f, "")
          if fxn:lower():find(want, 1, true) then
            synth.track, synth.fx, synth.fxname = tr, f, fxn
            synth.file = presetFileFor(fxn)
            return
          end
        end
      end
    end
  end
end

-- the preset file: { general = {lines}, presets = { {name, data, len} } }
local function readPresets(path)
  local pf = { general = {}, presets = {} }
  local f = io.open(path, "rb")
  if not f then return pf end
  local cur = nil
  for line in f:lines() do
    line = line:gsub("\r$", "")
    local sec = line:match("^%[(.-)%]$")
    if sec then
      if sec:match("^Preset%d+$") then cur = {}; pf.presets[#pf.presets + 1] = cur else cur = nil end
    elseif line ~= "" then
      local k, v = line:match("^([^=]+)=(.*)$")
      if k then
        if cur then cur[k] = v
        elseif k ~= "NbPresets" then pf.general[#pf.general + 1] = line end
      end
    end
  end
  f:close()
  return pf
end

local function writePresets(path, pf)
  local out = { "[General]" }
  for _, l in ipairs(pf.general) do out[#out + 1] = l end
  out[#out + 1] = "NbPresets=" .. #pf.presets
  out[#out + 1] = ""
  for i, p in ipairs(pf.presets) do
    out[#out + 1] = "[Preset" .. (i - 1) .. "]"
    for k, v in pairs(p) do
      if k ~= "Data" and k ~= "Len" and k ~= "Name" then out[#out + 1] = k .. "=" .. v end
    end
    out[#out + 1] = "Data=" .. (p.Data or "")
    out[#out + 1] = "Len=" .. (p.Len or "0")
    out[#out + 1] = "Name=" .. (p.Name or "")
    out[#out + 1] = ""
  end
  reaper.RecursiveCreateDirectory(reaper.GetResourcePath() .. "/presets", 0)
  local f = io.open(path, "wb")
  if not f then return false end
  f:write(table.concat(out, "\r\n"))
  f:close()
  return true
end

-- stable ids for the scaletta: id|name, one per line
local function idsPath() return reaper.GetResourcePath() .. "/Scripts/MyLooper/suoni.txt" end
local function loadIds()
  synth.ids = { byName = {}, byId = {}, next = 1 }
  local f = io.open(idsPath(), "r")
  if not f then return end
  for line in f:lines() do
    local id, name = line:match("^(%d+)|(.*)$")
    if id then
      id = tonumber(id)
      synth.ids.byName[name], synth.ids.byId[id] = id, name
      synth.ids.next = math.max(synth.ids.next, id + 1)
    end
  end
  f:close()
end
local function idFor(name)
  if not synth.ids then loadIds() end
  local id = synth.ids.byName[name]
  if id then return id end
  id = synth.ids.next
  synth.ids.next = id + 1
  synth.ids.byName[name], synth.ids.byId[id] = id, name
  local f = io.open(idsPath(), "a")
  if f then f:write(id .. "|" .. name .. "\n"); f:close() end
  return id
end

local function refreshSynthList(now)
  synth.listAt = now or 0
  synth.list = {}
  if synth.file == "" then return end
  for _, p in ipairs(readPresets(synth.file).presets) do
    if p.Name and p.Name ~= "" then synth.list[#synth.list + 1] = { id = idFor(p.Name), name = p.Name } end
  end
end

-- the state of the plugin, exactly as it is in the project (= the body of a preset)
local function synthState()
  if not synth.track then return nil end
  local ok, chunk = reaper.GetTrackStateChunk(synth.track, "", false)
  if not ok then return nil end
  local idx, inChain, lines, grab = -1, false, {}, false
  for line in chunk:gmatch("[^\r\n]+") do
    local t = line:match("^%s*(.-)%s*$")
    if grab then
      if t == ">" then break end
      lines[#lines + 1] = b64decode(t)       -- every line is whole base64 quads
    elseif t:match("^<FXCHAIN$") or t:match("^<FXCHAIN%s") then inChain = true
    elseif t:match("^<FXCHAIN_REC") then inChain = false
    elseif inChain and (t:match("^<VST ") or t:match("^<JS ") or t:match("^<AU ") or t:match("^<CLAP ")
           or t:match("^<DX ") or t:match("^<LV2 ") or t:match("^<VIDEO_EFFECT")) then
      idx = idx + 1
      if idx == synth.fx then grab = true end
    end
  end
  if #lines == 0 then return nil end
  return table.concat(lines)
end

local function soundName(state)
  local family, name = state:match('<META family="([^"]*)" name="([^"]*)"')
  if name and name ~= "" then
    return (family and family ~= "") and (name .. " (" .. family .. ")") or name
  end
  return "Suono " .. os.date("%d/%m %H.%M")
end

local function saveSound()
  scanSynth()
  if not synth.track then synth.msg = "Non trovo la traccia synth con Splice INSTRUMENT" return end
  local state = synthState()
  if not state then synth.msg = "Non riesco a leggere lo stato del synth" return end
  local name = soundName(state):gsub("[\r\n=%[%]]", " ")
  local sum = 0
  for i = 1, #state do sum = sum + state:byte(i) end
  local hex = (state .. string.char(sum % 256)):gsub(".", function(c) return string.format("%02X", c:byte()) end)
  local pf = readPresets(synth.file)
  local found = nil
  for _, p in ipairs(pf.presets) do if p.Name == name then found = p end end
  if not found then found = {}; pf.presets[#pf.presets + 1] = found end
  found.Data, found.Len, found.Name = hex, tostring(#state), name
  if not writePresets(synth.file, pf) then synth.msg = "Non riesco a scrivere il file dei preset" return end
  idFor(name)
  refreshSynthList(reaper.time_precise())
  -- the sound is already the current one: selecting it tells us if REAPER sees the new preset
  reaper.TrackFX_SetPreset(synth.track, synth.fx, name)
  local _, cur = reaper.TrackFX_GetPreset(synth.track, synth.fx, "")
  synth.msg = (cur == name) and ("Salvato: " .. name)
    or ("Salvato: " .. name .. " (se non lo carica, riavvia REAPER una volta)")
end

local function loadSound(id)
  if not synth.track then scanSynth() end
  if not synth.track then return end
  if not synth.ids then loadIds() end
  local name = synth.ids.byId[id]
  if not name then synth.msg = "Suono " .. id .. " non trovato" return end
  local ok = reaper.TrackFX_SetPreset(synth.track, synth.fx, name)
  synth.msg = ok and "" or ("Non riesco a caricare " .. name)
end

local function deleteSound(id)
  if not synth.ids then loadIds() end
  local name = synth.ids.byId[id]
  if not name or synth.file == "" then return end
  local pf = readPresets(synth.file)
  for i = #pf.presets, 1, -1 do if pf.presets[i].Name == name then table.remove(pf.presets, i) end end
  writePresets(synth.file, pf)
  refreshSynthList(reaper.time_precise())
end

local function synthJson()
  local items = {}
  for _, s in ipairs(synth.list) do
    items[#items + 1] = string.format('{"id":%d,"name":%s}', s.id, jsonStr(s.name))
  end
  local cur = ""
  if synth.track and synth.fx >= 0 then
    local ok, p = reaper.TrackFX_GetPreset(synth.track, synth.fx, "")
    if ok then cur = p or "" end
  end
  return string.format('{"ok":%d,"fx":%s,"cur":%s,"msg":%s,"list":[%s]}',
    synth.track and 1 or 0, jsonStr((synth.fxname or ""):gsub("^%w+:%s*", "")), jsonStr(cur),
    jsonStr(synth.msg), table.concat(items, ","))
end

---------------------------------------------------------------- memories (save / load)
local XF        = 18432
local XF_DATA   = XF + 32
local CHUNK     = 16384      -- frames per transfer
local NSLOTS    = 8
local job       = nil        -- running / last job, shown on the iPad
local slots     = {}         -- slot info for the UI
local xseq      = 0

local function memBase()
  local p = reaper.GetProjectPath()
  return (p ~= "" and p or reaper.GetResourcePath()) .. "/MyLooper"
end
local function memDir(slot) return memBase() .. "/mem" .. slot end

local function fileExists(path)
  local f = io.open(path, "rb")
  if f then f:close() return true end
  return false
end

local function readMeta(slot)
  local f = io.open(memDir(slot) .. "/mem.txt", "r")
  if not f then return nil end
  local m = { loopers = {}, sections = {} }
  for line in f:lines() do
    local k, v = line:match("^(%w+)=(.*)$")
    if k then
      m[k] = v
    else
      local parts = {}
      for x in (line .. "|"):gmatch("(.-)|") do parts[#parts + 1] = x end
      if parts[1] == "L" then
        m.loopers[#m.loopers + 1] = { id = tonumber(parts[2]), name = parts[3],
          mode = tonumber(parts[4]), recBeats = tonumber(parts[5]) }
      elseif parts[1] == "S" then
        m.sections[#m.sections + 1] = { id = tonumber(parts[2]), s = tonumber(parts[3]),
          beats = tonumber(parts[4]), cbeats = tonumber(parts[5]), frames = tonumber(parts[6]),
          vol = tonumber(parts[7]), pan = tonumber(parts[8]), mute = tonumber(parts[9]),
          cue = tonumber(parts[10]) or 0, phase = tonumber(parts[11]) or 0 }
      end
    end
  end
  f:close()
  return m
end

local function refreshSlots()
  local list = {}
  for i = 1, NSLOTS do
    local m = readMeta(i)
    list[i] = m and { slot = i, saved = m.saved or "", n = #m.sections, tempo = m.tempo or "" }
                 or { slot = i }
  end
  slots = list
end

-- one transfer request to the JSFX of looper id; yields until the JSFX has done it
local function xreq(id, op, s, off, n)
  xseq = math.max(xseq, reaper.gmem_read(XF), reaper.gmem_read(XF + 1)) + 1
  reaper.gmem_write(XF + 2, op)
  reaper.gmem_write(XF + 3, id)
  reaper.gmem_write(XF + 4, s)
  reaper.gmem_write(XF + 5, off or 0)
  reaper.gmem_write(XF + 6, n or 0)
  reaper.gmem_write(XF, xseq)                 -- publish last
  local t0 = reaper.time_precise()
  while reaper.gmem_read(XF + 1) ~= xseq do
    if reaper.time_precise() - t0 > 3 then
      error("il looper " .. id .. " non risponde (FX bypassato o traccia non attiva?)", 0)
    end
    coroutine.yield()
  end
end

local function wavHeader(frames, sr)
  local bytes = frames * 8
  return "RIFF" .. string.pack("<I4", 36 + bytes) .. "WAVE" ..
         "fmt " .. string.pack("<I4I2I2I4I4I2I2", 16, 3, 2, sr, sr * 8, 8, 32) ..
         "data" .. string.pack("<I4", bytes)
end

local function clean(name) return (name:gsub("[|\r\n]", "/")) end

local function saveJob(slot)
  local dir = memDir(slot)
  reaper.RecursiveCreateDirectory(dir, 0)
  -- 1) what is there to save
  local todo, total = {}, 0
  for _, l in ipairs(loopers) do
    for s = 0, 7 do
      xreq(l.id, 4, s)
      if reaper.gmem_read(XF + 12) > 0 then
        local it = { l = l, s = s,
          beats = reaper.gmem_read(XF + 13), cbeats = reaper.gmem_read(XF + 14),
          frames = math.floor(reaper.gmem_read(XF + 15)),
          vol = reaper.gmem_read(XF + 16), pan = reaper.gmem_read(XF + 17),
          mute = reaper.gmem_read(XF + 18), sr = math.floor(reaper.gmem_read(XF + 19)),
          cue = reaper.gmem_read(XF + 22), phase = reaper.gmem_read(XF + 23) }
        todo[#todo + 1] = it
        total = total + it.frames
      end
    end
  end
  -- 2) remove the old files of this slot
  for id = 1, 16 do for s = 0, 7 do os.remove(dir .. "/L" .. id .. "_S" .. s .. ".wav") end end
  -- 3) audio
  local done, sr = 0, 48000
  for _, it in ipairs(todo) do
    sr = it.sr > 0 and it.sr or sr
    local f = assert(io.open(dir .. "/L" .. it.l.id .. "_S" .. it.s .. ".wav", "wb"))
    f:write(wavHeader(it.frames, sr))
    local off = 0
    while off < it.frames do
      local n = math.min(CHUNK, it.frames - off)
      xreq(it.l.id, 1, it.s, off, n)
      local buf = {}
      for i = 0, n - 1 do
        buf[#buf + 1] = string.pack("<ff", reaper.gmem_read(XF_DATA + 2 * i), reaper.gmem_read(XF_DATA + 2 * i + 1))
      end
      f:write(table.concat(buf))
      off = off + n
      done = done + n
      job.p = total > 0 and done / total or 1
      coroutine.yield()
    end
    f:close()
  end
  -- 4) description (written last: a slot without mem.txt is not a valid memory)
  local lines = {
    "saved=" .. os.date("%d/%m %H:%M"),
    "tempo=" .. string.format("%.4f", reaper.Master_GetTempo()),
    "srate=" .. sr,
  }
  for _, l in ipairs(loopers) do
    local gb = l.id * 1024
    lines[#lines + 1] = string.format("L|%d|%s|%d|%g", l.id, clean(l.name),
      math.floor(reaper.gmem_read(gb + 2)), reaper.gmem_read(gb + 1))
  end
  for _, it in ipairs(todo) do
    lines[#lines + 1] = string.format("S|%d|%d|%g|%g|%d|%g|%g|%d|%d|%.6f", it.l.id, it.s, it.beats,
      it.cbeats, it.frames, it.vol, it.pan, math.floor(it.mute), math.floor(it.cue), it.phase or 0)
  end
  local f = assert(io.open(dir .. "/mem.txt", "w"))
  f:write(table.concat(lines, "\n"), "\n")
  f:close()
  job.msg = #todo .. " sezioni salvate"
end

local function loadJob(slot)
  local m = readMeta(slot)
  if not m then error("memoria " .. slot .. " vuota", 0) end
  local dir = memDir(slot)
  -- same tempo as when it was saved, otherwise the loops would not fit
  local tempo = tonumber(m.tempo)
  local note = ""
  if tempo and math.abs(tempo - reaper.Master_GetTempo()) > 0.01 then
    setTempo(tempo)
    note = " (tempo riportato a " .. string.format("%g", tempo) .. " BPM)"
  end
  -- saved looper -> current looper: same track name first, otherwise same position
  local map, used = {}, {}
  for _, sl in ipairs(m.loopers) do
    for _, l in ipairs(loopers) do
      if not used[l.id] and l.name == sl.name then map[sl.id] = l; used[l.id] = true; break end
    end
  end
  for _, sl in ipairs(m.loopers) do
    if not map[sl.id] then
      for _, l in ipairs(loopers) do
        if not used[l.id] and l.id == sl.id then map[sl.id] = l; used[l.id] = true; break end
      end
    end
  end
  -- total work
  local total, done = 0, 0
  for _, sec in ipairs(m.sections) do if map[sec.id] then total = total + sec.frames end end
  -- clear the target loopers and restore their settings
  for _, sl in ipairs(m.loopers) do
    local l = map[sl.id]
    if l then
      push(l.id, 8, 0)
      if sl.mode then push(l.id, 5, sl.mode) end
      if sl.recBeats and sl.recBeats > 0 then push(l.id, 17, math.floor(sl.recBeats * 2 + 0.5)) end
    end
  end
  coroutine.yield(); coroutine.yield()
  local loaded = 0
  for _, sec in ipairs(m.sections) do
    local l = map[sec.id]
    if l then
      local f = io.open(dir .. "/L" .. sec.id .. "_S" .. sec.s .. ".wav", "rb")
      if f then
        local data = f:read("a")
        f:close()
        local dpos = data:find("data", 13, true)
        if dpos then
          local bytes = string.unpack("<I4", data, dpos + 4)
          local frames = math.min(math.floor(bytes / 8), sec.frames or bytes)
          local pos = dpos + 8
          xreq(l.id, 5, sec.s)
          local off = 0
          while off < frames do
            local n = math.min(CHUNK, frames - off)
            for i = 0, n - 1 do
              local a, b
              a, b, pos = string.unpack("<ff", data, pos)
              reaper.gmem_write(XF_DATA + 2 * i, a)
              reaper.gmem_write(XF_DATA + 2 * i + 1, b)
            end
            xreq(l.id, 2, sec.s, off, n)
            off = off + n
            done = done + n
            job.p = total > 0 and done / total or 1
            coroutine.yield()
          end
          reaper.gmem_write(XF + 7, sec.beats)
          reaper.gmem_write(XF + 8, sec.cbeats)
          reaper.gmem_write(XF + 9, sec.vol or 1)
          reaper.gmem_write(XF + 10, sec.pan or 0)
          reaper.gmem_write(XF + 11, sec.mute or 0)
          reaper.gmem_write(XF + 21, sec.cue or 0)
          reaper.gmem_write(XF + 24, sec.phase or 0)
          xreq(l.id, 3, sec.s)
          loaded = loaded + 1
        end
      end
    end
  end
  job.msg = loaded .. " sezioni caricate" .. note
end

local function startJob(kind, slot)
  if job and not job.done then return end
  if slot < 1 or slot > NSLOTS then return end
  local fn = kind == "save" and saveJob or loadJob
  job = { kind = kind, slot = slot, p = 0, msg = "", err = "", done = false,
          co = coroutine.create(function() fn(slot) end) }
end

local function runJob(now)
  if not job or job.done then return end
  local t0 = reaper.time_precise()
  -- work for ~15 ms per run so REAPER stays responsive
  repeat
    local ok, err = coroutine.resume(job.co)
    if not ok then
      job.err = tostring(err); job.done = true; job.doneAt = now
    elseif coroutine.status(job.co) == "dead" then
      job.done = true; job.p = 1; job.doneAt = now
      refreshSlots()
    end
  until job.done or reaper.time_precise() - t0 > 0.015
end

---------------------------------------------------------------- scaletta (show)
-- A scaletta is the arrangement of a song written down in advance: at bar N this
-- section records, at bar M it plays, here a fade, there the drum machine stops.
-- The bridge keeps the clock and hands the time critical actions (rec/play/pause)
-- to the JSFX with the exact beat, so they land on the sample instead of on the
-- next run of this script.
--
-- Event types (shared with the web app):
--   1 rec   2 play   3 pause   4 silent rec          (one section)
--   5 fade in   6 fade out                            (looper, or section, val = bars*2)
--   7 filter   8 low   9 mid   10 high                (looper or section, val 0..200)
--   11 drum machine (val 0 = off, 1 = on, 2 = toggle)
--   12 tempo (val = bpm * 100)
--   13 wait: everything holds until the user says go
--   14 play all   15 stop all                         (one looper)
--
-- Wire format (ExtState "MyLooper/show"), no quotes or backslashes:
--   v1|name|bars|tempo|bar,type,looper,section,val;bar,type,...
local SHOW_SLOTS = 8
local show = nil              -- the scaletta in the editor / running
local showSlots = {}          -- what is on disk, for the UI
local run = { state = 0 }     -- 0 idle, 1 running, 2 waiting at a hold point

local function showDir() return memBase() .. "/scalette" end
local function showPath(slot) return showDir() .. "/show" .. slot .. ".txt" end

-- the web app sends it in a URL, so it may arrive percent encoded
local function urldecode(t)
  t = t:gsub("+", " ")
  return (t:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

local function parseShow(text)
  if not text or text == "" then return nil end
  if text:find("%%%x%x") or text:find("+", 1, true) then text = urldecode(text) end
  local ver, name, bars, tempo, evs = text:match("^(v%d+)|([^|]*)|([^|]*)|([^|]*)|(.*)$")
  if not ver then return nil end
  local sh = { name = name, bars = tonumber(bars) or 32, tempo = tonumber(tempo) or 0, events = {} }
  for ev in (evs .. ";"):gmatch("(.-);") do
    if ev ~= "" then
      local b, t, l, s, v = ev:match("^(-?%d+),(%d+),(-?%d+),(-?%d+),(-?%d+)$")
      if b then
        sh.events[#sh.events + 1] = { bar = tonumber(b), t = tonumber(t),
          l = tonumber(l), s = tonumber(s), v = tonumber(v) }
      end
    end
  end
  table.sort(sh.events, function(a, b)
    if a.bar ~= b.bar then return a.bar < b.bar end
    -- the wait goes last in its bar: everything else on that bar happens first
    if (a.t == 13) ~= (b.t == 13) then return b.t == 13 end
    return a.t < b.t
  end)
  return sh
end

local function serializeShow(sh)
  if not sh then return "" end
  local parts = {}
  for _, e in ipairs(sh.events) do
    parts[#parts + 1] = string.format("%d,%d,%d,%d,%d", e.bar, e.t, e.l, e.s, e.v)
  end
  return string.format("v1|%s|%d|%d|%s", sh.name or "", sh.bars or 32, sh.tempo or 0,
    table.concat(parts, ";"))
end

local function refreshShowSlots()
  for i = 1, SHOW_SLOTS do
    local f = io.open(showPath(i), "r")
    if f then
      local sh = parseShow(f:read("*l") or "")
      f:close()
      showSlots[i] = sh and { slot = i, name = sh.name, bars = sh.bars, n = #sh.events } or { slot = i }
    else
      showSlots[i] = { slot = i }
    end
  end
end

local function saveShow(slot)
  if not show then return end
  reaper.RecursiveCreateDirectory(showDir(), 0)
  local f = io.open(showPath(slot), "w")
  if not f then return end
  f:write(serializeShow(show))
  f:close()
  refreshShowSlots()
end

local function loadShow(slot)
  local f = io.open(showPath(slot), "r")
  if not f then return end
  show = parseShow(f:read("*l") or "")
  f:close()
  run = { state = 0 }
  -- hand it back to the web app so the editor can show it
  reaper.SetExtState(EXT, "showdata", serializeShow(show), false)
end

local function deleteShow(slot)
  os.remove(showPath(slot))
  refreshShowSlots()
end

---------------------------------------------------------------- running it
local function barQN()
  local _, _, cml = reaper.TimeMap2_timeToBeats(0, reaper.GetPlayPosition())
  return (cml and cml > 0) and cml or 4
end

local function nowQN()
  local _, _, _, fullbeats = reaper.TimeMap2_timeToBeats(0, reaper.GetPlayPosition())
  return fullbeats or 0
end

local function nextBarQN()
  local pos = reaper.GetPlayPosition()
  local _, measures = reaper.TimeMap2_timeToBeats(0, pos)
  local t = reaper.TimeMap2_beatsToTime(0, 0, measures + 1)
  local _, _, _, fb = reaper.TimeMap2_timeToBeats(0, t)
  return fb or (nowQN() + barQN())
end

local function eventQN(e)
  return run.start + run.paused + (e.bar - 1) * run.bar
end

local chaseTo   -- below: puts everything as it would be at a bar (for "Avvia da bar X")

-- fromBar: start the scaletta from that bar (1 / nil = from the beginning)
local function startShow(fromBar)
  if not show then return end
  fromBar = math.max(1, math.floor(fromBar or 1))
  local wasPlaying = isPlaying()
  if not wasPlaying then
    if show.tempo and show.tempo > 0 then reaper.SetCurrentBPM(0, show.tempo, false) end
    playFromBar()
  end
  local bar = barQN()
  local now = nowQN()
  local start = nextBarQN()
  -- se la stanghetta e' proprio adesso non c'e' il tempo di prenotare: la successiva
  if start - now < bar * 0.25 then start = start + bar end
  run = { state = 1, start = start - (fromBar - 1) * bar, paused = 0, bar = bar, fired = {}, booked = {},
          check = {}, nbook = 0, ndone = 0, nfall = 0, newTake = {}, redo = {}, back = 0, backUntil = 0,
          from = fromBar }
  if wasPlaying and show.tempo and show.tempo > 0 then setTempo(show.tempo, start) end
  if fromBar > 1 then
    -- what comes before is not played: it is "chased" (applied now, as it would be at that bar)
    for i, e in ipairs(show.events) do if e.bar < fromBar then run.fired[i] = true end end
    chaseTo(fromBar, start)
  end
  -- uno stacco anche sulla drum? serve il gate sulle sue tracce
  for _, e in ipairs(show.events) do
    if e.t == 17 and e.l == 0 and math.floor(e.v / 4096) % 4 > 0 then ensureGate() break end
  end
end

local function stopShow()
  -- drop whatever was booked but has not happened yet
  if run.booked then
    for key in pairs(run.booked) do
      local id, s = key:match("^(%d+):(%d+)$")
      if id then push(tonumber(id), 28, tonumber(s)) end   -- act 0 = cancel
    end
  end
  -- e gli stacchi prenotati
  if run.nstk and run.nstk > 0 then
    for _, l in ipairs(loopers) do push(l.id, 31, 8) end
    gateClear()
  end
  run = { state = 0 }
end

-- Indietro: the scaletta goes back one bar (pressed twice in the same bar: two bars...).
-- From the next bar line it plays again the bar you are in, so a rec you forgot to play
-- is done again (a new take starts over, see act 5 / 6 of the JSFX). What was booked in
-- the JSFX for the next bar is cancelled; fades, filter and EQ already done stay as they are.
local REDO = { [1] = true, [2] = true, [3] = true, [4] = true, [11] = true, [12] = true, [14] = true,
               [15] = true, [16] = true, [17] = true, [18] = true, [19] = true, [22] = true }
local function rewindShow()
  if run.state ~= 1 or not show then return end
  local now = nowQN()
  local cur = math.floor((now - run.start - run.paused) / run.bar) + 1
  if cur < 1 then return end
  for key in pairs(run.booked or {}) do
    local id, sc = key:match("^(%d+):(%d+)$")
    if id then push(tonumber(id), 28, tonumber(sc)) end      -- act 0 = cancel
  end
  run.booked = {}
  if run.nstk and run.nstk > 0 then
    for _, l in ipairs(loopers) do push(l.id, 31, 8) end
    gateClear()
  end
  for i, e in ipairs(show.events) do
    if e.bar >= cur and run.fired[i] and not e.gone and REDO[e.t] and not (e.t == 11 and e.v == 2) then
      run.fired[i] = nil
      run.redo[i] = true
      if run.clr then run.clr[i] = nil end
    end
  end
  for k = #run.check, 1, -1 do
    if run.check[k].e.bar >= cur then table.remove(run.check, k) end
  end
  run.paused = run.paused + run.bar
  -- how many times in this bar (for the iPad): until the next bar line
  local nextLine = run.start + run.paused + cur * run.bar - run.bar
  if now >= (run.backUntil or 0) then run.back = 0 end
  run.back = (run.back or 0) + 1
  run.backUntil = nextLine
end

-- Attesa: the scaletta stays on its bar (the loops and the drum keep going round) until
-- Continua; from the next bar line it goes on with the bar after the wait.
local function continueShow()
  if run.state ~= 2 then return end
  run.paused = run.paused + (nextBarQN() - run.holdAt) - run.bar
  run.state = 1
end

-- Rete di sicurezza: se la prenotazione nel JSFX non ha avuto effetto (JSFX
-- vecchio, id diverso, qualunque cosa), un giro dopo il bridge manda il comando
-- normale. Meglio un pelo in ritardo che niente.
-- tipo di evento della scaletta -> azione prenotata nel JSFX (comando 28)
local SCHED_ACT = { [1] = 3, [2] = 2, [3] = 1, [4] = 4 }

-- how long a rec of the scaletta lasts: from its bar to the play / pause of the same section
-- after it (or play all / stop all of its instrument). nil = not closed by the scaletta.
local function recBars(i)
  local e = show.events[i]
  for j = i + 1, #show.events do
    local f = show.events[j]
    if f.bar > e.bar and f.l == e.l and
       ((f.s == e.s and (f.t == 2 or f.t == 3)) or (f.s < 0 and (f.t == 14 or f.t == 15))) then
      return f.bar - e.bar
    end
  end
  return nil
end

-- a rec of this section on this bar? / a "Scarta" that hits this section on this bar?
local function recAt(id, sc, bar)
  for _, f in ipairs(show.events) do
    if f.bar == bar and (f.t == 1 or f.t == 4) and f.l == id and f.s == sc then return true end
  end
  return false
end
local function clearAt(id, sc, bar)
  for _, f in ipairs(show.events) do
    if f.bar == bar and f.t == 19 and (f.l == 0 or (f.l == id and (f.s < 0 or f.s == sc))) then return true end
  end
  return false
end

local function gsec(id, s, off) return reaper.gmem_read(id * 1024 + 16 + s * 12 + (off or 0)) end
local function looperVer(id) return reaper.gmem_read(id * 1024 + 11) end

local function sectionDone(e)
  local stt = gsec(e.l, e.s)
  if e.t == 1 or e.t == 4 then return stt >= 3 or gsec(e.l, e.s, 1) == 3 end
  if e.t == 2 then return stt >= 2 or gsec(e.l, e.s, 2) < 1 end
  if e.t == 3 then return stt <= 1 end
  return true
end

local function fireSectionNow(e)
  local stt = gsec(e.l, e.s)
  local pend = gsec(e.l, e.s, 1)
  local has = gsec(e.l, e.s, 2)
  -- "hold" e "rec silenziosa" sono interruttori: su una rec gia' in attesa la
  -- annullerebbero. Quindi solo se non c'e' gia' niente in arrivo.
  if e.t == 1 then
    if stt < 3 and pend ~= 3 then push(e.l, 2, e.s) end             -- hold = rec
  elseif e.t == 4 then
    if stt < 2 and pend ~= 3 then push(e.l, 18, e.s) end            -- rec silenziosa
  elseif e.t == 2 then
    if stt < 2 and has > 0 then push(e.l, 22, e.s) end -- play subito
  elseif e.t == 3 then
    if stt >= 2 then push(e.l, 22, e.s) end            -- pausa subito
  end
end

-- what a non time critical event does, fired when its bar arrives
local function fireEvent(e)
  local sec = e.s >= 0 and e.s or 0
  if e.t == 5 or e.t == 6 then
    local dir = (e.t == 5) and 1 or 0
    local half = math.max(1, math.min(128, e.v))
    if e.l == 0 then                                   -- Generale: every track, like the header fade
      for _, l in ipairs(loopers) do push(l.id, 20, half * 2 + dir) end
    elseif e.s >= 0 then push(e.l, 21, sec + 8 * (half * 2 + dir))
    else push(e.l, 20, half * 2 + dir) end
  elseif e.t >= 7 and e.t <= 10 then
    -- filter (7) / low mid high (8..10): v = value 0..200 + 256 * transition in quarter
    -- bars (0 = right away). The transition runs in the JSFX, locked to the beat.
    local val = e.v % 256
    local q = math.floor(e.v / 256)
    local kind = e.t - 7
    local ids = {}
    if e.l == 0 then for _, l in ipairs(loopers) do ids[#ids + 1] = l.id end else ids[1] = e.l end
    for _, id in ipairs(ids) do
      if e.l == 0 and e.s < 0 and hasMaster(id) then
        -- Generale = the master FX (the same as "Generale" of the FX mixer), on the beat
        local dur4 = q > 0 and math.min(1023, math.floor(q / 4 * run.bar * 4 + 0.5)) or 0
        local beat4 = math.floor(eventQN(e) * 4 + 0.5)
        push(id, 32, 9 + 16 * (kind + 4 * (val + 256 * (dur4 + 1024 * beat4))))
      elseif q > 0 and looperVer(id) >= 12 then
        local dur4 = math.min(1023, math.floor(q / 4 * run.bar * 4 + 0.5))
        local beat4 = math.floor(eventQN(e) * 4 + 0.5)
        push(id, 32, (e.s >= 0 and sec or 8) + 16 * (kind + 4 * (val + 256 * (dur4 + 1024 * beat4))))
      elseif kind == 0 then
        if e.s >= 0 then push(id, 25, sec + 8 * val) else push(id, 23, val) end
      else
        local band = kind - 1
        if e.s >= 0 then push(id, 26, sec + 8 * (band + 3 * val)) else push(id, 24, band + 3 * val) end
      end
    end
  elseif e.t == 11 and e.l == -1 then                 -- one machine (its row in the scaletta)
    machOnOff(e.s, e.v == 2 and 2 or (e.v == 1 and 1 or 0))
  elseif e.t == 11 then                                -- Generale: every drum machine
    if e.v == 2 then toggleDrums() else drumsTo(e.v == 1 and 0 or 1) end
  elseif e.t == 12 then
    if e.v > 0 then setTempo(e.v / 100, eventQN(e)) end
  elseif e.t == 14 then
    push(e.l, 3, 0)
  elseif e.t == 15 then
    push(e.l, 4, 0)
  elseif e.t == 16 then
    sendPattern(e.v)
  elseif e.t == 18 then
    loadSound(e.v)
  end
end

-- "Avvia da bar X": everything that happened before X is applied right away, like a DAW
-- "chasing" its controllers. Recs are not redone: a section that was recorded before X
-- simply goes in play if it has something (from the last time you played it), the ones
-- that were paused / cleared before X go paused / cleared. Filter and EQ go to their
-- last value, drum on/off, pattern, synth sound and BPM to the last ones.
chaseTo = function(X, startQN)
  local sec = {}        -- "id:s" -> "play" | "pause" | "clear"
  local fx = {}         -- "id:s:t" -> event with the last value
  local drumOn, pattern, sound, bpm = nil, nil, nil, nil
  local machOn = {}     -- [machine id] = true / false: the last on / off of its row before X
  local machPat = {}    -- [machine id] = its last pattern before X
  local machBnk = {}    -- [machine id] = its last bank before X
  local function ids(l) local t = {} if l == 0 then for _, x in ipairs(loopers) do t[#t + 1] = x.id end else t[1] = l end return t end
  local function setSec(l, s, v)
    for _, id in ipairs(ids(l)) do
      if s >= 0 and l ~= 0 then sec[id .. ":" .. s] = v
      else for k = 0, 7 do sec[id .. ":" .. k] = v end end
    end
  end
  for _, e in ipairs(show.events) do
    if e.bar < X then
      if e.t == 1 or e.t == 2 then setSec(e.l, e.s, "play")
      elseif e.t == 3 or e.t == 4 then setSec(e.l, e.s, "pause")      -- a silent rec ends in pause
      elseif e.t == 14 or e.t == 5 then setSec(e.l, e.s, "play")
      elseif e.t == 15 or e.t == 6 then setSec(e.l, e.s, "pause")
      elseif e.t == 19 then setSec(e.l, e.s, "clear")
      elseif e.t >= 7 and e.t <= 10 then fx[e.l .. ":" .. e.s .. ":" .. e.t] = e
      elseif e.t == 11 and e.l == -1 then
        if e.v == 2 then
          if machOn[e.s] == nil then machOn[e.s] = not machMuted(e.s) end
          machOn[e.s] = not machOn[e.s]
        else
          machOn[e.s] = e.v == 1
        end
      elseif e.l == -1 and e.t == 16 then machPat[e.s] = e.v
      elseif e.l == -1 and e.t == 22 then machBnk[e.s] = e.v
      elseif e.l == -1 then                 -- other actions of a machine row: not in REAPER
      elseif e.t == 11 then
        if e.v == 2 then
          if drumOn == nil then drumOn = drums.mute == 0 end
          drumOn = not drumOn
        else
          drumOn = e.v == 1
        end
      elseif e.t == 16 then pattern = e.v
      elseif e.t == 18 then sound = e.v
      elseif e.t == 12 and e.v > 0 then bpm = e.v / 100
      end
    end
  end
  -- What the scaletta only touches AFTER X did not exist yet at bar X: those sections are
  -- silent there (paused, the audio stays: their rec later on starts a new take anyway),
  -- and a filter / EQ that only moves later is still at its starting point (open / flat).
  local laterFx = {}
  for _, e in ipairs(show.events) do
    if e.bar >= X then
      if (e.t >= 1 and e.t <= 6) or e.t == 14 or e.t == 15 or e.t == 19 then
        for _, id in ipairs(ids(e.l)) do
          local list = (e.s >= 0 and e.l ~= 0) and { e.s } or { 0, 1, 2, 3, 4, 5, 6, 7 }
          for _, k in ipairs(list) do
            local key = id .. ":" .. k
            if sec[key] == nil then sec[key] = "pause" end
          end
        end
      elseif e.t >= 7 and e.t <= 10 then
        local key = e.l .. ":" .. e.s .. ":" .. e.t
        if fx[key] == nil and not laterFx[key] then
          laterFx[key] = { t = e.t, l = e.l, s = e.s, v = 100, bar = e.bar }   -- 100 = open / flat
        end
      end
    end
  end
  for key, e in pairs(laterFx) do fx[key] = e end
  for key, v in pairs(sec) do
    local id, s = key:match("^(%d+):(%d+)$")
    id, s = tonumber(id), tonumber(s)
    local st, has = gsec(id, s), gsec(id, s, 2)
    if v == "clear" then
      if has > 0 or st > 0 then push(id, 9, s) end
    elseif v == "play" then
      if has > 0 and st < 2 then push(id, 22, s) end
    elseif st >= 2 then
      push(id, 22, s)
    end
  end
  for _, e in pairs(fx) do
    fireEvent({ t = e.t, l = e.l, s = e.s, v = e.v % 256, bar = e.bar })   -- straight to the value
  end
  if drumOn ~= nil then setDrums(drumOn and 0 or 1) end
  for id, on in pairs(machOn) do machSet(id, on and 0 or 1) end
  if pattern then sendPattern(pattern) end
  for id, n in pairs(machPat) do machPattern(id, n) end
  for id, n in pairs(machBnk) do machBank(id, n) end
  if sound then loadSound(sound) end
  if bpm then setTempo(bpm, startQN) end
end

-- stacco: v = pos + 64*dur (+ 4096 if the drum stops too), pos / dur in eighths.
-- Booked in the JSFX (and in the drum gate) for the exact beats.
local function bookStacco(e, at)
  local pos = e.v % 64
  local dur = math.floor(e.v / 64) % 64
  local withDrum = math.floor(e.v / 4096) % 2 == 1
  local onlyDrum = math.floor(e.v / 8192) % 2 == 1        -- Generale: the loopers keep playing
  if dur < 1 then return end
  local a = at + pos * 0.5
  local b = a + dur * 0.5
  local arg = 16 * (dur * 2 + 1024 * math.floor(a * 4 + 0.5))
  if e.l == 0 then
    if not onlyDrum then for _, l in ipairs(loopers) do push(l.id, 31, 8 + arg) end end
    if withDrum or onlyDrum then gateWindow(a, b) end
  elseif e.s < 0 then
    push(e.l, 31, 8 + arg)
  else
    push(e.l, 31, e.s + arg)
  end
  run.nstk = (run.nstk or 0) + 1
end

-- "Vai alla scaletta N" (Generale row, t 21, v = slot): on its bar the scaletta in that slot starts
-- from its bar 1, the transport keeps going. Two steps:
--  1. 1¼ bars before: the new events are added after the old ones (moved to that bar), so the
--     first ones can be booked a bar ahead as usual; the old events from that bar on are dropped
--  2. on the bar: it becomes the new scaletta (bars from 1 again, the editor gets it)
local function readShowSlot(slot)
  local f = io.open(showPath(slot), "r")
  if not f then return nil end
  local sh = parseShow(f:read("*l") or "")
  f:close()
  return sh
end
local function runGoto(now)
  if run.jump then                                   -- step 2
    local j = run.jump
    if now < run.start + run.paused + j.shift * run.bar then return end   -- its bar (a wait may have moved it)
    local map, events = {}, {}
    for i, e in ipairs(show.events) do
      if e.nx then
        events[#events + 1] = { bar = e.bar - j.shift, t = e.t, l = e.l, s = e.s, v = e.v }
        map[i] = #events
      end
    end
    local function remap(t)
      if not t then return t end
      local out = {}
      for i, v in pairs(t) do if map[i] then out[map[i]] = v end end
      return out
    end
    run.fired, run.newTake, run.redo, run.clr = remap(run.fired), remap(run.newTake), remap(run.redo), remap(run.clr)
    for key, i in pairs(run.booked) do run.booked[key] = map[i] end
    run.start = run.start + j.shift * run.bar
    run.from, run.jump = 1, nil
    show = { name = j.name, bars = j.bars, tempo = j.tempo, events = events }
    reaper.SetExtState(EXT, "showdata", serializeShow(show), false)
    return
  end
  for i, e in ipairs(show.events) do                 -- step 1
    if e.t == 21 and e.l == 0 and not run.fired[i] then
      local at = eventQN(e)
      if now < at - run.bar * 1.25 then return end
      run.fired[i] = true
      local nxt = readShowSlot(e.v)
      if not nxt then return end                     -- an empty slot: nothing happens
      for k, x in ipairs(show.events) do
        if x.bar >= e.bar and not run.fired[k] then run.fired[k] = true; x.gone = true end
      end
      local shift = e.bar - 1
      for _, x in ipairs(nxt.events) do
        show.events[#show.events + 1] = { bar = x.bar + shift, t = x.t, l = x.l, s = x.s, v = x.v, nx = true }
      end
      run.jump = { shift = shift, name = nxt.name, bars = nxt.bars, tempo = nxt.tempo }
      if nxt.tempo and nxt.tempo > 0 then setTempo(nxt.tempo, at) end
      return
    end
  end
end

local function runShow()
  if run.state == 0 or not show then return end
  if not isPlaying() then return end        -- transport stopped: the show waits
  local now = nowQN()

  -- a hold point freezes everything until the user presses Continua
  if run.state == 2 then return end
  runGoto(now)

  -- la prenotazione ha fatto effetto? se no, si manda il comando normale
  for k = #run.check, 1, -1 do
    local c = run.check[k]
    if now >= c.at then
      if not sectionDone(c.e) then
        fireSectionNow(c.e)
        run.nfall = (run.nfall or 0) + 1
      end
      table.remove(run.check, k)
    end
  end

  local lookahead = run.bar                 -- book the section actions one bar ahead
  local lastBar = 0
  for _, e in ipairs(show.events) do lastBar = math.max(lastBar, e.bar) end
  local holdBar = nil                       -- a wait still to come: nothing after it is booked
  for i, e in ipairs(show.events) do
    if holdBar and e.bar > holdBar then break end
    if not run.fired[i] then
      local at = eventQN(e)
      if e.t == 21 then                     -- "vai alla scaletta": runGoto
      elseif e.l == -1 and e.t == 22 then   -- a machine's bank: PASSO-16 reads it and puts it in at
        -- the end of its loop, so during the bar before (a quarter of a bar in, to be in that loop)
        if now >= at - run.bar * 0.75 then run.fired[i] = true; machBank(e.s, e.v) end
      elseif e.l == -1 and e.t ~= 11 and e.t ~= 16 then   -- a machine row: in REAPER on / off, pattern, bank
        run.fired[i] = true
      elseif e.l == -1 and e.t == 16 then   -- a machine's pattern
        if machParam(e.s) then              -- a plug-in: it switches at the end of its loop, so half a bar before
          if now >= at - run.bar * 0.5 then run.fired[i] = true; machPattern(e.s, e.v) end
        elseif e.s == 1 then                -- the UNO: as the Generale pattern
          local leadQN = unoSetting("uno_lead", 0) * 0.5
          if now >= at - leadQN then run.fired[i] = true; machPattern(1, e.v) end
        else
          run.fired[i] = true
        end
      elseif e.t == 13 then                 -- wait
        if now >= at then
          run.fired[i] = true
          run.state = 2
          run.holdAt = at
          run.holdBar = e.bar
          return
        end
        holdBar = e.bar
      elseif e.t >= 1 and e.t <= 4 and e.s >= 0 then
        local key = e.l .. ":" .. e.s
        local canBook = looperVer(e.l) >= 10
        if canBook and at <= now + lookahead and not run.booked[key] then
          -- the JSFX fires it on the exact beat: s + 8*act + 64*(beat*2).
          -- ATTENZIONE: i tipi della scaletta (1 rec, 2 play, 3 pausa, 4 rec in cuffia)
          -- NON sono le azioni del JSFX (1 pausa, 2 play, 3 rec, 4 rec in cuffia).
          local act = SCHED_ACT[e.t]
          -- the first time: remember if this rec makes a new take (section empty / paused)
          if run.newTake[i] == nil then run.newTake[i] = gsec(e.l, e.s) <= 1 end
          -- went back to redo it: a new take starts over (5 / 6), an overdub just overdubs again
          -- (a "Scarta" on the same bar = the rec replaces what was there: a new take as well)
          local scarta = (e.t == 1 or e.t == 4) and clearAt(e.l, e.s, e.bar)
          if ((run.redo[i] and run.newTake[i]) or scarta) and (e.t == 1 or e.t == 4) and looperVer(e.l) >= 13 then
            act = (e.t == 1) and 5 or 6
          end
          -- the take lasts as long as the scaletta says, not the rec length of the looper
          if e.t == 1 or e.t == 4 then
            local nb = recBars(i)
            local tsn = reaper.gmem_read(e.l * 1024 + 5)
            if nb and looperVer(e.l) >= 14 then
              push(e.l, 33, e.s + 8 * math.floor(nb * (tsn > 0 and tsn or 4) * 2 + 0.5))
            end
          end
          push(e.l, 28, e.s + 8 * act + 64 * math.floor(at * 2 + 0.5))
          run.booked[key] = i
          run.nbook = (run.nbook or 0) + 1
        end
        if now >= at then
          run.fired[i] = true
          run.ndone = (run.ndone or 0) + 1
          if run.booked[key] == i then run.booked[key] = nil end
          if canBook then
            run.check[#run.check + 1] = { e = e, at = at + 0.75 }  -- ricontrolla fra poco
          else
            fireSectionNow(e)
            run.nfall = (run.nfall or 0) + 1
          end
        end
      elseif e.t == 19 then                 -- scarta: booked in the JSFX on the beat (act 7)
        local ids = {}
        if e.l == 0 then for _, l in ipairs(loopers) do ids[#ids + 1] = l.id end else ids[1] = e.l end
        local targets = {}
        for _, id in ipairs(ids) do
          if e.l ~= 0 and e.s >= 0 then targets[#targets + 1] = { id, e.s }
          else for sc = 0, 7 do targets[#targets + 1] = { id, sc } end end
        end
        run.clr = run.clr or {}
        run.clr[i] = run.clr[i] or {}
        local done = run.clr[i]
        if at <= now + lookahead then
          for _, t in ipairs(targets) do
            local id, sc = t[1], t[2]
            local key = id .. ":" .. sc
            -- a rec on the same bar takes its place (it starts a new take anyway)
            if not done[key] and not recAt(id, sc, e.bar) and looperVer(id) >= 15 and not run.booked[key] then
              push(id, 28, sc + 8 * 7 + 64 * math.floor(at * 2 + 0.5))
              run.booked[key] = i
              done[key] = true
              run.nbook = (run.nbook or 0) + 1
            end
          end
        end
        if now >= at then
          for _, t in ipairs(targets) do
            local id, sc = t[1], t[2]
            local key = id .. ":" .. sc
            if not done[key] and not recAt(id, sc, e.bar) then push(id, 9, sc); done[key] = true end
            if run.booked[key] == i then run.booked[key] = nil end
          end
          run.fired[i] = true
          run.ndone = (run.ndone or 0) + 1
        end
      elseif e.t == 17 then                 -- stacco: booked a bar ahead, the JSFX does the rest
        if at <= now + lookahead then
          run.fired[i] = true
          run.ndone = (run.ndone or 0) + 1
          bookStacco(e, at)
        end
      elseif e.t == 12 then                 -- tempo: a marker on its bar, set half a bar before
        if now >= at - run.bar * 0.5 then
          run.fired[i] = true
          fireEvent(e)
        end
      elseif e.t == 16 then                 -- pattern: sent a bit early if so set
        local leadQN = unoSetting("uno_lead", 0) * 0.5
        local via = gateMidiReady()           -- through the gate: handed over half a bar before
        if now >= at - leadQN - (via and run.bar * 0.5 or 0) then
          run.fired[i] = true
          sendPattern(e.v, via and (at - leadQN) or nil)
        end
      elseif now >= at then
        run.fired[i] = true
        fireEvent(e)
      end
    end
  end

  -- past the end: the scaletta is over
  if now >= run.start + run.paused + math.max(lastBar, show.bars or 0) * run.bar then
    run.state = 0
  end
end

---------------------------------------------------------------- improv
-- The Improv: actions on the next 16 bars, written live from a track (its sections) or on
-- the Generale row (drum, BPM, stacchi...). A second scaletta with its own runner, on the
-- bars of the project (bar N = measure N), on top of a written scaletta that is running.
-- Same code as the scaletta: show / run are swapped with ishow / irun around runShow().
-- Commands: 250 = read ExtState improv_* (all its events from the current bar on), 251 = drop it.
local ishow, irun = nil, { state = 0 }
local function swapImprov() show, ishow = ishow, show; run, irun = irun, run end
local function measureNow()
  local _, measures = reaper.TimeMap2_timeToBeats(0, reaper.GetPlayPosition())
  return math.floor(measures or 0)
end
local function improvNow() return isPlaying() and (measureNow() + 1) or 0 end
local function evKey(e) return string.format("%d,%d,%d,%d,%d", e.bar, e.t, e.l, e.s, e.v) end

local function improvClear()
  if not ishow then return end
  swapImprov(); stopShow(); swapImprov()
  ishow, irun = nil, { state = 0 }
end

local function improvSet(sh)
  if not isPlaying() then return end
  local cur = improvNow()
  local evs = {}
  if sh then
    for _, e in ipairs(sh.events) do
      if e.t > 0 and e.t ~= 13 and e.bar >= cur then evs[#evs + 1] = e end   -- no waits
    end
  end
  local bar = barQN()
  local nr = { state = 1, start = (nextBarQN() - bar) - measureNow() * bar, paused = 0, bar = bar, fired = {},
               booked = {}, check = {}, nbook = 0, ndone = 0, nfall = 0, newTake = {}, redo = {}, back = 0,
               backUntil = 0, from = 1 }
  if ishow and irun.state ~= 0 then
    -- the same events keep what already happened to them (fired, booked, checked)
    nr.start, nr.bar, nr.nstk = irun.start, irun.bar, irun.nstk
    nr.check = irun.check or {}                          -- it holds the events, not their index
    local map, used = {}, {}
    for i, e in ipairs(ishow.events) do
      local k = evKey(e)
      for j, f in ipairs(evs) do
        if not used[j] and evKey(f) == k then map[i] = j; used[j] = true; break end
      end
    end
    for i in pairs(irun.fired or {}) do if map[i] then nr.fired[map[i]] = true end end
    for key, i in pairs(irun.booked or {}) do
      if map[i] then nr.booked[key] = map[i]
      else                                               -- taken away before it happened
        local id, s = key:match("^(%d+):(%d+)$")
        if id then push(tonumber(id), 28, tonumber(s)) end
      end
    end
    for i, v in pairs(irun.newTake or {}) do if map[i] then nr.newTake[map[i]] = v end end
    if irun.clr then
      nr.clr = {}
      for i, v in pairs(irun.clr) do if map[i] then nr.clr[map[i]] = v end end
    end
  end
  irun = nr
  ishow = { name = "improv", bars = 0, tempo = 0, events = evs }
  if #evs == 0 and next(irun.booked) == nil and #irun.check == 0 then ishow, irun = nil, { state = 0 } end
end

local function runImprov()
  if not ishow then return end
  if not isPlaying() then improvClear() return end      -- stopped: it's over
  swapImprov(); runShow(); swapImprov()
  if irun.state == 0 then ishow, irun = nil, { state = 0 } end   -- all done
end

local function improvState()
  local parts = {}
  if ishow then for _, e in ipairs(ishow.events) do parts[#parts + 1] = evKey(e) end end
  return string.format('{"now":%d,"on":%d,"ev":%s}', improvNow(), ishow and 1 or 0, jsonStr(table.concat(parts, ";")))
end

-- a text the page sends in pieces: key_0, key_1, ... and key_n
local function readChunks(key)
  local n = tonumber(reaper.GetExtState(EXT, key .. "_n"))
  if not n or n <= 0 then return reaper.GetExtState(EXT, key) end
  local parts = {}
  for i = 0, n - 1 do
    local p = reaper.GetExtState(EXT, key .. "_" .. i)
    if p:find("%%%x%x") then p = p:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end) end
    parts[#parts + 1] = p
  end
  return table.concat(parts)
end

local function showState()
  local slots = {}
  for i = 1, SHOW_SLOTS do
    local sl = showSlots[i] or { slot = i }
    slots[#slots + 1] = sl.name
      and string.format('{"slot":%d,"name":%s,"bars":%d,"n":%d}', i, jsonStr(sl.name), sl.bars or 0, sl.n or 0)
      or string.format('{"slot":%d}', i)
  end
  local bar, nextTxt = 0, ""
  if run.state > 0 and show then
    bar = math.floor((nowQN() - run.start - run.paused) / run.bar) + 1
    if run.state == 2 and run.holdBar then bar = run.holdBar end   -- waiting: still on that bar
    if bar < 1 then bar = 0 end
    for i, e in ipairs(show.events) do
      if not run.fired[i] then
        nextTxt = string.format("bar %d", e.bar)
        break
      end
    end
  end
  local ver = 99
  for _, l in ipairs(loopers) do ver = math.min(ver, looperVer(l.id)) end
  if ver == 99 then ver = 0 end
  local back = 0
  if run.state > 0 and (run.back or 0) > 0 and nowQN() < (run.backUntil or 0) then back = run.back end
  return string.format('{"st":%d,"bar":%d,"back":%d,"name":%s,"bars":%d,"n":%d,"next":%s,' ..
    '"ver":%d,"book":%d,"done":%d,"fall":%d,"slots":[%s]}',
    run.state, bar, back, jsonStr(show and show.name or ""), show and show.bars or 0,
    show and #show.events or 0, jsonStr(nextTxt),
    ver, run.nbook or 0, run.ndone or 0, run.nfall or 0, table.concat(slots, ","))
end

local function handle(target, code, arg)
  if code == 100 then                        -- REAPER transport play/stop
    if isPlaying() then reaper.OnStopButton() else playFromBar() end
    return
  end
  if code == 263 or code == 264 then           -- volume: arg = gain * 10000
    local g = math.max(0, math.min(4, arg / 10000))
    local tr
    if code == 264 then tr = drums.tracks[target]          -- a drum machine track (1, 2, ...)
    elseif target == 0 then tr = reaper.GetMasterTrack(0)   -- Generale = the master
    else tr = looperTrack(target) end
    if okTrack(tr) then reaper.SetMediaTrackInfo_Value(tr, "D_VOL", g) end
    return
  end
  if code == 265 then                          -- mute of an instrument track: arg 0 / 1
    local tr = looperTrack(target)
    if tr then reaper.SetMediaTrackInfo_Value(tr, "B_MUTE", arg > 0 and 1 or 0) end
    return
  end
  if code == 232 then machOnOff(arg % 64, math.floor(arg / 64)) return end
  if code == 234 then machPattern(arg % 64, math.floor(arg / 64)) return end  -- a machine's pattern: id + 64 * pattern  -- a machine: id + 64 * (0 off, 1 on, 2 switch)
  if code == 239 then machBank(arg % 64, math.floor(arg / 64)) return end      -- a machine's bank: id + 64 * bank (0 = Interna)
  if code == 260 then masterSet(0, arg) return end                       -- master filter 0..200
  if code == 261 then masterSet(1 + arg % 3, math.floor(arg / 3)) return end -- master EQ band + 3*gain
  if code == 262 then for _, l in ipairs(loopers) do push(l.id, 27, 10) end return end  -- master open
  if code == 200 then startJob("save", arg) return end
  if code == 201 then startJob("load", arg) return end
  if code == 202 then toggleDrums() return end       -- drum machine: mute / unmute at the bar
  if code == 203 then                                -- drum machine: resync (again = cancel)
    if sync.beat > 0 then sync.beat, sync.bar = 0, 0; reaper.gmem_write(GATE + 10, 0) else requestResync() end
    return
  end
  if code == 204 then                                -- resync settings: auto + 2*pattern bars
    reaper.SetExtState(EXT, "drum_sync_auto", tostring(arg % 2), true)
    reaper.SetExtState(EXT, "drum_patlen", tostring(math.max(1, math.floor(arg / 2))), true)
    return
  end
  -- scaletta
  if code == 210 then                                -- the scaletta from the iPad, in pieces
    local n = tonumber(reaper.GetExtState(EXT, "show_n"))
    local text
    if n and n > 0 then
      local parts = {}
      for i = 0, n - 1 do
        local p = reaper.GetExtState(EXT, "show_" .. i)
        if p:find("%%%x%x") then p = p:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end) end
        parts[#parts + 1] = p
      end
      text = table.concat(parts)
    else
      text = reaper.GetExtState(EXT, "show")               -- older page
    end
    show = parseShow(text)
    -- keep a copy the page can read back: after a reload it gets the scaletta that is playing
    if show then reaper.SetExtState(EXT, "showdata", serializeShow(show), false) end
    return
  end
  if code == 250 then improvSet(parseShow(readChunks("improv"))) return end   -- Improv
  if code == 251 then improvClear() return end
  if code == 211 then saveShow(arg) return end
  if code == 212 then loadShow(arg) return end
  if code == 213 then deleteShow(arg) return end
  if code == 214 then startShow(arg) return end
  if code == 215 then stopShow() return end
  if code == 216 then continueShow() return end
  if code == 219 then rewindShow() return end          -- scaletta: back one bar
  if code == 217 then sendPattern(arg) return end
  if code == 220 then saveSound() return end           -- synth: save the current sound
  if code == 221 then loadSound(arg) return end        -- synth: load sound id
  if code == 222 then deleteSound(arg) return end      -- synth: delete sound id      -- pattern now (to try it)
  if code == 218 then                                  -- pattern settings: ofs + 2*lead
    reaper.SetExtState(EXT, "uno_ofs", tostring(arg % 2), true)
    reaper.SetExtState(EXT, "uno_lead", tostring(math.floor(arg / 2)), true)
    return
  end
  if AUTO_TRANSPORT and (code == 1 or code == 2 or code == 3) and not isPlaying() then
    playFromBar()
  end
  for _, l in ipairs(loopers) do
    if target == 0 or target == l.id then push(l.id, code, arg) end
  end
end

-- cmd format: "<session>~<seq>.<target>.<code>.<arg>_<seq>.<target>.<code>.<arg>..."
-- The web app resends every command until it sees it acknowledged, so nothing is lost
-- if two commands arrive between two runs of this script.
local function readCommands()
  local s = reaper.GetExtState(EXT, "cmd")
  if s == "" then return end
  local sess, list = s:match("^(%w+)~(.*)$")
  if not sess then return end
  if sess ~= lastSess then lastSess = sess; lastSeq = 0 end
  for seq, tgt, code, arg in list:gmatch("(%d+)%.(%d+)%.(%d+)%.(%d+)") do
    seq = tonumber(seq)
    if seq > lastSeq then
      lastSeq = seq
      handle(tonumber(tgt), tonumber(code), tonumber(arg))
    end
  end
end

---------------------------------------------------------------- state
local function buildState(now)
  local out = {}
  for _, l in ipairs(loopers) do
    local gb = l.id * 1024
    local g  = function(o) return reaper.gmem_read(gb + o) end
    local hb = g(0)
    local seen = hbSeen[l.id]
    if not seen or seen.hb ~= hb then hbSeen[l.id] = { hb = hb, time = now } end
    local alive = (now - hbSeen[l.id].time) < 1.0

    local secs = {}
    for s = 0, 7 do
      local o = 16 + s * 12
      local f = 120 + s * 6      -- filter, low, mid, high, fade gain, fade kind
      secs[#secs + 1] = string.format(
        '{"st":%s,"pend":%s,"has":%s,"lvl":%s,"pos":%s,"beats":%s,"lenSec":%s,"vol":%s,"pan":%s,' ..
        '"mute":%s,"cue":%s,"fil":%s,"lo":%s,"mid":%s,"hi":%s,"fadeG":%s,"fade":%s}',
        num(g(o)), num(g(o + 1)), num(g(o + 2)), num(math.min(1, g(o + 3))),
        num(g(o + 4)), num(g(o + 5)), num(g(o + 6)), num(g(o + 7)), num(g(o + 8)), num(g(o + 9)),
        num(g(o + 10)),
        num(g(f)), num(g(f + 1)), num(g(f + 2)), num(g(f + 3)), num(g(f + 4)), num(g(f + 5)))
    end

    out[#out + 1] = string.format(
      '{"id":%d,"name":%s,"color":%s,"alive":%s,"ver":%s,"beats":%s,"mode":%s,"pos":%s,' ..
      '"running":%s,"tsNum":%s,"tsDenom":%s,"lenSec":%s,"mon":%s,"canDouble":%s,"maxSec":%s,' ..
      '"undoSec":%s,"undo":%s,"fadeG":%s,"fade":%s,"fadeK":%s,' ..
      '"fil":%s,"lo":%s,"mid":%s,"hi":%s,"sections":[%s]}',
      l.id, jsonStr(l.name), jsonStr(l.color), alive and "true" or "false", num(g(11)),
      num(g(1)), num(g(2)), num(g(3)), num(g(4)), num(g(5)), num(g(9)), num(g(6)), num(g(7)),
      num(g(8)), num(g(10)), num(g(12)), num(g(13)), num(g(14)), num(g(15)), num(g(116)),
      num(g(112)), num(g(113)), num(g(114)), num(g(115)),
      table.concat(secs, ","))
  end

  local mem = {}
  for _, sl in ipairs(slots) do
    mem[#mem + 1] = sl.saved
      and string.format('{"slot":%d,"saved":%s,"n":%d,"tempo":%s}', sl.slot, jsonStr(sl.saved), sl.n,
                        jsonStr(sl.tempo or ""))
      or string.format('{"slot":%d}', sl.slot)
  end
  local jobJson = "null"
  if job and (not job.done or now - (job.doneAt or now) < 5) then
    jobJson = string.format('{"kind":%s,"slot":%d,"p":%s,"done":%s,"msg":%s,"err":%s}',
      jsonStr(job.kind), job.slot, num(job.p), job.done and "true" or "false",
      jsonStr(job.msg or ""), jsonStr(job.err or ""))
  end

  -- the master FX as the first looper holds it (they all hold the same)
  local gfx = { 0, 1, 1, 1 }
  local first = loopers[1]
  if first and hasMaster(first.id) then
    local gb = first.id * 1024
    gfx = { reaper.gmem_read(gb + 170), reaper.gmem_read(gb + 171), reaper.gmem_read(gb + 172), reaper.gmem_read(gb + 173) }
  end
  local syncJson = string.format('{"bar":%d,"auto":%d,"len":%d,"x":%d,"n":%d,"miss":%d,"out":%d}',
    sync.bar, syncSetting("drum_sync_auto", 0), syncSetting("drum_patlen", 1), sync.xruns, sync.n, sync.miss,
    midiOutOk() and 1 or 0)
  local drumsJson = string.format('{"n":%d,"mute":%d,"pend":%d,"gate":%d,"sync":%s,' ..
    '"uno":{"dev":%d,"name":%s,"last":%d,"sent":%d,"err":%s,"ofs":%d,"lead":%d,"api":%d,"route":%s}}',
    #drums.tracks, drums.mute, drums.want, gateAlive(now) and 1 or 0, syncJson,
    uno.dev, jsonStr(uno.name), uno.last, uno.sent, jsonStr(uno.err),
    unoSetting("uno_ofs", 0), unoSetting("uno_lead", 0), reaper.SendMIDIMessageToHardware and 1 or 0,
    jsonStr(uno.route or ""))

  return string.format(
    '{"t":%d,"proto":%d,"sess":%s,"ack":%d,"playing":%s,"tempo":%s,"loopers":[%s],"mem":[%s],' ..
    '"job":%s,"drums":%s,"synth":%s,"show":%s,"improv":%s,"gfx":{"fil":%s,"lo":%s,"mid":%s,"hi":%s},"vol":%s,"machines":%s}',
    tick, PROTO, jsonStr(lastSess), lastSeq, isPlaying() and "true" or "false",
    num(reaper.Master_GetTempo()), table.concat(out, ","), table.concat(mem, ","), jobJson, drumsJson, synthJson(),
    showState(), improvState(), num(gfx[1]), num(gfx[2]), num(gfx[3]), num(gfx[4]), volState(), machinesJson())
end

---------------------------------------------------------------- main loop
local lastErr = nil
local function step()
  local now = reaper.time_precise()
  tick = (tick + 1) % 1000000
  if now - lastScan > SCAN_EVERY then
    scan()
    scanDrums()
    scanUno()
    scanSynth()
    cleanDrumMidiOut()
    if now - synth.listAt > 10 then refreshSynthList(now) end
    if not job or job.done then refreshSlots(); refreshShowSlots() end
    lastScan = now
  end
  readCommands()
  runTempo()
  runDrums()
  runMachWrites()
  runSync()
  runShow()
  runImprov()
  runJob(now)
  reaper.SetExtState(EXT, "state", buildState(now), false)
end

local myToken = string.format("%.6f", reaper.time_precise())

local function main()
  -- another (newer) copy of the bridge took over: this one stops
  if reaper.GetExtState(EXT, "bridge_owner") ~= myToken then return end
  -- an error must never stop the bridge: log it once and keep going
  local ok, err = pcall(step)
  if not ok and err ~= lastErr then
    lastErr = err
    reaper.ShowConsoleMsg("GL-8 bridge: " .. tostring(err) .. "\n")
  end
  reaper.defer(main)
end

-- a previous copy of the bridge (e.g. an old version) is still running? stop it
reaper.SetExtState(EXT, "bridge_owner", myToken, false)

reaper.atexit(function()
  if reaper.GetExtState(EXT, "bridge_owner") == myToken then
    reaper.SetExtState(EXT, "state", "", false)
  end
end)

reaper.SetExtState(EXT, "cmd", "", false)
main()
