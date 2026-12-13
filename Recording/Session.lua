local addonName, ns = ...

local Session = {}
ns.Session = Session

local Store, Recorder, Target, Instance, Boss, Journal = ns.Store, ns.Recorder, ns.Target, ns.Instance, ns.Boss, ns.Journal
local Cache, Modifier, Jobs = ns.Cache, ns.Modifier, ns.Jobs
local KV, Line, ProbeLine, Print, InCombat, MsSince = ns.KV, ns.Line, ns.ProbeLine, ns.Print, ns.InCombat, ns.MsSince

local format, floor, max = string.format, math.floor, math.max
local create, resume, status, yield = coroutine.create, coroutine.resume, coroutine.status, coroutine.yield

local OFF, IDLE, ARMED, REC = "off", "idle", "armed", "rec"
local DUMMY, BOSS, TRASH = "dummy", "boss", "trash"
local ENCOUNTER = "encounter"
local WIN, LOST, WIPE = "win", "lost", "wipe"
local CLOSING = { [BOSS] = true, [WIN] = true, [LOST] = true }
local RESULT = { [BOSS] = "kill", [WIN] = "win", [LOST] = "lost", [WIPE] = "wipe" }
local DR_WINDOW = 300
local REGEN_GRACE = 30
local BOSS_GRACE = 5
local KILL_GRACE = 3
local TRASH_GRACE = 3
local ENCOUNTER_STEP = 1
local ENCOUNTER_ACTIVE = 5
local ENCOUNTER_CAP = 900
local ENGAGE_STEP = 1
local MANUAL_IDLE = 600
local RESUME_WINDOW = 3600
local MOD_WAIT = 15
local SNAP_QUIET = 2
local TIME_SLICE = 2
local STEP_SLICE = 0.5
local TIME_TRIES = 48
local TIME_FRAME = 0.01

local state = IDLE
local db
local armed
local session, lastSession, lastEndAt
local resumable
local fullSaid
local lastForm
local postPending
local regenT, endT
local pullAt, pullSrv, killAt, killSrv, killGame, killLadder, finish
local frameAt, frameSrv
local watchFrom, quietAt
local encounter, encounterEntries, encounterSeen
local graceWhy
local encounterEvents = 0
local encounterRegistered = false
local hookedClear = false
local auraWatching = false
local settling
local modWatch
local timeStep, timeTimer
local timeTries = 0
local logOurs, logSeenOn, logOptOut = false, nil, false
local Stop
local engageCheck
local Guard
local final

local frame = CreateFrame("Frame")

local addonListen = false
local drTimer, drFor, recMode

local function DrOpen()
    return lastEndAt ~= nil and lastSession ~= nil and lastSession.mode ~= BOSS and lastSession.mode ~= TRASH
        and GetTime() - lastEndAt <= DR_WINDOW
end

local function AddonListen()
    local want = (state == ARMED and armed ~= nil and armed.mode == DUMMY)
        or (state == REC and recMode == DUMMY) or DrOpen()
    want = want and true or false
    if want and state == IDLE and lastEndAt and not (drTimer.running and drFor == lastEndAt) then
        drFor = lastEndAt
        drTimer.Start(DR_WINDOW - (GetTime() - lastEndAt) + 0.1)
    end
    if want == addonListen then return end
    addonListen = want
    if want then
        frame:RegisterEvent("CHAT_MSG_ADDON")
    else
        frame:UnregisterEvent("CHAT_MSG_ADDON")
    end
end

drTimer = ns.NewTimer(AddonListen)

local function UpdateUI()
    ns.Button.Refresh()
    ns.Panel.Refresh()
    ns.CleanStats.StateChanged()
    AddonListen()
end

local function Fault(where, err)
    if Recorder.Active() then
        Recorder.Warn("error", where .. ": " .. tostring(err))
    elseif db then
        Store.AddError(KV("ERROR", "time", ns.Stamp(), "where", where, "text", tostring(err)))
    end
    ns.SayError()
end

local function Held()
    return final ~= nil and not final.inside and not final.job.done
end

