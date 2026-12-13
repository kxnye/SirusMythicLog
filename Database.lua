local _, ns = ...

local Store = {}
ns.Store = Store

local D = ns.Data
local Jobs = ns.Jobs

local concat = table.concat
local Text = ns.Text
local floor, min = math.floor, math.min
local find, match, sub = string.find, string.match, string.sub

local DB_VERSION = 7
local CHUNK_LINES = 1024
local CHUNK_BYTES = 16384
local MODS_CAP = 64
local ERRORS_CAP = 20
local CLEAN_CAP = 20
local LOAD_CAP = 20
local EVICTED_CAP = 64
local INSP_CAP = 64
local STATE_CAP = 64
local STATES_BYTES = 1048576
local ATIP_IDS = 512
local ATIP_PER = 4
local ATIP_BYTES = 131072
local SPARE = 1048576
local WARM_CHUNKS = 64
local LUA_LIMIT_KB = 614400
local LOW_CAP = 25165824
local HINT_SHARE = 0.75
local EVICT_ORDER = { manual = 1, trash = 2, dummy = 3, boss = 4 }

Store.DB_CAP = 50331648
Store.FIGHT_CAP = 20971520
Store.RESERVE = 262144
Store.CHUNK_LINES = CHUNK_LINES
Store.CHUNK_BYTES = CHUNK_BYTES

local db
local insp = {}
local cur, chunks
local sized, later = {}, {}
local lazy, deferring = false, false
local buf = {}
local bufN, bufBytes = 0, 0
local records, bytes, dropped = 0, 0, 0
local capped = false
local dbBytes = 0
local fights, fightOf, closing
local FightById, Summarize
local keepOf, onEvict
local shedJob, shedDone
local hinted = false
local whoOf = setmetatable({}, { __mode = "k" })
local sizeOf = setmetatable({}, { __mode = "k" })
local refsOf = setmetatable({}, { __mode = "k" })
local sigMemo, sigCount = {}, 0
local statesBytes
local tipIndex, tipIds, tipBytes

local function DropFights()
    fights, fightOf, closing = nil, nil, nil
end

local function Measure(session)
    local total = 0
    for _, chunk in ipairs(session.chunks) do
        total = total + #chunk + 1
    end
    return total
end

local function Size(session)
    local size = sizeOf[session]
    if not size then
        size = Measure(session)
        sizeOf[session] = size
    end
    return size
end

local function CleanRefs(line, used)
    for id in line:gmatch(";[gbs]=(%d+)") do
        used[tonumber(id)] = true
    end
end

local function ChunkRefs(chunk, used)
    local at = 1
    while true do
        local _, last = find(chunk, "STATIC;id=", at, true)
        if not last then return end
        local id = tonumber(match(chunk, "^%d+", last + 1))
        if id then
            used[id] = true
        end
        at = last + 1
    end
end

local function Refs(session)
    local refs = refsOf[session]
    if not refs then
        refs = {}
        for _, chunk in ipairs(session.chunks) do
            ChunkRefs(chunk, refs)
        end
        refsOf[session] = refs
    end
    return refs
end

local function Recount()
    dbBytes = 0
    for _, session in ipairs(db.sessions) do
        dbBytes = dbBytes + Measure(session)
    end
    for _, static in pairs(db.statics) do
        dbBytes = dbBytes + #(static.text or "") + 1
    end
    for _, line in ipairs(db.mods) do
        dbBytes = dbBytes + #line + 1
    end
    for _, line in ipairs(db.errors or {}) do
        dbBytes = dbBytes + #line + 1
    end
    for _, entries in ipairs({ db.clean, db.states }) do
        for _, entry in ipairs(entries) do
            for _, line in ipairs(entry.lines) do
                dbBytes = dbBytes + #line + 1
            end
        end
    end
    for _, line in pairs(db.away) do
        dbBytes = dbBytes + #line + 1
    end
    for _, list in ipairs({ db.load, db.evicted, db.atip }) do
        for _, line in ipairs(list) do
            dbBytes = dbBytes + #line + 1
        end
    end
end

