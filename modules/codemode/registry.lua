-- Curated tool registry. This file is a code-review gate: adding a tool, or
-- changing its description, validator, or handler, is a committed change with
-- review — never a config entry, never hot-reloaded from disk. The registry
-- builder is called once by init.lua with host dependencies.
--
-- Build the registry with the host's transport and keys:
--     local tools = require('codemode.registry').build({
--         http = simplehttp,
--         yfinance_api_key = ivar2.config.yfinanceApiKey,
--     })
--
-- Every entry: {description, params, timeout_ms, handler}.
--   description  is the only thing steering the model. The review rule:
--                the handler must do exactly what the sentence says.
--   params       documents shape for the prompt; it is NOT the enforcement.
--   handler(args, ctx, reply):
--     * validates its own args in the first lines (the validator is the lock);
--     * returns a table to answer now, or
--     * returns nil and calls reply(result) later (async simplehttp);
--     * never echoes an upstream body, a raw error, a path, or a key —
--       only canned {error=...} strings and small plain-data tables.
--
-- Rules that hold for every entry, and are checkable by reading this file:
--   1. Read-only public data. No write tool exists in v1.
--   2. Arg validation is independent of params and runs first.
--   3. No tool takes a URL or a filesystem path; base URLs are source
--      constants, and validated input is already URL-safe.
--   4. Handlers get args plus {nick, channel, time}. No ivar2.config value
--      may reach output; the key is used for the request only.
--   5. Canned errors only.
--   6. Handlers run in the broker coroutine under pcall with timeout_ms.

local cjson = require 'cjson'

local M = {}

