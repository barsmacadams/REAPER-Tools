-- Background watcher for Auto Strip Silence (runs independently of Region Tracker)
-- Zero work when no tracks are record-armed; checks armed tracks only after recording stops.
local ext_section = "ChatGPT"
local ext_key = "StripSilence_Toggle"
local ext_hb = "AutoStrip_WatcherHeartbeat"
local _, script_path = reaper.get_action_context()
local script_dir = script_path and script_path:match("^(.*[/\\])") or (reaper.GetResourcePath() .. "/Scripts/ChatGPT/")
local strip_script = script_dir .. "Strip Silence.lua"
local strip_file = io.open(strip_script, "r")
if strip_file then
    strip_file:close()
else
    -- Older ReaPack installs use the package name as the script filename.
    strip_script = script_dir .. "Strip Silence (barsmacadams).lua"
end

local last_items = {}
local items_initialized = false
local was_recording = false
local pending_after_rec = false
local rec_stop_time = 0
local lws_wait_token = ""
local last_hb_update = 0
local last_arm_check = 0
local last_state_cnt = -1
local has_armed = false
local last_undo_state = nil
local is_undo_in_progress = false
local undo_block_active = false

local function check_undo_state()
    local cur = reaper.Undo_CanUndo2(0)
    if cur ~= last_undo_state and cur and cur:find("Undo") then
        is_undo_in_progress = true
        reaper.defer(function() is_undo_in_progress = false end)
    end
    last_undo_state = cur
end

local function has_any_armed_track()
    local n = reaper.CountTracks(0)
    for i = 0, n - 1 do
        local tr = reaper.GetTrack(0, i)
        if tr and reaper.GetMediaTrackInfo_Value(tr, "I_RECARM") == 1 then
            return true
        end
    end
    return false
end

local function get_item_state(item)
    local take = item and reaper.GetActiveTake(item)
    if not take then return nil end
    return {
        take = take,
        source = reaper.GetMediaItemTake_Source(take),
        position = reaper.GetMediaItemInfo_Value(item, "D_POSITION"),
        length = reaper.GetMediaItemInfo_Value(item, "D_LENGTH"),
    }
end

local function item_state_changed(previous, current)
    if not previous or not current then return true end
    return previous.take ~= current.take or
        previous.source ~= current.source or
        math.abs(previous.position - current.position) > 0.001 or
        math.abs(previous.length - current.length) > 0.001
end

local function snapshot_armed_items()
    last_items = {}
    local nt = reaper.CountTracks(0)
    for t = 0, nt - 1 do
        local tr = reaper.GetTrack(0, t)
        if tr and reaper.GetMediaTrackInfo_Value(tr, "I_RECARM") == 1 then
            local ni = reaper.CountTrackMediaItems(tr)
            for i = 0, ni - 1 do
                local item = reaper.GetTrackMediaItem(tr, i)
                local state = item and get_item_state(item)
                if state then last_items[item] = state end
            end
        end
    end
end

