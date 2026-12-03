-- Trust-boundary filter for codemode output. Length is NOT this module's
-- job: ivar2 core splits long PRIVMSGs at the protocol limit and parks the
-- remainder in ivar2.more for !more (modules/more.lua), which every other
-- module relies on. The sanitizer only fixes what core cannot know:
--
--   * The text was written by a model that reads a prompt-injectable
--     channel. Strip the bytes a chat line must never carry: CTCP payloads
--     (\1 ... — /me, /VERSION, amplifiable NOTICE traffic), NUL, SOH, BEL,
--     reset (22), recolor (28), italic (29), underline (31).
--   * Normalize CR/CRLF to \n. irc.split counts bytes and ivar2:Send only
--     flattens newlines on the IRC socket; on other backends a raw \r would
--     ship inside the message body.
--   * \2 bold and \3 color pass through, like every other module (stonks
--     colors via util.color). Color parameters are capped at 5 digit/comma
--     characters so a digit flood cannot waste bandwidth.
--   * Formatting is force-closed at the end of the output, so a model that
--     opens bold/color and never closes it cannot bleed styling into the
--     next bot message. A split cutting through an open region mid-output
--     behaves exactly like it does for every other colored module message.
--
-- Returns one cleaned string (or nil if there is nothing to say).

local M = {}

-- Raw NUL inside a character class breaks patterns, so the scan is a byte
-- loop with this lookup table instead of a gsub.
local STRIPSET = {}
for _, b in ipairs({0, 1, 7, 22, 28, 29, 31}) do STRIPSET[b] = true end

-- Append the closers the text left open. Bold toggles on \2; color opens on
-- \3 + digits and closes on a bare \3 (that is how clients read it too).
local function close_formats(s)
	local bold_open = false
	local color_open = false
	local i, n = 1, #s
	while i <= n do
		local c = s:byte(i)
		if c == 2 then
			bold_open = not bold_open
		elseif c == 3 then
			if s:sub(i + 1, i + 1):match('%d') then
				color_open = true
			else
				color_open = false
			end
		end
		i = i + 1
	end
	if bold_open then s = s .. '\2' end
	if color_open then s = s .. '\3' end
	return s
end
-- Cut a string at a UTF-8 boundary: a cut inside a multi-byte sequence leaves
-- an invalid byte at the end, and every backend reads that as damage. Walk the
-- cut back past continuation bytes, so the result always ends on the end of a
-- whole character.
function M.cut_at_boundary(text, max_len)
	if #text <= max_len then return text end
	local cut = max_len
	while cut > 0 and text:byte(cut + 1) and text:byte(cut + 1) >= 0x80
		and text:byte(cut + 1) < 0xC0 do
		cut = cut - 1
	end
	return text:sub(1, cut)
end

-- Chat-template special tokens: a tool-call tuned model can emit its
-- template's native tool-call wire format (<|...|>) as ordinary text. Those
-- characters are printable, so nothing else here would stop them.
--
-- looks_like_wire is the real defence: the caller discards such a reply and
-- asks the model for a usable one. The gsub below is the net that catches
-- what the detector misses, so wire format can never leave this module.
local SPECIAL_TOKEN = '<|.-|>'

-- Multi-line XML blocks some templates emit instead of special tokens.
-- The inner class spans newlines, so a whole block goes as one match.
local TOOL_CALL_BLOCK = '<tool_call>[%s%S]-</tool_call>'
local TOOL_CALL_OPEN = '<tool_call>'
local TOOL_CALL_CLOSE = '</tool_call>'

-- True when text carries template token syntax.
function M.looks_like_wire(text)
	if type(text) ~= 'string' then return false end
	return text:find(SPECIAL_TOKEN) ~= nil
		or text:find(TOOL_CALL_OPEN) ~= nil
end

-- True when a text reply is really a script handover: a fenced block, the way
-- older prompts taught models to offer code. Nothing runs a fence any more, so
-- shipping one would put Lua source in front of the user. Only the caller
-- knows whether a real tool call was available, so it decides the policy.
function M.looks_like_code(text)
	if type(text) ~= 'string' then return false end
	return text:find('```', 1, true) ~= nil
