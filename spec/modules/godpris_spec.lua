package.path = table.concat({
	'libs/?.lua',
	'libs/?/init.lua',
	'spec/?.lua',
	'',
}, ';') .. package.path

package.cpath = table.concat({
	'libs/?.so',
	'',
}, ';') .. package.cpath

local busted = require 'busted'
local describe = busted.describe
local it = busted.it
local before_each = busted.before_each
local after_each = busted.after_each
local helper = require 'module_helper'

-- Canned responses keyed by URL fragment. The module captures
-- util.simplehttp at require time, so the dispatcher reads this table
-- at call time (same pattern as twitch_spec).
-- Local harness: the real util pulls in simplehttp -> zlib, which is
-- not available on every host, so the fake carries the formatting
-- methods with the same shape as libs/util.lua instead of wrapping
-- the real one.
local cjson = require 'cjson'
local responses = {}
local requests = {}

local function fmt_color(color, s)
	return string.format('\03%02d%s\03', color, s)
end

local function installFakeUtil()
	local fake = {
		json = cjson,
		bold = function(s) return string.format('\002%s\002', s) end,
		italic = function(s) return string.format('\029%s\029', s) end,
		green = function(s) return fmt_color(3, s) end,
		red = function(s) return fmt_color(4, s) end,
		simplehttp = function(url, cb)
			local uri = type(url) == 'table' and url.url or url
			table.insert(requests, uri)
			local body
			for fragment, canned in pairs(responses) do
				if uri:find(fragment, 1, true) then
					body = canned.body
					break
				end
			end
			local response = { status_code = body and 200 or 404 }
			if cb then cb(body, uri, response) end
			return body, uri, response
		end,
	}
	package.loaded['util'] = fake
	return fake
end

local function makeMock()
	return helper.mock_ivar2({ config = { prefix = '!', nick = 'bot' } })
end

local function days_ago(days)
	return os.date('%Y-%m-%d', os.time() - days * 86400)
end

-- Two products: id 100 costs 300, id 200 costs 250 (cheapest = 200).
local SEARCH = {
	body = '{"results":['
		.. '{"id":"100","title":"Dyrt Grafikk","brand":"BrandA","price":300,"price_count":2},'
		.. '{"id":"200","title":"Radeon AI Pro R9700","brand":"ASRock","price":250,"price_count":5}'
		.. ']}',
}

local function history_body(rows)
	local parts = {}
	for _, r in ipairs(rows) do
		parts[#parts + 1] = string.format('["%s","%s","%s"]', r[1], r[2], r[3])
	end
	return '{"history_meta":{},"history":[' .. table.concat(parts, ',') .. ']}'
end

-- Series relative to today so delta lookups are date-stable.
-- new = 250; 1m baseline 250 -> +0.0%; 3m baseline 300 -> -16.7%; 1y: n/a
local HISTORY = {
	body = history_body({
		{ days_ago(100), '300.00', 'Proshop' },
		{ days_ago(80), '200.00', 'Proshop' },
		{ days_ago(30), '200.00', 'Multicom' },   -- price rose since: 1m turns green
		{ days_ago(1), '250.00', 'avXperten' },
	}),
}

describe('godpris', function()
	local real_util

	before_each(function()
		responses = {}
		requests = {}
		real_util = installFakeUtil()
	end)

	after_each(function()
		package.loaded['util'] = real_util
	end)

	it('picks the cheapest hit and formats price, shop, offers and deltas', function()
		responses['/api/product/search'] = SEARCH
		responses['/api/product/history'] = HISTORY
		local ctx = helper.context('godpris', makeMock())
		local captures = ctx:invoke('!pris r9700')
		assert.are_equal(1, #captures.say)
		local line = captures.say[1]
		assert.truthy(line:find('[\002250\002] kr', 1, true), line)
		assert.are_equal(1, line:find('[\002250\002] kr', 1, true))   -- bold number leads, kr outside bold
		assert.truthy(line:find('Radeon AI Pro R9700 (ASRock)', 1, true), line)
		assert.truthy((line:find('250', 1, true)) < (line:find('Radeon', 1, true)))
		assert.truthy(line:find('@ \029avXperten\029, 5 offers', 1, true), line)
		-- shopper coloring: price up red, down greenred
		assert.truthy(line:find('1m \00304%+25%.0%%\003 3m \00303%-16%.7%%\003 1y n/a'), line)
		assert.truthy(line:find('https://godpris.no/produkt/200', 1, true), line)
	end)

	it('reports current price only when history is empty', function()
		responses['/api/product/search'] = SEARCH
		responses['/api/product/history'] = { body = '{"history":[]}' }
		local ctx = helper.context('godpris', makeMock())
		local captures = ctx:invoke('!godpris r9700')
		local line = captures.say[1]
		assert.truthy(line:find('[\002250\002] kr', 1, true), line)
		assert.truthy(line:find('(5 offers)', 1, true), line)
		assert.is_nil(line:find('1m', 1, true), line)
	end)

	it('reports current price only when history call fails', function()
		responses['/api/product/search'] = SEARCH
		-- no history response canned: fake answers with nil body
		local ctx = helper.context('godpris', makeMock())
		local captures = ctx:invoke('!pris r9700')
		assert.truthy(captures.say[1]:find('[\002250\002] kr', 1, true), captures.say[1])
	end)

	it('replies no match when search returns nothing', function()
		responses['/api/product/search'] = { body = '{"results":[]}' }
		local ctx = helper.context('godpris', makeMock())
		local captures = ctx:invoke('!pris zzznope')
		assert.are_equal(0, #captures.say)
		assert.truthy(captures.reply[1]:find('no godpris match', 1, true), captures.reply[1])
	end)

	it('fails soft when search request fails', function()
		-- nothing canned at all
		local ctx = helper.context('godpris', makeMock())
		local captures = ctx:invoke('!pris r9700')
		assert.are_equal(0, #captures.say)
		assert.truthy(captures.reply[1]:find('lookup failed', 1, true), captures.reply[1])
	end)


	it('shows usage for bare command', function()
		local ctx = helper.context('godpris', makeMock())
		local captures = ctx:invoke('!pris')
		assert.truthy(captures.say[1]:find('usage', 1, true), captures.say[1])
		assert.are_equal(0, #requests)
	end)
end)