local function loop()
    if reaper.GetExtState(ext_section, ext_key) ~= "1" then
        reaper.SetExtState(ext_section, ext_hb, "0", false)
        return
    end

    local now = reaper.time_precise()
    if (now - last_hb_update) >= 0.5 then
        last_hb_update = now
        reaper.SetExtState(ext_section, ext_hb, tostring(now), false)
    end

    -- Check if any track is record-armed (throttled to every 0.5s, and skipped if project state didn't change)
    if (now - last_arm_check) >= 0.5 then
        last_arm_check = now
        local cur_cnt = reaper.GetProjectStateChangeCount(0)
        if cur_cnt ~= last_state_cnt then
            last_state_cnt = cur_cnt
            local armed_now = has_any_armed_track()
            if armed_now and not has_armed then
                snapshot_armed_items()
                items_initialized = true
            elseif not armed_now then
                items_initialized = false
                was_recording = false
                pending_after_rec = false
                last_items = {}
            end
            has_armed = armed_now
        end
    end

    if not has_armed then
        reaper.defer(loop)
        return
    end

    check_undo_state()

    if not items_initialized then
        snapshot_armed_items()
        items_initialized = true
        reaper.defer(loop)
        return
    end

    local is_rec = (reaper.GetPlayState() & 4) ~= 0
    if is_rec then
        was_recording = true
        pending_after_rec = false
        reaper.defer(loop)
        return
    end
    if was_recording then
        was_recording = false
        pending_after_rec = true
        rec_stop_time = now
        lws_wait_token = reaper.GetExtState("LiveWaveScale", "recordToken")
        reaper.defer(loop)
        return
    end

    -- No artificial delay when LiveWaveScale is off. QuickPunch still gets the
    -- 0.15 s it needs to replace the punch source. With LiveWaveScale on, wait
    -- only for its post-record correlation handoff, not for a fixed timeout.
    -- The timeout is only a recovery path for an old/unloaded test plugin.
    local elapsed = now - rec_stop_time
    local quickpunch_enabled = reaper.GetExtState("QuickPunch", "enabled") == "1"
    -- QuickPunch finalizes at >= 0.15s on a 30ms timer; wait >= 0.32s so Strip Silence
    -- never races ahead of QuickPunch Finalize (and >= 0.25s for FLAC/peak flush otherwise).
    local min_wait = quickpunch_enabled and 0.32 or 0.25
    local quickpunch_ready = elapsed >= min_wait
    local lws_ready = true
    local lws_enabled = reaper.GetExtState("LiveWaveScale", "enabled") == "1"
    if lws_enabled then
        lws_ready = lws_wait_token ~= "" and
            reaper.GetExtState("LiveWaveScale", "recordDone") == lws_wait_token
        if elapsed >= 1.50 then lws_ready = true end
    end

    if pending_after_rec and not is_undo_in_progress and quickpunch_ready and lws_ready then
        pending_after_rec = false
        reaper.SetExtState(ext_section, "AutoStrip_LastWait", string.format("%.3f", elapsed), false)
        reaper.SetExtState(ext_section, "AutoStrip_LWSReady", lws_ready and "1" or "0", false)
        reaper.SetExtState(ext_section, "AutoStrip_QPReady", quickpunch_ready and "1" or "0", false)
        lws_wait_token = ""
        local new_items = {}
        local nt = reaper.CountTracks(0)
        for t = 0, nt - 1 do
            local tr = reaper.GetTrack(0, t)
            if tr and reaper.GetMediaTrackInfo_Value(tr, "I_RECARM") == 1 then
                local ni = reaper.CountTrackMediaItems(tr)
                for i = 0, ni - 1 do
                    local item = reaper.GetTrackMediaItem(tr, i)
                    local state = item and get_item_state(item)
                    if state and item_state_changed(last_items[item], state) then
                        table.insert(new_items, item)
                    end
                end
            end
        end
        snapshot_armed_items()

        if #new_items > 0 and not undo_block_active then
            undo_block_active = true
            reaper.Undo_BeginBlock()
            local target_key = "__REAPER_AutoStripSilence_TargetItems"
            local previous_targets = rawget(_G, target_key)
            rawset(_G, target_key, new_items)
            reaper.SetExtState(ext_section, "StripSilence_HeadlessOnce", "1", false)
            local chunk, load_err = loadfile(strip_script)
            if chunk then
                local ok, err = pcall(chunk, new_items)
                if not ok then
                    reaper.ShowConsoleMsg("Auto Strip Silence error: " .. tostring(err) .. "\n")
                end
            else
                reaper.ShowConsoleMsg("Auto Strip Silence error: " .. tostring(load_err) .. "\n")
            end
            rawset(_G, target_key, previous_targets)
            reaper.SetExtState(ext_section, "StripSilence_HeadlessOnce", "0", false)
            snapshot_armed_items()
            reaper.Undo_EndBlock("Strip Silence Auto-apply", -1)
            undo_block_active = false
        end
    end

    reaper.defer(loop)
end

-- Avoid duplicate instances if already beating recently
local prev_hb = tonumber(reaper.GetExtState(ext_section, ext_hb)) or 0
if prev_hb > 0 and (reaper.time_precise() - prev_hb) < 1.5 then
    return
end

if reaper.GetExtState(ext_section, ext_key) == "1" then
    loop()
end
