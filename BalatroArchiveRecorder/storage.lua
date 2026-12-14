local codec = require("balatro_archive_recorder.codec")
local fs = love.filesystem
local storage = {revision = 0}
local summary_fields = {
    "id", "status", "result", "started_at", "finished_at", "updated_at",
    "deck_key", "deck_set", "deck_name", "stake", "seed", "seeded", "challenge",
    "start_ante", "final_ante", "final_round", "win_ante", "best_hand_score",
    "endless_reached", "blind_key", "blind_name", "blind_fallback",
    "unplayed",
}

local active_slot, index, index_is_current, saved
local function root()
    local slot = tonumber(G and G.SETTINGS and G.SETTINGS.profile) or 1
    return "comfort-run-history/p" .. slot, slot
end

local function read(path)
    local body = fs.read(path)
    local value, err = codec.decode(body)
    if value then return value, body end
    value = codec.decode(fs.read(path .. ".bak"))
    if not value and err and fs.getInfo(path) then
        print("[ArchiveRecorder] Unreadable " .. path .. ": " .. tostring(err))
    end
    return value
end

local function write(path, body)
    assert(fs.createDirectory(path:match("^(.*)/[^/]+$")))
    local save = fs.getSaveDirectory() .. "/" .. path
    local staged, backup = path .. ".tmp", path .. ".bak"
    assert(fs.write(staged, body))
    if fs.getInfo(path) then
        if fs.getInfo(backup) then assert(fs.remove(backup)) end
        assert(os.rename(save, save .. ".bak"))
    end
    local ok, err = os.rename(save .. ".tmp", save)
    if not ok then
        if fs.getInfo(backup) then os.rename(save .. ".bak", save) end
        error(err)
    end
    if fs.getInfo(backup) then fs.remove(backup) end
end

function storage.index()
    local folder, slot = root()
    if slot ~= active_slot then
        local modern = folder .. "/index.data"
        local legacy = folder .. "/index.lua"
        local path = (fs.getInfo(modern) or fs.getInfo(modern .. ".bak")) and modern or legacy
        local data, body = read(path)
        if not data and (fs.getInfo(path) or fs.getInfo(path .. ".bak")) then
            error("Cannot open archive index: " .. path)
        end
        index = data or {next_id = 1, runs = {}}
        assert(type(index.runs) == "table", "Invalid archive index")
        index.next_id = tonumber(index.next_id) or 1
        index_is_current = path == modern and body ~= nil
        active_slot = slot
        saved = nil
        storage.revision = storage.revision + 1
    end
    return index
end

local function paths(id)
    local number = assert(tonumber(id), "Invalid run ID")
    assert(number >= 1 and number == math.floor(number), "Invalid run ID")
    local base = root() .. "/runs/" .. number
    return base .. "/report.data", base .. "/blinds/", base .. ".lua"
end

local function node_path(dir, file)
    if type(file) == "string" and file:match("^%d+%-%x+%.data$") then return dir .. file end
end

local function node_summary(node, n)
    return {
        ordinal = n, label = node.label, ante = node.ante, slot = node.slot,
        blind_key = node.blind_key, blind_name = node.blind_name, blind_fallback = node.blind_fallback,
        skipped = node.skipped, items = node.shop and node.shop.items,
    }
end

local function summarize_run(run)
    local summary = {}
    for _, key in ipairs(summary_fields) do summary[key] = run[key] end
    return summary
end

function storage.summary(id)
    for _, run in ipairs(storage.index().runs) do
        if tostring(run.id) == tostring(id) then return run end
    end
end

function storage.report(id)
    local entry = storage.summary(id)
    if not entry then return end
    local report, _, legacy = paths(id)
    if entry.storage == 2 then
        local full = read(report)
        return full
    end
    local full = read(legacy)
    if not full then return entry end
    full.id = full.id or entry.id
    local nodes = full.nodes
    full.nodes = {}
    for n, node in ipairs(nodes or {}) do full.nodes[n] = node_summary(node, n) end
    return full
end

function storage.blind(id, ordinal)
    local entry = storage.summary(id)
    ordinal = tonumber(ordinal)
    if not entry or not ordinal or ordinal < 1 or ordinal ~= math.floor(ordinal) then return end
    local report, dir, legacy = paths(id)
    if entry.storage ~= 2 then
        local run = read(legacy)
        return run and run.nodes and run.nodes[ordinal]
    end
    local saved = read(report)
    local node = saved and saved.nodes and saved.nodes[ordinal]
    local path = node and node_path(dir, node.file)
    local full = path and read(path)
    return full
