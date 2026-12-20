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

-- Deep enough listed quantity to trust the live median alone. Below this, a single high ask
-- (Ironwood Maul 15g x1) must not beat the 7d median (~1.3g) as Sniper "usual".
M.THICK_QTY = 8

-- Sniper usual / Compared-to wall (copper). Thick books use the live median (Huge Emerald
-- crashed to ~1g while 7d/30d stayed high). Thin books use min(live, 7d) so one expensive
-- listing cannot invent multi-gold "deals".
function M.usual(item)
	local row = price(item)
	if not row or not row.median or row.median <= 0 then
		return
	end
	local live, week, qty = row.median, row.median7d, row.quantity or 0
	if qty >= THICK_QTY or not week or week <= 0 then
		return live
	end
	return min(live, week)
end

function M.median(item)
	return usual(item)
end

-- Ask once per session to run AHledger as scanner-only so its tooltip does not double ours.
local asked
function M.maybe_request_scanner_only()
	if asked or not available() then
		return
	end
	asked = true
	local a = api()
	if type(a.RequestScannerOnly) ~= 'function' then
		return
	end
	a.RequestScannerOnly('auxForever', function() end)
end

function aux.event.PLAYER_LOGIN()
	maybe_request_scanner_only()
	local m = market()
	if m and available() then
		aux.print(credit() .. ' · ' .. (api().GetMarketLabel and api().GetMarketLabel() or m))
	end
end
