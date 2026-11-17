select(2, ...) 'aux.core.tooltip'

local aux = require 'aux'
local info = require 'aux.util.info'
local money =  require 'aux.util.money'
local disenchant = require 'aux.core.disenchant'
local history = require 'aux.core.history'
local gui = require 'aux.gui'
local search_tab = require 'aux.tabs.search'

local UNKNOWN = GRAY_FONT_COLOR_CODE .. '?' .. FONT_COLOR_CODE_CLOSE

-- Forever: GameTooltip:GetItem() and SetItemKey often drop the random-suffix bonus IDs that
-- C_AuctionHouse item links carry, so the built-in tooltip shows the base item with no +stats.
-- Full auction links still work with GetItemStats; we note those links from AH hover code,
-- remember them by item key after an item search, and re-add missing +stat lines.

local last_link = {}
local last_hover = {}
local retry_tip, retry_link, retry_frames = nil, nil, 0
local inject_announced
local cached_suffix_lines = {}

local function item_string(link)
    return type(link) == 'string' and (strmatch(link, 'item:[%-:%d]+') or link)
end

-- Must be declared before note_hover / cache_suffix_stats (Lua locals are nil above their line).
local function nonempty_stat_lines(lines)
    return lines and #lines > 0 and lines or nil
end

local function prefetch_link(link)
    local item_id = tonumber(strmatch(link or '', 'item:(%-?%d+)'))
    if item_id and C_Item and C_Item.RequestLoadItemDataByID then
        C_Item.RequestLoadItemDataByID(item_id)
    end
end

function M.note_link(tooltip, link)
    if tooltip and type(link) == 'string' and strfind(link, 'item:', 1, true)
        and not (issecretvalue and issecretvalue(link)) then
        last_link[tooltip] = link
        last_hover.link = link
        prefetch_link(link)
    end
end

-- AuxSuffixFix lesson: TooltipDataProcessor runs inside SetHyperlink, so the full auction
-- link must be stashed before that call. note_link alone is not enough if something else
-- invokes SetHyperlink without going through ShowRecordTooltip.
local function wrap_sethyperlink(tooltip)
    if not tooltip or tooltip.AuxForever_SetHyperlinkWrapped then
        return
    end
    local orig = tooltip.SetHyperlink
    if type(orig) ~= 'function' then
        return
    end
    tooltip.SetHyperlink = function(self, link, ...)
        note_link(self, link)
        return orig(self, link, ...)
    end
    tooltip.AuxForever_SetHyperlinkWrapped = true
end

function M.note_hover(record, link)
    last_hover.record = record
    if type(link) == 'string' then
        last_hover.link = link
    elseif record and type(record.link) == 'string' then
        last_hover.link = record.link
    end
    -- Prefetch only; never compute stats here (errors on hover blanked the buy bar).
    if last_hover.link then
        pcall(prefetch_link, last_hover.link)
    end
end

-- Always fill a fresh table. A shared GetItemStats return value keeps leftover keys from the
-- previous item, which made "full link vs base" deltas all zero.
-- Forever: prefer C_Item.GetItemStats(link) with no dest table (AuxSuffixFix). The global
-- GetItemStats often exists but returns an empty table, which previously masked C_Item.
local function copy_stats(link)
    link = item_string(link)
    if not link then
        return
    end
    local function take(src)
        if type(src) ~= 'table' then
            return
        end
        local copy = {}
        for k, v in pairs(src) do
            -- Forever may hand out secret numbers; keep values that compare as numbers.
            if type(v) == 'number' or (issecretvalue and issecretvalue(v)) then
                copy[k] = v
            end
        end
        return next(copy) and copy or nil
    end
    if C_Item and C_Item.GetItemStats then
        local ok, result = pcall(C_Item.GetItemStats, link)
        local copy = ok and take(result)
        if copy then
            return copy
        end
        local dest = {}
        ok, result = pcall(C_Item.GetItemStats, link, dest)
        copy = ok and (take(result) or take(dest))
        if copy then
            return copy
        end
    end
    if GetItemStats then
        local dest = {}
        local ok, result = pcall(GetItemStats, link, dest)
        local copy = ok and (take(result) or take(dest))
        if copy then
            return copy
        end
    end
end

