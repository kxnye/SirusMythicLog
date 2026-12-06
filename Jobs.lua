local _, ns = ...

local Jobs = {}
ns.Jobs = Jobs

local create, resume, yield, status, running = coroutine.create, coroutine.resume, coroutine.yield, coroutine.status,
    coroutine.running
local debugprofilestop = debugprofilestop
local tinsert, tremove = table.insert, table.remove
local max, min = math.max, math.min

Jobs.BUDGET = 0.5
Jobs.FRAME = 0.75
Jobs.spent = 0

local SLICE_MIN = 0.1
local STARVE_FRAMES = 15

local COMBAT = { "PLAYER_REGEN_DISABLED", "PLAYER_REGEN_ENABLED" }

local queue = {}
local deadline
local held = false
local current
local rest = false
local timer
local frame = CreateFrame("Frame")

local function Fail(where, err)
    local text = where .. ": " .. tostring(err)
    if ns.Recorder and ns.Recorder.Active() then
        ns.Recorder.Warn("error", text)
    elseif ns.Store then
        pcall(ns.Store.AddError, ns.KV("ERROR", "time", ns.Stamp(), "where", where, "text", tostring(err)))
    end
    ns.SayError()
end

local function Ready(job)
    local other = job.waitFor
    if other and not other.done then return false end
    return job.urgent or not ns.InCombat()
end

local function Resume(job, budget)
    local outer, before, was = deadline, Jobs.spent, current
    local start = debugprofilestop()
    deadline = budget and start + budget or nil
    current = job
    local ok, err = resume(job.co)
    current = was
    local spent = debugprofilestop() - start
    deadline = outer
    local inner = Jobs.spent - before
    Jobs.spent = before + spent
    ns.Recorder.AddCpu(job.where, spent - inner)
    if not ok then
        Fail(job.where, err)
    end
    if status(job.co) == "dead" then
        job.done = true
    end
end

local function Drop(job)
    for i, other in ipairs(queue) do
        if other == job then
            tremove(queue, i)
            return
        end
    end
end

local function Schedule()
    local due, wait = false, false
    for _, job in ipairs(queue) do
        if Ready(job) then
            due = true
        else
            wait = true
        end
    end
    if due then
        if not timer.running then
            timer.Start(0)
        end
    elseif timer.running then
        timer.Stop()
    end
    for _, event in ipairs(COMBAT) do
        if wait or due then
            frame:RegisterEvent(event)
        else
            frame:UnregisterEvent(event)
        end
    end
end

local starved = 0

local function Step()
    local left = ns.FrameLeft(Jobs.FRAME)
    if left < SLICE_MIN then
        if starved < STARVE_FRAMES then
            starved = starved + 1
            Schedule()
            return
        end
        left = SLICE_MIN
    end
    starved = 0
    local budget = min(Jobs.BUDGET, left)
    local start = debugprofilestop()
    local ran = false
    while true do
        local left = budget - (debugprofilestop() - start)
        if ran and left <= 0 then break end
        local job
        for _, other in ipairs(queue) do
            if Ready(other) then
                job = other
                break
            end
        end
        if not job or (ran and job.fresh) then break end
        Resume(job, max(left, 0))
        ran = true
        if job.done then
            Drop(job)
        end
        if rest then
            rest = false
            break
        end
    end
    Schedule()
end

timer = ns.NewTimer(Step)
ns.OnEvent(frame, Schedule)

function Jobs.Add(where, fn, urgent)
    local job = { where = where, co = create(fn), urgent = urgent and true or false }
    local at = #queue + 1
    if job.urgent then
        for i, other in ipairs(queue) do
            if not other.urgent then
                at = i
                break
            end
        end
    end
    tinsert(queue, at, job)
    Schedule()
    return job
end

function Jobs.Yield()
    if deadline and not held and running() and debugprofilestop() >= deadline then
        yield()
    end
end

function Jobs.Sliced()
    return deadline ~= nil and not held and running() ~= nil
end

function Jobs.Hold(on)
    local was = held
    held = on and true or false
    return was
end

function Jobs.Pause()
    if deadline and not held and running() then
        rest = true
        yield()
    end
end

function Jobs.Fresh()
    local job = current
    if not (job and deadline and not held and running()) then return end
    job.fresh = true
    rest = true
    yield()
    job.fresh = nil
end

function Jobs.Call(fn, ...)
    local co = create(fn)
    local ok, err = resume(co, ...)
    while ok and status(co) == "suspended" do
        if running() then
            yield()
        end
        ok, err = resume(co)
    end
    return ok, err
end

function Jobs.Finish(job)
    if not job or job.done then return end
    while not job.done and status(job.co) == "suspended" do
        Resume(job, nil)
    end
    if job.done then
        Drop(job)
        Schedule()
    end
end

function Jobs.Wait(other)
    local job = current
    if not other or other.done then return end
    if not (job and deadline and not held and running() and Ready(other)) then
        Jobs.Finish(other)
        return
    end
    job.waitFor = other
    rest = true
    yield()
    job.waitFor = nil
    if not other.done then
        Jobs.Finish(other)
    end
end

function Jobs.Cancel(job)
    if not job or job.done then return end
    job.done = true
    Drop(job)
    Schedule()
end

function Jobs.Current()
    return current
end

function Jobs.Pending()
    return #queue
end
