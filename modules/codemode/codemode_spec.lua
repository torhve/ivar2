-- Codemode PoC specs: frame protocol unit tests plus real-sandbox
-- integration tests (bare luajit children; bwrap coverage lives on the
-- Linux bot host). Run: busted modules/codemode/codemode_spec.lua

package.path = 'modules/?.lua;' .. package.path

local frame = require 'codemode.frame'
local configmod = require 'codemode.config'

describe('frame protocol', function()
	local token = 'cafe1234'

	it('parses and formats every frame type symmetrically', function()
		local cases = {
			{t = 'S'},
			{t = 'O'},
			{t = 'C', id = 7, raw = '{"name":"echo"}'},
			{t = 'R', id = 7, raw = '{"result":{"a":1}}'},
			{t = 'E', raw = '{"ok":true,"truncated":false}'},
		}
		for _, c in ipairs(cases) do
			local line = frame.format(token, c)
			assert(line)
			local got, err = frame.parse(line, token)
			assert.truthy(got, err)
			assert.are.equal(c.t, got.t)
			if c.id then assert.are.equal(c.id, got.id) end
			if c.raw then assert.are.equal(c.raw, got.raw) end
		end
	end)

	it('rejects wrong tokens', function()
		assert.falsy((frame.parse('#S wrongtok', token)))
		assert.falsy((frame.parse('#C 1 wrongtok {}', token)))
		assert.falsy((frame.parse('#E wrongtok {}', token)))
	end)

	it('rejects oversized lines', function()
		assert.falsy((frame.parse('#S ' .. string.rep('x', frame.MAX_LINE), token)))
	end)

	it('rejects unknown frames', function()
		assert.falsy((frame.parse('garbage', token)))
		assert.falsy((frame.parse('#X ' .. token, token)))
	end)

	describe('host state machine', function()
		it('walks the happy path with raw output lines', function()
			local st = frame.new_host(token)
			assert.are.equal('start', st:feed('#S ' .. token))
			local ev = st:feed('#C 1 ' .. token .. ' {"name":"echo"}')
			assert.True(ev.call)
			-- anything arriving before the host replies is a violation
			assert.falsy((st:feed('#O ' .. token)))
			st:answered()  -- the host writes the #R now
			assert.are.equal('output-begin', st:feed('#O ' .. token))
			local o1 = st:feed('first line')
			assert.True(o1.output)
			assert.are.equal('first line', o1.text)
			local o2 = st:feed('#E not-the-token')   -- raw line, NOT a frame
			assert.True(o2.output)
			local end_ev = st:feed('#E ' .. token .. ' {"ok":true}')
			assert.True(end_ev.fin)
			assert.falsy((st:feed('anything')))       -- ended
		end)

		it('rejects out-of-order frames', function()
			local st = frame.new_host(token)
			assert.falsy((st:feed('#O ' .. token)))          -- before start
			st:feed('#S ' .. token)
			assert.falsy((st:feed('#S ' .. token)))          -- double start
			assert.falsy((st:feed('raw before output')))     -- raw outside block
			local st2 = frame.new_host(token)
			st2:feed('#S ' .. token)
			assert.falsy((st2:feed('#R 1 ' .. token .. ' {}'))) -- #R is host->child
		end)

		it('caps collected output', function()
			local st = frame.new_host(token)
			st:feed('#S ' .. token)
			st:feed('#O ' .. token)
			local big = string.rep('y', 5000)
			local overflowed = false
			for _ = 1, 6 do
				local ev = st:feed(big)
				assert.True(ev.output)
				if st.truncated then overflowed = true end
			end
			assert.True(overflowed)
			local ev = st:feed('#E ' .. token .. ' {}')
			assert.True(ev.fin)
		end)
	end)
end)

	describe('codemode registry', function()
		local registry = require 'codemode.registry'

		it('validates and uppercases the symbol', function()
			assert.are.equal('NVDA', registry.clean_symbol('nvda'))
			assert.are.equal('BRK.B', registry.clean_symbol('brk.b'))
			assert.are.equal('BTC-USD', registry.clean_symbol('btc-usd'))
			assert.are.equal('^GSPC', registry.clean_symbol('^gspc'))   -- index tickers pass
			assert.is_nil(registry.clean_symbol('GS^PC'))        -- caret only leads
			assert.is_nil(registry.clean_symbol('^^GSPC'))       -- caret once
			assert.is_nil(registry.clean_symbol('^'))            -- caret alone
			assert.is_nil(registry.clean_symbol('no pe'))        -- whitespace inside
			assert.is_nil(registry.clean_symbol('x;rm'))         -- metacharacter
			assert.is_nil(registry.clean_symbol(string.rep('A', 11)))
			assert.is_nil(registry.clean_symbol(nil))
			assert.is_nil(registry.clean_symbol(5))
		end)

		it('percent-encodes the caret in the request URL', function()
			local captured_url
			local fake = function(opts, cb)
				captured_url = opts.url
				cb('{"quoteSummary":{"result":[{"price":{"symbol":"^GSPC",'
					.. '"regularMarketPrice":{"fmt":"6800.10"},"regularMarketChangePercent":{"fmt":"-0.4%"}}}]}}')
			end
			local tools = registry.build({http = fake, yfinance_api_key = 'k'})
			tools.quote.handler({symbol = '^gspc'}, {}, function() end)
			assert.matches('quoteSummary/%%5EGSPC%?modules=price', captured_url)
			assert.truthy(not captured_url:find('^GSPC', 1, true))  -- no raw caret leaves
		end)

		it('builds quote with a description, shape and timeout', function()
			local tools = registry.build({http = function() end, yfinance_api_key = 'k'})
			assert.is_table(tools.quote)
			assert.is_function(tools.quote.handler)
			assert.matches('tool%("quote"', tools.quote.description)
			-- training-data handle for symbol formats; keep it in the catalog
			assert.matches('Yahoo Finance', tools.quote.description)
			assert.matches('%.OL', tools.quote.description)
			assert.are.equal('string', tools.quote.params.symbol.type)
			assert.is_number(tools.quote.timeout_ms)
		end)

		it('rejects a bad symbol without touching the transport', function()
			local called = false
			local tools = registry.build({http = function() called = true end, yfinance_api_key = 'k'})
			local r = tools.quote.handler({symbol = 'bad;symbol'}, {}, function() end)
			assert.is_table(r)
			assert.matches('bad ticker', r.error)
			assert.is_false(called)
		end)

		it('is async: returns nil and replies from the transport', function()
			local captured
			local fake = function(opts, cb)
				assert.matches('yfapi%.net/v11/finance/quoteSummary/NVDA%?modules=price', opts.url)
				assert.are.equal('k', opts.headers['x-api-key'])
				cb('{"quoteSummary":{"result":[{"price":{"symbol":"NVDA",'
					.. '"regularMarketPrice":{"fmt":"123.45"},"regularMarketChangePercent":{"fmt":"+1.2%"}}}]}}')
			end
			local tools = registry.build({http = fake, yfinance_api_key = 'k'})
			local ret = tools.quote.handler({symbol = 'nvda'}, {}, function(res) captured = res end)
			assert.is_nil(ret)                      -- nil return = async contract
			assert.are.equal('NVDA', captured.symbol)
			assert.are.equal('123.45', captured.price)
			assert.are.equal('+1.2%', captured.change_percent)
		end)

		it('maps upstream failures to canned errors, never the body', function()
			local got
			local tools = registry.build({http = function(_, cb) cb(nil) end, yfinance_api_key = 'k'})
			tools.quote.handler({symbol = 'NVDA'}, {}, function(r) got = r end)
			assert.matches('unreachable', got.error)

			local tools2 = registry.build({http = function(_, cb) cb('{"quoteSummary":{"result":[]}}') end,
				yfinance_api_key = 'k'})
			tools2.quote.handler({symbol = 'ZZZZ'}, {}, function(r) got = r end)
			assert.matches('no quote', got.error)
		end)

		it('fails closed when the service key is absent', function()
			local tools = registry.build({http = function() end})   -- no key
			local r = tools.quote.handler({symbol = 'NVDA'}, {}, function() end)
			assert.matches('not configured', r.error)
		end)

		it('validates and normalizes a place name', function()
			assert.are.equal('Rosendal', registry.clean_place('  Rosendal  '))
			assert.are.equal('New York', registry.clean_place('New York'))
			assert.is_nil(registry.clean_place('   '))
			assert.is_nil(registry.clean_place(''))
			assert.is_nil(registry.clean_place(nil))
			assert.is_nil(registry.clean_place('x\nPRIVMSG #a :hi'))   -- control byte
			assert.is_nil(registry.clean_place(string.rep('y', 81)))
		end)

		it('only accepts a relative forecast href from yr', function()
			assert.are.equal('/api/v0/locations/1-64944/forecast',
				registry.safe_href('/api/v0/locations/1-64944/forecast'))
			assert.is_nil(registry.safe_href('http://evil.test/x'))   -- no absolute
			assert.is_nil(registry.safe_href('/../../etc/passwd'))    -- no traversal
			assert.is_nil(registry.safe_href(nil))
		end)

		it('chains suggest then forecast and returns a small weather table', function()
			local urls = {}
			local fake = function(opts, cb)
				urls[#urls + 1] = opts.url
				if #urls == 1 then
					assert.matches('suggest%?language=en&q=rosendal', opts.url)
					cb('{"_embedded":{"location":[{"name":"Rosendal",'
						.. '"country":{"name":"Norway"},"_links":{"forecast":'
						.. '{"href":"/api/v0/locations/1-64944/forecast"}}}]}}')
				else
					assert.are.equal('http://www.yr.no/api/v0/locations/1-64944/forecast', opts.url)
					cb('{"shortIntervals":[{"temperature":{"value":5.9},'
						.. '"symbolCode":{"next1Hour":"cloudy"},"wind":{"speed":1.9},'
						.. '"precipitation":{"value":0}}]}')
				end
			end
			local tools = registry.build({http = fake})
			local got
			local ret = tools.weather.handler({place='rosendal'}, {}, function(r) got = r end)
			assert.is_nil(ret)
			assert.are.equal('Rosendal', got.place)
			assert.are.equal('Norway', got.country)
			assert.are.equal(5.9, got.temperature)
			assert.are.equal('cloudy', got.symbol)
			assert.are.equal(1.9, got.wind_ms)
			assert.are.equal(2, #urls)   -- two chained calls
		end)

		it('builds godpris for product prices, hardware included', function()
			local tools = registry.build({http = function() end})
			assert.is_table(tools.godpris)
			assert.is_function(tools.godpris.handler)
			assert.matches('tool%("godpris"', tools.godpris.description)
			-- The reason this tool exists: a shopper asked for a graphics card and
			-- the catalog had nothing that covers products.
			assert.matches('hardware', tools.godpris.description)
			assert.matches('price_nok', tools.godpris.description)
			assert.are.equal('string', tools.godpris.params.query.type)
			assert.is_number(tools.godpris.timeout_ms)
		end)

		it('rejects a bad product query without touching the transport', function()
			local called = false
			local tools = registry.build({http = function() called = true end})
			for _, bad in ipairs({'', '   ', string.rep('a', 121), 'radeon\nPRIVMSG #a :hi'}) do
				local r = tools.godpris.handler({query = bad}, {}, function() end)
				assert.is_table(r, 'expected a table for [' .. tostring(bad) .. ']')
				assert.matches('bad query', r.error)
			end
			local r = tools.godpris.handler({}, {}, function() end)
			assert.matches('bad query', r.error)
			assert.is_false(called)
		end)

		it('is async: chains search and history, and picks the cheapest offer', function()
			local function day_ago(days)
				return os.date('%Y-%m-%d', os.time() - days * 86400)
			end
			local urls = {}
			local fake = function(opts, cb)
				urls[#urls + 1] = opts.url
				if #urls == 1 then
					assert.matches('godpris%.no/api/product/search%?q=asus', opts.url)
					assert.truthy(opts.url:find('%20radeon', 1, true))   -- space encoded
					assert.is_string(opts.headers['User-Agent'])   -- the host wants one
					cb('{"results":[{"id":"77","title":"ASUS Radeon AI Pro R9700 32GB",'
						.. '"brand":"Asus","price":7890,"price_count":4},'
						.. '{"id":"78","title":"Other card","price":6100,"price_count":3},'
						.. '{"id":"79","title":"Dead listing","price":null}]}')
				else
					assert.matches('history%?id=i_78&market_id=1&all=1', opts.url)
					cb('{"history":[["' .. day_ago(200) .. '","5000","Komplett"],'
						.. '["' .. day_ago(70) .. '","7000","Proshop"],'
						.. '["' .. day_ago(20) .. '","6500","Power"],'
						.. '["' .. day_ago(1) .. '","6100","Power"]]}')
				end
			end
			local tools = registry.build({http = fake})
			local got
			local ret = tools.godpris.handler({query = 'asus radeon'}, {}, function(r) got = r end)
			assert.is_nil(ret)                            -- nil return = async contract
			assert.are.equal(2, #urls)                    -- history rides one tool call
			assert.are.equal('Other card', got.title)     -- cheapest, not first
			assert.are.equal(6100, got.price_nok)
			assert.are.equal(3, got.offers)
			assert.are.equal('Power', got.shop)
			assert.are.equal(-12.9, got.change_1m_percent)
			assert.are.equal(22.0, got.change_3m_percent)
			-- The series starts 200 days back: no row a year ago, so no year change.
			assert.is_nil(got.change_1y_percent)
		end)

		it('still answers the current price when history fails', function()
			local fake = function(opts, cb)
				if opts.url:find('search', 1, true) then
					cb('{"results":[{"id":"5","title":"Dish soap 1L","price":49,"price_count":2}]}')
				else
					cb(nil)   -- history unreachable
				end
			end
			local tools = registry.build({http = fake})
			local got
			tools.godpris.handler({query = 'dish soap'}, {}, function(r) got = r end)
			assert.are.equal(49, got.price_nok)
			assert.is_nil(got.change_1m_percent)
			assert.is_nil(got.shop)
		end)

		it('cans the answer when nothing matches or the service fails', function()
			local got
			local t1 = registry.build({http = function(_, cb) cb('{"results":[]}') end})
			t1.godpris.handler({query = 'flux capacitor'}, {}, function(r) got = r end)
			assert.matches('no price found', got.error)

			-- godpris has been known to answer 403 to polite clients. Say the
			-- status rather than telling the model the product does not exist.
			local t2 = registry.build({http = function(_, cb)
				cb('{"error":"forbidden"}', 'u', {status_code = 403})
			end})
			t2.godpris.handler({query = 'rtx 5090'}, {}, function(r) got = r end)
			assert.matches('HTTP 403', got.error)

			local t3 = registry.build({})   -- no transport
			local r = t3.godpris.handler({query = 'rtx 5090'}, {}, function() end)
			assert.matches('unavailable', r.error)
		end)

		it('names the HTTP status instead of inventing a content failure', function()
			local got
			-- rate limit: body present, status says 429
			local t1 = registry.build({http = function(_, cb)
				cb('{"quoteSummary":{"result":[]}}', 'u', {status_code = 429})
			end, yfinance_api_key = 'sk-test'})
			t1.quote.handler({symbol='NVDA'}, {}, function(r) got = r end)
			assert.matches('HTTP 429', got.error)
			-- wikipedia 404: friendly missing-page class, not HTTP noise
			local t2 = registry.build({http = function(_, cb)
				cb('{"error":"Not Found"}', 'u', {status_code = 404})
			end})
			t2.wikipedia.handler({topic='Xqzz'}, {}, function(r) got = r end)
			assert.matches('no wikipedia article', got.error)
			-- 500 stays honest too
			local t3 = registry.build({http = function(_, cb)
				cb(nil, 'u', {status_code = 500})
			end})
			t3.weather.handler({place='oslo'}, {}, function(r) got = r end)
			assert.matches('weather service returned HTTP 500', got.error)
		end)

		it('survives null-shaped upstream bodies (cjson userdata)', function()
			local got
			local t1 = registry.build({http = function(_, cb)
				cb('{"quoteSummary":{"result":null}}', 'u', {status_code = 200})
			end, yfinance_api_key = 'k'})
			t1.quote.handler({symbol='ZZQQX9'}, {}, function(r) got = r end)
			assert.matches('no quote for ZZQQX9', got.error)

			local t2 = registry.build({http = function(_, cb)
				cb('{"_embedded":{"location":null}}')
			end})
			t2.weather.handler({place='nowhere'}, {}, function(r) got = r end)
			assert.matches('no such place', got.error)

			local t3 = registry.build({http = function(_, cb)
				cb('{"articles":{"bm":null}}')
			end})
			t3.dict.handler({word='zzq'}, {}, function(r) got = r end)
			assert.matches('no dictionary entry', got.error)
		end)

		it('maps weather failures to canned errors', function()
			local got
			-- no location match
			local t1 = registry.build({http = function(_, cb) cb('{"_embedded":{"location":[]}}') end})
			t1.weather.handler({place='nowhere'}, {}, function(r) got = r end)
			assert.matches('no such place', got.error)
			-- upstream down
			local t2 = registry.build({http = function(_, cb) cb(nil) end})
			t2.weather.handler({place='oslo'}, {}, function(r) got = r end)
			assert.matches('unreachable', got.error)
			-- bad place, transport never touched
			local hit = false
			local t3 = registry.build({http = function() hit = true end})
			local r = t3.weather.handler({place=''}, {}, function() end)
			assert.matches('bad place', r.error)
			assert.is_false(hit)
		end)

		it('accepts only short letter language codes', function()
			assert.are.equal('nn', registry.clean_lang('NN'))
			assert.are.equal('de', registry.clean_lang('de'))
			assert.is_nil(registry.clean_lang('en;base64'))
			assert.is_nil(registry.clean_lang('no;rm -rf'))
			assert.is_nil(registry.clean_lang('tool'))     -- 4 letters
			assert.is_nil(registry.clean_lang('9'))
			assert.is_nil(registry.clean_lang(nil))
		end)

		it('fetches wikipedia with lang-selected host and plain fields', function()
			local captured
			local page = '{"title":"Stortinget","description":"Norges nasjonalforsamling",'
				.. '"extract":"Stortinget er Norges nasjonalforsamling.",'
				.. '"content_urls":{"desktop":{"page":"https://no.wikipedia.org/wiki/Stortinget"}}}'
			local fake = function(opts, cb)
				captured = opts.url
				cb(page)
			end
			local tools = registry.build({http = fake})
			local got
			local ret = tools.wikipedia.handler({topic='Stortinget', lang='no'}, {}, function(r) got = r end)
			assert.is_nil(ret)
			assert.are.equal('https://no.wikipedia.org/api/rest_v1/page/summary/Stortinget', captured)
			assert.are.equal('Stortinget', got.title)
			assert.are.equal('Norges nasjonalforsamling', got.description)
			assert.matches('nasjonalforsamling', got.extract)
			assert.matches('https://no%.wikipedia%.org', got.url)
			-- default lang
			tools.wikipedia.handler({topic='Oslo'}, {}, function() end)
			assert.matches('en%.wikipedia%.org', captured)
		end)

		it('rejects bad wikipedia args and missing pages', function()
			local hit = false
			local t0 = registry.build({http = function() hit = true end})
			assert.matches('bad topic', t0.wikipedia.handler({topic=''}, {}, function() end).error)
			assert.matches('bad lang', t0.wikipedia.handler({topic='x', lang='en;base64'}, {}, function() end).error)
			assert.is_false(hit)

			local got
			local t1 = registry.build({http = function(_, cb) cb('{"status":404,"type":"no article"}') end})
			t1.wikipedia.handler({topic='Xqzz9'}, {}, function(r) got = r end)
			assert.matches('no wikipedia article', got.error)
		end)

		it('caps a giant wikipedia extract', function()
			local big = string.rep('a', 5000)
			local tools = registry.build({http = function(_, cb)
				cb('{"title":"T","extract":"' .. big .. '"}')
			end})
			local got
			tools.wikipedia.handler({topic='T'}, {}, function(r) got = r end)
			assert.are.equal(1200, #got.extract)
		end)

		it('chains ordbok ids then article and defines the word', function()
			local urls = {}
			local want_articles = 'https://ord.uib.no/api/articles?w=bok&dict=bm&scope=eif'
			local fake = function(opts, cb)
				urls[#urls + 1] = opts.url
				if #urls == 1 then
					assert.are.equal(want_articles, opts.url)
					local dc = want_articles:match('dict=(%a+)')
					cb('{"meta":{"' .. dc .. '":{"total":2}},"articles":{"'
						.. dc .. '":[6790, 106786]}}')
				else
					local dc = want_articles:match('dict=(%a+)')
					assert.are.equal('https://ord.uib.no/' .. dc .. '/article/6790.json', opts.url)
					-- shape measured live from ord.uib.no, December 2026
					cb('{"lemmas":[{"lemma":"bok","inflection_class":"m., f."}],'
						.. '"body":{"definitions":[{"type_":"definition","elements":['
						.. '{"type_":"definition","elements":['
						.. '{"type_":"explanation","content":"sammenheftede ark med tekst"}]}]}]}}')
				end
			end
			local tools = registry.build({http = fake})
			local got
			local ret = tools.dict.handler({word='bok'}, {}, function(r) got = r end)
			assert.is_nil(ret)
			assert.are.equal('bok', got.word)
			assert.are.equal('m., f.', got.inflection)
			assert.are.equal('sammenheftede ark med tekst', got.definition)
			assert.are.equal(2, #urls)
			-- nn selects the nynorsk paths
			urls = {}
			want_articles = 'https://ord.uib.no/api/articles?w=bok&dict=nn&scope=eif'
			tools.dict.handler({word='bok', lang='nn'}, {}, function() end)
			assert.matches('dict=nn', urls[1])
			assert.matches('ord%.uib%.no/nn/article/', urls[2])
		end)

		it('maps dictionary failures to canned errors', function()
			local got
			local t1 = registry.build({http = function(_, cb) cb('{"articles":{"bm":[]}}') end})
			t1.dict.handler({word='zzzqq'}, {}, function(r) got = r end)
			assert.matches('no dictionary entry', got.error)

			local t2 = registry.build({http = function(_, cb) cb(nil) end})
			t2.dict.handler({word='bok'}, {}, function(r) got = r end)
			assert.matches('unreachable', got.error)

			local hit = false
			local t3 = registry.build({http = function() hit = true end})
			assert.matches('bad word', t3.dict.handler({word=''}, {}, function() end).error)
			assert.matches('bad lang', t3.dict.handler({word='bok', lang='bmnn'}, {}, function() end).error)
			assert.is_false(hit)
		end)
	end)
-- Integration: real sandbox.lua children. Skipped without LuaJIT's FFI
-- (specs assume `luajit`), which is how the suite runs.
if jit then
	local cjson = require 'cjson'
	local runner = require 'codemode.runner'
	local sandbox_path = 'modules/lua/sandbox.lua'

	local function run(script, opts)
		opts = opts or {}
		local cq = require 'cqueues'
		local cont = cq.new()
		local result, done = nil, false
		local ticks = 0
		cont:wrap(function()
			while true do
				ticks = ticks + 1
				cq.sleep(0.05)
			end
		end)
		local o = {
			script = script,
			token = opts.token or 'testtok01',
			registry = opts.registry or {echo = {description = 'echo back args', handler = function(args) return {echo = args} end}},
			controller = cont,
			sandbox = sandbox_path,
			tools = opts.tools,
			on_status = opts.on_status,
			on_done = function(status, res)
				result = {status = status, res = res}
				done = true
			end,
		}
		runner.spawn(o)
		local deadline = cq.monotime() + (opts.deadline or 10)
		while not done and cq.monotime() < deadline do
			cont:step(0.1)
			runner.poll_reap()  -- the shared reaper lives on the first controller
		end
		assert(done, 'turn never finished within ' .. (opts.deadline or 10) .. 's')
		return result, ticks, cont
	end

	it('spawn reports failure through on_done instead of raising', function()
		-- An unwritable script path: the old asserts raised into the model
		-- callback's coroutine and the turn hung silently.
		local bad = '/proc/no-such-dir-ivar2/spec-never-writes.lua'
		local cq = require 'cqueues'
		local cont = cq.new()
		local got, called = nil, 0
		local ok = pcall(function()
			cont:wrap(function()
				runner.spawn({
					script = 'print(1)', token = 'spawntok1',
					registry = {}, controller = cont,
					sandbox = sandbox_path, script_path = bad,
					on_done = function(status, res) got = {status = status, res = res} end,
				})
			end)
			cont:step(0.2)
		end)
		runner.poll_reap()
		assert.True(ok, 'spawn must not raise')
		assert.is_true(got ~= nil, 'on_done must fire')
		assert.are.equal('spawn-failed', got.status)
		assert.matches('script file', got.res.reason)
		assert.is_nil(io.open(bad))  -- nothing orphaned
	end)

	describe('codemode runner integration', function()
		it('runs a plain script and captures its print output', function()
			local r = run('print("hi " .. (2 + 3))')
			assert.are.equal('done', r.status)
			assert.True(r.res.ok)
			assert.are.equal('hi 5', r.res.output)
		end)

		it('has no env introspection in framed mode', function()
			local r = run([[
				local names = {}
				for k in pairs(_G) do
					if k == 'getfenv' or k == 'setfenv' or k == 'require'
						or k == 'loadstring' or k == 'io' or k == 'debug' then
						names[#names+1] = k
					end
				end
				print(#names == 0 and 'clean' or table.concat(names, ','))
			]])
			assert.are.equal('done', r.status)
			assert.are.equal('clean', r.res.output)
		end)

		it('returns the end frame for a compile error without running', function()
			local r = run('this is not lua')
			assert.are.equal('done', r.status)
			assert.is_false(r.res.ok)
			assert.matches('expected', r.res.error)
		end)

		it('round-trips two tool calls through the broker', function()
			local script = [[
				local a = tool("echo", {n = 1})
				local b = tool("echo", {n = 2})
				print(a.echo.n + b.echo.n)
			]]
			local r = run(script)
			assert.are.equal('done', r.status)
			assert.are.equal('3', r.res.output)
		end)

		it('reports unknown tools with a steering message', function()
			local r = run('local t = tool("weather", {})\nprint(t.error or "no error")')
			assert.are.equal('done', r.status)
			assert.matches('unknown tool', r.res.output)
			assert.matches('echo', r.res.output)  -- lists available names
		end)

		it('serves a real async tool through the broker pipe', function()
			local registry = require 'codemode.registry'
			local fake = function(opts, cb)
				assert.matches('quoteSummary/NVDA', opts.url)
				cb('{"quoteSummary":{"result":[{"price":{"symbol":"NVDA",'
					.. '"regularMarketPrice":{"fmt":"$123.45"},"regularMarketChangePercent":{"fmt":"+1.2%"}}}]}}')
			end
			local tools = registry.build({http = fake, yfinance_api_key = 'k'})
			local r = run('local q = tool("quote", {symbol="nvda"})\nprint(q.price .. " " .. q.change_percent)',
				{registry = tools})
			assert.are.equal('done', r.status)
			assert.matches('%$123%.45', r.res.output)
			assert.matches('+1%.2%%', r.res.output)
		end)

		it('answers tool calls past the budget with an in-band error', function()
			local script = [[
				local last
				for i = 1, 10 do last = tool("echo", {i = i}) end
				print(last.error or "no error")
			]]
			local r = run(script)
			assert.are.equal('done', r.status)
			assert.matches('budget', r.res.output)
		end)

		it('maps handler exceptions to a canned error', function()
			local r = run(
				'print(tool("boom", {}).error or "no error")',
				{registry = {boom = {description = 'boom', handler = function() error('handler exploded') end}}})
			assert.are.equal('done', r.status)
			assert.matches('tool failed', r.res.output)
		end)

		it('times out a hanging tool and answers the script', function()
			local saved_tool_timeout = runner.tool_timeout
			runner.tool_timeout = 1
			local r = run('print(tool("hang", {}).error or "no error")',
				{registry = {hang = {description = 'hang', handler = function() require('cqueues').sleep(30) end}},
				 deadline = 8})
			runner.tool_timeout = saved_tool_timeout
			assert.are.equal('done', r.status)
			assert.matches('timed out', r.res.output)
		end)

		it('does not block the event loop while a tool is slow', function()
			local saved = runner.tool_timeout
			runner.tool_timeout = 5
			local r, ticks = run('print(tool("slow", {}).echo and "slept")',
				{registry = {slow = {description = 'slow', handler = function(a)
					require('cqueues').sleep(1.0)
					return {echo = true}
				end}}, deadline = 8})
			runner.tool_timeout = saved
			assert.are.equal('done', r.status)
			assert.are.equal('slept', r.res.output)
			-- 1.0 s of handler time should have driven many 50 ms ticks
			assert.is_true(ticks >= 10, 'loop starved: only ' .. ticks .. ' ticks')
		end)

		it('kills a compute loop via CPU limit', function()
			local saved = runner.limits
			runner.limits = {cpu = 1, core = 0}
			local r = run('local i = 0 while true do i = i + 1 end', {deadline = 8})
			runner.limits = saved
			-- death by SIGXCPU/SIGKILL surfaces as died
			assert.are.equal('died', r.status)
		end)

		it('detects child death after a successful tool call', function()
			-- One call succeeds, then the script burns CPU until RLIMIT_CPU kills it.
			local saved = runner.limits
			runner.limits = {cpu = 1, core = 0}
			local r = run('tool("echo", {ok = 1})\nlocal i = 0 while true do i = i + 1 end',
				{deadline = 8})
			runner.limits = saved
			assert.are.equal('died', r.status)
		end)

		it('keeps partial output when the script errors midway', function()
			local r = run('print("line one")\nerror("boom midway")')
			assert.are.equal('done', r.status)
			assert.is_false(r.res.ok)
			assert.matches('line one', r.res.output)
			assert.matches('boom midway', r.res.error)
		end)
		it('caps runaway print loops without OOM', function()
			local script = 'while true do print(string.rep("z", 1000)) end'
			local saved = runner.turn_timeout
			runner.turn_timeout = 5
			local r = run(script, {deadline = 9})
			runner.turn_timeout = saved
			-- The point: bounded output, no OOM — done, timeout, or CPU-killed.
			assert.True(r.status == 'done' or r.status == 'timeout' or r.status == 'died')
			if r.status == 'done' then
				assert.True(r.res.truncated)
				assert.is_true(#r.res.output <= frame.MAX_OUTPUT)
			end
		end)
	end)

	describe('codemode config', function()
		it('fails closed with no section', function()
			local conf, err = configmod.read({})
			assert.falsy(conf)
			assert.matches('no codemode config', err)
		end)

		it('fails closed when disabled', function()
			local conf, err = configmod.read({codemode = {}})
			assert.falsy(conf)
			assert.matches('not enabled', err)
		end)

		it('reads a valid section with defaults', function()
			local conf, err = configmod.read({codemode = {enabled = true}})
			assert.truthy(conf, err)
			assert.are.equal(3, conf.max_rounds)
			assert.falsy(conf.channels)
			assert.is_nil(conf.legacy_keys)
		end)

		it('bounds max_rounds', function()
			local one = configmod.read({codemode = {enabled = true, max_rounds = 1}})
			assert.are.equal(1, one.max_rounds)
			local _, err = configmod.read({codemode = {enabled = true, max_rounds = 99}})
			assert.matches('max_rounds', err)
		end)

		it('reads a turn_timeout and bounds it', function()
			local defaults = configmod.read({codemode = {enabled = true}})
			assert.are.equal(120, defaults.turn_timeout)
			local ten = configmod.read({codemode = {enabled = true, turn_timeout = 10}})
			assert.are.equal(10, ten.turn_timeout)
			local _, err = configmod.read({codemode = {enabled = true, turn_timeout = 0}})
			assert.matches('turn_timeout', err)
			local _, err2 = configmod.read({codemode = {enabled = true, turn_timeout = 901}})
			assert.matches('turn_timeout', err2)
		end)

		it('names the stale model-route keys instead of pretending they work', function()
			-- The act path has no model route of its own any more, but an old
			-- config must still boot: the keys are read, reported and ignored.
			local conf, err = configmod.read({codemode = {
				enabled = true, endpoint = 'https://model.invalid/v1', model = 'qwen3-coder',
				api_key = 'sk-test', reasoning = 'none', temperature = 0.2,
				max_tokens = 512, timeout = 30, max_attempts = 4, history_lines = 5,
			}})
			assert.truthy(conf, err)
			assert.is_nil(conf.model)
			local names = table.concat(conf.legacy_keys, ',')
			assert.matches('endpoint', names)
			assert.matches('model', names)
			assert.matches('timeout', names)
			assert.matches('history_lines', names)
		end)

		it('turns the channel allowlist into a set', function()
			local conf = configmod.read({codemode = {enabled = true, channels = {'#halla', '#test'}}})
			assert.True(configmod.channel_allowed(conf, '#halla'))
			assert.falsy(configmod.channel_allowed(conf, '#else'))
			local open = configmod.read({codemode = {enabled = true}})
			assert.True(configmod.channel_allowed(open, '#anywhere'))
		end)
	end)

	describe('output sanitizer', function()
		local sanitize = require 'codemode.sanitize'

		it('strips dangerous control bytes and CTCP, keeps text', function()
			assert.are.equal('clean x z', sanitize.sanitize('clean \7x\1ACTION\1 z'))
		end)

		it('keeps bold and color codes that are already closed', function()
			local src = 'a \2bold\2 \3' .. '04green\3 b'
			assert.are.equal(src, sanitize.sanitize(src))
		end)

		it('closes dangling bold and color once, at the end', function()
			local out = sanitize.sanitize('x \3' .. '12blue and \2oops')
			assert.are.equal('x \3' .. '12blue and \2oops\2\3', out)
		end)

		it('caps color parameter runs', function()
			assert.are.equal('\3' .. string.rep('9', 5) .. 'x\3',
				sanitize.sanitize('\3' .. string.rep('9', 40) .. 'x'))
		end)

		it('keeps interior newlines, trims the edges', function()
			assert.are.equal('a\nb', sanitize.sanitize('  a\nb  \n'))
		end)

		it('normalizes CRLF and CR to LF, never ships a raw CR', function()
			local out = sanitize.sanitize('evil\r\nPRIVMSG #x :haha\rx')
			assert.falsy(out:find('\r', 1, true))
			assert.are.equal('evil\nPRIVMSG #x :haha\nx', out)
		end)

		it('returns nil when nothing is left to say', function()
			assert.is_nil(sanitize.sanitize('   \n \7  '))
			assert.is_nil(sanitize.sanitize(''))
			assert.is_nil(sanitize.sanitize(nil))
			assert.is_nil(sanitize.sanitize(5))
		end)

		it('never drops content by length: a huge print survives intact', function()
			local big = string.rep('z', 5000)
			local out = sanitize.sanitize(big)
			assert.are.equal(5000, #out)   -- length is irc.split + !more's job
		end)
		it('flags a template wire-format reply, not prose', function()
			local leak = 'tool<|content_invoke_tool_json|>{"name":"quote","args":{"symbol":"NVDA"}}'
			assert.is_true(sanitize.looks_like_wire(leak))
			assert.is_false(sanitize.looks_like_wire('Bergen: 14 C, rain again'))
			assert.is_false(sanitize.looks_like_wire(nil))
			-- Angle brackets in ordinary text are not template tokens.
			assert.is_false(sanitize.looks_like_wire('a < b and c > d'))
		end)

		it('flags Unicode-separated tokens and XML blocks, not prose', function()
			-- Templates that separate words with U+2581 (▁) emit tokens the
			-- plain [%w_] class cannot see.
			local unicode_token = '<|tool▁calls▁begin|>'
			assert.is_true(sanitize.looks_like_wire(unicode_token))
			local xml = '<tool_call>{"name":"lua","arguments":{"code":"print(1)"}}</tool_call>'
			assert.is_true(sanitize.looks_like_wire(xml))
			-- An unclosed tag still flags: the model is talking to its template.
			assert.is_true(sanitize.looks_like_wire('here is <tool_call>{"name":"lua"'))
			-- An ordinary angle bracket and an unterminated lone tag is not
			-- ordinary prose, but a stray closing tag is not wire either.
			assert.is_false(sanitize.looks_like_wire('a < b and c > d'))
			assert.is_false(sanitize.looks_like_wire('4 > 2'))
		end)

		it('strips Unicode-separated tokens and XML blocks at the send boundary', function()
			local out = sanitize.sanitize('answer <|tool▁calls▁begin|> done')
			assert.is_nil(out:find('<|', 1, true))
			assert.matches('answer', out)
			assert.matches('done', out)
			local xml = sanitize.sanitize('said <tool_call>{"name":"lua"}</tool_call> then left')
			assert.is_nil(xml:find('tool_call', 1, true))
			assert.matches('then left', xml)
			-- A multi-line block goes with it, tag and content.
			local multi = sanitize.sanitize('a <tool_call>\nprint("x")\n</tool_call> b')
			assert.is_nil(multi:find('print', 1, true))
			assert.matches('b', multi)
			local err = sanitize.clean_error('bad <|weird_token|> and <tool_call>nope</tool_call> here')
			assert.is_nil(err:find('<|', 1, true))
			assert.is_nil(err:find('tool_call', 1, true))
			local model = sanitize.model_text('x <|weird_token|> and <tool_call>y</tool_call> z')
			assert.is_nil(model:find('<|', 1, true))
			assert.is_nil(model:find('tool_call', 1, true))
		end)

		it('strips template tokens at the send boundary', function()
			local out = sanitize.sanitize('said <|tool_call|> then left')
			assert.is_nil(out:find('<|', 1, true))
			assert.matches('said', out)
			assert.matches('then left', out)
			assert.is_nil(sanitize.clean_error('bad <|weird_token|> here'):find('<|', 1, true))
		end)
		it('flags a fenced script in a text reply, and ordinary prose not', function()
			assert.is_true(sanitize.looks_like_code('sure:\n```lua\nprint("hi")\n```'))
			assert.is_false(sanitize.looks_like_code('Bergen: 14 C, rain again'))
			-- A single backtick in chatter is not a script handover.
			assert.is_false(sanitize.looks_like_code("don't `ping` me for that"))
			assert.is_false(sanitize.looks_like_code(nil))
		end)

		it('cuts model text at a UTF-8 boundary, never mid-sequence', function()
			-- The emoji is 4 bytes; a cut that lands inside it must walk back to
			-- the start of the character, not leave orphan continuation bytes.
			local s = 'ab😀cdef'
			local out = sanitize.model_text(s, 3)
			assert.matches('^ab', out)
			assert.is_nil(out:find('😀', 1, true))
			assert.matches('(output cut)', out)
			local small = sanitize.cut_at_boundary('héllo', 2)
			assert.are.equal('h', small)   -- é is 2 bytes; cut at 2 must walk back
			assert.are.equal('héllo', sanitize.cut_at_boundary('héllo', 50))
		end)

		it('cuts clean_error at a UTF-8 boundary', function()
			local err = sanitize.clean_error('boom😀 boom', 5)
			assert.are.equal('boom', err)  -- 5 is inside the 4-byte emoji: walk back
		end)

		it('cleans script output the model will read back', function()
			-- Tool results re-enter the prompt: control bytes only confuse the
			-- model, and showing it its own wire format teaches it to leak it.
			local out = sanitize.model_text('temp \1ACTION\1 5 <|tool_call|> x\nsecond line')
			assert.is_nil(out:find('\1', 1, true))
			assert.is_nil(out:find('<|', 1, true))
			assert.matches('second line', out)   -- newlines are model input, keep them
			assert.are.equal('', sanitize.model_text(nil))
			assert.matches('output cut', sanitize.model_text(string.rep('y', 100), 10))
		end)

	end)
end


describe('codemode error text and persona prompt', function()
	local sanitize = require 'codemode.sanitize'
	local promptmod = require 'codemode.prompt'

	it('strips tracebacks and host paths from script errors', function()
		local err = sanitize.clean_error([[lua:1: attempt to perform arithmetic on a nil value
stack traceback:
	modules/lua/sandbox.lua:311: in function 'add'
	[C]: in ?]])
		assert.are.equal('lua:1: attempt to perform arithmetic on a nil value', err)
		assert.is_nil(err:find('sandbox%.lua'))
		assert.is_nil(err:find('traceback'))
		assert.are.equal('lua:311: boom',
			sanitize.clean_error('modules/lua/sandbox.lua:311: boom'))
		assert.are.equal('script failed', sanitize.clean_error(nil))
		assert.are.equal(3, #sanitize.clean_error(string.rep('x', 99), 3))
	end)

	it('leaves no control byte in error text', function()
		-- Script error() text is attacker-shaped: CTCP, NUL and BEL must
		-- not survive the trip to the channel. Literal control bytes in a
		-- Lua 5.1 pattern are illegal, so the scan uses string.byte.
		local err = sanitize.clean_error('lua:1: boom \1ACTION waves\1 end')
		for i = 1, #err do
			local b = err:byte(i)
			assert.is_true(b >= 32 and b ~= 127, 'control byte ' .. b .. ' survived')
		end
		assert.matches('boom', err)
	end)

	it('advertises persona, language and memory facts', function()
		local sys = promptmod.chat_system({}, {tool_calls = 8, nick = 'laiko'})
		assert.matches('laiko', sys)
		assert.matches('language of the request', sys)
		assert.matches('!new', sys)
		assert.matches('memory only', sys)
		assert.matches('restart', sys)
		assert.matches('Never invent a number', sys)
		-- An empty catalog says so, instead of leaving the model guessing.
		assert.matches('no tools configured', sys)
	end)

	it('offers one tool object in the shape the model server accepts', function()
		local tool = promptmod.lua_tool({tool_calls = 8, cpu_seconds = 3})
		-- The server rejects the whole request with HTTP 400 unless every
		-- tools entry is exactly {type='function', function={...}}.
		assert.are.equal('function', tool.type)
		local fn = tool['function']
		assert.are.equal('lua', fn.name)
		assert.are.equal('object', fn.parameters.type)
		assert.are.equal('string', fn.parameters.properties.code.type)
		assert.are.equal('code', fn.parameters.required[1])
		-- The description is where the model learns that lookups are Lua
		-- globals, not more tools: one call shape, one template grammar.
		assert.matches('Lua globals, not tools', fn.description)
		assert.matches('at most 8 tool calls', fn.description)
	end)

	it('teaches the script shape, and puts the example last', function()
		local registry = require 'codemode.registry'
		local tools = registry.build({http = function() end})
		local sys = promptmod.chat_system(tools, {tool_calls = 8, nick = 'laiko'})

		-- Field access, the .error branch, and the compute case: without the
		-- last one, weak models call a tool for arithmetic.
		assert.matches('tool%("weather", {place = "Bergen"}%)', sys)
		assert.matches('if r%.error then print', sys)
		assert.matches('print%(17 %* 23%) prints 391', sys)

		-- Order matters for weak models: the example must sit after the lookup
		-- catalog, so it is the last thing before the user's line.
		local catalog = sys:find('Lookups inside the script', 1, true)
		local example = sys:find('looks like this:', 1, true)
		assert.is_true(example > catalog)
		assert.matches('never put a script, a tool name', sys:lower())

		-- No fence anywhere in the prompt. Nothing runs a fenced block now, so
		-- showing one teaches the model to hand back dead text (probe E).
		assert.is_nil(sys:find('```', 1, true))
	end)

	it('never shows a tool the registry does not have', function()
		local registry = require 'codemode.registry'
		local tools = registry.build({http = function() end})
		local sys = promptmod.chat_system(tools, {tool_calls = 8, nick = 'laiko'})
		for name in sys:gmatch('tool%("([%w_]+)"') do
			assert(tools[name], 'prompt advertises tool("' .. name .. '") that the registry lacks')
		end
	end)

	it('keeps a format reminder in the nudge voice', function()
		-- The nudge names one path that works: plain text, plus the lua tool
		-- only when the request offered it.
		local plain = promptmod.nudge()
		assert.matches('plain text', plain)
		assert.is_nil(plain:find('`lua` tool', 1, true))
		local armed = promptmod.nudge(true)
		assert.matches('plain text', armed)
		assert.matches('`lua` tool', armed)
		-- The example lives once, in the chat prompt. The nudge only reminds,
		-- so the two voices cannot drift apart.
		assert.is_nil(armed:find('Bergen', 1, true))
		assert.is_nil(plain:find('Bergen', 1, true))
	end)
end)
