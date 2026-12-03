math.randomseed(tonumber(tostring(os.time()):reverse():sub(1, 9)) or 0)
local handler = function(self, source, destination, lua)
	local token = string.format('%08x', math.random(0, 0x7fffffff))
	local inputFile = os.tmpname()
	local outputFile = os.tmpname()

	-- emulate the interepter
	if(lua:match('^%s*(%S)') == '=') then
		lua = lua:gsub('^%s*(%S)', 'return ')
	end

	local file = io.open(inputFile, 'w')
	file:write(lua)
	file:close()

	local cmd = string.format([[modules/lua/sandbox.sh %s %s %s 2> /dev/null]], inputFile, outputFile, token)
	local status = os.execute(cmd) / 256
	file = io.open(outputFile, 'r')
	local output = file:read('*a') or ''
	file:close()

	-- Clean up our mess
	os.remove(inputFile)
	os.remove(outputFile)

	if(status == 0) then
		-- The sandbox always prints RUN: first. If the trailing :END marker is
		-- missing the sandbox died mid-run, so keep the partial output as is.
		output = output:gsub('^RUN:', '')
		-- Match the token so output ending in a literal ":END" survives.
		local endsfx = ':END ' .. token
		local errsfx = ':ERR ' .. token
		if(output:sub(-#endsfx) == endsfx) then
			output = output:sub(1, -#endsfx - 1)
		elseif(output:sub(-#errsfx) == errsfx) then
			output = output:sub(1, -#errsfx - 1)
		end
		output = output:gsub('%s+$', '')

		if(output == 'not enough memory') then
			output = 'Your code exceeded set memory limits'
		end
	elseif(status == 137) then
		output = 'Your code exceeded set CPU limits'
	elseif(status == 1) then
		-- Cut the RUN: and ERR: prefixes and trailing newline
		output = output:gsub('^RUN:', ''):gsub('^ERR:', '')
	end

	-- Keep a wall of output out of the channel
	if(#output > 1000) then
		output = output:sub(1, 1000) .. ' [...]'
	end

	if(not output:match('%S')) then
		output = 'No output'
	end

	ivar2:Msg('privmsg', destination, source, '%s: %s', source.nick, output)
end
return {
	PRIVMSG = {
		['^lua>(.+)$'] = handler,
		['^%plua(.+)$'] = handler,
	},
}