local function RestartNumbering()
    if #db.sessions == 0 then
        db.nextId = 1
        if next(db.statics) == nil then
            db.staticNext = 1
        end
    end
end

function Store.Init(saved)
    if type(saved) ~= "table" then
        saved = {}
    end
    if (tonumber(saved.v) or 0) < 3 then
        saved.autoLog = false
    end
    saved.v = DB_VERSION
    local luaKB = collectgarbage("count")
    local gcKB, gcMs
    if luaKB > LUA_LIMIT_KB then
        local start = debugprofilestop()
        collectgarbage("collect")
        gcKB = collectgarbage("count")
        gcMs = debugprofilestop() - start
    end
    Store.luaKB0 = luaKB
    Store.liveKB0 = gcKB or luaKB
    Store.capDropped = Store.liveKB0 > LUA_LIMIT_KB
    if Store.capDropped then
        Store.DB_CAP = LOW_CAP
    end
    saved.cap = Store.DB_CAP
    if saved.trash == nil then
        saved.trash = true
    end
    if saved.enabled == nil then
        saved.enabled = true
    end
    if saved.dummy == nil then
        saved.dummy = true
    end
    if saved.boss == nil then
        saved.boss = true
    end
    for _, key in ipairs({ "sessions", "statics", "staticLast", "mods", "ui", "clean", "load", "evicted", "states", "atip", "away" }) do
        if type(saved[key]) ~= "table" then
            saved[key] = {}
        end
    end
    if type(saved.errors) ~= "table" then
        saved.errors = nil
    end
    saved.insp = nil
    saved.ui.mine = nil
    for _, session in ipairs(saved.sessions) do
        if type(session.chunks) ~= "table" then
            session.chunks = {}
        end
    end
    for _, entries in ipairs({ saved.clean, saved.states }) do
        for _, entry in ipairs(entries) do
            if type(entry.lines) ~= "table" then
                entry.lines = {}
            end
        end
    end
    saved.nextId = tonumber(saved.nextId) or (#saved.sessions + 1)
    saved.staticNext = tonumber(saved.staticNext) or 1
    local probe, safe = {}, {}
    for byte = 1, 255 do
        if byte ~= 26 then
            probe[#probe + 1] = string.char(byte)
            if byte ~= 10 and byte ~= 13 then
                safe[#safe + 1] = string.char(byte)
            end
        end
    end
    saved.probe7 = concat(safe)
    SirusMythicLogProbe = concat(probe)
    db = saved
    DropFights()
    RestartNumbering()
    Recount()
    local ms = debugprofilestop() - (ns.loadStart or 0) - (gcMs or 0)
    Store.loadLine = ns.KV("LOAD", "at", time(), "ms", floor(ms + 0.5), "dbKB", floor(dbBytes / 1024 + 0.5),
        "luaKB", floor(luaKB + 0.5), "gcKB", gcKB and floor(gcKB + 0.5),
        "gcMs", gcMs and floor(gcMs + 0.5))
    Store.loadProbe = floor(ms + 0.5) .. "," .. floor(dbBytes / 1024 + 0.5) .. "," .. floor(luaKB + 0.5)
    Store.AddLine(db.load, Store.loadLine, LOAD_CAP)
    if #db.sessions > 0 then
        Jobs.Add("warm", Store.Warm)
    end
    return db
end

function Store.DbBytes()
    return dbBytes + bufBytes
end

function Store.Current()
    return cur
end

function Store.Stats()
    return records, bytes, dropped, capped
end

function Store.Entries()
    return db and db.sessions or {}
end

function Store.UI()
    return db.ui
end

function Store.Owner()
    return GetRealmName(), UnitGUID("player")
end

function Store.Owns(entry, realm, guid)
    return guid ~= nil and entry.player == guid and (entry.realm == nil or entry.realm == realm)
end

local function Fits(total, spare)
    return total + Store.RESERVE + spare <= Store.DB_CAP
end

function Store.Room()
    return Fits(Store.DbBytes(), 0)
end

function Store.Hooks(keep, evicted)
    keepOf, onEvict = keep, evicted
end

function Store.PeekId()
    return #db.sessions == 0 and 1 or db.nextId
end

function Store.NextId()
    local id = db.nextId
    db.nextId = id + 1
    return id
end

function Store.Flush()
    if not cur or bufN == 0 then return end
    if lazy then
        local list = { counted = bufBytes }
        for i = 1, bufN do
            list[i] = buf[i]
        end
        chunks[#chunks + 1] = ""
        later[#chunks] = list
        lazy = false
    else
        chunks[#chunks + 1] = concat(buf, "\n", 1, bufN)
    end
    dbBytes = dbBytes + bufBytes
    for i = 1, bufN do
        buf[i] = nil
    end
    bufN, bufBytes = 0, 0
    cur.bytes, cur.records, cur.dropped = bytes, records, dropped
end

local function Push(line)
    local size = 0
    if type(line) == "table" and not deferring then
        line = Text(line)
    end
    if type(line) == "table" then
        lazy = true
    else
        size = #line + 1
        if find(line, "STATIC;id=", 1, true) then
            ChunkRefs(line, Refs(cur))
        end
    end
    bufN = bufN + 1
    buf[bufN] = line
    bufBytes = bufBytes + size
    bytes = bytes + size
    records = records + 1
    if bufN >= CHUNK_LINES or bufBytes >= CHUNK_BYTES then
        Store.Flush()
    end
    return records
end

local Shed, Cap

local function Check(index)
    if bytes + Store.RESERVE > Store.FIGHT_CAP then
        Cap(true)
        return index
    end
    local used = dbBytes + bufBytes + Store.RESERVE
    if used + SPARE > Store.DB_CAP and not shedJob and not shedDone then
        shedJob = Jobs.Add("shed", Shed, true)
    end
    if not hinted and used > Store.DB_CAP * HINT_SHARE then
        hinted = true
        ns.Print("место для логов занято на 75%: отправьте файл на upload.sirusmythic.ru и нажмите «Очистить всё» в /sml")
    end
    if used > Store.DB_CAP then
        Jobs.Finish(shedJob)
        if dbBytes + bufBytes + Store.RESERVE > Store.DB_CAP then
            Cap()
        end
    end
    return index
end

function Store.Write(line)
    if not cur or not line then return nil end
    if capped then
        dropped = dropped + 1
        return nil
    end
    return Check(Push(line))
end

function Store.Reserve(n, size)
    if not cur then return nil end
    if capped then
        dropped = dropped + n
        return nil
    end
    Store.Flush()
    local slot = #chunks + 1
    chunks[slot] = ""
    sized[slot] = size ~= nil
    size = size or 1
    dbBytes = dbBytes + size
    bytes = bytes + size
    records = records + n
    cur.bytes, cur.records = bytes, records
    if n > 0 then
        Check(records)
    end
    return slot
end

function Store.Fill(slot, text)
    if not cur or sized[slot] == nil then return false end
    chunks[slot] = text
    ChunkRefs(text, Refs(cur))
    local size = #text
    if not sized[slot] then
        dbBytes = dbBytes + size
        bytes = bytes + size
        cur.bytes = bytes
    end
    sized[slot] = nil
    if sizeOf[cur] then
        sizeOf[cur] = sizeOf[cur] + size
    end
    return true
end

function Store.ReplaceLast(index, line)
    if not cur or capped or index ~= records or bufN == 0 then return false end
    local delta = #line - #buf[bufN]
    if find(line, "STATIC;id=", 1, true) then
        ChunkRefs(line, Refs(cur))
    end
    buf[bufN] = line
    bufBytes = bufBytes + delta
    bytes = bytes + delta
    return true
end

function Store.Force(line)
    if cur and line then
        return Push(line)
    end
end

function Store.Settle()
    deferring = false
    while true do
        local slot, list = next(later)
        if not slot then return end
        later[slot] = nil
        local text = {}
        for i = 1, #list do
            text[i] = Text(list[i])
        end
        text = concat(text, "\n")
        chunks[slot] = text
        ChunkRefs(text, Refs(cur))
        local size = #text + 1 - list.counted
        dbBytes = dbBytes + size
        bytes = bytes + size
        cur.bytes = bytes
        if sizeOf[cur] then
            sizeOf[cur] = sizeOf[cur] + #text
        end
        Jobs.Yield()
    end
end

function Store.AddLine(list, line, cap)
    if #list >= cap then
        dbBytes = dbBytes - #list[1] - 1
        table.remove(list, 1)
    end
    list[#list + 1] = line
    dbBytes = dbBytes + #line + 1
end

function Store.Inspected(guid, text)
    if not insp[guid] then
        local count = 0
        for _ in pairs(insp) do
            count = count + 1
        end
        if count >= INSP_CAP then
            local oldest, oldestAt
            for key, line in pairs(insp) do
                local at = tonumber(match(line, ";at=(%d+)")) or 0
                if not oldestAt or at < oldestAt then
                    oldest, oldestAt = key, at
                end
            end
            if oldest then
                insp[oldest] = nil
            end
        end
    end
    insp[guid] = text
end

function Store.InspectOf(guid)
    return insp[guid]
end

function Store.ReplaceChunk(session, index, text)
    local old = session.chunks[index]
    if not old then return false end
    session.chunks[index] = text
    local delta = #text - #old
    dbBytes = dbBytes + delta
    session.bytes = (session.bytes or 0) + delta
    if sizeOf[session] then
        sizeOf[session] = sizeOf[session] + delta
    end
    if refsOf[session] then
        ChunkRefs(text, refsOf[session])
    end
    local fight = fightOf and fightOf[session]
    if fight then
        Summarize(fight)
    end
    return true
end

function Store.Holds(session)
    for _, entry in ipairs(db.sessions) do
        if entry == session then return true end
    end
    return false
end

function Store.ChunkCount(session)
    return #session.chunks
end

FightById = function(id)
    if not fights or id == nil then return nil end
    for _, fight in ipairs(fights) do
        local first = fight.first or fight.entries[#fight.entries]
        if first.kind ~= "snap" and first.id == id then
            return fight
        end
    end
    return nil
end

function Store.Open(session)
    cur = session
    chunks = session.chunks
    sized, later, lazy, deferring = {}, {}, false, true
    records, bytes, dropped = 0, 0, 0
    capped, shedDone = false, false
    Refs(session)
    db.sessions[#db.sessions + 1] = session
    if fights then
        local fight = session.kind ~= "snap" and FightById(session.id)
        if fight then
            for i, other in ipairs(fights) do
                if other == fight then
                    table.remove(fights, i)
                    break
                end
            end
            table.insert(fight.entries, 1, session)
        else
            fight = { entries = { session } }
        end
        table.insert(fights, 1, fight)
        fightOf[session] = fight
        closing = nil
    end
end

function Store.Close(state)
    Store.Flush()
    Store.Settle()
    cur.bytes, cur.records, cur.dropped = bytes, records, dropped
    cur.state = capped and "capped" or state
    local closed = cur
    closing = fightOf and fightOf[closed] or nil
    cur, chunks = nil, nil
    return closed
end

function Store.Append(session, line)
    if session == cur then
        Store.Force(line)
        return
    end
    line = Text(line)
    session.chunks[#session.chunks + 1] = line
    dbBytes = dbBytes + #line + 1
    session.bytes = (session.bytes or 0) + #line + 1
    if sizeOf[session] then
        sizeOf[session] = sizeOf[session] + #line + 1
    end
    if refsOf[session] then
        ChunkRefs(line, refsOf[session])
    end
    local fight = fightOf and fightOf[session]
    if fight then
        Summarize(fight)
    end
end

function Store.Static(guid, text)
    local last = db.staticLast[guid]
    local known = last and db.statics[last]
    if known and known.text == text then return last end
    for id, static in pairs(db.statics) do
        if static.guid == guid and static.text == text then
            db.staticLast[guid] = id
            return id
        end
    end
    local id = db.staticNext
    db.staticNext = id + 1
    db.statics[id] = { guid = guid, text = text }
    db.staticLast[guid] = id
    dbBytes = dbBytes + #text + 1
    return id
end

function Store.LastStatic(key)
    local id = db.staticLast[key]
    local static = id and db.statics[id]
    if not static then return nil end
    return id, static.text
end

function Store.AddMod(line)
    line = Text(line)
    local list = db.mods
    if #list >= MODS_CAP then
        dbBytes = dbBytes - #list[1] - 1
        table.remove(list, 1)
    end
    list[#list + 1] = line
    dbBytes = dbBytes + #line + 1
end

function Store.AddError(line)
    if type(db.errors) ~= "table" then
        db.errors = {}
    end
    local list = db.errors
    if #list >= ERRORS_CAP then
        dbBytes = dbBytes - #list[1] - 1
        table.remove(list, 1)
    end
    list[#list + 1] = line
    dbBytes = dbBytes + #line + 1
end

Summarize = function(fight)
    local parts = fight.entries
    local first, newest = parts[#parts], parts[1]
    local ms, bytes, weighted, weight = 0, 0, 0, 0
    fight.current, fight.dps = nil, nil
    for _, entry in ipairs(parts) do
        ms = ms + (entry.ms or 0)
        bytes = bytes + (entry.bytes or 0)
        if entry.dps and (entry.ms or 0) > 0 then
            weighted = weighted + entry.dps * entry.ms
            weight = weight + entry.ms
        end
        if entry == cur then
            fight.current = true
        end
    end
    fight.first, fight.ms, fight.bytes = first, ms, bytes
    if #parts == 1 then
        fight.dps = first.dps
    elseif weight > 0 then
        fight.dps = floor(weighted / weight + 0.5)
    end
    fight.open = newest.state == "open" and not fight.current
    fight.capped = newest.state == "capped"
    return fight
end

function Store.Fights()
    if fights then
        local live = cur and fightOf[cur]
        if live then
            Summarize(live)
        end
        if closing and closing ~= live then
            Summarize(closing)
        end
        return fights
    end
    local list, byId, of = {}, {}, setmetatable({}, { __mode = "k" })
    for index = #db.sessions, 1, -1 do
        local entry = db.sessions[index]
        local fight = entry.kind ~= "snap" and byId[entry.id]
        if not fight then
            fight = { entries = {} }
            list[#list + 1] = fight
            if entry.kind ~= "snap" then
                byId[entry.id] = fight
            end
        end
        fight.entries[#fight.entries + 1] = entry
        of[entry] = fight
    end
    for _, fight in ipairs(list) do
        Summarize(fight)
    end
    fights, fightOf = list, of
    closing = cur == nil and #db.sessions > 0 and of[db.sessions[#db.sessions]] or nil
    return list
end

function Store.Fight(id)
    if not fights then
        Store.Fights()
    end
    return FightById(id)
end

local function Recorded(entry)
    local chunks = entry.chunks
    local count = #chunks
    for i = 1, min(count, 2) do
        local chunk = chunks[i == 1 and 1 or count]
        local line = type(chunk) == "string" and match(chunk, "\nPLAYER;([^\n]*)")
        if line then
            local spec = ns.MainTab(match(chunk, "\nTALENTGROUP;[^\n]-;points=(%d+)/(%d+)/(%d+)"))
            if not spec then
                for id in chunk:gmatch("\nSTATIC;id=(%d+)") do
                    local static = db.statics[tonumber(id)]
                    local text = static and static.text
                    if text and find(text, "TALENTGROUP;", 1, true) then
                        spec = ns.MainTab(match(text, "TALENTGROUP;[^\n]-;points=(%d+)/(%d+)/(%d+)"))
                        break
                    end
                end
            end
            return match(line, ";classToken=([^;]*)"), spec, match(line, "^name=([^;]*)")
        end
    end
end

function Store.Who(entry)
    local who = whoOf[entry]
    if who ~= nil then return who end
    local class, spec, name = entry.classToken, entry.spec, entry.name
    if class == nil then
        class, spec, name = Recorded(entry)
    end
    local icons = class and D.SPEC_ICON[class]
    local icon = icons and spec and icons[spec]
    who = icon and { icon = icon, class = class, name = name } or false
    whoOf[entry] = who
    return who
end

function Store.FightOf(entry)
    for _, fight in ipairs(Store.Fights()) do
        for _, part in ipairs(fight.entries) do
            if part == entry then return fight end
        end
    end
    return nil
end

function Store.LastOpen()
    for i = #db.sessions, 1, -1 do
        local session = db.sessions[i]
        if session.kind ~= "snap" then return session.state == "open" and session or nil end
    end
    return nil
end

local function PinnedRefs(used)
    for _, entries in ipairs({ db.clean, db.states }) do
        for _, entry in ipairs(entries) do
            for _, line in ipairs(entry.lines) do
                CleanRefs(line, used)
            end
        end
    end
    return used
end

local function DropUnusedStatics()
    local used = {}
    for _, session in ipairs(db.sessions) do
        for id in pairs(Refs(session)) do
            used[id] = true
        end
    end
    PinnedRefs(used)
    local freed = 0
    for id, static in pairs(db.statics) do
        if not used[id] then
            freed = freed + #(static.text or "") + 1
            db.statics[id] = nil
        end
    end
    for guid, id in pairs(db.staticLast) do
        if not db.statics[id] then
            db.staticLast[guid] = nil
        end
    end
    return freed
end

function Store.Remove(entry)
    if entry == cur then return false end
    for i, session in ipairs(db.sessions) do
        if session == entry then
            table.remove(db.sessions, i)
            DropFights()
            dbBytes = dbBytes - Size(entry) - DropUnusedStatics()
            RestartNumbering()
            shedDone = false
            return true
        end
    end
    return false
end

local function Removable(fight, keep)
    for _, entry in ipairs(fight.entries) do
        if entry == cur or keep[entry] then return false end
    end
    return true
end

local function Plan(keep, spare)
    local total = Store.DbBytes()
    if Fits(total, spare) then return nil end
    local count, pinned = {}, {}
    for _, session in ipairs(db.sessions) do
        for id in pairs(Refs(session)) do
            count[id] = (count[id] or 0) + 1
        end
    end
    PinnedRefs(pinned)
    local function Free(id)
        local static = db.statics[id]
        if static and not pinned[id] then
            total = total - #(static.text or "") - 1
        end
    end
    for id in pairs(db.statics) do
        if not count[id] then
            Free(id)
        end
    end
    local list, drop, gone = Store.Fights(), {}, {}
    local order = {}
    for index = #list, 1, -1 do
        order[#order + 1] = list[index]
    end
    table.sort(order, function(a, b)
        local ka, kb = EVICT_ORDER[Store.KindOf(a.first)] or 4, EVICT_ORDER[Store.KindOf(b.first)] or 4
        if ka ~= kb then return ka < kb end
        return (a.first.id or 0) < (b.first.id or 0)
    end)
    for _, fight in ipairs(order) do
        if Removable(fight, keep) then
            gone[#gone + 1] = fight
            for _, entry in ipairs(fight.entries) do
                drop[entry] = true
                total = total - Size(entry)
                for id in pairs(Refs(entry)) do
                    count[id] = count[id] - 1
                    if count[id] == 0 then
                        Free(id)
                    end
                end
            end
            if Fits(total, spare) then
                return drop, gone, total
            end
        end
    end
    return nil
end

function Store.KindOf(entry)
    if entry.manual then return "manual" end
    if entry.mode == "trash" then return "trash" end
    if entry.mode == "boss" then return "boss" end
    return "dummy"
end

local function Evicted(gone, why)
    for _, fight in ipairs(gone) do
        for _, entry in ipairs(fight.entries) do
            Store.AddLine(db.evicted, ns.KV("EV", "at", time(), "id", entry.id, "part", entry.part,
                "mode", Store.KindOf(entry), "bytes", Size(entry), "started", entry.started, "why", why), EVICTED_CAP)
        end
    end
end

local function Drop(drop, total)
    local kept = {}
    for _, session in ipairs(db.sessions) do
        if not drop[session] then
            kept[#kept + 1] = session
        end
    end
    db.sessions = kept
    DropFights()
    DropUnusedStatics()
    RestartNumbering()
    dbBytes = total - bufBytes
end

local function Keep()
    return keepOf and keepOf() or {}
end

function Store.Full()
    return not Store.Room() and not Plan(Keep(), 0)
end

local function WarmRefs(session)
    if refsOf[session] then return end
    local refs = {}
    for i, chunk in ipairs(session.chunks) do
        ChunkRefs(chunk, refs)
        if i % WARM_CHUNKS == 0 then
            Jobs.Yield()
        end
    end
    refsOf[session] = refsOf[session] or refs
end

function Store.Warm()
    for _, session in ipairs(db.sessions) do
        WarmRefs(session)
        if session ~= cur then
            Size(session)
        end
        Jobs.Yield()
    end
end

function Store.Evict(spare)
    local drop, gone, total = Plan(Keep(), spare or 0)
    if not drop then return nil end
    Drop(drop, total)
    Evicted(gone, "db")
    if onEvict then
        onEvict(gone)
    end
    return gone
end

Shed = function()
    Store.Warm()
    shedJob = nil
    if not cur or capped then return end
    if not (Store.Evict(SPARE) or Store.Evict(0)) then
        shedDone = true
    end
end

Cap = function(fight)
    capped = true
    ns.Recorder.Warn("cap", bytes)
    ns.Recorder.Throttle()
    if fight then
        ns.Print(("запись боя дошла до предела %d МБ, дальше в этом бою записывается только итог"):format(floor(Store.FIGHT_CAP / 1048576)))
    else
        ns.Print("место для логов закончилось, дальше в этом бою записывается только итог. Отправьте файл на upload.sirusmythic.ru и нажмите «Очистить всё» в /sml")
    end
end

function Store.Reset()
    if cur then return false end
    db.sessions = {}
    DropFights()
    db.statics = {}
    db.staticLast = {}
    db.mods = {}
    db.errors = nil
    db.clean = {}
    db.evicted = {}
    db.states = {}
    db.atip = {}
    db.away = {}
    sigMemo, sigCount, statesBytes, tipIndex = {}, 0, nil, nil
    dbBytes = 0
    Recount()
    shedDone = false
    RestartNumbering()
    return true
end

local function CleanEntry(create)
    local realm, guid = Store.Owner()
    if not guid then return nil end
    for _, entry in ipairs(db.clean) do
        if Store.Owns(entry, realm, guid) then return entry end
    end
    if not create then return nil end
    local entry = { player = guid, realm = realm, lines = {} }
    db.clean[#db.clean + 1] = entry
    return entry
end

function Store.LastClean()
    local entry = CleanEntry(false)
    return entry and entry.lines[#entry.lines]
end

function Store.AddClean(line, info)
    local entry = CleanEntry(true)
    for key, value in pairs(info) do
        entry[key] = value
    end
    local lines = entry.lines
    lines[#lines + 1] = line
    dbBytes = dbBytes + #line + 1
    if #lines <= CLEAN_CAP then return end
    local gone = {}
    while #lines > CLEAN_CAP do
        local old = table.remove(lines, 1)
        dbBytes = dbBytes - #old - 1
        CleanRefs(old, gone)
    end
    local kept = PinnedRefs({})
    for id in pairs(kept) do
        gone[id] = nil
    end
    if next(gone) then
        dbBytes = dbBytes - DropUnusedStatics()
    end
end

function Store.Ready()
    return db ~= nil
end

function Store.AddLoad(line)
    Store.AddLine(db.load, line, LOAD_CAP)
end

function Store.SetAway(guid, line)
    local old = db.away[guid]
    dbBytes = dbBytes + #line + 1 - (old and #old + 1 or 0)
    db.away[guid] = line
end

function Store.TakeAway(guid)
    local line = db.away[guid]
    if line then
        db.away[guid] = nil
        dbBytes = dbBytes - #line - 1
    end
    return line
end

local function StatesBytes()
    if not statesBytes then
        statesBytes = 0
        for _, entry in ipairs(db.states) do
            for _, line in ipairs(entry.lines) do
                statesBytes = statesBytes + #line + 1
            end
        end
    end
    return statesBytes
end

local function StateEntry(create)
    local realm, guid = Store.Owner()
    if not guid then return nil end
    for _, entry in ipairs(db.states) do
        if Store.Owns(entry, realm, guid) then return entry end
    end
    if not create then return nil end
    local entry = { player = guid, realm = realm, lines = {} }
    db.states[#db.states + 1] = entry
    return entry
end

local function SigOf(line, sigOf)
    local sig = sigMemo[line]
    if sig == nil then
        if sigCount >= 4 * STATE_CAP then
            sigMemo, sigCount = {}, 0
        end
        sig = sigOf(line) or false
        sigMemo[line] = sig
        sigCount = sigCount + 1
    end
    return sig
end

function Store.FindState(sig, sigOf)
    local entry = StateEntry(false)
    if not entry then return nil end
    local lines = entry.lines
    for i = #lines, 1, -1 do
        local line = lines[i]
        if sigMemo[line] == nil then
            Jobs.Yield()
        end
        if lines[i] ~= line then return nil end
        if SigOf(line, sigOf) == sig then return i end
    end
end

local function DropStateLine(entry, index)
    local old = table.remove(entry.lines, index)
    dbBytes = dbBytes - #old - 1
    statesBytes = StatesBytes() - #old - 1
    sigMemo[old] = nil
    return old
end

function Store.AddState(line, info, sig)
    local entry = StateEntry(true)
    for key, value in pairs(info) do
        entry[key] = value
    end
    local size = StatesBytes()
    local gone = {}
    while #entry.lines >= STATE_CAP do
        CleanRefs(DropStateLine(entry, 1), gone)
        size = StatesBytes()
    end
    while size + #line + 1 > STATES_BYTES do
        local most
        for _, other in ipairs(db.states) do
            if #other.lines > 0 and (not most or #other.lines > #most.lines) then
                most = other
            end
        end
        if not most then break end
        CleanRefs(DropStateLine(most, 1), gone)
        size = StatesBytes()
    end
    entry.lines[#entry.lines + 1] = line
    dbBytes = dbBytes + #line + 1
    statesBytes = StatesBytes() + #line + 1
    sigMemo[line] = sig
    sigCount = sigCount + 1
    if next(gone) then
        for id in pairs(PinnedRefs({})) do
            gone[id] = nil
        end
        if next(gone) then
            dbBytes = dbBytes - DropUnusedStatics()
        end
    end
end

function Store.ReplaceState(index, line)
    local entry = StateEntry(false)
    local old = entry and entry.lines[index]
    if not old then return false end
    entry.lines[index] = line
    dbBytes = dbBytes + #line - #old
    statesBytes = StatesBytes() + #line - #old
    sigMemo[line], sigMemo[old] = sigMemo[old], nil
    return old
end

function Store.StateLine(index)
    local entry = StateEntry(false)
    return entry and entry.lines[index]
end

local function TipIndex()
    if tipIndex then return end
    tipIndex, tipIds, tipBytes = {}, 0, 0
    for _, line in ipairs(db.atip) do
        local sp, k = match(line, "^ATIP;sp=(%d+);k=(%d+);text=")
        sp, k = tonumber(sp), tonumber(k)
        if sp and k then
            local known = tipIndex[sp]
            if not known then
                known = { n = 0 }
                tipIndex[sp] = known
                tipIds = tipIds + 1
            end
            known[sub(line, #("ATIP;sp=" .. sp .. ";k=" .. k .. ";text=") + 1)] = k
            known.n = math.max(known.n, k)
        end
        tipBytes = tipBytes + #line + 1
    end
end

function Store.AuraTip(sp, text)
    TipIndex()
    local known = tipIndex[sp]
    local escaped = ns.Esc(text)
    if known and known[escaped] then return known[escaped] end
    if not known and tipIds >= ATIP_IDS then return nil end
    if known and known.n >= ATIP_PER then return nil end
    local k = known and known.n + 1 or 1
    local line = "ATIP;sp=" .. sp .. ";k=" .. k .. ";text=" .. escaped
    if tipBytes + #line + 1 > ATIP_BYTES then return nil end
    if not known then
        known = { n = 0 }
        tipIndex[sp] = known
        tipIds = tipIds + 1
    end
    known[escaped], known.n = k, k
    db.atip[#db.atip + 1] = line
    tipBytes = tipBytes + #line + 1
    dbBytes = dbBytes + #line + 1
    return k
end
