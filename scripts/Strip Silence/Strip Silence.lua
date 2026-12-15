-- Strip Silence Script

-- Переключатель GUI
local show_gui = 1 -- 1 = показывать GUI, 0 = сразу применять без GUI
-- Auto Strip passes target items directly; legacy watchers signal through ExtState.
local headless_items = ...
if type(headless_items) ~= "table" then
    headless_items = rawget(_G, "__REAPER_AutoStripSilence_TargetItems")
end
local legacy_headless = reaper.GetExtState("ChatGPT", "StripSilence_HeadlessOnce") == "1"
local headless_once = type(headless_items) == "table" or legacy_headless
if headless_once then
    reaper.SetExtState("ChatGPT", "StripSilence_HeadlessOnce", "0", false)
end

-- Встроенная библиотека функций
local Arc = {};

---------- / no_undo() --------------------------------------------------------------
function Arc.no_undo()reaper.defer(function()end)end;

--- 122 ---------- Action -----------------------------------------------------------
function Arc.Action(...)
   local Table = {...};
   for i = 1, #Table do
     reaper.Main_OnCommand(reaper.NamedCommandLookup(Table[i]),0);
   end;
end

--- 118 ---- GetSampleNumberPosValue(take,SkipNumberOfSamplesPerChannel,true,true,true); ----
function Arc.GetSampleNumberPosValue(take,SkipNumberOfSamplesPerChannel,FeelVolumeOfItem,FeelVolumeOfTake,FeelVolumeOfEnvelopeItem)
    if not take or reaper.TakeIsMIDI(take)then return false,false,false,false,false,false,false end;
    ------------------------------------------------------------------------------------------
    if not tonumber(SkipNumberOfSamplesPerChannel) then SkipNumberOfSamplesPerChannel = 0 end;
    SkipNumberOfSamplesPerChannel = math.floor(SkipNumberOfSamplesPerChannel+0.5);
    ------------------------------------------------
    local item = reaper.GetMediaItemTake_Item(take);
    -- Reset Play Rate -------------------------------------------------------------
    local PlayRate_Original =  reaper.GetMediaItemTakeInfo_Value(take,"D_PLAYRATE");
    local Item_len_Original = reaper.GetMediaItemInfo_Value(item,"D_LENGTH");
    reaper.SetMediaItemInfo_Value(item,"D_LENGTH",Item_len_Original * PlayRate_Original);
    reaper.SetMediaItemTakeInfo_Value(take,"D_PLAYRATE",1);
    -------------------------------------------------------
    local item_pos = reaper.GetMediaItemInfo_Value(item,"D_POSITION");
    local item_len = reaper.GetMediaItemInfo_Value(item,"D_LENGTH");
    local accessor = reaper.CreateTakeAudioAccessor(take);
    local source = reaper.GetMediaItemTake_Source(take);
    local samplerate = reaper.GetMediaSourceSampleRate(source);
    local numchannels = reaper.GetMediaSourceNumChannels(source);
    local item_len_idx = math.ceil(item_len);
    -----------------------------------------
    local CountSamples_OneChannel  = math.floor(item_len*samplerate+2);
    local CountSamples_AllChannels = math.floor(item_len*samplerate+2)*numchannels;
    -------------------------------------------------------------------------------
    local NumberSamplesOneChan  = {};
    local NumberSamplesAllChan  = {};
    local Sample_min            = {};
    local Sample_max            = {};
    local TimeSample            = {};
    ---------------------------------
    local breakX,multi;
    -------------------
    for i1 = 1, item_len_idx do
        local buffer = reaper.new_array(samplerate*numchannels); -- 1 sec
        local Accessor_Samples = reaper.GetAudioAccessorSamples(
                                                    accessor   , -- accessor
                                                    samplerate , -- samplerate
                                                    numchannels, -- numchannels
                                                    i1-1       , -- starttime_sec
                                                    samplerate , -- numsamplesperchannel
                                                    buffer     ) -- reaper.array samplebuffer
        -------------------------------------------------------------------------------------
        local ContinueCounting = (i1-1) * samplerate; -- Продолжить Подсчет
        -------------------------------------------------------------------
        for i2 = 1, samplerate*numchannels,numchannels*(SkipNumberOfSamplesPerChannel+1) do

            --- / Sample Point Number / --------------------------------
            local SamplePointNumb = (i2-1)/numchannels+ContinueCounting;
            ------------------------------------------------------------

            -- / min max sample from all channels /------------
            local Sample_min_all_channels = 9^99;
            local Sample_max_all_channels = 0;
            for i3 = 1, numchannels do
                local Sample = math.abs(buffer[i2+(i3-1)]);
                Sample_min_all_channels = math.min(Sample,Sample_min_all_channels);
                Sample_max_all_channels = math.max(Sample,Sample_max_all_channels);
            end;

            ---/ Feel volume of take - Чувствительность к громкости тейка /---
            if FeelVolumeOfTake == true then
                Sample_min_all_channels = Sample_min_all_channels*reaper.GetMediaItemTakeInfo_Value(take, "D_VOL");
                Sample_max_all_channels = Sample_max_all_channels*reaper.GetMediaItemTakeInfo_Value(take, "D_VOL");
            end;

            ---/ Feel volume of item - Чувствительность к громкости элемента /---
            if FeelVolumeOfItem == true then
                Sample_min_all_channels = Sample_min_all_channels*reaper.GetMediaItemInfo_Value(item, "D_VOL");
                Sample_max_all_channels = Sample_max_all_channels*reaper.GetMediaItemInfo_Value(item, "D_VOL");
            end;

            --- / Feel Volume Of Envelope Item /------------
            if FeelVolumeOfEnvelopeItem == true then
                local Envelope = reaper.GetTakeEnvelopeByName(take,"Volume");
                if Envelope then
                   local retval,value,_,_,_ = reaper.Envelope_Evaluate(Envelope,SamplePointNumb/samplerate,samplerate,0);
                   if retval > 0 then
                       Sample_min_all_channels = Sample_min_all_channels * value;
                       Sample_max_all_channels = Sample_max_all_channels * value;
                   end;
                end;
            end;

            -- / min max sample from all channels /------------
            Sample_min[#Sample_min+1] = Sample_min_all_channels;
            Sample_max[#Sample_max+1] = Sample_max_all_channels;
            ----------------------------------------------------

            --- Sample Number - One / All Channels ---------------------------------
            NumberSamplesAllChan[#NumberSamplesAllChan+1] = (i2 + ContinueCounting);
            if numchannels > 2 then multi = 1 else multi = 0 end;
            NumberSamplesOneChan[#NumberSamplesOneChan+1] = math.floor(((i2 + ContinueCounting)/numchannels)+0.5)+multi;
            ------------------------------------------------------------------------------------------------------------

            --- GetTime ------------------------------------------------------------------------
            TimeSample[#TimeSample+1] = SamplePointNumb/samplerate/PlayRate_Original + item_pos;

            --- End Of Element, To Complete Cycle ---------------------------------------------
           if TimeSample[#TimeSample] > Item_len_Original + item_pos then breakX = 1 break end;
           ------------------------------------------------------------------------------------
        end;
        buffer.clear();
        if breakX == 1 then break end;
    end
    reaper.DestroyAudioAccessor(accessor);
    ---
    -- Restore Play Rate -------------------------------------------------------
    reaper.SetMediaItemInfo_Value(item,"D_LENGTH",item_len / PlayRate_Original);
    reaper.SetMediaItemTakeInfo_Value(take,"D_PLAYRATE",PlayRate_Original);
    -----------------------------------------------------------------------
    TimeSample[1] = item_pos;
    TimeSample[#TimeSample] = item_pos + Item_len_Original;
    -----------------------------------------------------------------------------
    return CountSamples_AllChannels,CountSamples_OneChannel,NumberSamplesAllChan,
           NumberSamplesOneChan,Sample_min,Sample_max,TimeSample;----------------
end

-- Настройки по умолчанию
local defaults = {
    threshold = -60.0,      -- -60
    left_gap = 15,         -- 15
    right_gap = 31,         -- 31
    fade_in = 45,         -- 45
    fade_out = 150,        -- 150
    min_length = 0.05,     -- 0.050
}

-- Глобальная таблица для хранения текущих настроек
local settings = {}

-- Загружаем/сохраняем значения
local function load_settings()
    local s = {}
    for k,v in pairs(defaults) do
        local val = reaper.GetExtState("Chat_StripSilence", k)
        if val ~= "" then s[k] = tonumber(val) else s[k] = v end
    end
    return s
end

local function save_settings(s)
    for k,v in pairs(s) do reaper.SetExtState("Chat_StripSilence", k, tostring(v), true) end
end

-- Функция сброса настроек к значениям по умолчанию
local function reset_settings()
    for k,v in pairs(defaults) do
        settings[k] = v
        reaper.SetExtState("Chat_StripSilence", k, tostring(v), true)
    end
    return true
end

-- Функция для обновления значений в коде скрипта
local function update_script_values(new_settings)
    -- Получаем путь к текущему скрипту
    local _, script_path = reaper.get_action_context()
    if not script_path then return false end

    -- Читаем содержимое скрипта
    local file = io.open(script_path, "r")
    if not file then return false end

    local content = file:read("*a")
    file:close()

    -- Обновляем значения в содержимом
    for key, value in pairs(new_settings) do
        local pattern = key .. "%s*=%s*([%-%d%.]+)"
        local replacement = key .. " = " .. tostring(value)
        content = content:gsub(pattern, replacement)
    end

    -- Перезаписываем файл
    file = io.open(script_path, "w")
    if not file then return false end

    file:write(content)
    file:close()

    return true
end

-- Инициализация настроек
settings = load_settings()

local ctx = nil
local DATA = { should_close = false }

-- Функция проверки пересечения айтемов
local function get_item_crossfade_zones(item)
    if not item or not reaper.ValidatePtr2(0, item, "MediaItem*") then return {} end

    local zones = {}
    local item_pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
    local item_len = reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
    local item_end = item_pos + item_len

    -- Получаем все соседние айтемы на той же дорожке
    local track = reaper.GetMediaItem_Track(item)
    if not track then return zones end

    local item_count = reaper.CountTrackMediaItems(track)
    for i = 0, item_count - 1 do
        local other_item = reaper.GetTrackMediaItem(track, i)
        if other_item and other_item ~= item and reaper.ValidatePtr2(0, other_item, "MediaItem*") then
            local other_pos = reaper.GetMediaItemInfo_Value(other_item, "D_POSITION")
            local other_len = reaper.GetMediaItemInfo_Value(other_item, "D_LENGTH")
            local other_end = other_pos + other_len

            -- Проверяем пересечение
            if (item_end > other_pos and item_end < other_end) or (other_end > item_pos and other_end < item_end) then
                local crossfade_start = math.max(item_pos, other_pos)
                local crossfade_end = math.min(item_end, other_end)

                -- Добавляем небольшую буферную зону (10ms)
                local buffer = 0.01
                table.insert(zones, {start = crossfade_start - buffer, end_pos = crossfade_end + buffer})
            end
        end
    end

    return zones
end

-- Функция удаления коротких айтемов
local function delete_short_items(min_length, specific_items)
    if min_length <= 0 then return 0 end -- Если 0, не удаляем

    local items_to_check = {}
    local deleted_count = 0

    if specific_items then
        -- Проверяем конкретные айтемы
        items_to_check = specific_items
    else
        -- Проверяем все выбранные айтемы
        local CountSelItem = reaper.CountSelectedMediaItems(0)
        if CountSelItem == 0 then return 0 end

        for i = 0, CountSelItem - 1 do
            local item = reaper.GetSelectedMediaItem(0, i)
            if item and reaper.ValidatePtr2(0, item, "MediaItem*") then
                table.insert(items_to_check, item)
            end
        end
    end

    if #items_to_check == 0 then return 0 end

    -- Проходим по айтемам в обратном порядке
    for i = #items_to_check, 1, -1 do
        local item = items_to_check[i]
        if item and reaper.ValidatePtr2(0, item, "MediaItem*") then
            -- Проверяем, не замьючен ли айтем или его активный тейк
            local is_muted = reaper.GetMediaItemInfo_Value(item, "B_MUTE") > 0
            if not is_muted then
                local take = reaper.GetActiveTake(item)
                if take then
                    is_muted = reaper.GetMediaItemTakeInfo_Value(take, "B_MUTE") > 0
                end
            end

            if not is_muted then
                local item_len = reaper.GetMediaItemInfo_Value(item, "D_LENGTH")

                -- Проверяем длину айтема
                if item_len <= min_length then
                    -- Проверяем, не находится ли айтем в зоне пересечения
                    local crossfade_zones = get_item_crossfade_zones(item)
                    local should_delete = true

                    local item_pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
                    local item_end = item_pos + item_len

                    for _, zone in ipairs(crossfade_zones) do
                        if item_pos < zone.end_pos and item_end > zone.start then
                            should_delete = false
                            break
                        end
                    end

                    if should_delete then
                        reaper.DeleteTrackMediaItem(reaper.GetMediaItem_Track(item), item)
                        deleted_count = deleted_count + 1
                    end
                end
            end
        end
    end

    if deleted_count > 0 then
        reaper.UpdateArrange()
    end

    return deleted_count
end

-- Вычисление точных пиков по 10-мс окнам без пропуска сэмплов
local function get_block_peaks_10ms(item, take)
    local src = reaper.GetMediaItemTake_Source(take)
    local sr = src and reaper.GetMediaSourceSampleRate(src) or 0
    if sr < 8000 then sr = 48000 end
    local scan_sr = math.min(48000, math.floor(sr))
    local item_pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
    local item_len = reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
    if item_len <= 0 then return nil, nil end

    local acc = reaper.CreateTakeAudioAccessor(take)
    if not acc then return nil, nil end

    local step_samp = math.max(1, math.floor(scan_sr / 100 + 0.5))
    local chunk_bins = 100 -- 1 секунда за раз
    local chunk_samp = step_samp * chunk_bins
    local buf = reaper.new_array(chunk_samp)

    local Sample_max = {}
    local TimeSample = {}
    local t = 0.0
    local idx = 0
    local global_max = 0.0
    local total_samp = 0

    while t < item_len do
        local rem_samp = math.max(1, math.floor((item_len - t) * scan_sr + 0.5))
        local n = math.min(chunk_samp, rem_samp)
        buf.clear()
        local ok = reaper.GetAudioAccessorSamples(acc, scan_sr, 1, t, n, buf)
        if ok > 0 then
            local offset = 0
            while offset < n do
                local bin_end = math.min(n, offset + step_samp)
                local bin_pk = 0.0
                for s = offset + 1, bin_end do
                    local v = math.abs(buf[s])
                    if v > bin_pk then bin_pk = v end
                end
                if bin_pk > global_max then global_max = bin_pk end
                idx = idx + 1
                Sample_max[idx] = bin_pk
                TimeSample[idx] = item_pos + t + (offset / scan_sr)
                offset = bin_end
            end
            total_samp = total_samp + n
        end
        t = t + (n / scan_sr)
    end

    reaper.DestroyAudioAccessor(acc)
    if total_samp == 0 or global_max == 0.0 or #TimeSample == 0 then
        return nil, nil
    end
    return Sample_max, TimeSample
end

-- Функция удаления тишины
local function strip_silence(items_to_process)
    reaper.PreventUIRefresh(1)
    reaper.Undo_BeginBlock()

    local target_items = {}
    if items_to_process then
        for _, item in ipairs(items_to_process) do
            if item and reaper.ValidatePtr2(0, item, "MediaItem*") then
                table.insert(target_items, item)
            end
        end
    else
        local selected_count = reaper.CountSelectedMediaItems(0)
        for i = 0, selected_count - 1 do
            local item = reaper.GetSelectedMediaItem(0, i)
            if item and reaper.ValidatePtr2(0, item, "MediaItem*") then
                table.insert(target_items, item)
            end
        end
    end

    local CountSelItem = #target_items
    if CountSelItem == 0 then
        reaper.Undo_EndBlock("Strip Silence - No items selected", -1)
        reaper.PreventUIRefresh(-1)
        return
    end

    -- Используем текущие значения из глобальной таблица settings
    local ValInDB = 10^(settings.threshold / 20)
    local RightGap = settings.right_gap
    local LeftGap = settings.left_gap
    local FadeIn = settings.fade_in / 1000
    local FadeOut = settings.fade_out / 1000
    local created_items = {} -- Собираем созданные айтемы
    local original_fades = {} -- Сохраняем оригинальные фейды и позиции

    -- Сначала удаляем существующие короткие айтемы только из целевого списка
    delete_short_items(settings.min_length, target_items)

    -- Удалённые короткие айтемы больше не должны попадать в дальнейшую обработку
    local valid_target_items = {}
    for _, item in ipairs(target_items) do
        if item and reaper.ValidatePtr2(0, item, "MediaItem*") then
            table.insert(valid_target_items, item)
        end
    end
    target_items = valid_target_items
    CountSelItem = #target_items
    if CountSelItem == 0 then
        reaper.Undo_EndBlock("Strip Silence - Removed short items", -1)
        reaper.PreventUIRefresh(-1)
        return
    end

    -- Сохраняем оригинальные фейды и позиции всех целевых айтемов
    for i = 1, CountSelItem do
        local item = target_items[i]
        if item and reaper.ValidatePtr2(0, item, "MediaItem*") then
            original_fades[item] = {
                fadein = reaper.GetMediaItemInfo_Value(item, "D_FADEINLEN"),
                fadeout = reaper.GetMediaItemInfo_Value(item, "D_FADEOUTLEN"),
                position = reaper.GetMediaItemInfo_Value(item, "D_POSITION"),
                length = reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
            }
        end
    end

    for i = CountSelItem, 1, -1 do
        local Selitem = target_items[i]
        if not Selitem or not reaper.ValidatePtr2(0, Selitem, "MediaItem*") then goto continue end

        -- Проверяем, не замьючен ли айтем или его активный тейк
        local is_muted = reaper.GetMediaItemInfo_Value(Selitem, "B_MUTE") > 0
        if not is_muted then
            local take = reaper.GetActiveTake(Selitem)
            if take then
                is_muted = reaper.GetMediaItemTakeInfo_Value(take, "B_MUTE") > 0
            end
        end
        if is_muted then goto continue end

        local take = reaper.GetActiveTake(Selitem)
        if not take then goto continue end

        -- Получаем зоны пересечения для этого айтема
        local crossfade_zones = get_item_crossfade_zones(Selitem)

        local Sample_max, TimeSample = get_block_peaks_10ms(Selitem, take)
        if not Sample_max or not TimeSample then goto continue end

        local zeroPeak, PosRight, rightEdge

        for j = #TimeSample, 1, -1 do
            if Sample_max[j] < ValInDB and j ~= 1 then
                if not PosRight then PosRight = j end
                zeroPeak = (zeroPeak or 0) + 1
            elseif Sample_max[j] >= ValInDB or j == 1 then
                if zeroPeak and zeroPeak >= 5 then
                    if not TimeSample[PosRight - LeftGap] then TimeSample[PosRight - LeftGap] = 0 end
                    if not TimeSample[j + 1 + RightGap] then TimeSample[j + 1 + RightGap] = 9^9 end

                    local rightCheck = (PosRight == #TimeSample) and PosRight or (PosRight - LeftGap)
                    local leftCheck = (j == 1) and j or (j + 1 + RightGap)

                    local delete_start = TimeSample[leftCheck]
                    local delete_end = TimeSample[rightCheck]

                    -- Проверяем, не попадает ли область удаления в зону пересечения
                    local should_skip = false
                    for _, zone in ipairs(crossfade_zones) do
                        if delete_start < zone.end_pos and delete_end > zone.start then
                            should_skip = true
                            break
                        end
                    end

                    if TimeSample[rightCheck] > TimeSample[leftCheck] and not should_skip then
                        local item_Sp_Left
                        local original_data = original_fades[Selitem]
                        local original_pos = original_data.position
                        local original_len = original_data.length
                        local original_end = original_pos + original_len

                        if j == 1 then
                            item_Sp_Left = Selitem
                        else
                            item_Sp_Left = reaper.SplitMediaItem(Selitem, TimeSample[j + 1 + RightGap])
                            if item_Sp_Left then
                                table.insert(created_items, item_Sp_Left)
                                -- Сохраняем оригинальные данные для нового айтема
                                original_fades[item_Sp_Left] = {
                                    fadein = reaper.GetMediaItemInfo_Value(item_Sp_Left, "D_FADEINLEN"),
                                    fadeout = reaper.GetMediaItemInfo_Value(item_Sp_Left, "D_FADEOUTLEN"),
                                    position = reaper.GetMediaItemInfo_Value(item_Sp_Left, "D_POSITION"),
                                    length = reaper.GetMediaItemInfo_Value(item_Sp_Left, "D_LENGTH")
                                }
                            end
                        end

                        if item_Sp_Left then
                            local item_Sp
                            if not rightEdge then
                                item_Sp = reaper.SplitMediaItem(item_Sp_Left, TimeSample[PosRight])
                            else
                                item_Sp = reaper.SplitMediaItem(item_Sp_Left, TimeSample[PosRight - LeftGap])
                            end

                            if item_Sp then
                                table.insert(created_items, item_Sp)
                                -- Сохраняем оригинальные данные для нового айтема
                                original_fades[item_Sp] = {
                                    fadein = reaper.GetMediaItemInfo_Value(item_Sp, "D_FADEINLEN"),
                                    fadeout = reaper.GetMediaItemInfo_Value(item_Sp, "D_FADEOUTLEN"),
                                    position = reaper.GetMediaItemInfo_Value(item_Sp, "D_POSITION"),
                                    length = reaper.GetMediaItemInfo_Value(item_Sp, "D_LENGTH")
                                }

                                -- Проверяем ЛЕВУЮ границу (fade-in) отдельно
                                local item_Sp_pos = reaper.GetMediaItemInfo_Value(item_Sp, "D_POSITION")
                                if math.abs(item_Sp_pos - original_pos) > 0.001 then
                                    -- Левая граница изменилась - применяем новый fade-in
                                    reaper.SetMediaItemInfo_Value(item_Sp, "D_FADEINLEN", FadeIn)
                                else
                                    -- Левая граница не изменилась - сохраняем оригинальный fade-in
                                    reaper.SetMediaItemInfo_Value(item_Sp, "D_FADEINLEN", original_data.fadein)
                                end

                                -- Проверяем ПРАВУЮ границу (fade-out) отдельно
                                local item_Sp_end = item_Sp_pos + reaper.GetMediaItemInfo_Value(item_Sp, "D_LENGTH")
                                if math.abs(item_Sp_end - original_end) > 0.001 then
                                    -- Правая граница изменилась - применяем новый fade-out
                                    reaper.SetMediaItemInfo_Value(item_Sp, "D_FADEOUTLEN", FadeOut)
                                    reaper.SetMediaItemInfo_Value(item_Sp, "C_FADEOUTSHAPE", 5)
                                    reaper.SetMediaItemInfo_Value(item_Sp, "D_FADEOUTDIR", 0)
                                else
                                    -- Правая граница не изменилась - сохраняем оригинальный fade-out
                                    reaper.SetMediaItemInfo_Value(item_Sp, "D_FADEOUTLEN", original_data.fadeout)
                                end
                            end

                            if item_Sp_Left then
                                -- Проверяем ЛЕВУЮ границу (fade-in) отдельно для item_Sp_Left
                                local item_Sp_Left_pos = reaper.GetMediaItemInfo_Value(item_Sp_Left, "D_POSITION")
                                if math.abs(item_Sp_Left_pos - original_pos) > 0.001 then
                                    -- Левая граница изменилась - применяем новый fade-in
                                    reaper.SetMediaItemInfo_Value(item_Sp_Left, "D_FADEINLEN", FadeIn)
                                else
                                    -- Левая граница не изменилась - сохраняем оригинальный fade-in
                                    reaper.SetMediaItemInfo_Value(item_Sp_Left, "D_FADEINLEN", original_data.fadein)
                                end

                                -- Проверяем ПРАВУЮ границу (fade-out) отдельно для item_Sp_Left
                                local item_Sp_Left_end = item_Sp_Left_pos + reaper.GetMediaItemInfo_Value(item_Sp_Left, "D_LENGTH")
                                if math.abs(item_Sp_Left_end - original_end) > 0.001 then
                                    -- Правая граница изменилась - применяем новый fade-out
                                    reaper.SetMediaItemInfo_Value(item_Sp_Left, "D_FADEOUTLEN", FadeOut)
                                    reaper.SetMediaItemInfo_Value(item_Sp_Left, "C_FADEOUTSHAPE", 5)
                                    reaper.SetMediaItemInfo_Value(item_Sp_Left, "D_FADEOUTDIR", 0)
                                else
                                    -- Правая граница не изменилась - сохраняем оригинальный fade-out
                                    reaper.SetMediaItemInfo_Value(item_Sp_Left, "D_FADEOUTLEN", original_data.fadeout)
                                end
                            end

                            reaper.DeleteTrackMediaItem(reaper.GetMediaItem_Track(item_Sp_Left), item_Sp_Left)
                        end
                    end
                end
                rightEdge = 1
                PosRight = nil
                zeroPeak = 0
            end
        end

        ::continue::
    end

    -- После обработки всех айтемов удаляем короткие созданные айтемы
    if #created_items > 0 then
        delete_short_items(settings.min_length, created_items)
    end

    reaper.Undo_EndBlock("Strip Silence - Remove silence and short items", -1)
    reaper.PreventUIRefresh(-1)
    reaper.UpdateArrange()
end

-- Отрисовка GUI
local function draw_gui()
    if DATA.should_close then
        return false
    end

    local window_flags = reaper.ImGui_WindowFlags_None()
    window_flags = window_flags | reaper.ImGui_WindowFlags_NoCollapse()
    reaper.ImGui_SetNextWindowSize(ctx, 300, 320, reaper.ImGui_Cond_FirstUseEver())

    local visible, open = reaper.ImGui_Begin(ctx, "Strip Silence", true, window_flags)
    if not visible then
        if not open then
            DATA.should_close = true
        end
        return open
    end

    -- Esc закрывает
    if reaper.ImGui_IsKeyPressed(ctx, reaper.ImGui_Key_Escape()) then
        DATA.should_close = true
        reaper.ImGui_End(ctx)
        return false
    end

    -- Крестик закрывает (простая проверка)
    if not open then
        DATA.should_close = true
        reaper.ImGui_End(ctx)
        return false
    end

    -- Поля с подсказкой по дефолту
    reaper.ImGui_Text(ctx, "Threshold (dB)")
    reaper.ImGui_PushItemWidth(ctx, -1)
    local changed, new_threshold = reaper.ImGui_InputDouble(ctx, "##Threshold", settings.threshold, 0, 0, '%.1f')
    if changed then
        settings.threshold = new_threshold
        -- Сохраняем настройки и обновляем скрипт
        save_settings(settings)
        update_script_values(settings)
    end

    reaper.ImGui_Text(ctx, "Left Gap (ms)")
    local changed, new_left_gap = reaper.ImGui_InputInt(ctx, "##LeftGap", settings.left_gap, 0, 0)
    if changed then
        settings.left_gap = new_left_gap
        save_settings(settings)
        update_script_values(settings)
    end

    reaper.ImGui_Text(ctx, "Right Gap (ms)")
    local changed, new_right_gap = reaper.ImGui_InputInt(ctx, "##RightGap", settings.right_gap, 0, 0)
    if changed then
        settings.right_gap = new_right_gap
        save_settings(settings)
        update_script_values(settings)
    end

    reaper.ImGui_Text(ctx, "Fade In (ms)")
    local changed, new_fade_in = reaper.ImGui_InputInt(ctx, "##FadeIn", settings.fade_in, 0, 0)
    if changed then
        settings.fade_in = new_fade_in
        save_settings(settings)
        update_script_values(settings)
    end

    reaper.ImGui_Text(ctx, "Fade Out (ms)")
    local changed, new_fade_out = reaper.ImGui_InputInt(ctx, "##FadeOut", settings.fade_out, 0, 0)
    if changed then
        settings.fade_out = new_fade_out
        save_settings(settings)
        update_script_values(settings)
    end

    reaper.ImGui_Text(ctx, "Delete items <= (s)")
    reaper.ImGui_PushItemWidth(ctx, -1)
    local changed, new_min_length = reaper.ImGui_InputDouble(ctx, "##MinLength", settings.min_length, 0, 0, '%.3f')
    if changed then
        settings.min_length = new_min_length
        save_settings(settings)
        update_script_values(settings)
    end

    reaper.ImGui_Dummy(ctx, 0, 5)

    -- Кнопки Apply и Reset в одном ряду
    local btn_w = 120
    local reset_btn_w = 30
    local total_width = btn_w + reset_btn_w + 10 -- 10 - отступ между кнопками

    reaper.ImGui_SetCursorPosX(ctx, (reaper.ImGui_GetWindowWidth(ctx) - total_width) / 2)

    local enter_pressed = reaper.ImGui_IsKeyPressed(ctx, reaper.ImGui_Key_Enter()) or reaper.ImGui_IsKeyPressed(ctx, reaper.ImGui_Key_KeypadEnter())

    -- Кнопка Apply
    if reaper.ImGui_Button(ctx, "Apply", btn_w, 0) or enter_pressed then
        strip_silence()
        DATA.should_close = true
    end

    reaper.ImGui_SameLine(ctx)

    -- Маленькая квадратная кнопка Reset (R) - фиолетовый цвет
    reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Button(), 0x80000080) -- Фиолетовый цвет для кнопки
    if reaper.ImGui_Button(ctx, "R", reset_btn_w, 0) then
        reset_settings()
        update_script_values(settings)
    end
    reaper.ImGui_PopStyleColor(ctx)

    if reaper.ImGui_IsItemHovered(ctx) then
        reaper.ImGui_SetTooltip(ctx, "Reset to default values")
    end

    reaper.ImGui_End(ctx)
    return not DATA.should_close
end

-- Основной цикл
local function main_loop()
    if not DATA.should_close then
        local continue = draw_gui()
        if continue then
            reaper.defer(main_loop)
        end
    end
end

local function remove_pure_silent_items(peak_thresh_db, rms_thresh_db, items_to_process)
    local peak_lim = 10 ^ (peak_thresh_db / 20)
    local rms_lim = 10 ^ (rms_thresh_db / 20)
    for idx = #items_to_process, 1, -1 do
        local item = items_to_process[idx]
        if item and reaper.ValidatePtr2(0, item, "MediaItem*") then
            local take = reaper.GetActiveTake(item)
            if take and not reaper.TakeIsMIDI(take) then
                local src = reaper.GetMediaItemTake_Source(take)
                local sr = src and reaper.GetMediaSourceSampleRate(src) or 0
                local nch = src and reaper.GetMediaSourceNumChannels(src) or 0
                local len = reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
                if sr >= 8000 and nch >= 1 and len > 0 then
                    local acc = reaper.CreateTakeAudioAccessor(take)
                    if acc then
                        local gain = reaper.GetMediaItemInfo_Value(item, "D_VOL") * reaper.GetMediaItemTakeInfo_Value(take, "D_VOL")
                        local max_pk = 0.0
                        local sum_sq = 0.0
                        local total_samp = 0
                        local scan_sr = math.min(48000, math.floor(sr))
                        local chunk = scan_sr
                        local buf = reaper.new_array(chunk)
                        local t = 0.0
                        while t < len do
                            local n = math.min(chunk, math.max(1, math.floor((len - t) * scan_sr + 0.5)))
                            buf.clear()
                            local ok = reaper.GetAudioAccessorSamples(acc, scan_sr, 1, t, n, buf)
                            if ok > 0 then
                                for s = 1, n do
                                    local v = math.abs(buf[s]) * gain
                                    if v > max_pk then max_pk = v end
                                    sum_sq = sum_sq + v * v
                                end
                                total_samp = total_samp + n
                            end
                            t = t + (n / scan_sr)
                        end
                        reaper.DestroyAudioAccessor(acc)
                        if total_samp > 0 and max_pk > 0.0 then
                            local rms = math.sqrt(sum_sq / total_samp)
                            local del = (max_pk < peak_lim and rms < rms_lim)
                            if del then
                                reaper.DeleteTrackMediaItem(reaper.GetMediaItem_Track(item), item)
                            end
                        end
                    end
                end
            end
        end
    end
end

-- Старт
if headless_once then
    -- Бережный пресет для авто-применения из Auto Strip (не меняет настройки ручного GUI)
    -- Новые watcher-версии передают ссылки напрямую; для старых используем их уже выбранные цели.
    if type(headless_items) ~= "table" then
        headless_items = {}
        local selected_count = reaper.CountSelectedMediaItems(0)
        for i = 0, selected_count - 1 do
            local item = reaper.GetSelectedMediaItem(0, i)
            if item and reaper.ValidatePtr2(0, item, "MediaItem*") then
                table.insert(headless_items, item)
            end
        end
    end

    -- 1) Сначала удаляем целиком тихие/фоновые айтемы (пик < -50 dB или RMS < -56 dB)
    reaper.Undo_BeginBlock()
    remove_pure_silent_items(-50.0, -56.0, headless_items)

    local remaining_items = {}
    for _, item in ipairs(headless_items) do
        if item and reaper.ValidatePtr2(0, item, "MediaItem*") then
            table.insert(remaining_items, item)
        end
    end

    if #remaining_items > 0 then
        -- 2) Для айтемов с речью: шаг анализа = 10 мс (left_gap=15 -> 150 мс, right_gap=45 -> 450 мс)
        settings.threshold = -62.0
        settings.left_gap = 15
        settings.right_gap = 45
        settings.fade_in = 25
        settings.fade_out = 250
        settings.min_length = 0.020
        strip_silence(remaining_items)
    end
    reaper.Undo_EndBlock("Strip Silence Auto-apply", -1)
    reaper.UpdateArrange()
    return
end

if show_gui == 0 then
    strip_silence()
    return
end

ctx = reaper.ImGui_CreateContext("Strip Silence")
main_loop()