local function stat_label(key)
    if type(key) ~= 'string' then
        return
    end
    local label = _G[key]
    if type(label) == 'string' and label ~= '' then
        return label
    end
    local short = strmatch(key, '^ITEM_MOD_(.+)_SHORT$') or strmatch(key, '^ITEM_MOD_(.+)$')
    if short then
        return gsub(strlower(short), '_', ' ')
    end
end

local function tooltip_has_label(tooltip, label)
    local name = tooltip:GetName()
    for i = 1, tooltip:NumLines() do
        local fs = _G[name .. 'TextLeft' .. i]
        local text = fs and fs:GetText()
        if type(text) == 'string' and strfind(text, label, 1, true) then
            return true
        end
    end
    return false
end

-- Equip-stat lines missing from the tooltip. Prefer bonus-vs-base deltas; if that yields nothing
-- (shared-table quirks, base equal), fall back to every ITEM_MOD_* on the link not already shown.
function M.suffix_stat_lines(link)
    link = item_string(link)
    if not link then
        return
    end
    local item_id = tonumber(strmatch(link, 'item:(%-?%d+)'))
    if not item_id then
        return
    end
    local with = copy_stats(link)
    if not with then
        return
    end
    local base = copy_stats('item:' .. item_id) or {}
    local lines, seen = {}, {}
    local function add(label, amount)
        if not label or seen[label] or amount == nil then
            return
        end
        local ok, positive = pcall(function() return amount > 0 end)
        if ok and positive then
            seen[label] = true
            tinsert(lines, { label = label, amount = amount })
        end
    end
    for k, v in pairs(with) do
        -- DPS / armor are base weapon/armor fields, not random-suffix bonuses.
        if k ~= 'RESISTANCE0_NAME' and k ~= 'DAMAGE_PER_SECOND' then
            local label = stat_label(k)
            local base_v = base[k] or 0
            local ok, delta = pcall(function() return v - base_v end)
            if ok then
                add(label, delta)
            end
        end
    end
    if #lines == 0 then
        for k, v in pairs(with) do
            if type(k) == 'string' and strfind(k, 'ITEM_MOD_', 1, true) then
                add(stat_label(k), v)
            end
        end
    end
    return nonempty_stat_lines(lines)
end

-- Drop weapon DPS (and any pre-poisoned DPS labels) from injectable +stat lines.
local function filter_suffix_lines(lines)
    if not lines or #lines == 0 then
        return
    end
    local dps_label = _G.DAMAGE_PER_SECOND
    local out = {}
    for _, entry in ipairs(lines) do
        local label = entry and entry.label
        if label and label ~= 'DAMAGE_PER_SECOND' and not (dps_label and label == dps_label) then
            tinsert(out, entry)
        end
    end
    return nonempty_stat_lines(out)
end

local function same_item_id(a, b)
    local id_a = info.item_id_from_link(a) or (type(a) == 'number' and a)
    local id_b = info.item_id_from_link(b) or (type(b) == 'number' and b)
    return id_a and id_b and id_a == id_b
end

-- Precomputed +stat lines by item string, filled when search results arrive (not on hover).
function M.cache_suffix_stats(link)
    link = item_string(link)
    if not link then
        return
    end
    -- Inside this module call the env name, not M.suffix_stat_lines: M has no __index.
    local lines = filter_suffix_lines(suffix_stat_lines(link))
    if lines then
        cached_suffix_lines[link] = lines
    end
    return lines
end

local suffix_retry = CreateFrame('Frame')
suffix_retry:Hide()
suffix_retry:SetScript('OnUpdate', function(self)
    -- Forever: a late GameTooltip:Show() rebuilds the tip and drops aux AddLines (DE / value /
    -- vendor). AddLine on an already-open tip is enough; never Show() from this retry.
    if retry_tip and retry_tip:IsShown() and retry_link then
        local tip_link = last_link[retry_tip]
        -- Tip moved to another item while frames were pending — do not paint prior +stats.
        if not tip_link or not same_item_id(tip_link, retry_link) then
            retry_frames = 0
            self:Hide()
            return
        end
        local ok, added = pcall(add_suffix_stats, retry_tip, retry_link)
        if ok and added then
            retry_frames = 0
        end
    end
    retry_frames = retry_frames - 1
    if retry_frames <= 0 then
        self:Hide()
    end
end)

