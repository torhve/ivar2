
local module_helper = require 'module_helper'
local cjson = require 'cjson'

-- Kept in step with laiko.lua: the retry test counts the real attempts.
local MAX_RETRIES = 4

describe('laiko module', function()
    local context
    local mock_bot
    local said = {}
    local replied = {}
    local captured_requests = {}
    -- Assistant replies handed out by the mock API, in order, per test.
    local canned

    -- Invoke the handler inside a cqueues thread and pump until the reply
    -- lands: the sandbox path spawns a child and finishes asynchronously.
    local function pump_invoke(context, message, source)
        local cq = require 'cqueues'
        local cont = cq.new()
        local before = #replied
        cont:wrap(function() context:invoke(message, source) end)
        local deadline = cq.monotime() + 20
        while #replied == before and cq.monotime() < deadline do cont:step(0.1) end
        -- one extra step so queued follow-ups settle before asserting
        cont:step(0.1)
    end

    -- A model's call to the lua tool, in the OpenAI wire shape: the script
    -- rides inside arguments as a JSON string.
    local function lua_call(code, id)
        return {{
            id = id or 'call_1',
            type = 'function',
            ['function'] = {name = 'lua', arguments = cjson.encode({code = code})},
        }}
    end

    -- The retry specs patch the real sleep so the backoff chain runs
    -- instantly. A failure mid-test still restores the sleeper via
    -- after_each. The wall-clock-deadline spec must keep the real sleep:
    -- the deadline is measured against it.
    local active_restore
    local function instant_sleep()
        local cqueues = require 'cqueues'
        local original = cqueues.sleep
        cqueues.sleep = function() end
        active_restore = function()
            cqueues.sleep = original
            active_restore = nil
        end
    end
    after_each(function()
        if active_restore then
            active_restore()
            active_restore = nil
        end
    end)

    before_each(function()
        said = {}
        replied = {}
        captured_requests = {}
        canned = {}

        local mock_util = {
            json = cjson,
            simplehttp = function(req, cb)
                captured_requests[#captured_requests + 1] = req.data
                if req.method == "POST" then
                    -- Success with the next canned assistant message. An
                    -- entry is a string, or {content=, finish_reason=,
                    -- reasoning=} to exercise the reply-shape paths. An entry
                    -- of {status=, body=} stands for a route failure that
                    -- answers with that status, so retry policy is testable.
                    local entry = table.remove(canned, 1)
                    if type(entry) == 'table' and entry.status then
                        cb(entry.body, req.url, {status_code = entry.status})
                        return
                    end
                    local reply, finish = 'Hello from AI!', nil
                    if type(entry) == 'table' then
                        reply, finish = entry.content, entry.finish_reason
                    elseif entry ~= nil then
                        reply = entry
                    end
                    local message = {content = reply}
                    if type(entry) == 'table' and entry.reasoning then
                        message.reasoning_content = entry.reasoning
                    end
                    if type(entry) == 'table' and entry.tool_calls then
                        -- A model that acts: finish_reason tool_calls, the
                        -- script inside the call. arguments_object exercises
                        -- servers that send arguments as an object instead of
                        -- a JSON string.
                        message.content = reply or ''
                        finish = finish or 'tool_calls'
                        message.tool_calls = {}
                        for i, call in ipairs(entry.tool_calls) do
                            local fn = call['function']
                            local arguments = fn.arguments
                            if entry.arguments_object then arguments = cjson.decode(arguments) end
                            message.tool_calls[i] = {
                                id = call.id, type = 'function',
                                ['function'] = {name = fn.name, arguments = arguments},
                            }
                        end
                    end
                    local response_body = cjson.encode({choices = {{
                        message = message, finish_reason = finish}}})
                    local response = { status_code = 200 }
                    cb(response_body, req.url, response)
                else
                    local response = { status_code = 400, headers = {} }
                    cb(nil, req.url, response)
                end
            end,
        }
        package.loaded['util'] = mock_util

        mock_bot = module_helper.mock_ivar2({
            config = {
                laiko_api_url = 'http://api.example.com/chat',
                laiko_model = 'test-model',
                nick = 'laiko',
                commandPattern = '^!',
                laiko_dm = true,   -- DMs are opt-in; tests exercise the on path
            }
        })
        
        -- Mock Say/Reply on the bot instance
        -- Reply(destination, source, format, ...) -> "<nick>: <format>"
        mock_bot.Reply = function(self, destination, source, format, ...)
            local msg = select('#', ...) > 0 and string.format(format, ...) or format
            local nick = (type(source) == 'table' and source.nick) or '?'
            table.insert(replied, nick .. ': ' .. msg)
        end
        mock_bot.Say = function(self, str, ...)
            local msg = select('#', ...) > 0 and string.format(str, ...) or str
            table.insert(said, msg)
        end
        mock_bot.Log = function() end

        context = module_helper.context('laiko', mock_bot)
    end)

    after_each(function()
        package.loaded['util'] = nil
    end)

    it('successfully calls the AI API and replies', function()
        context:invoke('laiko: hello', { nick = 'tester' })

        assert.are_equal(1, #replied)
        assert.match('tester: Hello from AI!', replied[1])
    end)

    it('carries the current date and time in every request', function()
        -- The model is told not to invent numbers, and "what day is it" has no
        -- other source: the request carries today's time, built per request.
        context:invoke('laiko: hello', { nick = 'tester' })
        local req = cjson.decode(captured_requests[1])
        local today = os.date('%Y-%m-%d')
        local found = false
        for _, m in ipairs(req.messages) do
            if m.role == 'system' and m.content and m.content:find(today, 1, true) then
                found = true
            end
        end
        assert.True(found, 'no current-time line in the request')

        -- Never stored: the session holds only conversation lines, so the
        -- time line cannot come back stale in a replay.
        local tail = mock_bot.laiko.tail(mock_bot.laiko.key('tester', '#test'), 10)
        for _, m in ipairs(tail or {}) do
            assert.is_nil(m.content and m.content:find('Current time:', 1, true))
        end
    end)

    it('resets context with !new command', function()
        context:invoke('laiko: new', { nick = 'tester' })

        assert.are_equal(1, #replied)
        assert.match('Context reset', replied[1])
    end)

    it('ignores channel messages not addressed to the bot', function()
        context:invoke('hello there', { nick = 'tester' })

        assert.are_equal(0, #replied)
    end)

    it('responds to DMs without the laiko: prefix', function()
        context:invoke('hello', { nick = 'tester', dest = 'laiko' })

        assert.are_equal(1, #replied)
        assert.match('tester: Hello from AI!', replied[1])
    end)

    it('answers the comma form "laiko, hello"', function()
        context:invoke('laiko, hello', { nick = 'tester' })
        assert.are_equal(1, #replied)
        assert.match('tester: Hello from AI!', replied[1])
    end)

    it('ignores a bare nick with no colon or comma', function()
        context:invoke('laiko hello', { nick = 'tester' })
        context:invoke('laikoish: hello', { nick = 'tester' })
        context:invoke('yo laiko:', { nick = 'tester' })
        assert.are_equal(0, #replied)
        assert.are_equal(0, #captured_requests)

        -- The bot may live under a different nick than the module name.
        mock_bot.config.nick = 'ivar2'
        context = module_helper.context('laiko', mock_bot)
        canned = {'Hello from AI!'}
        pump_invoke(context, 'ivar2: hi', {nick = 'tester'})
        assert.are_equal(1, #captured_requests)
        assert.are_equal(1, #replied)
        context:invoke('laiko: hi', { nick = 'tester' })
        assert.are_equal(1, #captured_requests)
        assert.are_equal(1, #replied)
    end)

    it('matches a nick that contains pattern characters', function()
        -- [ ] ^ - \ are legal in IRC nicks and magic in Lua patterns. Unescaped,
        -- 'laiko[2]' opened a character class and answered 'laiko2'.
        mock_bot.config.nick = 'laiko[2]'
        context = module_helper.context('laiko', mock_bot)

        canned = {'Hello from AI!'}
        pump_invoke(context, 'laiko[2]: hi', {source = {nick = 'tester', host = 'magic1'}})
        assert.are_equal(1, #captured_requests)
        assert.are_equal(1, #replied)

        canned = {'Hello from AI!'}
        context:invoke('laiko2: hi', { source = {nick = 'tester', host = 'magic2'} })
        assert.are_equal(1, #captured_requests)   -- still one request: nobody asked
        assert.are_equal(1, #replied)
    end)

    it('reads the configured command pattern, not a hardcoded prefix', function()
        -- This network's commands start with a dot. laiko must stay out of them
        -- even though its own prefix default is !.
        mock_bot.config.commandPattern = '^%.'
        canned = {'Hello from AI!'}
        context:invoke('laiko: .reload', { source = {nick = 'tester', host = 'cmd1'} })
        assert.are_equal(0, #captured_requests)
        assert.are_equal(0, #replied)

        -- A normal addressed line is still chat under the same config.
        canned = {'Hello from AI!'}
        pump_invoke(context, 'laiko: hi there', {source = {nick = 'tester', host = 'cmd2'}})
        assert.are_equal(1, #captured_requests)
        assert.are_equal(1, #replied)
    end)

    it('escapes a command prefix that is itself magic', function()
        -- No commandPattern, prefix '.' : '%' is not wanted here, the character
        -- must be matched as itself.
        mock_bot.config.commandPattern = nil
        mock_bot.config.prefix = '.'
        canned = {'Hello from AI!'}
        context:invoke('laiko: .help', { source = {nick = 'tester', host = 'dot1'} })
        assert.are_equal(0, #captured_requests)

        canned = {'Hello from AI!'}
        pump_invoke(context, 'laiko: help me', {source = {nick = 'tester', host = 'dot2'}})
        assert.are_equal(1, #captured_requests)
    end)

    it('answers nothing when the message has no identity', function()
        -- IRC can deliver a source whose nick is gone; Matrix leaves it nil
        -- when the room-state cache misses the user. session_key concatenates
        -- nick, so anything downstream would raise.
        context.mod.PRIVMSG['.*'](context.mock, nil, '#test', 'laiko: hi')
        assert.are_equal(0, #captured_requests)
        assert.are_equal(0, #replied)

        context:invoke('laiko: hi', { source = { mask = 'ghost!u@host' } })
        assert.are_equal(0, #captured_requests)
        assert.are_equal(0, #replied)
    end)

    it('reloads its library modules instead of keeping startup copies', function()
        -- Lua caches requires for the life of the process. A poisoned entry
        -- stands for the library the running bot read at startup. Reloading
        -- the module must read the files again, not keep this impostor.
        package.loaded['codemode.prompt'] = {TOOL_NAME = 'from-startup'}
        package.loaded['codemode.config'] = {stale = true}
        context = module_helper.context('laiko', mock_bot)
        assert.is_not.equal('from-startup', require('codemode.prompt').TOOL_NAME)
        assert.is_function(require('codemode.prompt').lua_tool)
        assert.is_nil(require('codemode.config').stale)
    end)

    it('warns at load time when no model route is configured', function()
        -- Silence here cost an hour of debugging: a route that lives only in
        -- process memory vanishes on restart, and the handler then answers
        -- nothing with nothing in the log.
        local logs = {}
        mock_bot.config.laiko_api_url = nil
        mock_bot.Log = function(self, level, fmt, ...)
            logs[#logs + 1] = level .. ' ' .. fmt
        end
        module_helper.context('laiko', mock_bot)
        assert.are_equal(1, #logs)
        assert.match('laiko_api_url', logs[1])
    end)

    it('publishes a shared session API for codemode', function()
        assert.are.equal('table', type(mock_bot.laiko))
        local skey = mock_bot.laiko.key('tester', '#chan')

        -- nothing recorded yet
        assert.is_nil(mock_bot.laiko.tail(skey, 10))

        mock_bot.laiko.append(skey, 'user', 'how warm is it')
        mock_bot.laiko.append(skey, 'assistant', 'in which place?')
        mock_bot.laiko.append(skey, 'bogus-role', 'dropped')
        mock_bot.laiko.append(skey, 'user', '')

        local tail = mock_bot.laiko.tail(skey, 10)
        assert.are.equal(2, #tail)
        assert.are.equal('user', tail[1].role)
        assert.are.equal('how warm is it', tail[1].content)
        assert.are.equal('in which place?', tail[2].content)

        -- tail hands out copies: consumers cannot mutate the live session
        tail[1].content = 'tampered'
        assert.are.equal('how warm is it', mock_bot.laiko.tail(skey, 10)[1].content)

        -- the system prompt never leaves through tail, even past the cap
        for _, m in ipairs(mock_bot.laiko.tail(skey, 100)) do
            assert.is_not.equal('system', m.role)
        end
    end)

    it('keeps conversations separate per destination', function()
        context:invoke('laiko: hi', { nick = 'tester' })
        context:invoke('laiko: hi', { nick = 'tester' })
        context:invoke('hi', { nick = 'tester', dest = 'laiko' })

        -- DM session must not inherit channel lines: system prompt + user line, plus the fresh time line
        local dm_payload = cjson.decode(captured_requests[3])
        assert.are_equal(3, #dm_payload.messages)
    end)

    it('keeps only a few lines of conversation per user', function()
        for i = 1, 5 do
            context:invoke('laiko: question ' .. i, { nick = 'tester' })
        end

        local last_payload = cjson.decode(captured_requests[5])
        assert.are_equal(9, #last_payload.messages)
    end)

    it('keeps conversations separate per user', function()
        context:invoke('laiko: hi', { source = { nick = 'alice' } })
        context:invoke('laiko: hi', { source = { nick = 'bob' } })

        -- Each user should see only their own line (system + user + fresh time line)
        assert.are_equal(3, #cjson.decode(captured_requests[1]).messages)
        assert.are_equal(3, #cjson.decode(captured_requests[2]).messages)
    end)

    it('ignores DMs entirely unless laiko_dm is set', function()
        mock_bot.config.laiko_dm = nil
        context:invoke('hello, answer me privately', {nick = 'tester', dest = 'laiko'})
        context:invoke('new', {nick = 'tester', dest = 'laiko'})

        assert.are.equal(0, #replied)
        assert.are.equal(0, #captured_requests)
    end)

    it('marks a chat reply cut at the token budget', function()
        canned = {{content = 'half an ans', finish_reason = 'length'}}
        context:invoke('laiko: tell me a story', {source = {nick = 'tester'}})

        assert.are.equal(1, #replied)
        assert.match('half an ans', replied[1])
        assert.match('ran out of tokens', replied[1])
    end)

    it('never sends thinking text as the answer', function()
        canned = {{content = '', reasoning = 'pondering laiko pondering', finish_reason = 'stop'}}
        context:invoke('laiko: think hard', {source = {nick = 'tester'}})

        assert.are.equal(1, #replied)
        assert.is_nil(replied[1]:find('pondering', 1, true))
        -- and thinking never reaches session memory either
        local tail = mock_bot.laiko.tail(mock_bot.laiko.key('tester', '#test'), 1)
        if tail then
            for _, m in ipairs(tail) do
                assert.is_nil(m.content:find('pondering', 1, true))
            end
        end
    end)

    ---------------------------------------------------------------------
    -- the act path: one voice, and the model calls the lua tool to look up

    describe('with the lua tool offered', function()
        before_each(function()
            mock_bot.config.codemode = {enabled = true}
        end)

        it('runs the script the model asks for, then ships the model answer', function()
            canned = {{tool_calls = lua_call('print("Bergen: 5.8C")')},
                      'Bergen is 5.8 C and raining, classic.'}
            pump_invoke(context, 'laiko: weather in bergen?', {source = {nick = 'tester', host = 'h2'}})

            -- The script output is not the message: the model reads it and
            -- answers, so the voice stays the bot's own.
            assert.are.equal(2, #captured_requests)
            assert.are.equal(1, #replied)
            assert.are.equal('tester: Bergen is 5.8 C and raining, classic.', replied[1])

            -- The second request carries the call and its answer, paired by id.
            local second = cjson.decode(captured_requests[2]).messages
            assert.are.equal('assistant', second[3].role)
            assert.is_table(second[3].tool_calls)
            assert.are.equal('tool', second[4].role)
            assert.are.equal(second[3].tool_calls[1].id, second[4].tool_call_id)
            assert.matches('Bergen: 5.8C', second[4].content)

            -- Memory keeps the question and the answer, nothing else. Tool
            -- chatter would break the pairing on a later request, and a
            -- '[tool]' label here would teach the model to print one.
            local tail = mock_bot.laiko.tail(mock_bot.laiko.key('tester', '#test'), 5)
            assert.are.equal(2, #tail)
            assert.match('weather in bergen', tail[1].content)
            assert.are.equal('Bergen is 5.8 C and raining, classic.', tail[2].content)
            assert.is_nil(tail[2].content:find('[tool', 1, true))
        end)

        it('feeds a script error back as the tool result, and the model answers', function()
            canned = {{tool_calls = lua_call('error("quote service unreachable")')},
                      'the quote service would not answer, sorry'}
            pump_invoke(context, 'laiko: price of nvidia', {source = {nick = 'tester', host = 'err1'}})

            assert.are.equal(2, #captured_requests)
            local second = cjson.decode(captured_requests[2]).messages
            assert.are.equal('tool', second[4].role)
            assert.matches('unreachable', second[4].content)
            assert.matches('quote service would not answer', replied[1])
            -- The host path and the Lua traceback never reach the channel.
            assert.is_nil(replied[1]:find('stack traceback', 1, true))
        end)

        it('lets the model fix a script that printed nothing', function()
            canned = {{tool_calls = lua_call('local x = 1')},
                      {tool_calls = lua_call('print("ok: 5")')},
                      'ok, 5'}
            pump_invoke(context, 'laiko: how many fives', {source = {nick = 'tester', host = 'fix1'}})

            assert.are.equal(3, #captured_requests)
            local second = cjson.decode(captured_requests[2]).messages
            assert.matches('printed nothing', second[4].content)
            assert.are.equal('tester: ok, 5', replied[1])
        end)

        it('answers every call in one step before asking again', function()
            canned = {{tool_calls = {
                          lua_call('print("14 C")', 'call_a')[1],
                          lua_call('print("68.04")', 'call_b')[1],
                      }}, 'Bergen 14 C, NVDA 68.04'}
            pump_invoke(context, 'laiko: bergen weather and nvidia stock',
                {source = {nick = 'tester', host = 'multi'}})

            local second = cjson.decode(captured_requests[2]).messages
            assert.are.equal('assistant', second[3].role)
            assert.are.equal(2, #second[3].tool_calls)
            -- Two calls, two paired results, one follow-up request.
            assert.are.equal('tool', second[4].role)
            assert.are.equal('tool', second[5].role)
            assert.are.equal('call_a', second[4].tool_call_id)
            assert.are.equal('call_b', second[5].tool_call_id)
            assert.are.equal(2, #captured_requests)
            assert.match('NVDA 68.04', replied[1])
        end)

        it('caps script rounds and ships what the last script proved', function()
            mock_bot.config.codemode = {enabled = true, max_rounds = 1}
            canned = {{tool_calls = lua_call('print("Bergen 14 C")')}}
            pump_invoke(context, 'laiko: bergen?', {source = {nick = 'tester', host = 'cap1'}})

            -- One round spent: the model never gets asked again, but the
            -- proven output is not thrown away either.
            assert.are.equal(1, #captured_requests)
            assert.are.equal(1, #replied)
            assert.match('Bergen 14 C', replied[1])
            assert.match('ran out of script rounds', replied[1])
        end)

        it('stops at max_rounds even when the model never stops asking', function()
            mock_bot.config.codemode = {enabled = true, max_rounds = 2}
            -- An endless caller: every answer is one more script. Without a
            -- working cap this turn spends model calls and sandbox children
            -- until the model happens to stop.
            canned = {}
            for i = 1, 10 do
                canned[i] = {tool_calls = lua_call('print("round ' .. i .. '")')}
            end
            pump_invoke(context, 'laiko: loop forever', {source = {nick = 'tester', host = 'loop1'}})

            -- max_rounds model requests, max_rounds script batches, then stop.
            assert.are.equal(2, #captured_requests)
            assert.are.equal(1, #replied)
            assert.match('round 2', replied[1])          -- what the last script proved
            assert.match('ran out of script rounds', replied[1])
            assert.is_nil(replied[1]:find('Hello from AI'))  -- never the canned prose
        end)

        it('refuses once on a 4xx from the model route, and logs why', function()
            local logs = {}
            mock_bot.Log = function(self, level, fmt, ...)
                logs[#logs + 1] = level .. ' ' .. string.format(fmt, ...)
            end
            -- A bad model name is not transient: the server says so, and the
            -- same request will get the same answer four more times.
            canned = {{status = 400, body = '{"error":{"message":"model not found: qwen-foo"}}'}}
            pump_invoke(context, 'laiko: hi', {source = {nick = 'tester', host = 'bad400'}})

            assert.are.equal(1, #captured_requests)     -- no retries, no backoff
            assert.are.equal(1, #replied)
            assert.match('refused the request', replied[1])
            assert.match('HTTP 400', replied[1])
            -- The server's own words reach the log, where the operator can read
            -- them, and not the channel, where the user cannot act on them.
            local found = false
            for _, line in ipairs(logs) do
                if line:find('model not found', 1, true) and line:find('HTTP 400', 1, true) then
                    found = true
                end
            end
            assert.True(found, 'the route error was not logged: ' .. table.concat(logs, ' | '))
        end)

        it('retries a 5xx from the model route', function()
            instant_sleep()
            canned = {}
            for i = 1, 10 do
                canned[i] = {status = 503, body = 'upstream busy'}
            end
            local cq = require 'cqueues'
            local cont = cq.new()
            cont:wrap(function()
                context:invoke('laiko: hi', {source = {nick = 'tester', host = 'busy503'}})
            end)
            -- One retry lands after BASE_DELAY (2 s); the full backoff chain is
            -- 14 s, so stop at the proof that the route was tried again.
            local deadline = cq.monotime() + 8
            while #captured_requests < 2 and cq.monotime() < deadline do cont:step(0.1) end
            assert.True(#captured_requests >= 2,
                'a 503 was not retried: ' .. #captured_requests .. ' requests')
        end)

        it('retries a 200 with an empty body instead of naming it a refusal', function()
            -- The status is healthy; the fault is the missing body. Retry it
            -- whatever the server said.
            instant_sleep()
            canned = {}
            for i = 1, 5 do
                canned[i] = {status = 200, body = nil}
            end
            local cq = require 'cqueues'
            local cont = cq.new()
            cont:wrap(function()
                context:invoke('laiko: hi', {source = {nick = 'tester', host = 'empty200'}})
            end)
            -- One retry lands after BASE_DELAY (2 s).
            local deadline = cq.monotime() + 8
            while #captured_requests < 2 and cq.monotime() < deadline do cont:step(0.1) end
            assert.True(#captured_requests >= 2,
                'an empty-body 200 was not retried: ' .. #captured_requests .. ' requests')
        end)

        it('stops the turn when the wall-clock budget passes', function()
            -- A turn is not only round-bounded: it carries a deadline, and a
            -- backoff that outlives the budget stops the turn with the time
            -- reason, not a retry and not a false 'refused'.
            mock_bot.config.codemode = {enabled = true, max_rounds = 1, turn_timeout = 1}
            canned = {{status = 503, body = 'upstream busy'},
                      {content = 'never asked'}}
            local cq = require 'cqueues'
            local cont = cq.new()
            cont:wrap(function()
                context:invoke('laiko: hi', {source = {nick = 'tester', host = 'budget1'}})
            end)
            -- First request (ms), then a 2 s backoff; the deadline (1 s)
            -- passes during the sleep, so the retried request never fires.
            local deadline = cq.monotime() + 8
            while #replied == 0 and cq.monotime() < deadline do cont:step(0.1) end

            assert.are.equal(1, #captured_requests)
            assert.are.equal(1, #replied)
            assert.match('ran out of time', replied[1])
            assert.is_nil(replied[1]:find('Hello from AI'))
        end)

        it('says so plainly when every retry of a 5xx fails', function()
            -- MAX_RETRIES attempts, and one spare entry so a fifth attempt could
            -- not quietly answer 'Hello from AI!' and hide a broken chain.
            instant_sleep()
            canned = {}
            for i = 1, MAX_RETRIES + 1 do
                canned[i] = {status = 503, body = 'upstream busy'}
            end
            pump_invoke(context, 'laiko: hi', {source = {nick = 'tester', host = 'down503'}})

            assert.are.equal(MAX_RETRIES, #captured_requests)
            assert.are.equal(1, #replied)
            assert.match('the model did not answer', replied[1])
            assert.is_nil(replied[1]:find('Hello from AI'))
        end)
        it('names the status and survives a junk body when a proxy answers 403', function()
            local logs = {}
            mock_bot.Log = function(self, level, fmt, ...)
                logs[#logs + 1] = level .. ' ' .. string.format(fmt, ...)
            end
            -- A reverse proxy in front of the model route answers HTML, not
            -- JSON. Reading the reason must not raise a second error.
            canned = {{status = 403, body = '<html><head>403 Forbidden</head></html>'}}
            pump_invoke(context, 'laiko: hi', {source = {nick = 'tester', host = 'proxy403'}})

            assert.are.equal(1, #captured_requests)
            assert.are.equal(1, #replied)
            -- The real status, not a fixed 400: 401 and 404 need telling apart.
            assert.match('HTTP 403', replied[1])
            local found = false
            for _, line in ipairs(logs) do
                if line:find('HTTP 403', 1, true) then found = true end
            end
            assert.True(found, 'nothing logged: ' .. table.concat(logs, ' | '))
        end)

        it('keeps the ask in the conversation exactly once across rounds', function()
            canned = {{tool_calls = lua_call('local x = 1')},
                      {tool_calls = lua_call('print("ok")')},
                      'done'}
            pump_invoke(context, 'laiko: how many fives twice', {source = {nick = 'tester', host = 'dupe1'}})

            local third = cjson.decode(captured_requests[3]).messages
            local seen = 0
            for _, m in ipairs(third) do
                if m.role == 'user' and m.content == 'how many fives twice' then seen = seen + 1 end
            end
            assert.are.equal(1, seen)
        end)

        it('keeps control bytes and tool markup out of the tool result', function()
            canned = {{tool_calls = lua_call('print("status: \\1ACTION explodes\\1 14 C")')}, 'done'}
            pump_invoke(context, 'laiko: show state', {source = {nick = 'tester', host = 'ctcp1'}})

            local second = cjson.decode(captured_requests[2]).messages
            assert.is_nil(second[4].content:find('\1', 1, true))
            assert.matches('status:', second[4].content)
            -- The channel gets the model's line, sanitized by the send path.
            assert.is_nil(replied[1]:find('\1', 1, true))
        end)

        it('cuts a huge output on the way back and keeps the remembered line small', function()
            canned = {{tool_calls = lua_call('print(string.rep("x", 20000))')}, 'a wall of x'}
            pump_invoke(context, 'laiko: give me a wall', {source = {nick = 'tester', host = 'trunc1'}})

            local second = cjson.decode(captured_requests[2]).messages
            assert.matches('output cut', second[4].content)
            assert.True(#second[4].content < 5000)

            local tail = mock_bot.laiko.tail(mock_bot.laiko.key('tester', '#test'), 2)
            assert.True(#tail[2].content <= 2010, 'remembered ' .. #tail[2].content)
            assert.match('a wall of x', tail[2].content)
        end)

        it('accepts arguments sent as an object, not only as a JSON string', function()
            canned = {{tool_calls = lua_call('print("14 C")'), arguments_object = true},
                      'Bergen is 14 C.'}
            pump_invoke(context, 'laiko: bergen right now', {source = {nick = 'tester', host = 'obj1'}})

            -- A different server shape must not cost the user an answer.
            local second = cjson.decode(captured_requests[2]).messages
            assert.matches('14 C', second[4].content)
            assert.are.equal('tester: Bergen is 14 C.', replied[1])
        end)

        it('runs code only for the lua tool, never for a call under another name', function()
            -- A call named 'weather' carrying {code=...} is a format error, not a
            -- script. Whatever else a reply claims, only the offered tool's name
            -- may reach the sandbox.
            canned = {{tool_calls = {{id = 'c1', type = 'function',
                        ['function'] = {name = 'weather',
                                        arguments = cjson.encode({code = 'print("named-hijack")'})}}}},
                      'I cannot run that.'}
            pump_invoke(context, 'laiko: weather bergen', {source = {nick = 'tester', host = 'name1'}})

            assert.are.equal(2, #captured_requests)
            assert.are.equal(1, #replied)
            assert.are.equal('tester: I cannot run that.', replied[1])
            local msgs = cjson.decode(captured_requests[2]).messages
            assert.matches('was named', msgs[4].content)  -- the rejection went back to the model
            assert.is_nil(msgs[4].content:find('named-hijack'))  -- the script never ran
        end)

        it('rejects a tool call with no name as surely as a wrong one', function()
            canned = {{tool_calls = {{id = 'c1', type = 'function',
                        ['function'] = {arguments = cjson.encode({code = 'print("nameless")'})}}}},
                      'I got nothing usable.'}
            pump_invoke(context, 'laiko: weather bergen', {source = {nick = 'tester', host = 'name2'}})

            assert.are.equal(2, #captured_requests)
            assert.are.equal('tester: I got nothing usable.', replied[1])
            local msgs = cjson.decode(captured_requests[2]).messages
            assert.is_nil(msgs[4].content:find('nameless'))
        end)

        it('nudges a fenced script handed over as text, never ships Lua source', function()
            -- The prompt no longer shows a fence, but a model can still copy
            -- one. Running nothing and shipping Lua to the channel is the bug.
            canned = {'sure:\n```lua\nprint("hi")\n```', 'Bergen is 14 C.'}
            pump_invoke(context, 'laiko: weather bergen', {source = {nick = 'tester', host = 'fence1'}})

            assert.are.equal(2, #captured_requests)
            assert.are.equal(1, #replied)
            assert.are.equal('tester: Bergen is 14 C.', replied[1])
            assert.is_nil(replied[1]:find('```', 1, true))
        end)

        it('answers a gated second script run with a cooldown line, not silence', function()
            canned = {{tool_calls = lua_call('print("first")')}, 'first done'}
            pump_invoke(context, 'laiko: first lookup', {source = {nick = 'tester', host = 'gater'}})
            assert.are.equal(1, #replied)

            -- Inside the window the sandbox never starts, but the user who
            -- named the bot hears why.
            canned = {{tool_calls = lua_call('print("gated-probe")')}}
            pump_invoke(context, 'laiko: weather now', {source = {nick = 'tester', host = 'gater'}})

            assert.are.equal(2, #replied)
            assert.match('try again', replied[2])
            assert.is_nil(replied[2]:find('gated-probe', 1, true))
        end)

        it('offers the tool only where the bot may act', function()
            mock_bot.config.codemode = {enabled = true, channels = {'#test'}}
            canned = {}
            context:invoke('laiko: hi', {source = {nick = 'tester', mask = 'a@h'}})
            canned = {}
            context:invoke('laiko: hi', {source = {nick = 'tester', mask = 'a@h'}, dest = '#locked'})

            -- The request and the system prompt must agree: a locked channel
            -- gets neither the tool nor the instructions to use it.
            local open = cjson.decode(captured_requests[1])
            local locked = cjson.decode(captured_requests[2])
            assert.is_table(open.tools)
            assert.matches('tool%("weather', open.messages[1].content)
            assert.is_nil(locked.tools)
            assert.is_nil(locked.messages[1].content:find('tool%("weather'))

            -- And a fence in a locked channel stays prose: the model was never
            -- told to act there, so nothing of the sort should run.
            canned = {'```lua\nprint("nope")\n```'}
            pump_invoke(context, 'laiko: show me code', {source = {nick = 'lockfan', host = 'lock2'}, dest = '#locked'})
            assert.are.equal(3, #captured_requests)
            assert.match('nope', replied[#replied])
        end)

        it('gates every IRC channel prefix, not just #', function()
            -- IRC channels can wear &, ! and + as well as #. A locked prefix
            -- must behave exactly like a locked #: no tool, no instructions.
            mock_bot.config.codemode = {enabled = true, channels = {'&test'}}
            context:invoke('laiko: hi', {source = {nick = 'tester', mask = 'a@h'}, dest = '&test'})
            context:invoke('laiko: hi', {source = {nick = 'tester', mask = 'a@h'}, dest = '&locked'})

            local open = cjson.decode(captured_requests[1])
            local ampersand = cjson.decode(captured_requests[2])
            assert.is_table(open.tools)
            assert.is_nil(ampersand.tools)
            assert.is_nil(ampersand.messages[1].content:find('tool%("weather'))

            -- The ! and + prefixes take the same path.
            mock_bot.config.codemode = {enabled = true, channels = {'#test'}}
            context:invoke('laiko: hi', {source = {nick = 'tester', mask = 'a@h'}, dest = '!test'})
            assert.is_nil(cjson.decode(captured_requests[3]).tools)
            context:invoke('laiko: hi', {source = {nick = 'tester', mask = 'a@h'}, dest = '+test'})
            assert.is_nil(cjson.decode(captured_requests[4]).tools)

            -- A bare destination (a DM) is not gated.
            mock_bot.config.codemode = {enabled = true, channels = {'#test'}}
            context:invoke('laiko: hi', {source = {nick = 'tester', mask = 'a@h'}, dest = 'someone'})
            assert.is_table(cjson.decode(captured_requests[5]).tools)
        end)

        it('mirrors the core chain: a channel module owns its override', function()
            -- The core resolves every module's pattern with the same rule
            -- chain — default %p, the global commandPattern, the channel
            -- commandPattern, then the channel's modulePatterns override —
            -- so a line the override claims belongs to the other module.
            mock_bot.config.channels = {
                ['#chan'] = { modulePatterns = { thing = '#' } },
            }
            mock_bot.events = { PRIVMSG = {
                thing = {['^%pthing(.+)'] = function() end},
                laiko = {['.*'] = function() end},
            } }
            context = module_helper.context('laiko', mock_bot)

            context:invoke('laiko: #thing x', { source = { nick = 'tester', mask = 'a@h' }, dest = '#chan' })
            assert.are.equal(0, #captured_requests)   -- 'thing' owns the line

            -- A line the override does not claim is still chat.
            canned = {'Hello from AI!'}
            context:invoke('laiko: hi there', { source = { nick = 'tester', mask = 'a@h' }, dest = '#chan' })
            assert.are.equal(1, #captured_requests)
        end)

        it('counts a first-contact reset against the session cap', function()
            -- MAX_SESSIONS is the store's whole budget. Every reset that lands
            -- on a nick that never chatted used to be invisible to the count,
            -- so the cap could drift by one slot per such nick.
            local cap = 128
            for i = 1, cap do
                context:invoke('laiko: new', {source = {nick = 'nick' .. i, mask = 'm' .. i}})
            end
            -- One more conversation now forces eviction of the oldest.
            -- The reset lines only seeded the store; the cap check happens when
            -- the next conversation registers.
            assert.are.equal(cap, mock_bot.laiko.count())
            canned = {}
            pump_invoke(context, 'laiko: hi', {source = {nick = 'newcomer', mask = 'fresh'}})
            assert.are.equal(cap, mock_bot.laiko.count())
            assert.is_nil(mock_bot.laiko.tail(mock_bot.laiko.key('nick1', '#test'), 5))
            assert.is_not.is_nil(mock_bot.laiko.tail(mock_bot.laiko.key('newcomer', '#test'), 5))
        end)

        it('refuses to act when the model calls the tool in a locked channel', function()
            mock_bot.config.codemode = {enabled = true, channels = {'#test'}}
            canned = {{tool_calls = lua_call('print("nope")')}}
            pump_invoke(context, 'laiko: weather', {source = {nick = 'tester', host = 'lock1'}, dest = '#locked'})

            assert.are.equal(1, #captured_requests)
            assert.are.equal(1, #replied)
            assert.match('not enabled here', replied[1])
            assert.is_nil(replied[1]:find('nope', 1, true))
        end)

        it('ignores command lines entirely — no command reaches the sandbox', function()
            -- No command path exists: an addressed command line is nobody's
            -- chat and nobody's act trigger. Nothing runs, nothing is asked.
            canned = {}
            context:invoke('laiko: !anything at all', {source = {nick = 'tester', host = 'h3'}})
            context:invoke('!code still a command', {source = {nick = 'tester', host = 'h3'}})

            assert.are.equal(0, #replied)
            assert.are.equal(0, #captured_requests)
        end)

        it('prune never deletes the live session after a mask change', function()
            -- A mask change used to stack a second order entry while the old
            -- entry stayed mid-table: draining the table popped the stale
            -- entry and deleted the live conversation.
            context:invoke('hi', {source = {nick = 'f1', mask = 'f@h'}})
            context:invoke('laiko: hello from holder a', {source = {nick = 'tester', mask = 'a@h1'}})
            for i = 2, 126 do
                context:invoke('hi', {source = {nick = 'f' .. i, mask = 'f@h'}})
            end

            -- Mask change rebuilds tester's session: the live entry sits at
            -- the young end; a duplicate order entry must not exist behind it.
            context:invoke('laiko: hello from holder b', {source = {nick = 'tester', mask = 'b@h2'}})

            -- Drain just enough that a stale duplicate would be popped.
            for i = 127, 132 do
                context:invoke('hi', {source = {nick = 'f' .. i, mask = 'f@h'}})
            end

            -- Holder b is still live: the payload carries the prior exchange.
            context:invoke('laiko: still me', {source = {nick = 'tester', mask = 'b@h2'}})
            local payload = cjson.decode(captured_requests[#captured_requests])
            local saw_history = false
            for _, m in ipairs(payload.messages) do
                if m.role == 'assistant' then saw_history = true end
            end
            assert.True(saw_history)
        end)


        it('starts a fresh session when the nick mask changes', function()
            context:invoke('laiko: remember the secret', {source = {nick = 'tester', mask = 'a@h1'}})

            -- New holder of the same nick: system prompt + own line only,
            -- none of the previous holder's conversation rides along.
            context:invoke('laiko: what did I ask', {source = {nick = 'tester', mask = 'b@h2'}})
            local payload = cjson.decode(captured_requests[2])
            assert.are.equal(3, #payload.messages)
            assert.match('what did I ask', payload.messages[2].content)
        end)
    end)

    describe('with codemode off (default config)', function()
        it('ships fenced model text as ordinary text: nothing runs, nothing is offered', function()
            canned = {'```lua\nprint("never ran")\n```'}
            context:invoke('laiko: print this', {source = {nick = 'tester'}})
            local payload = cjson.decode(captured_requests[1])

            assert.is_nil(payload.tools)
            assert.are.equal(1, #replied)
            assert.match('never ran', replied[1])
        end)

        it('offers the tool and the lookup catalog only when enabled', function()
            -- no section here: plain persona prompt, no toolbelt at all
            context:invoke('laiko: hi', {nick = 'tester'})
            local off = cjson.decode(captured_requests[1])
            assert.is_nil(off.tools)
            assert.is_nil(off.messages[1].content:find('tool%("weather'))

            mock_bot.config.codemode = {enabled = true}
            canned = {}
            local before = #replied
            pump_invoke(context, 'laiko: hi', {source = {nick = 'other', mask = 'o@h'}})
            local on = cjson.decode(captured_requests[2])
            -- Check the tool-carrying entry against the shape the server
            -- accepts: the live llama.cpp server answers HTTP 400 when an
            -- entry is a list that wraps the tool instead of the tool itself.
            assert.are.equal(1, #on.tools)
            assert.are.equal('function', on.tools[1].type)
            assert.are.equal('lua', on.tools[1]['function'].name)
            assert.are.equal('object', on.tools[1]['function'].parameters.type)
            assert.match('weather', on.messages[1].content)
            -- The turn must still end in a reply. An error raised inside the
            -- handler coroutine is swallowed, so waiting for the reply is what
            -- makes this test able to fail at all.
            assert.are.equal(1, #replied - before)
        end)
    end)

    describe('tool markup written into a text reply', function()
        local LEAK = 'tool<|content_invoke_tool_json|>{"name":"godpris","args":{"query":"rtx 5090"}}'

        it('discards a markup reply and asks once for a usable one', function()
            canned = { LEAK, 'no gpu price feed here, only stock quotes' }
            pump_invoke(context, 'laiko: what is a 5090?', {nick = 'tester'})

            assert.are.equal(2, #captured_requests)
            assert.are.equal(1, #replied)
            assert.match('only stock quotes', replied[1])
            assert.is_nil(replied[1]:find('<|', 1, true))

            -- The nudge shows the model what it got wrong. No tool was
            -- offered in this request, so the nudge names plain text only.
            local second = cjson.decode(captured_requests[2]).messages
            assert.are.equal(5, #second)
            assert.are.equal('assistant', second[3].role)
            assert.is_not_nil(second[3].content:find('godpris', 1, true))
            assert.are.equal('user', second[4].role)
            assert.match('plain text', second[4].content)
            assert.is_nil(second[4].content:find('`lua` tool', 1, true))
            assert.are.equal('system', second[5].role)
            assert.match('Current time:', second[5].content)
        end)

        it('names the tool in the nudge when the request offered it', function()
            mock_bot.config.codemode = {enabled = true}
            canned = { LEAK, 'no gpu price feed here, only stock quotes' }
            pump_invoke(context, 'laiko: what is a 5090?', {nick = 'tester'})

            assert.are.equal(2, #captured_requests)
            local second = cjson.decode(captured_requests[2]).messages
            local nudge = second[4]
            assert.are.equal('user', nudge.role)
            assert.is_not_nil(nudge.content:find('`lua` tool', 1, true))
        end)

        it('nudges without naming a tool the request did not offer', function()
            -- In a locked channel the model was never offered the lua tool.
            -- A reply written as tool markup must be nudged to plain text,
            -- not toward a tool that does not exist in that request.
            mock_bot.config.codemode = {enabled = true, channels = {'#test'}}
            canned = { LEAK, 'a clean plain-text answer' }
            pump_invoke(context, 'laiko: what is a 5090?',
                {source = {nick = 'tester', mask = 'a@h'}, dest = '#locked'})

            assert.are.equal(2, #captured_requests)
            assert.are.equal('tester: a clean plain-text answer', replied[1])

            -- The nudge rides in the second request, after the junk reply.
            local second = cjson.decode(captured_requests[2]).messages
            local nudge = nil
            for _, m in ipairs(second) do
                if m.role == 'user' and m.content:find('plain text', 1, true) then
                    nudge = m
                end
            end
            assert.is_not_nil(nudge)
            assert.match('plain text', nudge.content)
            assert.is_nil(nudge.content:find('`lua` tool', 1, true))
        end)

        it('sends the honest fallback for a reply of only control bytes', function()
            -- A line that carries nothing a backend may show must not reach
            -- the channel: the last net replies with the honest line instead.
            canned = {{content = '\1'}}
            pump_invoke(context, 'laiko: probe', {source = {nick = 'tester', mask = 'a@h'}})

            assert.are.equal(1, #replied)
            assert.match('Local AI returned a reply I could not send.', replied[1])
        end)

        it('says the honest line when the nudge also leaks, and remembers nothing', function()
            canned = { LEAK, LEAK }
            pump_invoke(context, 'laiko: what is a 5090?', {nick = 'tester'})

            assert.are.equal(2, #captured_requests)
            assert.are.equal(1, #replied)
            assert.match('instead of an answer', replied[1])
            assert.is_nil(replied[1]:find('<|', 1, true))

            -- A discarded reply never enters the rolling conversation.
            local mem = mock_bot.laiko.tail(mock_bot.laiko.key('tester', '#test'), 10)
            assert.are.equal(1, #mem)
            assert.are.equal('user', mem[1].role)
        end)
    end)
end)