local function After(fn)
    if Held() then
        final.tails[#final.tails + 1] = fn
    else
        fn()
    end
end

local pend
local starting
local opening

local function Opened()
    local job = opening
    opening = nil
    Jobs.Finish(job)
end

local function Settle(all)
    local entry = final
    if entry and not entry.inside then
        Jobs.Finish(entry.job)
        if final == entry then
            final = nil
        end
    end
    local job = pend
    if job and Jobs.Current() ~= job then
        pend = nil
        Jobs.Finish(job)
    end
    if all then
        Cache.Posted()
    end
end

local function Pend(where, fn)
    if pend then
        Jobs.Cancel(pend)
    end
    if where ~= "start" then
        starting = nil
    end
    Recorder.Arm()
    local job
    job = Jobs.Add(where, function()
        fn()
        if pend == job then
            pend = nil
        end
    end)
    pend = job
    return job
end

local function Unpend()
    if pend and pend.where == "arm" then
        Jobs.Cancel(pend)
        pend = nil
        if state == IDLE and not final then
            Recorder.Disarm()
        end
    end
end

Session.Settle = Settle

local function RunStep(entry, fn)
    local co = create(fn)
    entry.inside = true
    local ok, err = resume(co)
    while ok and status(co) == "suspended" do
        entry.inside = false
        yield()
        entry.inside = true
        ok, err = resume(co)
    end
    entry.inside = false
    if not ok then
        Fault("stop", err)
    end
end

local function Finalize(steps)
    local entry = { tails = {} }
    final = entry
    Recorder.Arm()
    entry.job = Jobs.Add("stop", function()
        for _, fn in ipairs(steps) do
            RunStep(entry, fn)
            Jobs.Yield()
        end
        if state ~= ARMED then
            Recorder.Disarm()
        end
        local tails = entry.tails
        local i = 1
        while tails[i] do
            RunStep(entry, tails[i])
            i = i + 1
            Jobs.Yield()
        end
        if final == entry then
            final = nil
        end
    end)
end

Cache.Held = Held
Cache.Defer = function(fn)
    final.tails[#final.tails + 1] = fn
    return true
end

local laterFn
local later = ns.NewTimer(function()
    local fn = laterFn
    laterFn = nil
    if fn and state ~= REC then
        fn()
    end
    ns.CleanStats.Resume()
end)

local function Later(seconds, fn)
    laterFn = fn
    later.Start(seconds)
end

local function CancelLater()
    laterFn = nil
    later.Stop()
end

local CheckEncounter

local grace = ns.NewTimer(function()
    if state ~= REC then return end
    if graceWhy == ENCOUNTER then
        CheckEncounter()
    elseif CLOSING[graceWhy] or not InCombat() then
        Stop(graceWhy or "idle")
    end
end)

local function Wait(why, seconds)
    graceWhy = why
    grace.Start(seconds)
end

local function GroupInCombat()
    local raid = GetNumRaidMembers()
    if raid > 0 then
        for i = 1, raid do
            if UnitAffectingCombat("raid" .. i) then return true end
        end
        return false
    end
    for i = 1, GetNumPartyMembers() do
        if UnitAffectingCombat("party" .. i) then return true end
    end
    return false
end

local function EncounterAlive()
    local now = GetTime()
    local idle = false
    for _, subject in ipairs(Recorder.Subjects()) do
        if not subject.dead then
            local unit = Boss.Find(subject.guid, subject.unit)
            if unit then
                if UnitAffectingCombat(unit) and not UnitIsDead(unit) then return true end
                idle = true
            else
                local seen = Boss.Seen(subject.guid)
                if seen and not seen.kill and now - seen.last <= ENCOUNTER_ACTIVE then return true end
            end
        end
    end
    return not idle and GroupInCombat()
end

local function LastActivityT()
    local last
    for _, subject in ipairs(Recorder.Subjects()) do
        local seen = Boss.Seen(subject.guid)
        if seen and (not last or seen.last > last) then
            last = seen.last
        end
    end
    if last and session and session.t0 then
        return max(0, floor((last - session.t0) * 1000 + 0.5))
    end
    return Recorder.Now()
end

local refreshing

local function RefreshArmed()
    refreshing = nil
    if state ~= ARMED or not armed or armed.resume or armed.pending or InCombat() then return end
    local entry = armed
    if Cache.Take() and armed == entry and state == ARMED then
        armed.snap = Cache.Copy()
        Cache.Render(armed.snap)
    end
end

local settle = ns.NewTimer(function()
    if not refreshing then
        refreshing = Jobs.Add("arm", function()
            local ok, err = Jobs.Call(RefreshArmed)
            if not ok then
                Fault("settle", err)
            end
        end)
    end
end)

local function Unsettled()
    settle.Start(SNAP_QUIET)
end

local readying

local function Wanted()
    return db ~= nil and ((db.enabled and (db.dummy or db.boss or db.trash)) or ns.Panel.Shown())
end

local ready = ns.NewTimer(function()
    if readying or state == REC or InCombat() or not Cache.Stale() or not Wanted() then return end
    readying = Jobs.Add("ready", function()
        if state ~= REC and not InCombat() then
            Cache.Book()
            Cache.Render(Cache.Take())
        end
        readying = nil
    end)
end)

local function Ready()
    ready.Start(SNAP_QUIET)
end

function Session.Prepare()
    if not settling and not ready.running and not readying and state ~= REC and not InCombat() and Cache.Stale() then
        Ready()
    end
end

local function WatchSheet()
    local want = state == ARMED and armed ~= nil and not armed.resume and not InCombat()
    if want == settling then return end
    settling = want
    if want then
        ready.Stop()
        Cache.OnChange(Unsettled)
        if Cache.Stale() and not armed.pending then
            Unsettled()
        end
    else
        Cache.OnChange(Ready)
        settle.Stop()
        Ready()
    end
end

local function SetAuraWatch()
    WatchSheet()
    local want = (state == ARMED and not InCombat()) or modWatch ~= nil
    if want == auraWatching then return end
    auraWatching = want
    if want then
        ns.RegisterUnit(frame, "UNIT_AURA", "player")
    else
        frame:UnregisterEvent("UNIT_AURA")
    end
end

local modTimer

local function EndModifierWatch()
    modWatch = nil
    modTimer.Stop()
    SetAuraWatch()
end

local function SaveModifier(where, found)
    local out = {}
    Modifier.Lines(where, found, out, MsSince(modWatch.at))
    for _, line in ipairs(out) do
        Store.AddMod(line)
    end
    Modifier.last = Modifier.Key(found)
end

modTimer = ns.NewTimer(function()
    if modWatch and not Recorder.Active() and not InCombat() then
        SaveModifier("equip", Modifier.Read())
    end
    EndModifierWatch()
end)

local function WatchModifier()
    if Recorder.Active() or InCombat() then return end
    if not modWatch then
        modWatch = { key = Modifier.Key(Modifier.Read()) }
    end
    modWatch.at = GetTime()
    modTimer.Start(MOD_WAIT)
end

local function CancelModifierWatch()
    if modWatch then
        EndModifierWatch()
    end
end

local function CheckModifier()
    if not modWatch then return end
    if InCombat() then
        EndModifierWatch()
        return
    end
    local found = Modifier.Read()
    if Modifier.Key(found) ~= modWatch.key then
        SaveModifier("change", found)
        EndModifierWatch()
    end
end

local function ClientLogOn()
    local on = LoggingCombat() and true or false
    if logSeenOn and not on then
        logOptOut = true
        logOurs = false
    end
    logSeenOn = on
    return on
end

local function ArmClientLog(fresh, out)
    if fresh then
        logOptOut = false
    end
    local before = ClientLogOn()
    local call = "skip"
    if not before and db.autoLog and not logOptOut then
        local ok, err = pcall(LoggingCombat, true)
        call = ok and "ok" or tostring(err)
    end
    local after = LoggingCombat() and true or false
    out[#out + 1] = ProbeLine("log.before", before and 1 or 0)
    out[#out + 1] = ProbeLine("log.call", call)
    out[#out + 1] = ProbeLine("log.after", after and 1 or 0)
    local enabled = after and not before
    if enabled then
        logOurs = true
    end
    logSeenOn = after
    return after, enabled
end

local function ReleaseClientLog()
    if state == REC or not logOurs then return end
    logOurs = false
    if not pcall(LoggingCombat, false) or LoggingCombat() then return end
    logSeenOn = false
    if lastSession then
        Store.Append(lastSession, ProbeLine("log.off", 1))
    end
end

local function TimeSlice()
    local start = debugprofilestop()
    local last = GetTime()
    while debugprofilestop() - start < STEP_SLICE do
        local now = GetTime()
        if now ~= last then
            return floor((now - last) * 1000 + 0.5)
        end
    end
    timeTries = timeTries + 1
    if timeTries >= TIME_TRIES then return 0 end
    return nil
end

timeTimer = ns.NewTimer(function()
    if timeStep ~= nil or state == REC or InCombat() then return end
    timeStep = TimeSlice()
    if timeStep == nil then
        timeTimer.Start(TIME_FRAME)
    elseif armed and armed.lines then
        armed.lines[#armed.lines + 1] = ProbeLine("gt.step", timeStep)
    end
end)

local function StaticProbes(out)
    out[#out + 1] = ProbeLine("api.RegisterUnitEvent", type(frame.RegisterUnitEvent))
    out[#out + 1] = ProbeLine("hook.clear", hookedClear and 1 or 0)
    out[#out + 1] = ProbeLine("cvar.predictedPower", GetCVar("predictedPower"))
    if ns.Snapshot.talentsMatch ~= nil then
        out[#out + 1] = ProbeLine("talents.match", ns.Snapshot.talentsMatch)
    end
    ns.CleanStats.Probes(out)
end

local function ClientProbes(out)
    if timeStep == nil and not InCombat() and not timeTimer.running then
        timeTimer.Start(TIME_FRAME)
    end
    if timeStep ~= nil then
        out[#out + 1] = ProbeLine("gt.step", timeStep)
    end
    local book = Cache.LastBook()
    out[#out + 1] = ProbeLine("range.melee", book and book.melee or 0)
    out[#out + 1] = ProbeLine("gcd.ref", book and book.gcd or 0)
    out[#out + 1] = ProbeLine("timer.native", grace.native and 1 or 0)
end

local function Keep()
    local keep = {}
    if resumable then
        keep[resumable] = true
    end
    if postPending then
        keep[postPending] = true
    end
    if armed and armed.resume then
        keep[armed.resume] = true
    end
    return keep
end

local function Evicted(gone)
    local ids = {}
    for _, fight in ipairs(gone) do
        for _, entry in ipairs(fight.entries) do
            if entry == lastSession then
                lastSession = nil
            end
        end
        ids[#ids + 1] = fight.first.id
    end
    table.sort(ids)
    if #ids == 1 then
        Print(format("место для логов: удалён самый старый бой %d.", ids[1]))
    elseif #ids > 1 then
        Print(format("место для логов: удалены самые старые бои %s.", table.concat(ids, ", ")))
    end
    UpdateUI()
end

Store.Hooks(Keep, Evicted)

local function RoomForRecording()
    Store.Evict()
    if Store.Room() then return true end
    if not fullSaid then
        fullSaid = true
        Print("место для логов закончилось, новые бои не записываются. Отправьте файл на upload.sirusmythic.ru и нажмите «Очистить всё» в /sml")
    end
    return false
end

local function AutoDummy()
    return db.enabled and db.dummy
end

local function AutoBoss()
    return db.enabled and db.boss
end

local function AutoTrash()
    return db.enabled and db.trash
end

local function UpdatePrep()
    if not db then return end
    local want = state ~= REC and db.enabled and not Store.Full()
        and ((Instance.Group() and (db.boss or db.trash)) or (state == ARMED and armed ~= nil and armed.mode == DUMMY))
    if want then
        Recorder.Prep(true)
    elseif Recorder.Prepping() then
        Recorder.Prep(false)
    end
end

local function UpdateListen()
    local bossRec = state == REC and session ~= nil and session.mode == BOSS
    Boss.Listen(db ~= nil and Instance.Group() and (AutoBoss() or bossRec))
end

local function ModeOf(info)
    if Target.IsDummy(info) then return AutoDummy() and DUMMY or nil end
    if info and AutoBoss() and Instance.Group() and Boss.Check("target") then return BOSS end
    return nil
end

local function BuildArm(info, mode, fresh, rearm, calm)
    Cache.Book()
    local snap
    if rearm or Cache.Take(calm) then
        snap = Cache.Copy()
    end
    Jobs.Yield()
    local where = rearm and "rearm" or "arm"
    local out = {}
    local modKey = Modifier.Snapshot("arm", out)
    if mode ~= BOSS then
        out[#out + 1] = Target.DummyLine(where)
    end
    out[#out + 1] = Target.Line(info, where)
    StaticProbes(out)
    ClientProbes(out)
    local logOn, logAuto
    if rearm then
        logOn = ClientLogOn()
        out[#out + 1] = ProbeLine("log.after", logOn and 1 or 0)
    else
        logOn, logAuto = ArmClientLog(fresh, out)
    end
    return {
        guid = info and info.guid,
        name = info and info.name,
        mode = mode,
        snap = snap,
        lines = out,
        modKey = modKey,
        logOn = logOn,
        logAuto = logAuto,
        at = GetTime(),
    }
end

local function SetArmed(value)
    armed = value
    state = ARMED
    Recorder.Arm()
    SetAuraWatch()
    UpdatePrep()
    UpdateUI()
    if value.mode == BOSS and not value.resume then
        ns.Roster.BeforePull(value.guid)
    end
end

local function Disarm()
    Unpend()
    state = IDLE
    armed = nil
    Recorder.Disarm()
    SetAuraWatch()
    UpdatePrep()
    UpdateUI()
end

local function Arm(warm)
    if Held() then
        After(function() Arm(warm) end)
        return
    end
    if state == REC or InCombat() then return end
    local info = Target.Info()
    local mode = ModeOf(info)
    if not mode or not Target.Alive() then
        Unpend()
        if state == ARMED then
            Disarm()
        end
        if mode ~= DUMMY then
            ReleaseClientLog()
        end
        if warm and AutoBoss() and Instance.Group() then
            Jobs.Add("warm", function()
                Cache.Book()
                Cache.Render(Cache.Take())
            end)
        end
        return
    end
    if not RoomForRecording() then return end
    local fresh = not (armed and armed.guid == info.guid)
    if not Cache.LastBook() then
        Cache.Book()
    end
    local entry = { guid = info.guid, name = info.name, mode = mode, pending = true }
    SetArmed(entry)
    Pend("arm", function()
        local value = BuildArm(info, mode, fresh, false, true)
        if armed == entry then
            for key, v in pairs(value) do
                entry[key] = v
            end
            entry.pending = nil
            if settling and Cache.Stale() then
                Unsettled()
            end
        end
    end)
end

local function ArmLater()
    if state ~= REC then
        Arm(true)
    end
end

local function Resumable(guid, player, trigger)
    if armed and armed.resume and (trigger == "manual" or armed.resume.target == guid) then
        return armed.resume
    end
    if resumable and guid and resumable.target == guid and resumable.player == player
        and time() - (resumable.epoch or 0) < RESUME_WINDOW then
        return resumable
    end
    return nil
end

local function SubjectsOf(mode, info, bosses)
    if mode ~= BOSS then
        if not info then return {} end
        info.by = Target.IsDummy(info) and DUMMY or "target"
        return { info }
    end
    local found = bosses or Boss.Scan()
    local chosen, friendly
    for _, boss in ipairs(found) do
        if boss.encounter and (not chosen or (friendly and not boss.friendly)) then
            chosen, friendly = boss.encounter, boss.friendly
        end
    end
    local list = {}
    for _, boss in ipairs(found) do
        if not boss.encounter or boss.encounter == chosen then
            list[#list + 1] = boss
        end
    end
    if #list == 0 and info then
        info.by = "target"
        list[1] = info
    end
    return list, chosen
end

local function MarkSeen(info)
    if encounterEntries and info.entry and encounterEntries[info.entry] then
        encounterSeen[info.entry] = true
    end
end

local function Unseen()
    if not encounterEntries then return nil end
    local count = 0
    for entry in pairs(encounterEntries) do
        if not encounterSeen[entry] then
            count = count + 1
        end
    end
    return count
end

local function ManualMode(info)
    if Target.IsDummy(info) then return DUMMY end
    if Instance.Group() or Boss.Check("target") then return BOSS end
    return DUMMY
end

local clientLine

local function ClientLine()
    if not clientLine then
        local version, build, built, toc = GetBuildInfo()
        clientLine = KV("CLIENT", "version", version, "build", build, "date", built, "toc", toc, "locale", GetLocale(),
            "gtStep", Session.gtStep, "dpStep", Session.dpStep, "calAt", Session.calAt)
    end
    return clientLine
end

local function Steps()
    local start = debugprofilestop()
    local gt, gtStep = GetTime(), nil
    local dp, dpStep = debugprofilestop(), nil
    while debugprofilestop() - start < TIME_SLICE and not (gtStep and dpStep) do
        local now = GetTime()
        if not gtStep and now ~= gt then
            gtStep = (now - gt) * 1000
        end
        local p = debugprofilestop()
        if not dpStep and p ~= dp then
            dpStep = p - dp
        end
    end
    Session.gtStep = gtStep and format("%.3f", gtStep) or nil
    Session.dpStep = dpStep and format("%.6f", dpStep) or nil
    Session.calAt = time()
end

local function StopLines(closed, out)
    Modifier.last = Modifier.Snapshot("stop", out)
    if closed.mode ~= BOSS and closed.mode ~= TRASH then
        out[#out + 1] = Target.DummyLine("stop")
    end
    return out
end

local function PostLines(closed)
    local out = StopLines(closed, {})
    out[#out + 1] = Target.Line(Target.Info(), "post")
    return out
end

local function SkipPost(nextId)
    local closed = postPending
    postPending = nil
    Jobs.Add("skip", function()
        if not Store.Holds(closed) then return end
        local out = StopLines(closed, {})
        out[#out + 1] = ProbeLine("post.skip", nextId)
        for _, line in ipairs(out) do
            Store.Append(closed, line)
        end
    end, true)
end

local Open

local function Preview(trigger, mode, bosses)
    local info = Target.Info()
    mode = mode or (armed and armed.mode) or ManualMode(info)
    local subjects, chosen = {}, nil
    if mode ~= TRASH then
        subjects, chosen = SubjectsOf(mode, info, bosses)
    end
    local first = subjects[1]
    local resume = Resumable(first and first.guid, UnitGUID("player") or "", trigger)
    local _, classToken = UnitClass("player")
    return {
        id = resume and resume.id or Store.PeekId(),
        manual = true,
        name = UnitName("player"),
        classToken = classToken,
        spec = ns.Snapshot.MainTab(),
        started = ns.Stamp(),
        epoch = time(),
        target = first and first.guid,
        mode = (mode == BOSS or mode == TRASH) and mode or nil,
        boss = mode == BOSS and (Journal.Name(chosen) or (first and first.name)) or nil,
    }
end

local function Begin(trigger, mode, bosses, now)
    ns.Session.Settle()
    if state == REC or not RoomForRecording() then return false end
    if trigger == "manual" and not now and not InCombat() then
        local shown = Preview(trigger, mode, bosses)
        starting = shown
        shown.job = Pend("start", function()
            Begin(trigger, mode, bosses, true)
        end)
        UpdateUI()
        return true
    end
    local inCombat = InCombat() and not now
    local info = Target.Info()
    local player = UnitGUID("player") or ""
    local pre = armed
    mode = mode or (pre and pre.mode) or ManualMode(info)
    local subjects, chosen
    if mode == TRASH then
        subjects = {}
    else
        subjects, chosen = SubjectsOf(mode, info, bosses)
    end
    local first = subjects[1]
    local manual = trigger == "manual"
    local resume = Resumable(first and first.guid, player, trigger)
    if resume then
        trigger = "resume"
        manual = manual or resume.manual == true
    end
    local armedHere = pre and not pre.resume and (not info or pre.guid == info.guid)
    if not Cache.LastBook() or (not inCombat and not (armedHere and trigger == "auto")) then
        Cache.Book()
    end
    if not inCombat and (not armedHere or Cache.StaticDirty() or (trigger ~= "auto" and Cache.Stale())) then
        pre = BuildArm(info, mode, false, false, now)
    elseif not armedHere then
        local out = {}
        if mode == BOSS then
            StaticProbes(out)
        else
            out[1] = Target.DummyLine("start")
        end
        out[#out + 1] = Target.Line(info, "start")
        ClientProbes(out)
        local logOn, logAuto = ArmClientLog(false, out)
        local stale, dyn = Cache.State()
        pre = { lines = out, logOn = logOn, logAuto = logAuto, stale = stale, dyn = dyn, snap = Cache.Copy() }
    else
        pre.stale, pre.dyn = Cache.State()
    end
    local ok, err
    if now then
        ok, err = Jobs.Call(Open, trigger, mode, manual, resume, first, subjects, chosen, pre, info, player)
    else
        local was = Jobs.Hold(true)
        ok, err = pcall(Open, trigger, mode, manual, resume, first, subjects, chosen, pre, info, player)
        Jobs.Hold(was)
    end
    if not ok then
        error(err, 0)
    end
    return true
end

Open = function(trigger, mode, manual, resume, first, subjects, chosen, pre, info, player)
    local cpu0, jobs0 = debugprofilestop(), Jobs.spent
    local id, part
    if resume then
        id, part = resume.id, (resume.part or 1) + 1
    else
        id, part = Store.NextId(), 1
    end
    local place = Instance.Info()
    local _, classToken = UnitClass("player")
    local shown = starting ~= nil and starting.job == Jobs.Current() and starting or nil
    starting = nil
    session = {
        id = id,
        part = part > 1 and part or nil,
        label = resume and resume.label or "",
        state = "open",
        started = shown and shown.started or ns.Stamp(),
        epoch = shown and shown.epoch or time(),
        target = first and first.guid,
        player = player,
        realm = GetRealmName(),
        name = UnitName("player"),
        classToken = classToken,
        spec = ns.Snapshot.MainTab(),
        bytes = 0,
        records = 0,
        dropped = 0,
        errors = 0,
        chunks = {},
        mode = (mode == BOSS or mode == TRASH) and mode or nil,
        manual = manual or nil,
        boss = mode == BOSS and (Journal.Name(chosen) or (first and first.name)) or nil,
        encounter = chosen and Journal.Id(chosen) or nil,
        instance = (mode == BOSS or mode == TRASH) and place.name or nil,
    }
    resumable = nil
    Store.Open(session)
    local snapSlot = pre.snap and Store.Reserve(0)
    for _, line in ipairs(pre.lines) do
        Store.Write(line)
    end
    Modifier.last = pre.modKey or Modifier.last
    Store.Write(Line("SESSION", "id", id, "schema", ns.SCHEMA, "label", session.label, "trigger", trigger,
        "mode", session.mode, "manual", manual and 1 or nil, "cl", pre.logOn and 1 or 0,
        "clAuto", pre.logAuto and 1 or 0, "stale", pre.stale and 1 or 0, "snapDyn", pre.dyn and 1 or nil,
        "snapAgeMs", pre.snap and pre.snap.at and MsSince(pre.snap.at) or nil,
        "armAgoMs", pre.at and MsSince(pre.at) or nil,
        "part", session.part, "by", mode == BOSS and first and first.by or nil, "encounter", session.encounter,
        "bosses", chosen and Journal.Count(chosen) or nil))
    Store.Write(Target.Line(info, "start"))
    Store.Write(Instance.Line("start"))
    Store.Write(Instance.MythicLine("start"))
    if mode == BOSS or mode == TRASH then
        Store.Write(Instance.RosterLine())
    end
    if mode == BOSS then
        Store.Write(ProbeLine("event.encounter", encounterRegistered and 1 or 0))
        Store.Write(ProbeLine("boss.units", Boss.EncounterUnits()))
        Store.Write(ProbeLine("journal.client", Journal.ClientLine()))
    end
    Store.Write(ClientLine())
    state = REC
    recMode = mode
    armed = nil
    regenT, endT, graceWhy = nil, nil, nil
    killAt, killSrv, killGame, killLadder, watchFrom, quietAt, finish = nil, nil, nil, nil, nil, nil, nil
    pullAt, pullSrv = GetTime(), time()
    if mode == BOSS then
        local framed = frameAt and Boss.EncounterUnits() > 0
        for _, subject in ipairs(subjects) do
            local seen = Boss.Engagement(subject.guid)
            if seen and seen.first < pullAt then
                pullAt, pullSrv = seen.first, seen.srv
            end
            if subject.friendly and framed and frameAt < pullAt then
                pullAt, pullSrv = frameAt, frameSrv
            end
        end
    end
    engageCheck.Stop()
    UpdateListen()
    encounterEvents = 0
    CancelLater()
    timeTimer.Stop()
    grace.Stop()
    CancelModifierWatch()
    SetAuraWatch()
    encounter, encounterSeen = chosen, {}
    encounterEntries = chosen and Journal.Entries(chosen) or nil
    for _, subject in ipairs(subjects) do
        MarkSeen(subject)
    end
    session.t0 = Recorder.Begin(mode, subjects, pre.snap and pre.snap.links)
    ns.CombatLog.Members(encounterEntries)
    opening = Jobs.Add("open", function()
        if snapSlot then
            Cache.Write(pre.snap, player, snapSlot)
        end
        Store.Flush()
        Store.Settle()
        ns.Stream.Unpack()
    end, true)
    if postPending then
        SkipPost(id)
    end
    Recorder.AddCpu("begin", debugprofilestop() - cpu0 - (Jobs.spent - jobs0))
    if trigger ~= "resume" and mode ~= TRASH then
        local how = manual and ", запись запущена вручную" or ""
        if session.boss then
            Print(format("запись боя %d: %s%s.", id, session.boss, how))
        else
            Print(format("запись боя %d%s.", id, how))
        end
    end
    UpdateUI()
    return true
end

local function TryBoss()
    if not AutoBoss() or not InCombat() or not Instance.Group() then return false end
    if state == REC and not (session and session.mode == TRASH and not session.manual) then return false end
    local live = {}
    local idle = false
    for _, boss in ipairs(Boss.Scan()) do
        if boss.engaged then
            live[#live + 1] = boss
        else
            idle = true
        end
    end
    if #live == 0 then
        if idle and engageCheck.native and not engageCheck.running then
            engageCheck.Start(ENGAGE_STEP)
        end
        return false
    end
    engageCheck.Stop()
    if state == REC then
        Stop("boss")
    end
    return Begin("auto", BOSS, live)
end

local function TryTrash()
    if state == REC or not AutoTrash() or not InCombat() or not Instance.Group() then return false end
    return Begin("auto", TRASH)
end

engageCheck = ns.NewTimer(function()
    if InCombat() then
        TryBoss()
    end
end)

local function Post(closed, out)
    Cache.After(closed)
    out[#out + 1] = KV("MEMORY", "luaKB", floor(collectgarbage("count") + 0.5), "dbKB",
        floor(Store.DbBytes() / 1024 + 0.5), "where", "post")
    for _, line in ipairs(out) do
        Store.Append(closed, line)
    end
end

local function Rearm()
    local info = Target.Info()
    if not Target.IsDummy(info) then
        ReleaseClientLog()
        return
    end
    if not AutoDummy() or not Target.Alive() or not RoomForRecording() then return end
    SetArmed(BuildArm(info, DUMMY, false, true))
    Later(2, ArmLater)
end

local function SaySaved(fight)
    if not fight then return end
    local first = fight.first
    if first.mode == TRASH and not fight.capped then return end
    Print(format("бой %d%s записан: %s, %s%s.", first.id, first.boss and (" (" .. first.boss .. ")") or "",
        ns.Duration(fight.ms), ns.Size(fight.bytes), fight.capped and ", обрезан из-за нехватки памяти" or ""))
end

local function EncounterSpan(reason, info)
    local t0 = session.t0
    if session.mode ~= BOSS or not pullAt or not t0 then return nil end
    local ended = killAt ~= nil and (finish == BOSS or finish == WIN) and (reason == finish or session.manual)
    local pullT = floor((pullAt - t0) * 1000 + 0.5)
    local endAtT = ended and floor((killAt - t0) * 1000 + 0.5) or nil
    local toT = endAtT or endT or regenT or info.t
    local encSec
    if ended and killSrv and pullSrv then
        encSec = killSrv - pullSrv + 1
    else
        encSec = floor((toT - pullT) / 1000) + 1
    end
    local killT = ended and finish == BOSS and endAtT or nil
    local winT = ended and finish == WIN and endAtT or nil
    return pullT, killT, winT, max(1, toT - pullT), max(1, encSec)
end

local function ResultOf(killT, winT)
    if killT then return RESULT[BOSS] end
    if winT then return RESULT[WIN] end
    if finish == LOST or finish == WIPE then return RESULT[finish] end
    return nil
end

Stop = function(reason)
    if state ~= REC then return false end
    Opened()
    local waited = grace.running or reason == "idle"
    grace.Stop()
    graceWhy = nil
    engageCheck.Stop()
    local info = Recorder.End()
    local bossPart = session.mode == BOSS
    local pullT, killT, winT, gameMs, encSec = EncounterSpan(reason, info)
    local gameDamage, bossDamage
    if pullT then
        if killT or winT or (finish == LOST and killGame) then
            gameDamage, bossDamage = killGame, killLadder
        else
            gameDamage, bossDamage = info.gameDamage, info.ladderDamage
        end
    end
    local logOn = ClientLogOn()
    Store.Force(ns.SyncLine("end"))
    Store.Force(Target.Line(Target.Info(), "end"))
    Store.Force(Instance.MythicLine("end"))
    local records, bytes, dropped, capped = Store.Stats()
    Store.Force(KV("END",
        "t", info.t,
        "records", records + 1,
        "bytes", bytes,
        "dropped", dropped,
        "capped", capped and 1 or 0,
        "errors", info.errors,
        "cl", logOn and 1 or 0,
        "luaKB", floor(collectgarbage("count") + 0.5),
        "cpuMs", format("%.3f", info.cpuMs),
        "cpuMaxMs", format("%.3f", info.cpuMaxMs),
        "cpuMaxBy", info.cpuMaxBy,
        "cpuMaxT", info.cpuMaxT,
        "cpuMaxFrame", info.cpuMaxFrame,
        "cpuBy", info.cpuBy,
        "frames", info.frames,
        "evMaxFrame", info.evMaxFrame,
        "ringMax", info.ringMax,
        "ringSync", info.ringSync,
        "encMs", format("%.3f", info.encMs or 0),
        "encMaxMs", format("%.3f", info.encMaxMs or 0),
        "luaKB0", Store.luaKB0 and floor(Store.luaKB0 + 0.5),
        "dx", info.dx,
        "ctx", info.ctx,
        "units", info.units,
        "spells", info.spells,
        "preRows", info.preRows,
        "fpsAvg", info.fpsAvg and floor(info.fpsAvg + 0.5) or nil,
        "fpsMin", info.fpsMin and floor(info.fpsMin + 0.5) or nil,
        "noCleu", info.noCleu,
        "clear", info.clear,
        "succCast", info.succCast,
        "cleuEvents", info.cleuEvents,
        "auraP", info.auraP,
        "foreign", info.foreign,
        "regenT", regenT,
        "endT", session.mode == BOSS and endT or nil,
        "encounter", encounter and Journal.Id(encounter) or nil,
        "unseen", Unseen(),
        "subjects", info.subjects,
        "ticks", info.ticks,
        "encounterTicks", session.mode == BOSS and info.encounterTicks or nil,
        "encounterEvents", session.mode == BOSS and encounterEvents or nil,
        "ownDamage", info.ownDamage,
        "power", info.power,
        "powerUnit", info.powerUnit,
        "petEvents", info.petEvents,
        "manual", session.manual and 1 or nil,
        "timerLagMs", grace.lagMs,
        "pullT", pullT,
        "killT", killT,
        "winT", winT,
        "encSec", encSec,
        "bossDamage", bossDamage,
        "gameDamage", gameDamage,
        "result", pullT and ResultOf(killT, winT) or nil,
        "reason", reason
    ))
    session.errors = info.errors
    if session.mode == BOSS and not session.manual then
        session.ms = endT or info.t
    elseif session.mode == TRASH and not session.manual then
        session.ms = regenT or info.t
    else
        session.ms = waited and regenT or info.t
    end
    if pullT then
        if gameDamage > 0 then
            session.dps = floor(gameDamage * 1000 / gameMs + 0.5)
        end
    else
        local fightEnd = info.targetDied or session.ms
        if info.firstHit and info.ownDamage > 0 and fightEnd > info.firstHit then
            session.dps = floor(info.ownDamage / max(1, floor((fightEnd - info.firstHit) / 1000)))
        end
    end
    local closed = Store.Close("done")
    lastSession, lastEndAt = closed, GetTime()
    session = nil
    state = IDLE
    regenT, endT = nil, nil
    pullAt, pullSrv, killAt, killSrv, killGame, killLadder, watchFrom, quietAt = nil, nil, nil, nil, nil, nil, nil, nil
    finish = nil
    encounter, encounterEntries, encounterSeen = nil, nil, nil
    UpdateListen()
    if InCombat() then
        postPending = closed
        SaySaved(Store.FightOf(closed))
        if reason ~= "boss" then
            UpdatePrep()
        end
        UpdateUI()
        if bossPart then
            ns.Roster.BeforePull()
        end
        return true
    end
    local out = PostLines(closed)
    local steps = {
        function() Post(closed, out) end,
        function() SaySaved(Store.FightOf(closed)) end,
    }
    if reason ~= "logout" then
        steps[#steps + 1] = function()
            Jobs.Pause()
            Rearm()
        end
    end
    if reason ~= "boss" then
        steps[#steps + 1] = UpdatePrep
    end
    steps[#steps + 1] = UpdateUI
    if bossPart then
        steps[#steps + 1] = function() ns.Roster.BeforePull() end
    end
    Finalize(steps)
    ns.Button.Refresh()
    ns.Panel.Refresh()
    return true
end

local function OnDummyResult(message)
    local npc, latest, latestSpec, best, bestSpec = strsplit(":", message or "")
    if state == REC and session.mode ~= BOSS and not session.manual and not InCombat() then
        Stop("dummy")
    end
    local at = GetTime()
    After(function()
        local entry = session or lastSession
        if not entry or entry.mode == BOSS or (not session and (not lastEndAt or at - lastEndAt > DR_WINDOW)) then
            return
        end
        local t = entry.t0 and floor((at - entry.t0) * 1000 + 0.5) or 0
        Store.Append(entry, KV("DR", "t", t, "npc", tonumber(npc) or npc, "latest", tonumber(latest),
            "latestSpec", tonumber(latestSpec), "best", tonumber(best), "bestSpec", tonumber(bestSpec)))
        UpdateUI()
    end)
end

local function Joined(info)
    if not Recorder.AddSubject(info) then return end
    MarkSeen(info)
    endT = nil
    killAt, killSrv, killGame, killLadder, finish = nil, nil, nil, nil, nil
    if CLOSING[graceWhy] then
        grace.Stop()
        graceWhy = nil
    end
end

local function AddBoss(unit)
    local guid, by, found = Boss.Check(unit)
    if not guid or Recorder.IsSubject(guid) then return end
    if found then
        if encounter and found ~= encounter then return end
        if not encounter then
            encounter, session.encounter = found, Journal.Id(found)
            encounterEntries = Journal.Entries(found)
            ns.CombatLog.Members(encounterEntries)
        end
    end
    local info = Target.Info(unit)
    info.by, info.encounter, info.friendly = by, found, by == "friendly" or nil
    Joined(info)
end

function Session.Discovered(guid, name, entry, t)
    if state ~= REC or not encounter or Recorder.IsSubject(guid) then return end
    local unit = Boss.Find(guid)
    local info = unit and Target.Info(unit) or { guid = guid, entry = entry, name = name }
    info.by, info.encounter, info.t = "journal", encounter, t
    Joined(info)
end

function Session.ArmedCast(event, unit, name, rank, target)
    Settle()
    if state ~= ARMED or not armed or UnitGUID("target") ~= armed.guid then return end
    if event == "UNIT_SPELLCAST_SENT" then
        if not target or target == "" or target == UnitName("player") then return end
        if armed.name and target ~= armed.name then return end
    elseif event ~= "UNIT_SPELLCAST_START" then
        return
    end
    Begin("auto")
end

function Session.CastActivity()
    if grace.running and graceWhy == "idle" then
        grace.Start(session.manual and MANUAL_IDLE or REGEN_GRACE)
    end
end

function Session.TargetChanged(guid)
    if state ~= REC or session.mode == TRASH then return end
    if session.mode == BOSS then

        if guid then
            AddBoss("target")
        end
    elseif not session.manual and not InCombat() and not Target.IsDummy(Target.Info()) then
        Stop("target")
    end
end

local function Council()
    return encounter ~= nil and Journal.Count(encounter) > 1
end

local function Close(why)
    if session.manual then return end
    if InCombat() then
        Wait(why, KILL_GRACE)
    else
        Stop(why)
    end
end

local function Finish(why, t)
    endT = t
    killAt, killSrv, finish = session.t0 and (session.t0 + t / 1000) or GetTime(), time(), why
    killGame, killLadder = ns.CombatLog.Damage()
    Close(why)
end

function Session.BossDied(t, guid)
    if state ~= REC or session.mode ~= BOSS then return end
    if Recorder.IsFriendly(guid) then
        if Recorder.HealWin(guid) and finish ~= WIN then
            Finish(LOST, t)
        end
        return
    end
    if not Recorder.BossesDead(session.manual) then return end
    endT = t
    killAt, killSrv, finish = session.t0 and (session.t0 + t / 1000) or GetTime(), time(), BOSS
    killGame, killLadder = ns.CombatLog.Damage()
    local at, srv = Boss.KillOf(guid)
    if at and at < killAt - 0.001 then
        killAt, killSrv = at, srv
        local game, ladder = ns.CombatLog.AtBlow(guid)
        if game then
            killGame, killLadder = game, ladder
        end
    end
    if session.manual or (Council() and (InCombat() or graceWhy == ENCOUNTER)) then return end
    Close(BOSS)
end

function Session.BossWon(t)
    if state ~= REC or session.mode ~= BOSS or finish == WIN or finish == LOST then return end
    Finish(WIN, t)
end

CheckEncounter = function()
    if InCombat() then
        graceWhy = nil
        return
    end
    ns.Stream.Flush()
    if finish == WIN or finish == LOST then
        Stop(finish)
        return
    end
    local now = GetTime()
    if Recorder.AllSubjectsDead() and not (Council() and GroupInCombat()) then
        Stop(BOSS)
        return
    end
    if EncounterAlive() then
        quietAt = nil
        endT = nil
    elseif not quietAt then
        quietAt = now
        endT = endT or LastActivityT()
    end
    if quietAt and now - quietAt >= BOSS_GRACE then
        finish = Recorder.Decided() and IsInInstance() and WIPE or nil
        Stop(UnitIsDeadOrGhost("player") and "dead" or "combat")
    elseif now - watchFrom >= ENCOUNTER_CAP then
        Stop("timeout")
    else
        Wait(ENCOUNTER, ENCOUNTER_STEP)
    end
end

function Guard(where, fn, ...)
    local ok, err = pcall(fn, ...)
    if not ok then
        Fault(where, err)
    end
end

function Session.BossEngaged()
    if db and InCombat() and (state ~= REC or (session and session.mode == TRASH)) then
        Guard("engage", TryBoss)
    end
end

local function SayResume(id)
    Print(format("запись боя %d прервана, продолжение по той же цели после удара.", id))
end

function frame:ADDON_LOADED(name)
    if name == addonName then
        SirusMythicLogDB = Store.Init(SirusMythicLogDB)
        db = SirusMythicLogDB
    end
end

function frame:PLAYER_LOGIN()
    Steps()
    Cache.Warm()
    WatchSheet()
    hookedClear = pcall(hooksecurefunc, "CombatLogClearEntries", Recorder.OnClear)
    lastForm = GetShapeshiftForm()
    local open = Store.LastOpen()
    local player = UnitGUID("player") or ""
    if open and open.target and open.player == player and time() - (open.epoch or 0) < RESUME_WINDOW then
        resumable = open
        if InCombat() then
            Cache.Book()
            SetArmed({ guid = open.target, resume = open, mode = open.mode == BOSS and BOSS or DUMMY })
            SayResume(open.id)
        end
    end
    if not InCombat() then
        Later(1, function()
            if state ~= IDLE then return end
            Arm(true)
            if armed and resumable and armed.guid == resumable.target then
                SayResume(resumable.id)
            end
        end)
    end
    UpdateUI()
    ns.Button.Setup()
end

function frame:PLAYER_LOGOUT()
    Opened()
    Recorder.FlushDue()
    ns.Stream.Flush()
    if state == REC and not InCombat() then
        Stop("logout")
    end
    Settle(true)
    ns.Stream.Flush()
    Store.Flush()
end

function frame:PLAYER_LEAVING_WORLD()
    Settle(true)
    Opened()
    Recorder.FlushDue()
    ns.Stream.Flush()
end

function frame:PLAYER_TARGET_CHANGED()
    if state == REC and not (session and session.mode == TRASH) then return end
    if InCombat() then
        if AutoBoss() and Boss.Check("target") then
            TryBoss()
        end
    else
        Arm(false)
    end
end

function frame:PLAYER_REGEN_ENABLED()
    if state == REC and session.manual then
        regenT = Recorder.Now()
        Recorder.Warn("regen", 1)
        if grace.native then
            Wait("idle", MANUAL_IDLE)
        end
    elseif state == REC and session.mode == TRASH then
        regenT = Recorder.Now()
        Recorder.Warn("regen", 1)
        if grace.native then
            Wait("idle", TRASH_GRACE)
        else
            Stop("combat")
        end
    elseif state == REC and session.mode == BOSS then
        ns.Stream.Flush()
        regenT = Recorder.Now()
        endT = endT or regenT
        Recorder.Warn("regen", 1)
        if finish == WIN or finish == LOST then
            Stop(finish)
        elseif Recorder.AllSubjectsDead() and not (Council() and GroupInCombat()) then
            Stop(BOSS)
        elseif not grace.native then
            Stop("combat")
        else
            watchFrom = GetTime()
            quietAt = watchFrom
            Wait(ENCOUNTER, ENCOUNTER_STEP)
        end
    elseif state == REC then
        if grace.native and Target.DummyAlive() then
            regenT = Recorder.Now()
            Recorder.Warn("regen", 1)
            Wait("idle", REGEN_GRACE)
        else
            Stop("combat")
        end
    elseif postPending then
        local closed = postPending
        postPending = nil
        local out = PostLines(closed)
        Finalize({ function() Post(closed, out) end, function()
            Jobs.Pause()
            Rearm()
        end })
    end
    After(function()
        if state == IDLE and not laterFn then
            Later(2, ArmLater)
        end
        SetAuraWatch()
    end)
end

function frame:PLAYER_REGEN_DISABLED()
    Settle()
    if state == REC then
        if grace.running and not CLOSING[graceWhy] then
            grace.Stop()
            graceWhy = nil
            if session.mode == BOSS and not session.manual then
                endT, quietAt = nil, nil
            end
            Recorder.Warn("regen", 0)
            if session.mode == TRASH then
                regenT = nil
                Recorder.Pull()
            end
        end
    elseif state == ARMED and armed and UnitGUID("target") == armed.guid
        and (armed.mode ~= BOSS or Boss.Engaged(armed.guid, "target")) then
        CancelLater()
        Begin("auto")
    elseif state == ARMED and armed and armed.mode == BOSS and UnitGUID("target") == armed.guid then
        CancelLater()
        TryBoss()
    else
        CancelLater()
        if not TryBoss() then
            TryTrash()
        end
    end
    CancelModifierWatch()
    SetAuraWatch()
end

function frame:INSTANCE_ENCOUNTER_ENGAGE_UNIT()
    Settle()
    local units = Boss.EncounterUnits()
    if units == 0 then
        frameAt, frameSrv = nil, nil
    elseif not frameAt then
        frameAt, frameSrv = GetTime(), time()
    end
    if state == REC then
        encounterEvents = encounterEvents + 1
        Recorder.Warn("frames", units)
    end
    if state == REC and session.mode == BOSS then
        for _, unit in ipairs(Boss.UNITS) do
            AddBoss(unit)
        end
    else
        TryBoss()
    end
end

function frame:CHAT_MSG_ADDON(prefix, message, channel, sender)
    if prefix ~= "ASMSG_DUMMY_CONTROL_SHOW" or channel ~= "UNKNOWN" or sender ~= UnitName("player") then
        return
    end
    OnDummyResult(message)
    After(function()
        if state == IDLE and not laterFn then
            Arm(false)
        end
    end)
end

function frame:UNIT_AURA(unit)
    if unit ~= "player" then return end
    CheckModifier()
end

function frame:PLAYER_EQUIPMENT_CHANGED()
    Cache.MarkAll()
    WatchModifier()
    SetAuraWatch()
end

function frame:CHARACTER_POINTS_CHANGED()
    Cache.MarkAll()
end

frame.PLAYER_TALENT_UPDATE = frame.CHARACTER_POINTS_CHANGED
function frame:PLAYER_TALENT_UPDATE_EX()
    if ns.Snapshot.SpecMoved("session") then
        Cache.MarkAll()
        if state == REC and ns.Snapshot.SpecMoved("group") then
            Cache.InStream("talentgroup")
        end
    end
end

function frame:PLAYER_TALENT_ACTIVE_GROUP_CHANGED()
    if not ns.Snapshot.SpecMoved("group") then return end
    Cache.MarkAll()
    if state == REC then
        Cache.InStream("talentgroup")
    end
end
frame.GLYPH_ADDED = frame.CHARACTER_POINTS_CHANGED
frame.GLYPH_REMOVED = frame.CHARACTER_POINTS_CHANGED
frame.GLYPH_UPDATED = frame.CHARACTER_POINTS_CHANGED
frame.LEARNED_SPELL_IN_TAB = frame.CHARACTER_POINTS_CHANGED

function frame:GET_ITEM_INFO_RECEIVED()
    Cache.ItemInfo()
end

function frame:SPELLS_CHANGED()
    Cache.MarkBook()
end

function frame:UPDATE_SHAPESHIFT_FORM()
    local form = GetShapeshiftForm()
    if form ~= lastForm then
        lastForm = form
        Cache.MarkDynamic()
    end
end

function frame:ZONE_CHANGED_NEW_AREA()
    Settle()
    if Instance.Group() then
        Journal.ReadClient()
    end
    if state ~= REC then
        Boss.Forget()
    end
    UpdateListen()
    UpdatePrep()
    if state == IDLE and not laterFn then
        Later(2, ArmLater)
    end
end

frame.PLAYER_ENTERING_WORLD = frame.ZONE_CHANGED_NEW_AREA

function frame:PLAYER_ALIVE()
    if state == REC and not UnitIsDeadOrGhost("player") then
        Recorder.Warn("alive", "alive")
        Cache.InStream("alive")
    end
end

function frame:PLAYER_UNGHOST()
    if state == REC and not UnitIsDeadOrGhost("player") then
        Recorder.Warn("alive", "unghost")
        Cache.InStream("unghost")
    end
end

ns.OnEvent(frame, function(self, event, ...)
    if pend and pend.where == "start" then
        Settle()
    end
    local ok, err = pcall(self[event], self, ...)
    if not ok then
        if Recorder.Active() then
            Recorder.Warn("error", event .. ": " .. tostring(err))
        elseif db then
            Store.AddError(KV("ERROR", "time", ns.Stamp(), "where", event, "text", tostring(err)))
        end
        ns.SayError()
    end
end)

for _, event in ipairs({
    "ADDON_LOADED", "PLAYER_LOGIN", "PLAYER_LOGOUT", "PLAYER_TARGET_CHANGED", "PLAYER_REGEN_ENABLED",
    "PLAYER_REGEN_DISABLED", "PLAYER_EQUIPMENT_CHANGED", "CHARACTER_POINTS_CHANGED",
    "PLAYER_TALENT_UPDATE", "GLYPH_ADDED", "GLYPH_REMOVED", "GLYPH_UPDATED", "UPDATE_SHAPESHIFT_FORM",
    "SPELLS_CHANGED", "LEARNED_SPELL_IN_TAB", "ZONE_CHANGED_NEW_AREA", "PLAYER_ENTERING_WORLD", "PLAYER_ALIVE",
    "PLAYER_UNGHOST", "PLAYER_LEAVING_WORLD",
}) do
    frame:RegisterEvent(event)
end
encounterRegistered = pcall(frame.RegisterEvent, frame, "INSTANCE_ENCOUNTER_ENGAGE_UNIT")
if frame.RegisterCustomEvent then
    pcall(frame.RegisterCustomEvent, frame, "PLAYER_TALENT_UPDATE_EX")
    pcall(frame.RegisterCustomEvent, frame, "PLAYER_TALENT_ACTIVE_GROUP_CHANGED")
    pcall(frame.RegisterCustomEvent, frame, "GET_ITEM_INFO_RECEIVED")
end

local function DropResume()
    Disarm()
    Arm(false)
end

local function Refresh()
    Settle()
    if state == REC and not session.manual and not (db.enabled and db[session.mode or DUMMY]) then
        Stop("off")
    end
    if state == ARMED and not ModeOf(Target.Info()) then
        Disarm()
    elseif state ~= REC then
        Arm(false)
    end
    UpdateListen()
    UpdatePrep()
    UpdateUI()
end

local function Starting()
    return state ~= REC and pend ~= nil and pend.where == "start" and not pend.done
end

function Session.State()
    if Starting() then return REC end
    if state ~= REC and db and not (db.enabled and (db.dummy or db.boss or db.trash)) then return OFF end

    return state
end

function Session.ArmedMode()
    return state == ARMED and armed and armed.mode or nil
end

function Session.Pending()
    return laterFn ~= nil or Held()
end

function Session.Setting(key)
    return db ~= nil and db[key] == true
end

function Session.SetSetting(key, on)
    db[key] = on and true or false
    if key ~= "autoLog" then
        Refresh()
    end
end

function Session.Start()
    return Begin("manual")
end

function Session.Stop()
    if Starting() then
        Jobs.Cancel(pend)
        pend = nil
        starting = nil
        if state ~= REC and not final then
            if state == ARMED then
                Recorder.Arm()
            else
                Recorder.Disarm()
            end
        end
        UpdateUI()
        return true
    end
    return Stop("manual")
end

function Session.Recording()
    if Starting() then
        return { entry = starting, ms = 0, bytes = 0, grace = false, starting = true }
    end
    if state ~= REC or not session then return nil end
    local _, bytes = Store.Stats()
    return { entry = session, ms = Recorder.Now(), bytes = bytes, grace = grace.running }
end

local function Freed()
    fullSaid = false
    if state == IDLE and not Store.Full() then
        Arm(false)
    end
    UpdateUI()
end

local function Forget(gone)
    if gone[lastSession] then
        lastSession = nil
    end
    if gone[resumable] then
        resumable = nil
    end
    if gone[postPending] then
        postPending = nil
    end
    if armed and gone[armed.resume] then
        DropResume()
    end
    Freed()
end

local function Refused()
    Print("список не очищен: идёт запись боя.")
    return false
end

function Session.Remove(entry)
    Settle(true)
    if not Store.Remove(entry) then return false end
    Forget({ [entry] = true })
    return true
end

function Session.Clear()
    Settle(true)
    if not Store.Reset() then return Refused() end
    lastSession, resumable, postPending = nil, nil, nil
    if armed and armed.resume then
        DropResume()
    end
    Freed()
    return true
end
