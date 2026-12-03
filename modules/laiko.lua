-- codemode is a library next to this module, not on the load path the bot or
-- the spec harness starts from.
package.path = "modules/?.lua;modules/?/init.lua;" .. package.path

local cqueues = require("cqueues")
local util = require("util")
local simplehttp = util.simplehttp
local json = util.json

-- reloadmodule laiko re-runs this file. Lua caches required modules for the
-- life of the process, so without the loop below a reload would run new laiko
-- code against the prompt, registry and config the process read at startup.
-- Those three files plus sanitize hold no live state, so reading them again is
-- safe. codemode.runner keeps its instance: it owns the SIGCHLD reaper and the
-- children a running turn waits on.
for _, name in ipairs({ "codemode.config", "codemode.prompt", "codemode.registry", "codemode.sanitize" }) do
	package.loaded[name] = nil
end

local configmod = require("codemode.config")
local promptmod = require("codemode.prompt")
local registrymod = require("codemode.registry")
local runnermod = require("codemode.runner")
local sanitize  = require("codemode.sanitize")

-- laiko is one voice on IRC. In a channel it answers only when addressed
-- ("laiko: ..." or "laiko, ..."); in DMs it answers everything, but only when
-- laiko_dm is on. It never answers a command line: that is another module's
-- business, and no command reaches the sandbox either way.
--
-- With a codemode config section (enabled = true) the same voice can act. Its
-- one model request carries a single tool, `lua`: the model calls it with a
-- Lua script, the bot runs that script in a sandbox, and what the script
-- printed comes back to the model as the tool result. The model then writes
-- the answer. A turn that needs no lookup is plain text. Without the section
-- (or with enabled = false) the tool is never offered: laiko is pure chat.
--
-- The engine lives in modules/codemode/ (sandbox runner, frame protocol,
-- curated registry, sanitizer). This module is the only user-facing module of
-- the pair; codemode has no entry point of its own.

local TOOL_NAME    = promptmod.TOOL_NAME  -- the loop runs only this tool (prompt owns the name)
local MAX_SCRIPT_BYTES = 16384            -- one script, as the model wrote it
local TOOL_CALL_BUDGET = runnermod.tool_budget
local MAX_TOOL_RESULT  = 4000             -- printed output handed back to the model
local MAX_MEMORY       = 2000             -- one remembered line
local ELLIPSIS         = "…"
local MAX_KEEP     = 8   -- messages kept per session: system prompt + 7 recent (3-4 turns)
local MAX_SESSIONS = 128 -- distinct conversations kept before the oldest goes
local MAX_RETRIES  = 4
local BASE_DELAY   = 2
local HTTP_TIMEOUT_MS = 60000
local SCRIPT_GATE_SECONDS = 15  -- one batch of script runs per host per window

-- The clock. The model gets today's date and time on every request, never
-- frozen in the session's system prompt: a conversation can live for hours,
-- and a frozen line would go stale. The line travels only in the request —
-- it is never recorded into the session store.
local function now_line()
	return 'Current time: ' .. os.date('%Y-%m-%d %H:%M') .. ' (host time).'
end

-- Persona for a bot that cannot act: the chat-only voice, no toolbelt.
local SYSTEM_PROMPT = "You are %s, a human chatter on IRC, chatting in a channel "
	.. "with friends. Answer like a typical person on IRC: short, informal, one "
	.. "line only — no markdown, no lists, no greeting, no bot-sounding phrasing. "
	.. "Reply in the language the request is written in. You have no tools "
	.. "configured: never claim to look anything up, and never invent a number. "
	.. "Your memory of a conversation is only the last few lines, and it is lost "
	.. "on restart or when the person says %snew."

-- ---------------------------------------------------------------------------
-- codemode section (sandbox and tool policy), and the lookup registry

local registry_cache
local function get_tools()
	if not registry_cache then
		registry_cache = registrymod.build({
			http = simplehttp,
			yfinance_api_key = ivar2.config.yfinanceApiKey,
		})
	end
	return registry_cache