end

function M.sanitize(text)
	if type(text) ~= 'string' then return nil end
	-- CR/CRLF become \n, so a script cannot forge CRLF on any backend and
	-- every backend sees one newline style (irc.split counts bytes, IRC's
	-- Send flattens \n to spaces; Matrix/Slack keep real line breaks).
	text = text:gsub('\r\n', '\n'):gsub('\r', '\n')
	-- CTCP payloads: everything from a \1 to end of run is command noise.
	text = text:gsub('\1[^\1\n]*\1?', '')
	-- Template token syntax and XML tool blocks, if any survived the
	-- caller's check.
	text = text:gsub(TOOL_CALL_BLOCK, '')
	text = text:gsub(TOOL_CALL_OPEN, '')
	text = text:gsub(TOOL_CALL_CLOSE, '')
	text = text:gsub(SPECIAL_TOKEN, '')
	-- Cap color parameter runs (\3 + up to 5 of [0-9,]).
	text = text:gsub('\3[%d,]+', function(m)
		local params = m:sub(2)
		if #params > 5 then params = params:sub(1, 5) end
		return '\3' .. params
	end)
	-- Strip the always-dangerous byte set by scan.
	local out = {}
	local dirty = false
	for i = 1, #text do
		local c = text:byte(i)
		if STRIPSET[c] then
			dirty = true
		else
			out[#out + 1] = text:sub(i, i)
		end
	end
	if dirty then text = table.concat(out) end
	-- Trim, but keep interior newlines: backends and irc.split handle them
	-- the same way they handle every other module's output.
	text = text:match('^%s*(.-)%s*$')
	if text == '' then return nil end
	return close_formats(text)
end
-- Text as the model should see it. Script output goes back into the prompt as
-- a tool result, so it must carry no control bytes and no template tokens:
-- wire format shown to a tool-tuned model teaches it to leak that format, and
-- a stray \1 only confuses it. Newlines survive; this is model input, not a
-- chat line.
function M.model_text(text, max_len)
	if type(text) ~= 'string' then return '' end
	text = text:gsub('[\1-\9\11-\31\127]', '\n')
	text = text:gsub(TOOL_CALL_BLOCK, '')
	text = text:gsub(TOOL_CALL_OPEN, '')
	text = text:gsub(TOOL_CALL_CLOSE, '')
	text = text:gsub(SPECIAL_TOKEN, '')
	text = text:match('^%s*(.-)%s*$')
	max_len = max_len or 4000
	if #text > max_len then text = M.cut_at_boundary(text, max_len) .. '\n(output cut)' end
	return text
end

-- Error text as the model and the channel should see it: the Lua message,
-- without the traceback tail or host paths. Same shape tuse shows its model.
function M.clean_error(err, max_len)
	if err == nil then return 'script failed' end
	local s = tostring(err)
	-- Error text is whatever the script's error() carried, so it is
	-- attacker-shaped: no control byte may survive, whatever follows.
	s = s:gsub('[%c]', ' ')
	s = s:gsub(TOOL_CALL_BLOCK, '')
	s = s:gsub(TOOL_CALL_OPEN, '')
	s = s:gsub(TOOL_CALL_CLOSE, '')
	s = s:gsub(SPECIAL_TOKEN, '')
	s = s:gsub('stack traceback:.-$', '')
	s = s:gsub('stack traceback:.*', '')          -- single line form
	s = s:gsub('%%S*sandbox%%.lua:%%d+: in function [^\n]*\n?', '')
	s = s:gsub('[^%s:]+%.lua:(%d+:)', 'lua:%1')   -- any host path -> :NN:
	s = s:gsub('%s+$', ''):gsub('^%s+', ''):gsub('%s%s+', ' ')
	if #s == 0 then s = 'script failed' end
	max_len = max_len or 400
	if #s > max_len then s = M.cut_at_boundary(s, max_len) end
	return s
end

return M