end

function storage.load(id)
    local entry = storage.summary(id)
    if not entry then return end
    local report, dir, legacy = paths(id)
    if entry.storage ~= 2 then
        local full = read(legacy)
        if full then full.id = full.id or entry.id end
        return full or entry
    end
    local full = read(report)
    if not full then return entry end
    for n, node in ipairs(full.nodes or {}) do
        local path = node_path(dir, node.file)
        full.nodes[n] = (path and read(path)) or node
    end
    return full
end

local function update_index(a, entry)
    local position
    for n, old in ipairs(a.runs) do
        if old.id == entry.id then
            position = n
            local same = old.storage == entry.storage
            for _, key in ipairs(summary_fields) do
                if old[key] ~= entry[key] then
                    same = false
                    break
                end
            end
            if same and index_is_current and a.version == 2 and a.next_id > entry.id then return end
            break
        end
    end
    local runs = {}
    for n, old in ipairs(a.runs) do runs[n] = old end
    if position then runs[position] = entry else table.insert(runs, 1, entry) end
    local next_index = {version = 2, next_id = math.max(a.next_id, entry.id + 1),
        cleared_through = a.cleared_through, runs = runs}
    write(root() .. "/index.data", codec.encode(next_index))
    index, index_is_current = next_index, true
    storage.revision = storage.revision + 1
end

function storage.save(run, first_changed, depth_limit)
    local a = storage.index()
    local file, dir = paths(run.id)
    local cached = first_changed and saved and saved.run == run and saved.file == file and saved
    -- A failed node or report write invalidates the fast path. A full retry also
    -- reclaims unreferenced node files left by the interrupted save.
    saved = nil
    local previous_body
    local summaries = {}
    if cached then
        previous_body = cached.body
    else
        local _, body = read(file)
        previous_body = body
    end
    local report = {}
    for key, value in pairs(run) do
        if key ~= "nodes" and key ~= "_summary" then report[key] = value end
    end
    local files, keep = {}, {}
    local unchanged = cached and math.min(first_changed - 1, #cached.summaries) or 0
    for n, node in ipairs(run.nodes or {}) do
        if n <= unchanged then
            files[n], summaries[n] = cached.files[n], cached.summaries[n]
        else
            local body = "return " .. codec.encode_value(node, depth_limit, 2) .. "\n"
            local name = n .. "-" .. love.data.encode("string", "hex", love.data.hash("sha256", body)) .. ".data"
            local path = dir .. name
            if fs.read(path) ~= body then write(path, body) end
            local summary = node_summary(node, n)
            summary.file = name
            files[n], summaries[n] = name, codec.encode_value(summary, depth_limit, 2)
        end
        keep[files[n]] = true
    end
    local body = codec.encode_record(report, summaries, depth_limit)
    if previous_body ~= body then
        write(file, body)
        storage.revision = storage.revision + 1
    end
    -- The report now references the new files, including when the index update
    -- below fails. Keep the previous report's files until this point.
    if cached then
        for _, old in ipairs(cached.files) do
            if not keep[old] then fs.remove(dir .. old) end
        end
    elseif fs.getInfo(dir, "directory") then
        for _, name in ipairs(fs.getDirectoryItems(dir)) do
            local path = node_path(dir, name)
            if path and not keep[name] then fs.remove(path) end
            local staged = name:match("^(.-)%.tmp$")
            if staged and node_path(dir, staged) then fs.remove(dir .. name) end
        end
    end
    if first_changed then
        saved = {run = run, file = file, files = files, summaries = summaries, body = body}
    end
    local entry = summarize_run(run)
    entry.storage = 2
    update_index(a, entry)
end

function storage.clear()
    local a = storage.index()
    local folder = root()
    local cleared = {version = 2, next_id = a.next_id, cleared_through = a.next_id - 1, runs = {}}
    write(folder .. "/index.data", codec.encode(cleared))
    index, index_is_current, saved = cleared, true, nil
    storage.revision = storage.revision + 1
    for _, entry in ipairs(a.runs) do
        local report, dir, legacy = paths(entry.id)
        if fs.getInfo(dir, "directory") then
            for _, file in ipairs(fs.getDirectoryItems(dir)) do fs.remove(dir .. file) end
            fs.remove(dir:sub(1, -2))
        end
        fs.remove(report .. ".bak")
        fs.remove(report)
        fs.remove(report:match("^(.*)/[^/]+$"))
        fs.remove(legacy)
    end
end

return storage