-- Returns true when at least one line was added. Does not Show(): callers must Show, because a
-- mid-extend Show() on Forever can drop later AddLines (disenchant / value).
function M.add_suffix_stats(tooltip, link)
    link = item_string(link or last_link[tooltip])
    if not tooltip or not link or (tooltip.IsForbidden and tooltip:IsForbidden()) then
        return false
    end
    if tooltip:NumLines() < 1 then
        return false
    end
    local tip_id = info.item_id_from_link(link)
    -- Empty tables from an early (failed) cache must not block a later GetItemStats retry.
    -- last_hover.record.suffix_stats is only for the same item_id — never the next tip.
    local lines = filter_suffix_lines(cached_suffix_lines[link])
    if not lines then
        local record = last_hover.record
        local record_id = record and (record.item_id or info.item_id_from_link(record.link))
        if record and tip_id and record_id and tip_id == record_id then
            lines = filter_suffix_lines(record.suffix_stats)
        end
    end
    lines = lines or filter_suffix_lines(suffix_stat_lines(link))
    if lines then
        cached_suffix_lines[link] = lines
        local record = last_hover.record
        local record_id = record and (record.item_id or info.item_id_from_link(record.link))
        if record and tip_id and record_id and tip_id == record_id then
            record.suffix_stats = lines
        end
    else
        return false
    end
    local added = false
    for _, entry in ipairs(lines) do
        if not tooltip_has_label(tooltip, entry.label) then
            tooltip:AddLine(format('+%d %s', entry.amount, entry.label), 0, 1, 0)
            added = true
        end
    end
    if added and not inject_announced then
        inject_announced = true
        aux.print('Suffix stats: added +stat lines to the tooltip (this message once).')
    end
    return added
end

-- Forever ItemKey.itemSuffix is often usable as a bonus id when no auction itemLink was
-- remembered yet (Fast parent before the item is opened). Try bonus-ID form, then classic
-- random-suffix field 7. Only return a candidate that GetItemStats can turn into +stat lines.
function M.synthetic_suffix_link(item_id, item_suffix)
    if not item_id or not item_suffix or item_suffix == 0 then
        return
    end
    local candidates = {
        format('item:%d::::::::::::1:%d', item_id, item_suffix),
        format('item:%d::::::%d', item_id, item_suffix),
    }
    for _, candidate in ipairs(candidates) do
        if nonempty_stat_lines(suffix_stat_lines(candidate)) then
            return candidate
        end
    end
end

function M.link_for_item_key(item_key)
    if type(item_key) ~= 'table' or not item_key.itemID then
        return
    end
    local suffix = item_key.itemSuffix or 0
    if suffix == 0 then
        return
    end
    local remembered = info.suffix_link_for(item_key.itemID, suffix)
    if remembered then
        return remembered
    end
    local synthetic = synthetic_suffix_link(item_key.itemID, suffix)
    if synthetic then
        info.remember_suffix_link(item_key.itemID, suffix, synthetic)
        return synthetic
    end
end

function M.schedule_suffix_stats(tooltip, link)
    if not tooltip then
        return
    end
    -- Never downgrade a bonus/retry link to a stripped tip link (Show() re-entry post-call).
    local previous = retry_link or last_link[tooltip]
    if link and previous and info.item_link_has_bonus_ids(previous)
        and not info.item_link_has_bonus_ids(link)
        and info.item_id_from_link(previous) == info.item_id_from_link(link) then
        link = previous
    end
    if link then
        -- Call the env binding, not M.note_link: M has no __index, so reads on M are nil.
        note_link(tooltip, link)
    end
    retry_tip = tooltip
    retry_link = link or last_link[tooltip]
    retry_frames = 8
    suffix_retry:Show()
end

