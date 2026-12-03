-- Framing between the host broker and sandbox.lua: one frame per line,
-- every frame carries the per-run token. This module is pure data: it does
-- no IO and knows no JSON beyond passing raw strings through, so it is
-- unit-testable on its own and shareable with sandbox.lua.
--
-- Child -> host:  #S <tok>                          run started (compiled)
--                 #C <id> <tok> <raw>               tool call
--                 #O <tok>                          raw output block follows
--                 #E <tok> <raw>                    end, then the child exits
-- Host -> child:  #R <id> <tok> <raw>               tool result
--
-- The token never enters the sandboxed script's environment, so output
-- cannot forge frames unless sandbox.lua itself is broken or the token
-- leaked — both are kill-the-child situations, not recoverable states.

local M = {}

M.MAX_LINE = 8192      -- host caps each protocol line
M.MAX_OUTPUT = 16384   -- host caps the collected output block

function M.parse(line, token)
	if #line > M.MAX_LINE then
		return nil, 'frame too long'
	end
	local kind = line:sub(1, 2)
	if kind == '#S' then
		if line ~= '#S ' .. token then return nil, 'bad start frame' end
		return {t = 'S'}
	elseif kind == '#C' then
		local id, tok, raw = line:match('^#C (%d+) (%S+) (.+)$')
		if not id or tok ~= token then return nil, 'bad call frame' end
		return {t = 'C', id = tonumber(id), raw = raw}
	elseif kind == '#O' then
		if line ~= '#O ' .. token then return nil, 'bad output frame' end
		return {t = 'O'}
	elseif kind == '#E' then
		local tok, raw = line:match('^#E (%S+) (.+)$')
		if not tok or tok ~= token then return nil, 'bad end frame' end
		return {t = 'E', raw = raw}
	elseif kind == '#R' then
		local id, tok, raw = line:match('^#R (%d+) (%S+) (.+)$')
		if not id or tok ~= token then return nil, 'bad reply frame' end
		return {t = 'R', id = tonumber(id), raw = raw}
	end
	return nil, 'unknown frame'
end

function M.format(tok, f)
	if f.t == 'S' then return '#S ' .. tok end
	if f.t == 'O' then return '#O ' .. tok end
	if f.t == 'C' then return '#C ' .. f.id .. ' ' .. tok .. ' ' .. f.raw end
	if f.t == 'R' then return '#R ' .. f.id .. ' ' .. tok .. ' ' .. f.raw end
	if f.t == 'E' then return '#E ' .. tok .. ' ' .. f.raw end
	return nil, 'unknown frame type'
end

-- Host-side state machine. feed() takes one line and returns an event:
--   'start'            child compiled and started
--   {call=true,id,raw} a tool call awaits a reply from the host
--   'output-begin'     raw output lines follow
--   {output=true,text} one raw output line (also carries 'truncated')
--   {end=true,raw}     run finished; state becomes 'ended'
-- Returns nil + reason on any protocol violation.
function M.new_host(token)
	local st = {
		token = token,
		state = 'idle',
		outlen = 0,
		truncated = false,
	}

	-- The host calls this after writing the #R for the outstanding call:
	-- only then may the child legally send another frame.
	function st:answered()
		if self.state == 'await' then self.state = 'running' end
	end

	function st:feed(line)
		if self.state == 'await' then
			-- The child blocks until the host answers the outstanding call,
			-- so nothing legal can arrive here. Anything is a violation.
			return nil, 'line while awaiting tool reply'
		end
		if self.state == 'ended' then
			return nil, 'line after end frame'
		end
		local f, perr = M.parse(line, self.token)
		if f then
			if f.t == 'S' then
				if self.state ~= 'idle' then return nil, 'start frame out of order' end
				self.state = 'running'
				return 'start'
			end
			if f.t == 'C' then
				if self.state ~= 'running' then return nil, 'call frame out of order' end
				self.state = 'await'
				f.call = true
				return f
			end
			if f.t == 'O' then
				if self.state ~= 'running' then return nil, 'output frame out of order' end
				self.state = 'output'
				return 'output-begin'
			end
			if f.t == 'E' then
				if self.state ~= 'running' and self.state ~= 'output' then return nil, 'end frame out of order' end
				self.state = 'ended'
				f.fin = true
				return f
			end
			return nil, 'unexpected frame type'  -- #R is host->child only
		end
		-- Not a frame: raw output line, only legal inside the output block.
		if self.state == 'output' then
			if #line > M.MAX_LINE then
				return nil, 'output line too long'
			end
			if self.outlen < M.MAX_OUTPUT then
				local room = M.MAX_OUTPUT - self.outlen
				if #line > room then
					line = line:sub(1, room)
					self.truncated = true
				end
				self.outlen = self.outlen + #line + 1
				return {output = true, text = line}
			end
			self.truncated = true
			return {output = true, text = nil}
		end
		return nil, 'raw line outside output block: ' .. perr
	end

	return st
end

return M
