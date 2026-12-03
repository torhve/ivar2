-- godpris: cheapest price on godpris.no with 1m/3m/1y price change.
-- Endpoints are godpris.no's own frontend API (undocumented, no auth):
--   /api/product/search?q=      -> results[] with lowest price per product
--   /api/product/history?id=i_<id>&market_id=1&all=1
--                               -> [[date, price, shop], ...] daily lowest series

local util = require'util'
local simplehttp = util.simplehttp
local json = util.json
local bold = util.bold

local BASE = 'https://godpris.no'
local UA = 'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36'
local MAX_QUERY = 120
local TITLE_MAX = 60

local function encode(s)
	return (s:gsub('[^%w%-_%.~]', function(c)
		return ('%%%02X'):format(c:byte())
	end))
end

local function httpopts(path)
	return {
		url = BASE .. path,
		method = 'GET',
		timeout = 10,
		headers = {['User-Agent'] = UA, ['Accept'] = 'application/json'},
	}
end

local function clean_query(text)
	if type(text) ~= 'string' then return nil end
	text = text:match('^%s*(.-)%s*$')
	if text == '' or #text > MAX_QUERY then return nil end
	if text:find('\0', 1, true) or text:find('[\1-\31\127]') then return nil end
	return text
end

-- Search results are one product each; price is the market-lowest (number or
-- nil). cjson turns upstream nulls into userdata, so type-guard everything.
local function pick_cheapest(results)
	local best
	for _, r in ipairs(results) do
		if type(r) == 'table' and type(r.price) == 'number' and r.price > 0 then
			if not best or r.price < best.price then best = r end
		end
	end
	return best
end

local function parse_history(data)
	local ok, decoded = pcall(json.decode, data)
	if not ok or type(decoded) ~= 'table' then return nil end
	local hist = decoded.history
	if type(hist) ~= 'table' or #hist == 0 then return nil end
	return hist
end

-- History rows are {iso-date, price string, shop}, ascending by date.
-- Rows come from upstream: guard every field before trusting it.
local function row_price(row)
	if type(row) ~= 'table' then return nil end
	return tonumber(row[2])
end

local function price_on_or_before(hist, datestr)
	for i = #hist, 1, -1 do
		local row = hist[i]
		if type(row) == 'table' and type(row[1]) == 'string' and row[1] <= datestr then
			return row_price(row)
		end
	end
	return nil
end

local function pct_change(old, new)
	if not old or old <= 0 or not new then return nil end
	return (new - old) / old * 100
end

local function fmt_pct(p)
	if not p then return 'n/a' end
	local s = string.format('%+.1f%%', p)
	-- shopper view: price up is bad (red), price down is good (green)
	if p > 0 then return util.red(s) end
	if p < 0 then return util.green(s) end
	return s
end

-- Space thousands: 25883 -> 25 883
local function fmt_price(n)
	local s = string.format('%d', n):reverse()
	s = s:gsub('(%d%d%d)', '%1 '):reverse():gsub('^ ', '')
	return s
end

local function days_ago(days)
	return os.date('%Y-%m-%d', os.time() - days*86400)
end

-- Build the single reply line from the search hit plus optional history.
local function format_result(best, hist)
	local title = best.title or '?'
	if #title > TITLE_MAX then title = title:sub(1, TITLE_MAX) .. '…' end

	-- Price leads the line: it is what the question was about.
	local parts = {'[' .. bold(fmt_price(best.price)) .. '] kr'}
	if type(best.brand) == 'string' and best.brand ~= '' then
		title = title .. ' (' .. best.brand .. ')'
	end
	parts[2] = title

	if hist then
		local last = hist[#hist]
		local shop = type(last) == 'table' and type(last[3]) == 'string' and last[3] or nil
		local latest = row_price(last)
		local tail = ''
		if shop then tail = '@ ' .. util.italic(shop) end
		if type(best.price_count) == 'number' then
			tail = tail .. (', ' .. best.price_count .. (best.price_count == 1 and ' offer' or ' offers'))
		end
		if tail ~= '' then parts[3] = tail end

		local new = latest or best.price
		parts[4] = string.format('1m %s 3m %s 1y %s',
			fmt_pct(pct_change(price_on_or_before(hist, days_ago(30)), new)),
			fmt_pct(pct_change(price_on_or_before(hist, days_ago(90)), new)),
			fmt_pct(pct_change(price_on_or_before(hist, days_ago(365)), new)))
	else
		if type(best.price_count) == 'number' then
			parts[3] = string.format('(%d offers)', best.price_count)
		end
	end

	parts[#parts+1] = BASE .. '/produkt/' .. tostring(best.id)
	return table.concat(parts, ' ')
end

local function lookup(self, source, destination, text)
	local q = clean_query(text)
	if not q then
		return reply('usage: !pris <query>, e.g. !pris radeon rx 9070')
	end


	simplehttp(httpopts('/api/product/search?q=' .. encode(q)), function(data)
		if not data then return reply('godpris lookup failed, try again later') end
		local ok, decoded = pcall(json.decode, data)
		if not ok or type(decoded) ~= 'table' or type(decoded.results) ~= 'table' then
			return reply('godpris lookup failed, try again later')
		end
		local best = pick_cheapest(decoded.results)
		if not best then return reply('no godpris match for: ' .. q) end

		-- History is best-effort: on any failure report current price only.
		local function report(hist)
			local line = format_result(best, hist)
			say(line)
		end

		local id = tonumber(best.id)
		if not id then return report(nil) end
		simplehttp(httpopts('/api/product/history?id=i_' .. id .. '&market_id=1&all=1'), function(hdata)
			if not hdata then return report(nil) end
			report(parse_history(hdata))
		end)
	end)
end

local function usage(self, source, destination)
	say('usage: !pris <query> — cheapest godpris.no price with 1m/3m/1y change')
end

return {
	PRIVMSG = {
		['^%ppris%s+(.+)$'] = lookup,
		['^%pgodpris%s+(.+)$'] = lookup,
		['^%ppris%s*$'] = usage,
		['^%pgodpris%s*$'] = usage,
	},
}