-- LuaJIT 5.1 patterns are limited: no %u/%l and no {n,m} quantifier (both
-- are 5.2). %a/%d and +/* are fine. Length is checked separately below.
-- A leading ^ marks an index ticker (^GSPC); it is allowed once, first.
local SYMBOL = '^%^?%a[%a%d%.%-]*$'

-- Allowed ticker bytes: letters, digits, dot, dash, and a leading caret for
-- index tickers. Everything but the caret is URL-path-safe and goes into the
-- request unencoded; the caret is percent-encoded by the caller (yfapi answers
-- 400 to a raw ^, 200 to %5E — measured against the live service).
local function clean_symbol(value)
	if type(value) ~= 'string' then return nil end
	local sym = value:upper()
	if #sym > 10 or not sym:match(SYMBOL) then return nil end
	return sym
end

-- yr.no host is a source constant; place text is model input, so it is
-- length-capped and control-freeed, then percent-encoded into the query.
local YR_BASE = 'http://www.yr.no'
local MAX_PLACE = 80

local function url_encode(s)
	return (s:gsub('[^%w%-_%.~]', function(c)
		return ('%%%02X'):format(c:byte())
	end))
end

-- Shared input cleaner for free-text query arguments (place, word, topic).
-- Rejects empty, overlong, and any control byte; percent-encoding happens at
-- the call site so upstreams receive exactly what a browser would send.
local function clean_text(value, max_len)
	if type(value) ~= 'string' then return nil end
	local text = value:match('^%s*(.-)%s*$')
	if text == '' or #text > max_len then return nil end
	for i = 1, #text do
		local c = text:byte(i)
		if c < 32 or c == 127 then return nil end
	end
	return text
end

-- BCP-47-lite language code for the wikipedia path segment: two or three
-- letters, lowercase. Anything else (injection, "en;base64", "EN") is nil.
local function clean_lang(value)
	if type(value) ~= 'string' then return nil end
	local lang = value:lower()
	if not lang:match('^%a%a%a?$') then return nil end
	return lang
end

-- Depth-first search for the first definition text in an ordbok article
-- body. The tree nests definition -> definition -> explanation, and the
-- exact depth varies by article, so walking beats guessing an index path.
local MAX_DEF_LEN = 400
local function first_definition(node, depth)
	if type(node) ~= 'table' or depth > 6 then return nil end
	if node.type_ == 'explanation' or node.type_ == 'definition' then
		local c = node.content
		if type(c) == 'string' and c:match('%S') then
			if #c > MAX_DEF_LEN then c = c:sub(1, MAX_DEF_LEN) end
			return c
		end
	end
	-- The body nests under .definitions, inner parts under .elements.
	for _, list in ipairs({node.definitions or {}, node.elements or {}}) do
		for _, child in ipairs(list) do
			local found = first_definition(child, depth + 1)
			if found then return found end
		end
	end
	return nil
end

-- Place names are free text (Unicode passes through; url_encode escapes).
local function clean_place(value)
	return clean_text(value, MAX_PLACE)
end

-- The forecast href comes back from yr, not the model. It must stay a plain
-- relative path so a bad upstream cannot turn it into an absolute redirect.
local function safe_href(href)
	-- Plain /api/... path only: no dot, so no traversal, no absolute form.
	if type(href) == 'string' and href:match('^/api/[%w/%-%+=]+$') then return href end
	return nil
end
-- Honest transport-failure class for upstream calls. simplehttp hands the
-- callback (data, uri, response); the status code says whether a body was a
-- real answer or an error page. Without this a 429 with a JSON body reads as
-- "no quote for NVDA" — the loudest lie the tools could tell.
-- Returns an error string, or nil when the call looks like a real 200.
local function upstream_error(prefix, data, resp)
	local code = resp and resp.status_code
	if code and code ~= 200 then
		return prefix .. ' returned HTTP ' .. tostring(code)
	end
	if not data then
		return prefix .. ' unreachable'
	end
	return nil
end

-- One line of upstream text into one line of output: control bytes and any
-- surplus length go, the words stay. clean_text rejects; this repairs, which
-- is the right call for a field worth keeping (a product title).
local function flat_text(value, max_len)
	if type(value) ~= 'string' then return nil end
	local text = value:gsub('[%c]', ' '):match('^%s*(.-)%s*$')
	if text == '' then return nil end
	if #text > max_len then text = text:sub(1, max_len) end
	return text
end

-- godpris.no publishes Norwegian shelf prices through its own frontend API
-- (undocumented, no auth). godpris.no rejects the default client string, so
-- the request carries a browser one. Search gives the current lowest price
-- per product; history gives the daily lowest series used for the changes.
local GODPRIS_BASE = 'https://godpris.no'
local GODPRIS_UA = 'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 '
	.. '(KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36'
local MAX_QUERY = 120

-- Search results are one product each, price the market-lowest. Upstream
-- nulls decode to cjson userdata, so every field is type-guarded.
local function pick_cheapest(results)
	local best
	for _, r in ipairs(results) do
		if type(r) == 'table' and type(r.price) == 'number' and r.price > 0 then
			if not best or r.price < best.price then best = r end
		end
	end
	return best
end

-- History rows are {iso-date, price string, shop}, oldest first.
local function parse_history(data)
	local ok, decoded = pcall(cjson.decode, data)
	if not ok or type(decoded) ~= 'table' then return nil end
	local hist = decoded.history
	if type(hist) ~= 'table' or #hist == 0 then return nil end
	return hist
end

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

-- Percentage change, or nil when there is no older price to compare with.
local function pct_change(old, new)
	if not old or old <= 0 or not new then return nil end
	local pct = (new - old) / old * 100
	-- One decimal: a price series this coarse carries no more truth than that.
	return math.floor(pct * 10 + 0.5) / 10
end

local function days_ago(days)
	return os.date('%Y-%m-%d', os.time() - days * 86400)
end

function M.build(deps)
	deps = deps or {}
	local http = deps.http
	local key = deps.yfinance_api_key

	return {
		quote = {
			description = 'Latest price and daily change for one stock, fund, crypto, or '
				.. 'index, in Yahoo Finance symbol format: US tickers (NVDA, BRK.B), crypto '
				.. '(BTC-USD), indices with a caret (^GSPC S&P 500, ^DJI, ^IXIC Nasdaq '
				.. 'Composite), Oslo Bors tickers with an .OL suffix (NHY.OL Norsk Hydro, '
				.. 'EQNR.OL Equinor, OSEBX.OL the index). Call: tool("quote", '
				.. '{symbol="NVDA"}). Returns {symbol, price, change_percent} as display '
				.. 'strings, or {error="..."} for a bad symbol, a symbol this service has no '
				.. 'data for, or an upstream failure.',
			params = { symbol = {type = 'string', pattern = SYMBOL, max_len = 10} },
			timeout_ms = 5000,
			handler = function(args, ctx, reply)
				local sym = clean_symbol(args and args.symbol)
				if not sym then return {error = 'bad ticker symbol: A-Z, digits, . or -, leading ^ for indices, max 10'} end
				if not http then return {error = 'quote service unavailable'} end
				if not key then return {error = 'quote service not configured'} end
				-- Caret is the one allowed byte that is not URL-path-safe. yfapi
				-- 400s a raw ^, so percent-encode it; every other byte passed
				-- through untouched (see clean_symbol for the allowed set).
				local path_sym = sym:gsub('%^', '%%5E')
				http({
					url = 'https://yfapi.net/v11/finance/quoteSummary/' .. path_sym .. '?modules=price',
					method = 'GET',
					timeout = 5000,
					headers = {['x-api-key'] = key},
				}, function(data, _, resp)
					local fail = upstream_error('quote service', data, resp)
					if fail then return reply({error = fail}) end
					local okd, decoded = pcall(cjson.decode, data)
					-- Upstream nulls decode to cjson userdata: type-guard every
					-- hop, or a dead ticker crashes this callback instead.
					local summary = okd and type(decoded.quoteSummary) == 'table'
						and decoded.quoteSummary.result
					local result = type(summary) == 'table' and summary[1]
					local p = type(result) == 'table' and result.price
					if type(p) ~= 'table' then
						return reply({error = 'no quote for ' .. sym})
					end
					-- Plain display strings only; no upstream object crosses the pipe.
					reply({
						symbol = p.symbol or sym,
						price = p.regularMarketPrice and p.regularMarketPrice.fmt,
						change_percent = p.regularMarketChangePercent and p.regularMarketChangePercent.fmt,
					})
				end)
				return nil   -- async: the http callback calls reply()
			end,
		},
		godpris = {
			description = 'Cheapest current Norwegian shelf price for one product, from '
				.. 'godpris.no. Use it for anything sold in Norwegian shops, including '
				.. 'computer hardware and electronics. Call: tool("godpris", '
				.. '{query="asus radeon r9700"}). Returns {title, brand, price_nok, offers, '
				.. 'shop, change_1m_percent, change_3m_percent, change_1y_percent}. price_nok '
				.. 'is Norwegian kroner; shop is the cheapest seller; the changes compare '
				.. 'today against one month, three months and one year back, and may be '
				.. 'absent for a new product. Returns {error="..."} when nothing matches or '
				.. 'the service fails.',
			params = { query = {type = 'string', max_len = MAX_QUERY} },
			timeout_ms = 12000,   -- two chained upstream calls
			handler = function(args, ctx, reply)
				local query = clean_text(args and args.query, MAX_QUERY)
				if not query then return {error = 'bad query: 1-120 printable characters'} end
				if not http then return {error = 'price service unavailable'} end
				http({
					url = GODPRIS_BASE .. '/api/product/search?q=' .. url_encode(query),
					method = 'GET',
					timeout = 5000,
					headers = {['User-Agent'] = GODPRIS_UA, ['Accept'] = 'application/json'},
				}, function(sdata, _, resp)
					local fail = upstream_error('price service', sdata, resp)
					if fail then return reply({error = fail}) end
					local oks, decoded = pcall(cjson.decode, sdata)
					if not oks or type(decoded) ~= 'table' or type(decoded.results) ~= 'table' then
						return reply({error = 'price service returned no data'})
					end
					local best = pick_cheapest(decoded.results)
					if not best then return reply({error = 'no price found for that product'}) end

					-- History is best-effort: any failure still answers with the
					-- current price, without the change columns.
					local function report(hist)
						local new = best.price
						local shop, last_row
						if hist then
							last_row = hist[#hist]
							if type(last_row) == 'table' and type(last_row[3]) == 'string' then
								shop = last_row[3]
							end
							local latest = row_price(last_row)
							if latest then new = latest end
						end
						reply({
							title = flat_text(best.title, 200),
							brand = type(best.brand) == 'string' and best.brand or nil,
							price_nok = new,
							offers = type(best.price_count) == 'number' and best.price_count or nil,
							shop = shop,
							change_1m_percent = hist and pct_change(price_on_or_before(hist, days_ago(30)), new) or nil,
							change_3m_percent = hist and pct_change(price_on_or_before(hist, days_ago(90)), new) or nil,
							change_1y_percent = hist and pct_change(price_on_or_before(hist, days_ago(365)), new) or nil,
						})
					end

					local id = tonumber(best.id)
					if not id then return report(nil) end
					http({
						url = GODPRIS_BASE .. '/api/product/history?id=i_' .. id .. '&market_id=1&all=1',
						method = 'GET',
						timeout = 5000,
						headers = {['User-Agent'] = GODPRIS_UA, ['Accept'] = 'application/json'},
					}, function(hdata, _, hresp)
						if upstream_error('price service', hdata, hresp) then
							return report(nil)
						end
						report(parse_history(hdata))
					end)
				end)
				return nil   -- async: the chained http callbacks call reply()
			end,
		},
		weather = {
			description = 'Current weather for one named place, from yr.no. '
				.. 'Call: tool("weather", {place="Rosendal"}). Returns {place, country, temperature '
				.. '(C), symbol, wind_ms, precipitation_mm} or {error="..."} for an unknown place '
				.. 'or an upstream failure.',
			params = { place = {type = 'string', max_len = MAX_PLACE} },
			timeout_ms = 10000,   -- two chained upstream calls
			handler = function(args, ctx, reply)
				local place = clean_place(args and args.place)
				if not place then return {error = 'bad place: 1-80 printable characters'} end
				if not http then return {error = 'weather service unavailable'} end
				http({
					url = YR_BASE .. '/api/v0/locations/suggest?language=en&q=' .. url_encode(place),
					method = 'GET',
					timeout = 5000,
				}, function(sdata, _, resp)
					local fail = upstream_error('weather service', sdata, resp)
					if fail then return reply({error = fail}) end
					local oks, sug = pcall(cjson.decode, sdata)
					local emb = oks and type(sug._embedded) == 'table' and sug._embedded.location
					local location
					if type(emb) == 'table' then _, location = next(emb) end   -- yr ranks first best
					local link = location and location._links and location._links.forecast
					local href = link and safe_href(link.href)
					if not href then return reply({error = 'no such place'}) end
					http({
						url = YR_BASE .. href,
						method = 'GET',
						timeout = 5000,
					}, function(fdata, _, resp)
						local fail = upstream_error('weather service', fdata, resp)
						if fail then return reply({error = fail}) end
						local okf, fc = pcall(cjson.decode, fdata)
						local now
						local si = okf and type(fc) == 'table' and fc.shortIntervals
						if type(si) == 'table' then _, now = next(si) end
						if type(now) ~= 'table' then return reply({error = 'no forecast available'}) end
						-- Small plain table only; no upstream object crosses the pipe.
						reply({
							place = location.name,
							country = location.country and location.country.name,
							temperature = now.temperature and now.temperature.value,
							symbol = now.symbolCode and now.symbolCode.next1Hour,
							wind_ms = now.wind and now.wind.speed,
							precipitation_mm = now.precipitation and now.precipitation.value,
						})
					end)
				end)
				return nil   -- async: the chained http callbacks call reply()
			end,
		},
		wikipedia = {
			description = 'Short summary of a topic from Wikipedia. Call: '
				.. 'tool("wikipedia", {topic="Oslo"}). Set lang to the language of the '
				.. 'question: omit for English, "no" for Norwegian (Bokmal), "nn" for '
				.. 'Nynorsk, "de" for German, and so on. Returns {title, description, '
				.. 'extract, url} as plain strings, or {error="..."} for a missing page '
				.. 'or an upstream failure.',
			params = {
				topic = {type = 'string', max_len = 200},
				lang = {type = 'string', pattern = '^%a%a%a?$', max_len = 3},
			},
			timeout_ms = 5000,
			handler = function(args, ctx, reply)
				local topic = clean_text(args and args.topic, 200)
				if not topic then return {error = 'bad topic: 1-200 printable characters'} end
				local lang = 'en'
				if args.lang ~= nil then
					lang = clean_lang(args.lang)
					if not lang then return {error = 'bad lang: two or three letters'} end
				end
				if not http then return {error = 'wikipedia service unavailable'} end
				http({
					url = 'https://' .. lang .. '.wikipedia.org/api/rest_v1/page/summary/'
						.. url_encode(topic),
					method = 'GET',
					timeout = 5000,
					headers = {['User-Agent'] = 'ivar2 codemode tool'},
				}, function(data, _, resp)
					if resp and resp.status_code == 404 then
						return reply({error = 'no wikipedia article for ' .. topic})
					end
					local fail = upstream_error('wikipedia service', data, resp)
					if fail then return reply({error = fail}) end
					local okd, page = pcall(cjson.decode, data)
					if not okd or type(page) ~= 'table' or not page.title then
						return reply({error = 'no wikipedia article for ' .. topic})
					end
					-- Plain strings only, extract length-capped; no upstream
					-- object or HTML crosses the pipe.
					local extract = page.extract
					if type(extract) == 'string' and #extract > 1200 then
						extract = extract:sub(1, 1200)
					end
					local url = page.content_urls and page.content_urls.desktop
						and page.content_urls.desktop.page
					reply({
						title = page.title,
						description = page.description,
						extract = extract,
						url = url,
					})
				end)
				return nil   -- async: the http callback calls reply()
			end,
		},
		dict = {
			description = 'Norwegian dictionary definition (Bokmaal or Nynorsk) '
				.. 'from ord.uib.no. Call: tool("dict", {word="bok"}) or '
				.. '{word="bok", lang="nn"}. Returns {word, inflection, definition} '
				.. 'as plain strings, or {error="..."} for an unknown word or an '
				.. 'upstream failure.',
			params = {
				word = {type = 'string', max_len = 64},
				lang = {type = 'string', pattern = '^bm$|^nn$', max_len = 2},
			},
			timeout_ms = 10000,   -- two chained upstream calls
			handler = function(args, ctx, reply)
				local word = clean_text(args and args.word, 64)
				if not word then return {error = 'bad word: 1-64 printable characters'} end
				local dict = 'bm'
				if args.lang ~= nil then
					if args.lang ~= 'bm' and args.lang ~= 'nn' then
						return {error = 'bad lang: bm or nn'}
					end
					dict = args.lang
				end
				if not http then return {error = 'dictionary service unavailable'} end
				http({
					url = 'https://ord.uib.no/api/articles?w=' .. url_encode(word)
						.. '&dict=' .. dict .. '&scope=eif',
					method = 'GET',
					timeout = 5000,
				}, function(adata, _, resp)
					local fail = upstream_error('dictionary service', adata, resp)
					if fail then return reply({error = fail}) end
					local oka, arts = pcall(cjson.decode, adata)
					local arts_tbl = oka and type(arts) == 'table' and type(arts.articles) == 'table'
						and arts.articles[dict]
					local article_id = type(arts_tbl) == 'table' and arts_tbl[1]
					-- ids is an array of article numbers; ids[1] is the best match.
					if type(article_id) ~= 'number' then
						return reply({error = 'no dictionary entry for ' .. word})
					end
					http({
						url = 'https://ord.uib.no/' .. dict .. '/article/' .. article_id .. '.json',
						method = 'GET',
						timeout = 5000,
					}, function(fdata, _, resp)
						local fail = upstream_error('dictionary service', fdata, resp)
						if fail then return reply({error = fail}) end
						local okf, art = pcall(cjson.decode, fdata)
						if not okf or type(art) ~= 'table' then
							return reply({error = 'dictionary entry unreadable'})
						end
						local definition = art.body and first_definition(art.body, 0)
						if not definition then return reply({error = 'no definition found'}) end
						local lemma = art.lemmas and art.lemmas[1]
						-- Plain strings only; no article structure crosses the pipe.
						reply({
							word = (lemma and lemma.lemma) or word,
							inflection = lemma and lemma.inflection_class,
							definition = definition,
						})
					end)
				end)
				return nil   -- async: the chained http callbacks call reply()
			end,
		},
	}
end

-- Exported for the spec: the validator used above, kept in one place.
M.clean_symbol = clean_symbol
M.clean_place = clean_place
M.safe_href = safe_href
M.clean_lang = clean_lang

return M