end

local legacy_warned
local function engine_conf()
	local conf, err = configmod.read(ivar2.config)
	if not conf then
		legacy_warned = false   -- warn again if a fixed config comes back
		return nil, err
	end
	if conf.legacy_keys and not legacy_warned then
		legacy_warned = true
		ivar2:Log("warn", "codemode: %s ignored (the act path uses laiko_api_url, "
			.. "laiko_api_key, laiko_model)", table.concat(conf.legacy_keys, ", "))
	end
	return conf
end

-- Wall clock for one turn. Rounds are capped by max_rounds, but a round can
-- spend a whole model timeout on the request plus sandbox time, so the cap
-- alone allows minutes. The turn carries a deadline and stops with the
-- exhaustion line once it passes.
local function turn_timeout()
	local conf = engine_conf()
	return (conf and conf.turn_timeout) or 120
end

-- ---------------------------------------------------------------------------
-- sessions

local sessions = {}
local session_order = {}        -- keys, oldest first; pruned at MAX_SESSIONS
local session_masks = {}        -- owner mask per session key; kept out of the array
                                -- so cjson still encodes a session as an array
local session_count = 0

-- A session key is '<nick>:<destination>', and an IRC nick cannot contain a
-- colon, so the first colon is the split. The destination is needed to decide
-- whether this conversation may act, and the store only ever holds the key.
local function key_destination(key)
	local key = tostring(key)
	local sep = key:find(':', 1, true)
	return sep and key:sub(sep + 1) or ''
end

-- Is this destination a channel? IRC channels wear '#', but '&', '!' and '+'
-- are valid channel prefixes too, so anything beyond a nick or an empty
-- string counts. A DM is a bare destination (the bot's own nick or a user
-- name); a channel destination has a prefix.
local function channel_prefix(destination)
	if destination == '' then return nil end
	local first = destination:sub(1, 1)
	if first == '#' or first == '&' or first == '!' or first == '+' then return first end
	return nil
end

-- The one decision about whether a conversation may reach the sandbox. The
-- system prompt, the request and the reply checks must all agree with it. A
-- session opened with the act prompt where the tool is withheld leaves the
-- model holding instructions to call a tool that is not there: it invents the
-- call, or writes the script as text, and that text goes to the channel.
local function may_act(destination)
	local conf = engine_conf()
	if not conf then return false end
	-- Only channels are gated. A DM has no listed destination.
	if not channel_prefix(destination) then return true end
	return configmod.channel_allowed(conf, destination)
end

-- The toolbelt is chosen once, when the conversation starts: mid-conversation
-- prompt swaps confuse a model more than they help. The choice follows the
-- same decision the request makes, so the model is never told to act where it
-- cannot.
local function new_session(destination)
	if may_act(destination) then
		return {{ role = "system",
			content = promptmod.chat_system(get_tools(), {tool_calls = TOOL_CALL_BUDGET,
				nick = ivar2.config.nick}) }}
	end
	return {{ role = "system",
		content = SYSTEM_PROMPT:format(ivar2.config.nick or "laiko",
			ivar2.config.prefix or "!") }}
end

local function session_key(nick, destination)
	return nick .. ":" .. tostring(destination or "")
end