-- /aux suffix: dump the last hovered AH link and whether GetItemStats sees bonus stats
function M.suffix_report()
    local link = last_hover.link or last_link[GameTooltip]
    local lines_out = {}
    if not link then
        tinsert(lines_out, 'No AH item hovered yet. Hover an auction icon, then run /aux suffix.')
        return lines_out
    end
    tinsert(lines_out, 'link=' .. gsub(link, '|', '||'))
    local stats = copy_stats(link)
    if not stats then
        tinsert(lines_out, 'GetItemStats: nil (link not usable)')
    else
        local parts = {}
        for k, v in pairs(stats) do
            tinsert(parts, format('%s=%s', tostring(stat_label(k) or k), tostring(v)))
        end
        sort(parts)
        tinsert(lines_out, 'GetItemStats: ' .. (#parts > 0 and table.concat(parts, ', ') or '(empty)'))
    end
    local bonus = suffix_stat_lines(link)
    if not bonus or #bonus == 0 then
        tinsert(lines_out, 'bonus lines: none (no ITEM_MOD delta vs base)')
    else
        local parts = {}
        for _, e in ipairs(bonus) do
            tinsert(parts, format('+%d %s', e.amount, e.label))
        end
        tinsert(lines_out, 'bonus lines: ' .. table.concat(parts, ', '))
    end
    if GameTooltip:IsShown() then
        local added = add_suffix_stats(GameTooltip, link)
        tinsert(lines_out, added and 're-injected into the open tooltip' or 'open tooltip unchanged (already shown or nothing to add)')
    end
    return lines_out
end

local function tip_has(fragment)
    if not GameTooltip:IsShown() then
        return false
    end
    for i = 1, GameTooltip:NumLines() do
        local font = _G['GameTooltipTextLeft' .. i]
        local text = font and font:GetText()
        if text and strfind(text, fragment, 1, true) then
            return true
        end
    end
    return false
end

-- /aux smoke: tooltip switches and whether DE / value / vendor lines are on the open tip
function M.smoke_report()
    local s = settings or aux.character_data.tooltip
    local lines_out = {}
    local function on_off(v)
        return v and 'on' or 'off'
    end
    tinsert(lines_out, format(
        'switches: value=%s daily=%s vendor_sell=%s vendor_buy=%s de_value=%s de_into=%s',
        on_off(s.value), on_off(s.daily), on_off(s.merchant_sell), on_off(s.merchant_buy),
        on_off(s.disenchant_value), on_off(s.disenchant_distribution)
    ))
    local link = last_hover.link or last_link[GameTooltip]
    if not link then
        local _, tip_link = GameTooltip:GetItem()
        link = tip_link
    end
    if not link then
        tinsert(lines_out, 'No item tip open. Hover green gear, then /aux smoke.')
        return lines_out
    end
    tinsert(lines_out, 'link=' .. gsub(link, '|', '||'))
    local item_id = info.parse_link(link)
    local item_info = info.item(item_id)
    if not item_info then
        tinsert(lines_out, 'GetItemInfo: not ready for this item')
        return lines_out
    end
    local quality = info.disenchant_quality(item_info, link, nil, GameTooltip)
    tinsert(lines_out, format(
        'item: quality=%s (info=%s hover=%s title=%s) slot=%s level=%s',
        tostring(quality), tostring(item_info.quality), tostring(info.quality_from_link(link)),
        tostring(info.quality_from_tooltip_title(GameTooltip)),
        tostring(item_info.slot), tostring(item_info.level)
    ))
    local dist = disenchant.distribution(item_info.slot, quality, item_info.level)
    tinsert(lines_out, format('de table: %d outcomes', #dist))
    tinsert(lines_out, format(
        'open tip: Disenchants into=%s Disenchant:=%s Vendor:=%s Value:=%s',
        tip_has('Disenchants into:') and 'yes' or 'no',
        tip_has('Disenchant:') and 'yes' or 'no',
        tip_has('Vendor:') and 'yes' or 'no',
        tip_has('Value:') and 'yes' or 'no'
    ))
    local de_ok = quality == 2 or quality == 3 or quality == 4
    if tip_has('Disenchant') and not de_ok then
        tinsert(lines_out, 'FAIL: DE must not show on white/gray (or unreadable quality).')
    end
    if de_ok and #dist > 0 and not tip_has('Disenchant')
        and (s.disenchant_distribution or s.disenchant_value) then
        tinsert(lines_out, 'FAIL: DE should show on this green+ tip.')
    end
    if s.merchant_sell and (item_info.sell_price or 0) ~= 0 and not tip_has('Vendor:') then
        tinsert(lines_out, 'FAIL: Vendor should show on this tip.')
    end
    if s.value and is_auctionable(item_id, item_info) and not tip_has('Value:') then
        tinsert(lines_out, 'FAIL: Value should show on this tip.')
    end
    return lines_out
end

local function is_secret(value)
    return issecretvalue and issecretvalue(value)
end

-- Forever: item tooltips are built through TooltipDataProcessor, so one post-call replaces the
-- per-method GameTooltip hooks of Classic aux. The quantity is read from the call that filled the
-- tooltip, where the item's stack size is known.
local quantity_getters = {
    GetBagItem = function(bag, slot)
        local item = C_Container.GetContainerItemInfo(bag, slot)
        return item and item.stackCount
    end,
    GetInventoryItem = function(unit, slot)
        return GetInventoryItemCount(unit, slot)
    end,
    GetLootItem = function(slot)
        return select(3, GetLootSlotInfo(slot))
    end,
    GetMerchantItem = function(slot)
        return select(4, GetMerchantItemInfo(slot))
    end,
    GetBuybackItem = function(slot)
        return select(4, GetBuybackItemInfo(slot))
    end,
    GetInboxItem = function(message_index, attachment_index)
        return select(4, GetInboxItem(message_index, attachment_index))
    end,
    GetSendMailItem = function(attachment_index)
        return select(4, GetSendMailItem(attachment_index))
    end,
    GetGuildBankItem = function(tab, slot)
        return select(2, GetGuildBankItemInfo(tab, slot))
    end,
    GetTradePlayerItem = function(slot)
        return select(3, GetTradePlayerItemInfo(slot))
    end,
    GetTradeTargetItem = function(slot)
        return select(3, GetTradeTargetItemInfo(slot))
    end,
    GetQuestItem = function(quest_type, item_index)
        return select(3, GetQuestItemInfo(quest_type, item_index))
    end,
    GetQuestLogItem = function(quest_type, item_index)
        if quest_type == 'choice' then
            return select(3, GetQuestLogChoiceInfo(item_index))
        end
        return select(3, GetQuestLogRewardInfo(item_index))
    end,
}

local function tooltip_quantity(tooltip)
    local processing_info = tooltip.processingInfo
    local getter = processing_info and quantity_getters[processing_info.getterName]
    if getter and processing_info.getterArgs then
        local ok, quantity = pcall(getter, unpack(processing_info.getterArgs, 1, processing_info.getterArgs.n or #processing_info.getterArgs))
        if ok and not is_secret(quantity) and type(quantity) == 'number' and quantity > 0 then
            return quantity
        end
    end
    return 1
end

-- 0.9 (FB-056, user_kc0ds7pqedmptpep): read the link from tooltip data with secret-value guards
-- before falling back to pcall(tooltip.GetItem). Blizzard's TooltipUtil.GetDisplayedItem calls
-- C_Item.GetItemLinkByGUID and GetItemInfo without checking issecretvalue first.
-- 0.9.1 (FB-076, reebs071): on Forever, recipe tooltips put the recipe ID in data.id while
-- data.hyperlink (and tooltip:GetItem) can hold the nested crafted item's hyperlink. Prefer
-- data.guid first (matching Blizzard's TooltipUtil.GetDisplayedItem), reject any link whose parsed
-- item ID differs from data.id, and fall back to the recipe's own link or item ID.
local function tooltip_link(tooltip, data)
    local expected_id
    if type(data) == 'table' and data.id ~= nil then
        if is_secret(data.id) then
            return nil
        end
        if type(data.id) == 'number' and data.id > 0 then
            expected_id = data.id
        end
    end

    local function valid_link(candidate)
        if type(candidate) ~= 'string' or is_secret(candidate) or not strfind(candidate, 'item:', 1, true) then
            return nil
        end
        if expected_id then
            local parsed_id = info.parse_link(candidate)
            if parsed_id ~= expected_id then
                return nil
            end
        end
        return candidate
    end

    local link
    if type(data) == 'table' then
        if data.guid ~= nil then
            if is_secret(data.guid) then
                return nil
            end
            if C_Item and C_Item.GetItemLinkByGUID then
                local ok, resolved = pcall(C_Item.GetItemLinkByGUID, data.guid)
                if ok then
                    link = valid_link(resolved)
                end
            end
        end
        if not link and data.hyperlink ~= nil then
            if is_secret(data.hyperlink) then
                return nil
            end
            link = valid_link(data.hyperlink)
        end
    end
    if not link and type(tooltip) == 'table' and type(tooltip.processingInfo) == 'table' then
        local pi = tooltip.processingInfo
        local args = pi.getterArgs
        if args then
            if pi.getterName == 'GetHyperlink' then
                link = valid_link(args[1])
            elseif pi.getterName == 'GetBagItem' and C_Container and C_Container.GetContainerItemLink then
                local ok, resolved = pcall(C_Container.GetContainerItemLink, args[1], args[2])
                if ok then
                    link = valid_link(resolved)
                end
            end
        end
    end
    if not link and tooltip and tooltip.GetItem then
        local ok, _, item_link = pcall(tooltip.GetItem, tooltip)
        if ok then
            link = valid_link(item_link)
        end
    end
    if not link and expected_id then
        local item_info = info.item(expected_id)
        link = item_info and valid_link(item_info.link)
        if not link and C_Item and C_Item.GetItemInfo then
            local ok, _, item_link = pcall(C_Item.GetItemInfo, expected_id)
            if ok then
                link = valid_link(item_link)
            end
        end
        if not link then
            link = 'item:' .. expected_id
        end
    end
    return link
end
M.tooltip_link = tooltip_link

function aux.event.AUX_LOADED()
    settings = aux.character_data.tooltip
    wrap_sethyperlink(GameTooltip)
    wrap_sethyperlink(ItemRefTooltip)
    TooltipDataProcessor.AddTooltipPostCall(Enum.TooltipDataType.Item, function(tooltip, data)
        if tooltip ~= GameTooltip and tooltip ~= ItemRefTooltip then
            return
        end
        if tooltip.IsForbidden and tooltip:IsForbidden() then
            return
        end
        local link = tooltip_link(tooltip, data)
        if not link then
            return
        end
        local ok_item, has_item = pcall(function() return strfind(link, 'item:', 1, true) end)
        if not ok_item or not has_item then
            return
        end
        -- Keep suffix memory on the current tip item only. Do not replace a same-item bonus
        -- auction link with a stripped Forever tip hyperlink (wipes of-the-X +stats).
        local previous = last_link[tooltip]
        if not (previous and info.item_link_has_bonus_ids(previous)
            and not info.item_link_has_bonus_ids(link)
            and info.item_id_from_link(previous) == info.item_id_from_link(link)) then
            last_link[tooltip] = link
            last_hover.link = link
        else
            link = previous
        end
        local tip_quality
        pcall(function() tip_quality = info.quality_from_tooltip_data(data) end)
        -- tip_quality for DE; data for Waylaid Crate bundle lines (tooltip_texts)
        extend_tooltip(tooltip, link, tooltip_quantity(tooltip), tip_quality, data)
        pcall(schedule_suffix_stats, tooltip, link)
    end)
    aux.event_listener('GET_ITEM_INFO_RECEIVED', function(item_id, success)
        if not success then
            return
        end
        local link = retry_link or last_hover.link
        local link_id = link and tonumber(strmatch(link, 'item:(%-?%d+)'))
        if link_id and link_id == item_id then
            cache_suffix_stats(link)
            -- Same as the retry frame: AddLine only. Show() here wiped DE/value on Forever.
            -- Only inject when the open tip is still this item.
            if retry_tip and retry_tip:IsShown() then
                local tip_link = last_link[retry_tip]
                if tip_link and same_item_id(tip_link, link) then
                    pcall(add_suffix_stats, retry_tip, link)
                end
            end
        end
    end)
end

-- auxForever: whether an item can be auctioned is read from a hidden tooltip of the item, which
-- the game has to build. aux did that on every hover of every item, anywhere in the game; the
-- answer never changes for an item, so it is kept (one entry per item hovered).
local auctionable_cache = {}

function M.is_auctionable(item_id, item_info)
    local known = auctionable_cache[item_id]
    if known == nil then
        known = info.auctionable(info.tooltip('link', item_info.link), item_info.quality) and true or false
        auctionable_cache[item_id] = known
    end
    return known
end

-- auxForever (0.5, 0.9, 0.10.0.1): how fresh the latest price is, after Value: "<1m", "42m",
-- "5h", "14d 3h", ">30d", colored by freshness (<3h blue, 3-9h green, 9-24h yellow, 24-48h orange,
-- >=48h red).
function M.age_suffix(age, age_seconds)
    local text = history.short_age_text(age, age_seconds)
    if not text then
        return ''
    end
    local color = history.age_color(age, age_seconds)
    return '  ' .. color(text)
end

-- tip_quality: Forever ItemName quality when the link has no |cnIQ color.
-- data: tooltip data table (crate bundle lines). Tests may still pass data as the 4th argument.
function extend_tooltip(tooltip, link, quantity, tip_quality, data)
    if type(tip_quality) == 'table' and data == nil then
        data, tip_quality = tip_quality, nil
        pcall(function() tip_quality = info.quality_from_tooltip_data(data) end)
    end
    local item_id, suffix_id = info.parse_link(link)
    -- 0.9 (FB-058, jebbush; Tyler): full stack by default, hold Shift for 1 item.
    -- Turning /aux tooltip stack off restores 1 item by default and Shift for the stack.
    local stack_default = settings.stack ~= false
    local show_stack = stack_default and not IsShiftKeyDown() or not stack_default and IsShiftKeyDown()
    quantity = show_stack and quantity or 1
    -- 0.9 build 3 (Tyler): keep tooltip lines minimal with no "for N" suffix
    local per = ''
    local item_info = info.item(item_id)
    -- auxForever: the disenchant table is only worked out when one of its lines is shown.
    -- Skip white/gray (and shirts). tip_quality is Forever's ItemName.quality when the hover link
    -- is a bare item: string with no |cnIQ color.
    local quality = item_info and info.disenchant_quality(item_info, link, tip_quality, tooltip)
    -- Compare with explicit uncommon/rare/epic — (quality or 0) >= 2 can fail on Forever secrets.
    local de_quality = quality == 2 or quality == 3 or quality == 4
    if item_info and (settings.disenchant_distribution or settings.disenchant_value)
        and de_quality then
        local distribution = disenchant.distribution(item_info.slot, quality, item_info.level)
        if #distribution > 0 then
            if settings.disenchant_distribution then
                tooltip:AddLine('Disenchants into:', aux.color.tooltip.disenchant.distribution())
                sort(distribution, function(a,b) return a.probability > b.probability end)
                for _, event in ipairs(distribution) do
                    tooltip:AddLine(format('  %s%% %s (%s-%s)', event.probability * 100, info.display_name(event.item_id, true) or 'item:' .. event.item_id, event.min_quantity, event.max_quantity), aux.color.tooltip.disenchant.distribution())
                end
            end
            if settings.disenchant_value then
                local disenchant_value = disenchant.value(item_info.slot, quality, item_info.level)
                if settings.money_icons then
                    tooltip:AddLine('Disenchant: ' .. (disenchant_value and GetCoinTextureString(disenchant_value) or UNKNOWN), aux.color.tooltip.disenchant.value())
                else
                    tooltip:AddLine('Disenchant: ' .. (disenchant_value and money.to_string2(disenchant_value) or UNKNOWN), aux.color.tooltip.disenchant.value())
                end
            end
        end
    end
    if settings.merchant_buy then
        local price, limited = info.merchant_buy_info(item_id)
        if price then
            if settings.money_icons then
                tooltip:AddLine('Vendor Buy ' .. (limited and '(limited): ' or ': ') .. GetCoinTextureString(price * quantity) .. per, aux.color.tooltip.merchant())
            else
                tooltip:AddLine('Vendor Buy ' .. (limited and '(limited): ' or ': ') .. money.to_string2(price * quantity) .. per, aux.color.tooltip.merchant())
            end
        end
    end
    if settings.merchant_sell then
        local price = item_info and item_info.sell_price
        if price ~= 0 then
            if settings.money_icons then
                tooltip:AddLine('Vendor: ' .. (price and GetCoinTextureString(price * quantity) .. per or UNKNOWN), aux.color.tooltip.merchant())
            else
                tooltip:AddLine('Vendor: ' .. (price and money.to_string2(price * quantity) .. per or UNKNOWN), aux.color.tooltip.merchant())
            end
        end
    end
    local function format_count(n)
        local text = tostring(floor(n + .5))
        while true do
            local done
            text, done = gsub(text, '^(%d+)(%d%d%d)', '%1,%2')
            if done == 0 then return text end
        end
    end
    local function coins(amount)
        return settings.money_icons and GetCoinTextureString(amount) or money.to_string2(amount)
    end
    local auctionable = not item_info or is_auctionable(item_id, item_info)
    -- 0.8: gear is priced per ending, which on Forever only the name tells (info.price_key)
    local item_key = info.link_price_key(link)
    -- auxForever (0.5, build 3): Value is the latest look at the item (what players just saw at the
    -- auction house); the multi-day usual price shows under it only when the two differ a lot
    local latest, age, age_seconds = history.latest(item_key)
    local value = history.value(item_key)
    if auctionable then
        if settings.value then
            -- 0.8.2 build 4 (FB-035, deep_structure; Tyler, 2026-11-09): the usual price shows as a percent
            -- on the Value line, "Value: 2s (67%)  42m", as the Search tab's % Hist. Value column
            -- and in its colors, instead of a "usually 3s" line under it. Its switch is "% of usual".
            local share = ''
            if latest and settings.usually ~= false and value and value > 0 then
                share = ' (' .. gui.percentage_historical(aux.round(latest / value * 100)) .. ')'
            end
            -- (0.8.2 build 6, Tyler: "I dont want to put shift instructions in the tooltip": the
            -- "Shift for 20" hint of build 1 is gone; Shift still shows a stack's prices)
            tooltip:AddLine('Value: ' .. (latest and coins(latest * quantity) .. share .. per .. age_suffix(age, age_seconds) or UNKNOWN), aux.color.tooltip.value())
        end
        if settings.usual then
            tooltip:AddLine('Usual: ' .. (value and coins(value * quantity) .. per or UNKNOWN), aux.color.tooltip.value())
        end
        if settings.daily then
            local market_value = history.market_value(item_key)
            local share = ''
            if market_value and value and value > 0 then
                share = ' (' .. gui.percentage_historical(aux.round(market_value / value * 100)) .. ')'
            end
            if settings.money_icons then
                tooltip:AddLine('Today: ' .. (market_value and GetCoinTextureString(market_value * quantity) .. per .. share or UNKNOWN), aux.color.tooltip.value())
            else
                tooltip:AddLine('Today: ' .. (market_value and money.to_string2(market_value * quantity) .. per .. share or UNKNOWN), aux.color.tooltip.value())
            end
        end
        if settings.listed then
            local listed = history.latest_units and history.latest_units(item_key)
            if listed and listed > 0 then
                tooltip:AddLine('Listed: ' .. format_count(listed), aux.color.tooltip.value())
            end
        end
        if settings.avg_buy then
            local avg_buy = require('aux.core.ledger').smart_avg_buy(item_key)
            if avg_buy and avg_buy > 0 then
                tooltip:AddLine('Your Avg Buy: ' .. coins(avg_buy * quantity) .. per, aux.color.tooltip.value())
            end
        end
    end

    -- auxForever (0.8, FB-020): a Waylaid Crate lists its bundles and what each costs. Its tooltip
    -- is read once per item (kept by the crate code), so other items cost one table lookup. Its
    -- switch: "Waylaid Crates" in Settings, /aux tooltip crate (0.8.2.1 build 7, FB-041).
    local bundles = settings.crate ~= false and search_tab.crate_bundles(item_id, function() return search_tab.tooltip_texts(tooltip, data) end)
    if bundles then
        search_tab.add_crate_lines(tooltip, bundles, settings.money_icons)
    end
    -- 0.9.1 (FB-023, Kortan; Tyler 2026-11-22): per-character Owned block, opt-in and off by default
    if settings.inventory then
        require('aux.core.inventory').add_tooltip_lines(tooltip, item_id)
    end
    -- 0.9 (FB-056): Blizzard's TooltipDataHandler calls tooltip:Show() right after post-calls
    -- finish; calling it here risks tainting GameTooltip during combat or dungeons.
    -- Forever: suffix +stats after Value/DE so a failed GetItemStats cannot skip those lines.
    -- No Show() here: upstream 0.9 (FB-056) avoids tooltip:Show() in post-calls (taint), and a
    -- second Show() on Forever rebuilds the tip and drops aux AddLines.
    pcall(add_suffix_stats, tooltip, link)
end

-- auxForever: /aux memory detail
function M.memory_counts()
    local n = 0
    for _ in pairs(auctionable_cache) do n = n + 1 end
    return n
end
