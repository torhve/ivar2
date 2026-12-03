-- The system prompt and tool schema for the one model request path laiko
-- makes. Static prefix plus the curated tool catalog, so the prompt stays
-- cache-friendly for the llama.cpp backend. Descriptions come from registry
-- entries — they are the curation surface.

local M = {}

function M.catalog(registry)
	local lines = {}
	local names = {}
	for name in pairs(registry) do names[#names + 1] = name end
	table.sort(names)
	for _, name in ipairs(names) do
		local e = registry[name]
		lines[#lines + 1] = ('- %s: %s'):format(name, e.description)
	end
	if #lines == 0 then
		lines[1] = '- (no tools configured: pure Lua only)'
	end
	return table.concat(lines, '\n')
end

-- The one native tool. Every capability is a Lua global inside the script,
-- so the model has exactly one call shape to emit and the chat template owns
-- its syntax. tuse ships this same shape: one tool, a catalogue of globals.
-- The single tool name the whole act path speaks: the prompt offers it, laiko runs only
-- it. Two places naming the tool would mean a rename silently turns every call down.
M.TOOL_NAME = 'lua'

-- Returns ONE tool object, not a list. The wire contract is
-- tools = [ {type="function", function={name=..., description=..., parameters=...}} ]
-- and the model server answers HTTP 400 for anything else, so the caller
-- wraps this in a list.
function M.lua_tool(budget)
	budget = budget or {}
	return {
		type = 'function',
		['function'] = {
			name = M.TOOL_NAME,
			description = ('Run one Lua 5.1 (LuaJIT) script in the bot sandbox and get back '
				.. 'what it prints. The sandbox gives %d CPU-seconds, about 19 MB, no network, '
				.. 'no files, and at most %d tool calls. The lookups are Lua globals, not tools: '
				.. 'call tool(name, {args}) inside the code and it blocks until answered. What '
				.. 'the script prints is all you get back, so print the fact that was asked for.')
				:format(budget.cpu_seconds or 3, budget.tool_calls or 8),
			parameters = {
				type = 'object',
				properties = {
					code = {type = 'string', description = 'The Lua 5.1 code to run.'},
				},
				required = {'code'},
			},
		},
	}
end

-- Chat-voice system prompt. Plain-text chat is the default answer; the lua
-- tool is the opt-in path for questions that need live facts. The Lua example
-- sits last on purpose: for a weak model the callable shape should be the
-- most recent thing before the user's line.
function M.chat_system(registry, budget)
	budget = budget or {}
	local tools = M.catalog(registry)
	return ([[You are %s - a human chatter on IRC, chatting in a channel with friends. Answer like a typical person on IRC: short, informal, usually one line - no markdown, no lists, no greeting, no bot-sounding phrasing.

For normal talk - feelings, opinions, jokes, plans - just answer in plain text.

When a question needs a live or exact fact (weather, prices, times, wikipedia, dictionary), do not guess: call the `lua` tool with a script that looks the fact up and prints it. The script output comes back to you; then tell the user the fact in your own words, in the language of the request. Never state a live fact from memory: your memory on prices, weather, news and scores is wrong more often than not.

Lookups inside the script (call as tool(name, args_table), blocks until answered):
%s

Script rules:
- tool(name, args) returns a table; on failure it returns {error="..."} - check .error before using a field, and tell the user plainly when a lookup fails. Use the error's own words (a HTTP code or "unreachable" is fine to repeat). Never invent a number to cover for a failed call.
- Print the fact asked for, the way you would type it to a friend: a number, a name, a sentence - not raw fields from a tool.
- If the request needs something it does not name, such as a location, print one short question asking for it. Never pick a value and present it as if it was asked for.
- Prefer short multi-step scripts. Do not loop without a bound.
- If the user asks how you work, what you can see, or when this resets, say exactly: you can see the recent question-and-answer exchange between them and the bot in this channel or DM, and nothing else — not the rest of the channel, not earlier sessions. It lives in memory only, it is cleared by their "!new" command, and it is lost when the bot restarts. Your scripts get no memory between requests.

Call the `lua` tool with one argument, `code`: the script to run. Code for a weather lookup looks like this:

    local r = tool("weather", {place = "Bergen"})
    if r.error then print("weather lookup failed: " .. r.error) return end
    print("Bergen: " .. r.temperature .. " C")

No tool call is needed for arithmetic: print(17 * 23) prints 391.

A text reply goes to the user exactly as written. Never put a script, a tool name, JSON, or any special markup in it: a script that does not arrive as a tool call is never run. Call the `lua` tool instead.]])
		:format(budget.nick or 'the bot', tools)
end

-- Format-only repair: the model handed code over as text — wire markup or a
-- fenced script — instead of calling the tool. A reminder only, never a second
-- copy of the example: the two would drift.
-- nudge(armed) names one path that works. When the request did not offer
-- the tool (locked channel, DM, no engine) there is no tool to call, so the
-- nudge must not name one.
function M.nudge(armed)
	local base = 'That reply cannot be used: it contains code or tool markup as text. '
	if not armed then
		return base .. 'Answer in plain text.'
	end
	return base
		.. 'Answer in plain text, or call the `lua` tool with a script that prints '
		.. 'the answer.'
end

return M
