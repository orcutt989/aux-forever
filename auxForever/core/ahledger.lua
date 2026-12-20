select(2, ...) 'aux.core.ahledger'

-- Optional bridge to AHledger's in-game price tables (refreshed by AHledger sync every 30
-- minutes). When present, Sniper usual / Compared-to prefer the player's market median from
-- ahledger.com instead of aux's own Full-scan history alone. Quietly does nothing without
-- AHledger installed. Credit: AHledgerAPI.CREDIT.

local aux = require 'aux'

-- Cache one GetPrice result per item for this login's market; tables refresh on /reload.
local cache, cache_market = {}, nil

local function api()
	return _G.AHledgerAPI
end

function M.available()
	local a = api()
	return a and type(a.GetPrice) == 'function' and true or false
end

function M.market()
	local a = api()
	if not a or type(a.GetMarket) ~= 'function' then
		return
	end
	return a.GetMarket()
end

function M.credit()
	local a = api()
	return a and a.CREDIT or 'Prices from AHledger (ahledger.com)'
end

local function item_id_of(item)
	if type(item) == 'number' then
		return item > 0 and item or nil
	end
	if type(item) == 'string' then
		return tonumber(strmatch(item, '^(%d+)')) or tonumber(strmatch(item, 'item:(%d+)'))
	end
end

-- Fresh GetPrice row for the player's market, or nil.
function M.price(item)
	local a = api()
	if not a or type(a.GetPrice) ~= 'function' then
		return
	end
	local id = item_id_of(item)
	if not id then
		return
	end
	local m = market()
	if m ~= cache_market then
		cache, cache_market = {}, m
	end
	local hit = cache[id]
	if hit ~= nil then
		return hit ~= false and hit or nil
	end
	local row = a.GetPrice(id)
	cache[id] = row or false
	return row
end

-- Sniper usual / Compared-to wall (copper): the lower of the live median and the 7-day median.
-- A crash is followed at once (the live median is the lower one: Huge Emerald ~1g while 7d/30d
-- stayed high), and a spike or reset cannot invent deals (Small Radiant Shard, RP Alliance US,
-- 2026-12-19: live 3g 65s, its 30-day high, while 7d was 99s, so 1g 20s looked like "33% of
-- usual"). This held for thin books only before; thick books (8+ listed) used the live median.
function M.usual(item)
	local row = price(item)
	if not row or not row.median or row.median <= 0 then
		return
	end
	local live, week = row.median, row.median7d
	if not week or week <= 0 then
		return live
	end
	return min(live, week)
end

function M.median(item)
	return usual(item)
end

-- AHledger's estimated units sold a day, or nil without an estimate (or without AHledger).
-- 0 means none sold this week.
function M.sold_per_day(item)
	local row = price(item)
	if not row or type(row.soldPerDay) ~= 'number' then
		return
	end
	return row.soldPerDay
end

-- AHledger's usual price for a price key ("11177:0"), or nil. Gear with a random ending
-- ("10380:of spirit") gets nil: aux prices each ending on its own, AHledger only the base item,
-- all endings together (the same rule as the Sniper). Callers fall back to aux's own history.
function M.usual_for_key(key)
	if type(key) ~= 'string' or not strmatch(key, '^%d+:0$') then
		return
	end
	return usual(key)
end

function aux.event.PLAYER_LOGIN()
	local m = market()
	if m and available() then
		aux.print(credit() .. ' · ' .. (api().GetMarketLabel and api().GetMarketLabel() or m))
	end
end