-- One place owns the store bookkeeping: the entry, the owner mask, the order
-- list, the count and the eviction. Counting anywhere else is how a reset
-- created a conversation that no slot accounted for.
local function register_session(key, session, mask)
	if not sessions[key] then
		session_count = session_count + 1
	end
	sessions[key] = session
	session_masks[key] = mask
	-- Drop any older order entry for this key: a stale entry behind a live one
	-- gets popped by eviction and deletes a conversation someone is having.
	for i = #session_order, 1, -1 do
		if session_order[i] == key then
			table.remove(session_order, i)
		end
	end
	session_order[#session_order + 1] = key
	while session_count > MAX_SESSIONS do
		local stale = table.remove(session_order, 1)
		if not stale then break end
		if sessions[stale] then
			sessions[stale] = nil
			session_masks[stale] = nil
			session_count = session_count - 1
		end
	end
end

-- A fresh holder of a nick gets a fresh conversation, silently. Nobody needs
-- to be told their predecessor's lines were dropped: the new nick takes over
-- the same slot, so the count does not move.
local function get_session(key, mask)
	local session = sessions[key]
	if session and mask and session_masks[key] ~= mask then
		session = nil
	end
	if not session then
		session = new_session(key_destination(key))
		register_session(key, session, mask)
	end
	return sessions[key]
end

local function reset_session(key, mask)
	register_session(key, new_session(key_destination(key)), mask)
end

local function trim_session(session)
	while #session > MAX_KEEP do
		table.remove(session, 2) -- drop oldest conversation line, keep the system prompt
	end
end

local function clip_memory(content)
	-- Do not end the line inside a UTF-8 sequence: a cut continuation byte is
	-- invalid input for every backend. The walk is shared with sanitize.
	return sanitize.cut_at_boundary(content, MAX_MEMORY) .. (#content > MAX_MEMORY and ELLIPSIS or '')
end

local function push_line(session, role, content)
	session[#session + 1] = {role = role, content = clip_memory(content)}
	trim_session(session)
end

local function record(key, role, content, mask)
	push_line(get_session(key, mask), role, content)
end

-- Copy of the conversation as it goes into a request. An empty array must
-- encode as [] and not {}: cjson turns an empty table into an object, and a
-- server rejects a message list whose last entry is an object instead of a
-- message.
local function snapshot(session)
	local out = {}
	for i = 1, #session do
		local m = session[i]
		if m.content and m.content ~= "" then
			out[i] = {role = m.role, content = m.content}
		end
	end
	return out
end

-- Shared API for other modules, and for the FIFO console, to read the live
-- conversation. tail hands out plain copies; append adds one line.
local api = {}

function api.key(nick, destination)
	return session_key(nick, destination)
end

-- Last n conversation lines, newest last, as {role=, content=} copies. The
-- system prompt is never handed out. nil when nothing has been said yet.
function api.tail(key, n)
	local session = sessions[key]
	if not session then return nil end
	local wanted = n or 10
	-- Collect the conversation lines, oldest first, then hand out the last n.
	local lines = {}
	local count = 0
	for i = 2, #session do
		local m = session[i]
		if m.content and m.content ~= "" then
			count = count + 1
			lines[count] = m
		end
	end
	if count == 0 then return nil end
	local first = count - wanted + 1
	if first < 1 then first = 1 end
	local out = {}
	for i = first, count do
		local m = lines[i]
		out[#out + 1] = {role = m.role, content = m.content}
	end
	return out
end

function api.append(key, role, content)
	if role ~= "user" and role ~= "assistant" then return end
	if type(content) ~= "string" or content == "" then return end
	push_line(get_session(key, session_masks[key]), role, content)
end

-- How many conversations the store holds. The FIFO console reads it to see
-- whether the cap is doing its job.
function api.count()
	return session_count
end

-- The reply helpers and the two loop entry points forward-declare each other,
-- and they must be locals, not globals: the core loads modules in a private
-- environment, so a module global would not be visible from a handler's
-- environment. A call to a name that is only a global here fails quietly
-- inside a runner callback, where the core's pcall hides the error and the
-- user waits forever.
local respond
local respond_note
local run_calls
local fetch_turn

-- ---------------------------------------------------------------------------
-- the act path

-- One batch of script runs per host per window. Later rounds of a turn that is
-- already running are not gated: that turn is bounded by codemode.max_rounds.
-- Silence on someone who named the bot is its own bug, so a gated user hears
-- why the bot is not answering.
local last_run = {}

local function host_of(source)
	local mask = source and source.mask or ''
	return mask:match("@(%S+)$") or mask
end

local function gate_open(source)
	local host = host_of(source)
	local now = os.time()
	local last = last_run[host]
	if last and now - last < SCRIPT_GATE_SECONDS then
		return false
	end
	last_run[host] = now
	return true
end

local function new_token()
	-- Per-run secret for the RPC frame and the private script filename. No
	-- process pid component: the runner prepends its own getpid() to the
	-- filename, and this value only has to be unique per run.
	return tostring(os.time()) .. "_" .. tostring(math.random(100000, 999999))
end

-- What one script run tells the model. Never the traceback tail, never stderr:
-- the model needs the failure class to decide what to do next, and the host
-- has nothing the model may see.
local function tool_result_text(status, res)
	if status == "timeout" then
		return "The sandbox ran out of time. Write a shorter script."
	elseif status == "violation" then
		return "The sandbox stopped the script: it broke the host protocol. Write a simpler script."
	elseif status ~= "done" then
		return "The sandbox stopped the script (" .. tostring(res.reason or status) .. "). Try a simpler script."
	elseif not res.ok then
		return "The script failed: " .. sanitize.clean_error(res.error)
	end
	local out = sanitize.model_text(res.output, MAX_TOOL_RESULT)
	if out == "" then
		return "The script ran and printed nothing. Print the answer, or answer in text."
	end
	if res.truncated then
		out = out .. "\n(the sandbox buffer cut the output)"
	end
	return out
end

local function stop_exhausted(self, source, destination, turn, why)
	-- The loop is over, but what a script proved is still true. Ship it rather
	-- than throw the work away. why is 'rounds' or 'time'; the line the user
	-- sees says honestly which one ran out.
	local reason = why == 'time' and 'ran out of time' or 'ran out of script rounds'
	if turn.last_output then
		local text = sanitize.sanitize(turn.last_output)
		if text then
			-- No marker here: the model reads this transcript and copies what
			-- it finds, and it has shipped a '[tool]' label to a channel.
			record(turn.skey, "assistant", text, source and source.mask)
			respond_note(self, source, destination, text, "note: " .. reason)
			return
		end
	end
	record(turn.skey, "assistant", "I " .. reason .. " before I had an answer.",
		source and source.mask)
	self:Reply(destination, source, "I " .. reason .. " before I had an answer.")
end

local function run_script(code, ctx, cb)
	runnermod.spawn({
		script = code,
		token = new_token(),
		registry = get_tools(),
		ctx = ctx,
		on_done = cb,
	})
end

-- Servers send `arguments` two ways: a JSON string (the OpenAI shape) or the
-- object itself. Both appear in the wild, so accept either and reject only a
-- call that truly carries no code. The name is checked first: it is the only
-- thing that marks a call as carrying Lua, so a call named anything else is a
-- format error, not a script, however its arguments look.
local function script_from_call(call)
	local func = call and call['function']
	if type(func) ~= 'table' or func.name ~= TOOL_NAME then
		return nil, ('only the %s tool runs code; this call was named %q'):format(
			TOOL_NAME, tostring(func and func.name))
	end
	local raw = func.arguments
	local decoded = raw
	if type(raw) == 'string' then
		local ok, parsed = pcall(json.decode, raw)
		decoded = ok and parsed
	end
	local code = type(decoded) == 'table' and decoded.code
	if type(code) ~= 'string' then return nil, 'the call carried no Lua code' end
	if #code > MAX_SCRIPT_BYTES then return nil, 'the script is too large' end
	return code
end

-- One batch of calls, run in the order the model sent them, then one follow-up
-- request. Every call gets a result: a tool call without its answer poisons
-- every later request for this conversation.
run_calls = function(self, source, destination, skey, messages, calls, turn)
	-- One acting round = one batch of script runs. This is the only place the
	-- counter moves, so max_rounds bounds what it counts: a turn that keeps
	-- asking for scripts spends one round per batch and stops here.
	turn.rounds = turn.rounds + 1

	local conf = engine_conf()
	local max_rounds = (conf and conf.max_rounds) or 3

	messages[#messages + 1] = {role = 'assistant', content = '', tool_calls = calls}
	local ctx = {nick = source.nick, channel = destination, time = os.time()}

	local i = 0
	local function next_call()
		if turn.deadline and os.time() >= turn.deadline then
			return stop_exhausted(self, source, destination, turn, 'time')
		end
		i = i + 1
		if i > #calls then
			-- The budget is spent on script batches. One round left means the
			-- batch just run was the last one allowed, so the follow-up request
			-- happens inside this round, not as a new one.
			if turn.rounds >= max_rounds then
				return stop_exhausted(self, source, destination, turn)
			end
			return fetch_turn(self, source, destination, skey, 1, messages, turn)
		end
		local call = calls[i]
		local function tool_result(content)
			messages[#messages + 1] = {role = 'tool', tool_call_id = call.id, name = TOOL_NAME,
				content = content}
		end
		local code, why = script_from_call(call)
		if not code then
			tool_result('The call was rejected: ' .. why)
			return next_call()
		end
		run_script(code, ctx, function(status, res)
			if status == 'done' and res.ok and (res.output or ''):match('%S') then
				turn.last_output = res.output
			end
			tool_result(tool_result_text(status, res))
			next_call()
		end)
	end
	next_call()
end

-- ---------------------------------------------------------------------------
-- chat path: one model request per turn, plus script rounds when the model asks
-- for them

-- Transport policy for the one model route. A missing response, 429 and 5xx
-- may pass on their own, so a retry is fair. Every other 4xx says the request
-- itself is wrong — a model name the server does not have, a body it refuses —
-- and a retry only spends backoff before the same refusal.
local function retryable_status(code)
	if not code then return true end
	return code == 429 or code >= 500
end

-- One line of the server's own explanation for the log. Error bodies can be
-- HTML or huge, so flatten, cap, and prefer the message field when JSON.
local function route_detail(data)
	if type(data) ~= 'string' or data == '' then return 'no body' end
	local ok, decoded = pcall(json.decode, data)
	local msg
	if ok and type(decoded) == 'table' then
		local err = decoded.error
		if type(err) == 'table' then msg = err.message elseif type(err) == 'string' then msg = err end
	end
	if type(msg) == 'string' and msg ~= '' then data = msg end
	data = data:gsub('[\1-\31\127]', ' ')
	if #data > 240 then data = data:sub(1, 240) end
	return data
end

-- Magic characters in a bot-supplied string. IRC nicks may contain [ ] ^ - \
-- ( ) ., all of which are magic in Lua patterns: escaped, a nick has to match
-- itself, and 'laiko[2]' addresses laiko[2] rather than opening a class.
local function pattern_quote(text)
	return (tostring(text):gsub('[%%%^%$%(%)%[%]%.%*%+%-%?{}]', '%%%1'))
end

-- The core decides whose line a message is by matching each module's pattern
-- against it, resolving the prefix the same way for every module: default
-- %p, the global commandPattern, the channel's commandPattern, then the
-- channel's per-module modulePatterns[moduleName] override. Laiko owns no
-- commands, so a line another module claims is not a chat line for the voice.
-- Without the registry in front of us (spec, minimal host), fall back to the
-- resolved prefix alone — the same chain, minus the other modules.
local function command_owned(destination, line)
	local channels = ivar2.config.channels
	local chan = (type(channels) == 'table' and destination) and channels[destination:lower()]

	local event_modules = ivar2.events and ivar2.events.PRIVMSG
	if not event_modules then
		-- No registry in front of us: same chain the core applies, minus the
		-- other modules. Laiko's own pattern is '.*' and carries no %p anchor,
		-- so the channel's modulePatterns.laiko would never apply to it.
		local npattern = ivar2.config.commandPattern or '%%p'
		if type(chan) == 'table' and type(chan.commandPattern) == 'string' then
			npattern = chan.commandPattern
		end
		if npattern == '%%p' then
			-- %p is any printable character; the configured prefix has to be
			-- matched as itself, so the character is quoted.
			npattern = pattern_quote((ivar2.config.prefix or '!'):sub(1, 1))
		elseif npattern:sub(1, 1) ~= '^' then
			npattern = '^' .. npattern
		end
		return line:match(npattern) ~= nil
	end

	for moduleName, handlers in pairs(event_modules) do
		if moduleName ~= 'laiko' and type(handlers) == 'table' then
			for pattern in pairs(handlers) do
				-- A numeric pattern dispatches the module for every line.
				if type(pattern) == 'number' then return true end
				if type(pattern) == 'string' then
					local npattern = ivar2.config.commandPattern or '%%p'
					if type(chan) == 'table' then
						npattern = chan.commandPattern or npattern
						if type(chan.modulePatterns) == 'table' then
							npattern = chan.modulePatterns[moduleName] or npattern
						end
					end
					-- The core substitutes ^%p with ^<npattern>; a pattern without
					-- the anchor is matched as-is, like the core does.
					if line:match(pattern:gsub('%^%%p', '%^' .. npattern)) then
						return true
					end
				end
			end
		end
	end
	return false
end

-- The last net: nothing reaches a channel with control bytes or template
-- tokens still in it, and nothing reaches it as nothing. Every reply leaves
-- through here, so the sanitize is unconditional — a caller can never
-- bypass it by forgetting to clean its own text.
respond = function(self, source, destination, text)
	local clean = sanitize.sanitize(text)
	if not clean then
		clean = "Local AI returned a reply I could not send."
	end
	self:Reply(destination, source, "%s", clean)
end

-- A reply with format arguments goes to the backend untouched: text always
-- rides as the one argument, so a reply can never be read as a format string.
-- The note rides as the second argument of the same reply.
respond_note = function(self, source, destination, text, note)
	local clean = sanitize.sanitize(text)
	if not clean then
		clean = "Local AI returned a reply I could not send."
	end
	self:Reply(destination, source, "%s\n%s", clean, note)
end

-- The send path is the last net: nothing reaches a channel with control bytes
-- or template tokens still in it, and nothing reaches it as nothing.
local function send_final(self, source, destination, skey, content, mask, note)
	local text = sanitize.sanitize(content)
	if not text then
		respond(self, source, destination, "Local AI returned a reply I could not send.")
		return
	end
	-- One transcript line, no marker: the model sees this history and imitates
	-- it, and a '[tool]' label in the history ends up in channel output.
	record(skey, "assistant", text, mask)
	if note then
		return respond_note(self, source, destination, text, note)
	end
	respond(self, source, destination, text)
end

-- A reply written as tool markup instead of an answer: discarded, never
-- remembered, and the model is told once what it did wrong. The rejected text
-- goes into the retry as cleaned text (never as raw wire format, which only
-- teaches the model that the format works), and the nudge names the one path
-- that does work.
local function nudge_once(self, source, destination, skey, attempt_count, messages, turn, rejected, armed)
	ivar2:Log("error", "laiko: model wrote tool markup into a text reply")
	local retry = {}
	for i = 1, #messages do retry[i] = messages[i] end
	retry[#retry + 1] = {role = "assistant", content = sanitize.model_text(rejected)}
	retry[#retry + 1] = {role = "user", content = promptmod.nudge(armed)}
	return fetch_turn(self, source, destination, skey, attempt_count + 1, retry, turn, true)
end

fetch_turn = function(self, source, destination, skey, attempt_count, messages, turn, nudged)
	turn = turn or {rounds = 0, skey = skey, deadline = os.time() + turn_timeout()}
	if turn.deadline and os.time() >= turn.deadline then
		-- The turn outlived its budget (a slow round, or a long backoff): stop
		-- with the exhaustion line rather than asking anything further.
		return stop_exhausted(self, source, destination, turn, 'time')
	end
	if nudged then turn.nudged = true end
	local msgs = messages or snapshot(get_session(skey, source and source.mask))
	-- Drop a stale time line if a replayed array carried one, then append a
	-- fresh one. Never stored; never persisted.
	for i = #msgs, 1, -1 do
		local m = msgs[i]
		if m.role == 'system' and m.content and m.content:sub(1, 13) == 'Current time:' then
			table.remove(msgs, i)
		end
	end
	msgs[#msgs + 1] = {role = 'system', content = now_line()}
	-- The same decision that chose this conversation's system prompt.
	local armed = may_act(destination)

	-- One voice, one route: this is the only model request the module makes.
	-- Thinking on at low effort, server default temperature and max tokens.
	local payload = {
		model = ivar2.config.laiko_model,
		messages = msgs,
		chat_template_kwargs = { enable_thinking = true, reasoning_effort = "low" },
	}
	-- Where the bot may not act, the tool is never offered: the model has
	-- nothing to call and can only talk.
	if armed then
		payload.tools = {promptmod.lua_tool({tool_calls = TOOL_CALL_BUDGET})}
	end

	local headers = {["Content-Type"] = "application/json"}
	if ivar2.config.laiko_api_key then
		headers.Authorization = "Bearer " .. ivar2.config.laiko_api_key
	end

	simplehttp({
		url = ivar2.config.laiko_api_url,
		method = "POST",
		data = json.encode(payload),
		headers = headers,
		timeout = HTTP_TIMEOUT_MS,
	}, function(data, url, response)
		local code = response and response.status_code
		if not data or (code and code ~= 200) then
			-- What the server said goes to the log, not the channel: it names
			-- models and routes, and the user cannot act on it.
			ivar2:Log('error', 'laiko: model route failed (HTTP %s): %s',
				tostring(code or 'no response'), route_detail(data))
			-- A body that never arrived is a fault of the route itself — a proxy
			-- or a server that drops the answer — not a refusal of the request.
			-- The status cannot be the reason to retry, because the status may be
			-- a healthy 200: it is the missing body that failed.
			local retryable = not data or retryable_status(code)
			if not retryable then
				respond(self, source, destination,
					'the model route refused the request (HTTP ' .. tostring(code) .. ')')
			elseif attempt_count < MAX_RETRIES then
				local delay = BASE_DELAY * (2 ^ (attempt_count - 1))
				local controller = cqueues.running()
				controller:wrap(function()
					cqueues.sleep(delay)
					fetch_turn(self, source, destination, skey, attempt_count + 1,
						messages, turn)
				end)
			else
				respond(self, source, destination, 'the model did not answer')
			end
			return
		end

		local ok, decoded = pcall(json.decode, data)
		local choice = ok and decoded and decoded.choices and decoded.choices[1]
		if not choice then
			respond(self, source, destination, "the model sent something I could not read")
			return
		end
		local message = choice.message
		local content = message and message.content

		-- A model that acts: run every call it sent, then ask once more.
		if message and message.tool_calls and #message.tool_calls > 0 then
			if not armed then
				-- The tool was not offered here (a locked channel), yet a model
				-- can still invent the call. Nothing runs, and the user hears why.
				respond(self, source, destination,
					"the lookup tool is not enabled here, so I did not run anything")
				return
			end
			-- The gate is checked when this turn starts acting. A later round of
			-- the same turn passes: that turn already spent its one slot and is
			-- bounded by codemode.max_rounds.
			if not turn.act_gated then
				if not gate_open(source) then
					respond(self, source, destination,
						"still busy with the last lookup here — try again in a few seconds")
					return
				end
				turn.act_gated = true
			end
			return run_calls(self, source, destination, skey, msgs,
				message.tool_calls, turn)
		end

		if type(content) ~= "string" or content == "" then
			-- Thinking text is never the answer: this model fills
			-- reasoning_content and leaves content empty when it runs out.
			respond(self, source, destination, "the model returned no text")
			return
		end

		if sanitize.looks_like_wire(content) or (armed and sanitize.looks_like_code(content)) then
			if turn.nudged then
				respond(self, source, destination,
					"the model wrote tool markup instead of an answer — ask again")
				return
			end
			return nudge_once(self, source, destination, skey, attempt_count,
				msgs, turn, content, armed)
		end

		if choice.finish_reason == "length" then
			-- Half an answer is still the model's own answer: ship it and say so.
			send_final(self, source, destination, skey, content, source and source.mask,
				"note: the model ran out of tokens")
			return
		end
		send_final(self, source, destination, skey, content, source and source.mask)
	end)
end

-- The session store is shared: other modules and the FIFO console read the live
-- conversation through it.
ivar2.laiko = api

-- ---------------------------------------------------------------------------
-- routing

-- The handler below answers nothing without a model route. Say so once at
-- load time: silence is otherwise indistinguishable from a dead bot, and a
-- route held only in process memory disappears on the next restart.
if not ivar2.config.laiko_api_url or not ivar2.config.laiko_model then
	ivar2:Log("warn", "laiko: no model route (set laiko_api_url and laiko_model) - answering nothing.")
end

return {
	PRIVMSG = {
		-- Every line reaches the handler; the checks below decide. A pattern
		-- cannot express "addressed and not a command" without reading the
		-- config prefix twice a line, and the cost of being wrong about a
		-- command line is another module's command going unanswered.
		[".*"] = function(self, source, destination, message)
			-- No identity, no answer: session_key concatenates nick, and a nil
			-- nick raises inside the handler. On IRC a malformed mask gets here;
			-- on Matrix the room-state cache can miss the user and leave nick nil.
			if not source or not source.nick then
				return
			end

			if not ivar2.config.laiko_api_url or not ivar2.config.laiko_model then
				return
			end

			local is_dm = destination
				and destination:lower() == (ivar2.config.nick or "laiko"):lower()
			-- DMs are opt-in: off means no model call, no session, no reply.
			if is_dm and not ivar2.config.laiko_dm then
				return
			end

			-- In a channel the bot answers only when named by its own nick:
			-- "ivar2: ..." or "ivar2, ..." on a bot called ivar2. The name is
			-- the configured nick, never the module name. A bare nick in the
			-- middle of a sentence is nobody's address, and an unaddressed
			-- sentence never costs a model call.
			local ask
			if is_dm then
				ask = message
			else
				local nick = pattern_quote(ivar2.config.nick or "laiko")
				ask = message:match("^" .. nick .. "%s*:%s*(.+)")
					or message:match("^" .. nick .. "%s*,%s*(.+)")
				if not ask then return end
			end

			-- A command line is another module's business. No command path reaches
			-- the sandbox: laiko has no command, and it does not chat over one.
			if command_owned(destination, message) or command_owned(destination, ask) then
				-- !new belongs to the core on a channel; in a DM nobody else
				-- sees the line, so laiko takes it.
				if is_dm and ask == "!new" then
					reset_session(session_key(source.nick, destination), source.mask)
					self:Reply(destination, source, "Context reset.")
				end
				return
			end

			-- An addressed "new" is laiko's own reset, on a channel or in a DM.
			if ask == "new" then
				reset_session(session_key(source.nick, destination), source.mask)
				self:Reply(destination, source, "Context reset.")
				return
			end

			local conf = engine_conf()
			local skey = session_key(source.nick, destination)
			get_session(skey, source.mask)   -- bind the owner mask before anything is asked
			record(skey, "user", ask, source and source.mask)
			fetch_turn(self, source, destination, skey, 1)
		end,
	},
}
