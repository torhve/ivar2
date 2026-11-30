-- vim: set noexpandtab:
package.path = table.concat({
	'libs/?.lua',
	'libs/?/init.lua',

	'',
}, ';') .. package.path

package.cpath = table.concat({
	'libs/?.so',

	'',
}, ';') .. package.cpath

local configFile, reload = ...

-- Check if we have moonscript available
local moonstatus, moonscript = pcall(require, 'moonscript')
moonscript = moonstatus and moonscript

local moonlines
if moonscript then
    moonlines = require 'moonlines'
end

local event = require 'event'
local util = require 'util'
local irc = require 'irc'
local lconsole = require'logging.console'
local lfs = require 'lfs'
local cqueues = require'cqueues'
local signal = require'cqueues.signal'
local socket = require'cqueues.socket'
local queue = cqueues.new()

-- Per-call say/reply contexts, keyed by the dispatch coroutine. Each
-- incoming message is dispatched in its own coroutine; a handler may suspend
-- for an async operation and resume later. Storing the call context on the
-- coroutine (not in the shared handler's environment) means concurrent
-- invocations of the same handler never overwrite each other's say closures.
--
-- The table lives in a process-wide registry instead of being a plain
-- chunk-local, because ivar2:Reload() re-executes this whole file in the same
-- process: a fresh chunk-local would give the new core its own table while the
-- socket loop keeps pushing contexts with the old core's table, so every
-- handler loaded by the reloaded core would fail to find its own context and
-- say()/reply() would break until the next restart. (Same reason
-- core/control.lua keeps its FIFO readers in _G.) Keys are coroutines and the
-- table is weak, so entries still die with their coroutine.
local call_contexts = rawget(_G, '__ivar2_call_contexts')
if(not call_contexts) then
	call_contexts = setmetatable({}, { __mode = 'k' })
	rawset(_G, '__ivar2_call_contexts', call_contexts)
end

math.randomseed(os.time())

local log = lconsole()

-- Flag checked by the main loop so it can exit cleanly after SIGTERM/SIGINT
local shutting_down = false

local ivar2 = {
	ignores = {},
	events = require'core/ircevents',
	event = event,
	channels = {},
	more = {},
	timers = {},
	config = {},
	cancelled_timers = {},
	util = util,
	timeout = 30,

	handle_error = function(self, err)
		self:Log('error', 'Socket error: %s', self.socket:error())
		self.socket:clearerr()
		if(self.config.autoReconnect) then
			self:Log('info', 'Lost connection to server. Reconnecting in 60 seconds.')
			self:Timer('_reconnect', 60, 60, function()
				self:Reconnect()
			end)
		else
			os.exit(1) -- no autoReconnect configured; shut down
		end
	end,

	handle_connected = function(self)
		if(not self.updated) then
			if(self.config.password) then
				self:Send('PASS %s', self.config.password)
			end
			self:Nick(self.config.nick)
			self:Send('USER %s 0 * :%s', self.config.ident, self.config.realname)
		else
			self.updated = nil
		end
	end,

	timeoutFunc = function(ivar2)
		local last_r = false
		local last_s = false
		return function()
			local stat = ivar2.socket:stat()
			local now = os.time()
			if stat and (not last_r or not last_s) then
				last_r = stat.rcvd.time
				last_s = stat.sent.time
				return
			end
			last_r = stat.rcvd.time
			last_s = stat.sent.time
			if (not stat) or (last_r+60*10 < now or last_s+60*10 < now ) then
				ivar2:Log('error', 'Socket stalled for 10 minutes.')
				if(ivar2.config.autoReconnect) then
					ivar2:Reconnect()
				end
			end
		end
	end,
}

local safeFormat = function(format, ...)
	if(select('#', ...) > 0) then
		local success, message = pcall(string.format, format, ...)
		if(success) then
			return message
		end
	else
		return format
	end
end

local function callContextSay(self, str, ...)
	-- Look up the call context for the coroutine currently running the
	-- handler. The stack entry survives the handler's async suspension,
	-- so a late say/reply closure still routes to its own call.
	local stack = call_contexts[coroutine.running()]
	local ctx = stack and stack[#stack]
	if(not ctx) then
		error('say() called outside of a dispatch context', 2)
	end
	local output = safeFormat(str, ...)
	if(not ctx.remainder) then
		self:Say(ctx.destination, ctx.source, output)
		return
	end
	-- Pipeline: each say routes its output through the next pipeline
	-- segment, and advances the remainder cursor so a handler saying more
	-- than once consumes the next stage.
	local newcommand, newRemainder = self:CommandSplitter(ctx.remainder)
	ctx.remainder = newRemainder
	local newline = newcommand .. ' ' .. output
	if(newRemainder) then
		newline = newline .. '|' .. newRemainder
	end
	self:DispatchCommand(ctx.command, newline, ctx.source, ctx.destination)
end

local function callContextReply(self, str, ...)
	local stack = call_contexts[coroutine.running()]
	local ctx = stack and stack[#stack]
	if(not ctx) then
		error('reply() called outside of a dispatch context', 2)
	end
	self:Reply(ctx.destination, ctx.source, str, ...)
end

local tableHasValue = function(table, value)
	if(type(table) ~= 'table') then return end

	for _, v in next, table do
		if(v == value) then return true end
	end
end

function ivar2:Log(level, ...)
	local message = safeFormat(...)
	if(message) then
		log[level](log, message)
	end
end

function ivar2:Send(format, ...)
	local message = safeFormat(format, ...)
	if(message) then
		message = message:gsub('[\r\n]+', ' ')

		self:Log('debug', message)

		if(self.socket) then
			self.socket:clearerr()
			self.socket:write(message .. '\r\n')
		end
	end
end

function ivar2:Quit(message)
	self.config.autoReconnect = nil
	self:SimpleDispatch('QUIT_OUT', message)

	if(message) then
		return self:Send('QUIT :%s', message)
	else
		return self:Send'QUIT'
	end
end

function ivar2:Join(channel, password)
	self:SimpleDispatch('JOIN_OUT', channel)
	if(password) then
		return self:Send('JOIN %s %s', channel, password)
	else
		return self:Send('JOIN %s', channel)
	end
end

function ivar2:Part(channel)
	self:SimpleDispatch('PART_OUT', channel)
	return self:Send('PART %s', channel)
end

function ivar2:Topic(destination, topic)
	self:SimpleDispatch('TOPIC_OUT', topic, {source=self.config.nick}, destination)
	if(topic) then
		return self:Send('TOPIC %s :%s', destination, topic)
	else
		return self:Send('TOPIC %s', destination)
	end
end

function ivar2:Mode(destination, mode)
	self:SimpleDispatch('MODE_OUT', mode, {source=self.config.nick}, destination)
	return self:Send('MODE %s %s', destination, mode)
end

function ivar2:Kick(destination, user, comment)
	self:SimpleDispatch('KICK_OUT', user, {source=self.config.nick}, destination)
	if(comment) then
		return self:Send('KICK %s %s :%s', destination, user, comment)
	else
		return self:Send('KICK %s %s', destination, user)
	end
end

function ivar2:Notice(destination, format, ...)
	local arg = safeFormat(format, ...)
	self:SimpleDispatch('NOTICE_OUT', arg, {nick=self.config.nick}, destination)
	return self:Send('NOTICE %s :%s', destination, arg)
end

function ivar2:Privmsg(destination, format, ...)
	local message, extra = irc.split(ivar2.hostmask, destination, safeFormat(format, ...), ivar2.config.splitMarker)
	-- Save the potential extra stuff from the split into the more container
	ivar2.more[destination] = extra
	-- Check if bot should use NOTICE instead of PRIVMSG
	local channel = self.config.channels[destination]
	if self.config.notice or (type(channel) == "table" and channel.notice) then
		return self:Notice(destination, message)
	end
	self:SimpleDispatch('PRIVMSG_OUT', message, {nick=self.config.nick}, destination)
	return self:Send('PRIVMSG %s :%s', destination, message)
end

function ivar2:Action(destination, format, ...)
	local message = safeFormat(format, ...)
	message = irc.formatCtcp(message, 'ACTION')
	return self:Privmsg(destination, message)
end

function ivar2:Msg(type, destination, source, ...)
	if(destination == self.config.nick) then
		destination = source.nick or source
	end
	if type == 'notice' then
		return self:Notice(destination, ...)
	elseif type == 'action' then
		return self:Action(destination, ...)
	else
		return self:Privmsg(destination, ...)
	end
end

function ivar2:Say(destination, source, ...)
	return self:Msg('privmsg', destination, source, ...)
end

function ivar2:Reply(destination, source, format, ...)
	return self:Msg('privmsg', destination, source, source.nick..': '..format, ...)
end

function ivar2:Nick(nick)
	self.config.nick = nick
	self:SimpleDispatch('NICK_OUT', {nick=self.config.nick})
	return self:Send('NICK %s', nick)
end

function ivar2:ParseMaskNick(source)
	return source:match'([^!]+)!'
end

function ivar2:ParseMask(mask)
	if type(mask) == 'table' then return mask end
	local source = {}
	source.mask, source.nick, source.ident, source.host = mask, mask:match'([^!]+)!([^@]+)@(.*)'
	return source
end

function ivar2:LimitOutput(destination, output, sep, padding)
	-- 512 - <nick> - ":" - "!" - 63 (max host size, rfc) - " " - destination
	local limit = 512 - #self.config.nick - 1 - 1 - 63 - 1 - #destination - (padding or 0)
	sep = sep or 2

	local out = {}
	for i=1, #output do
		local entry = output[i]
		limit = limit - #entry - sep
		if(limit > 0) then
			table.insert(out, entry)
		else
			break
		end
	end

	return out, limit
end

function ivar2:SimpleDispatch(command, argument, source, destination)
	-- Function that dispatches commands in the events table without
	-- splitting arguments and setting up function environment
	if(not self.events[command]) then return end

	if(source) then source = self:ParseMask(source) end

	for moduleName, moduleTable in next, self.events[command] do
		if(not self:IsModuleDisabled(moduleName, destination)) then
			for pattern, callback in next, moduleTable do
				local success, message
				if(type(pattern) == 'number' and source) then
					success, message = pcall(callback, self, source, destination, argument)
				else
					local channelPattern = self:ChannelCommandPattern(pattern, moduleName, destination)
					if(argument:match(channelPattern)) then
						success, message = pcall(callback, self, source, destination, argument)
					end
				end
				if(not success and message) then
					self:Log('error', 'Unable to execute handler %s from %s: %s', pattern, moduleName, message)
				end
			end
		end
	end
end

function ivar2:DispatchCommand(command, argument, source, destination)
	if(not self.events[command]) then return end

	if(source) then source = self:ParseMask(source) end

	for moduleName, moduleTable in next, self.events[command] do
		if(not self:IsModuleDisabled(moduleName, destination)) then
			for pattern, callback in next, moduleTable do
				local success, message
				if(type(pattern) == 'number' and not source) then
					success, message = pcall(callback, self, argument)
				elseif(type(pattern) == 'number' and source) then
					success, message = self:ModuleCall(command, callback, source, destination, false, argument)
				else
					local channelPattern = self:ChannelCommandPattern(pattern, moduleName, destination)
					-- Check command for filters, aka | operator
					-- Ex: !joke|!translate en no|!gay
					local cutarg, remainder = self:CommandSplitter(argument)

					if(cutarg:match(channelPattern)) then
						if(remainder) then
							self:Log('debug', 'Splitting command: %s into %s and %s', command, cutarg, remainder)
						end

						success, message = self:ModuleCall(command, callback, source, destination, remainder, cutarg:match(channelPattern))
					end
				end

				if(not success and message) then
					self:Log('error', 'Unable to execute handler %s from %s: %s', pattern, moduleName, message)
				end
			end
		end
	end
end

function ivar2:IsModuleDisabled(moduleName, destination)
	local channel = self.config.channels[destination]

	if(type(channel) == 'table') then
		return tableHasValue(channel.disabledModules, moduleName)
	end
end

function ivar2:DestinationLocale(destination)
	-- Get configured language for a destination, can be global or channel
	-- specific. Locale string should be a POSIX locale string, e.g.
	-- nn_NO, nb_NO, en_US,

	-- Modules can then opt into looking for this information and use it
	-- however it wants, for example by switching output language in its
	-- functions to another language than default
	--

	local default = 'en_US'
	local channel = self.config.channels[destination]

	if(type(channel) == 'table') then
		local dconf = channel.locale
		if(dconf) then
			return dconf
		end
	end

	local global = self.config.locale
	if(global) then
		return global
	end

	return default

end

function ivar2:ChannelCommandPattern(pattern, moduleName, destination)
	if not destination then
		return pattern
	end
	local default = '%%p'
	-- First check for a global pattern
	local npattern = self.config.commandPattern or default
	-- If a channel specific pattern exist, use it instead of the default ^%p
	-- Need to lowercase both in case of inconsistancies between server and client
	local channel = self.config.channels[destination:lower()]

	if(type(channel) == 'table') then
		npattern = channel.commandPattern or npattern

		-- Check for module override
		if(type(channel.modulePatterns) == 'table') then
			npattern = channel.modulePatterns[moduleName] or npattern
		end
	end

	return (pattern:gsub('%^%%p', '%^'..npattern))
end

function ivar2:Ignore(mask)
	self.ignores[mask] = true
end

function ivar2:Unignore(mask)
	self.ignores[mask] = nil
end

function ivar2:IsIgnored(destination, source)
	if(not destination) then return false end
	if(not source) then return false end
	if(self.ignores[source]) then return true end

	local channel = self.config.channels[destination]
	local nick = self:ParseMaskNick(source)
	if(type(channel) == 'table') then
		return tableHasValue(channel.ignoredNicks, nick)
	end
end

function ivar2:EnableModule(moduleName, moduleTable)
	self:Log('info', 'Loading module %s.', moduleName)
	-- Some modules don't return handlers, for example webservermodules,
	-- or pure timermodules, etc.
	if type(moduleTable) ~= 'table' then
		return
	end

	for command, handlers in next, moduleTable do
		-- A module returning e.g. `PRIVMSG = function(...) end` instead of a
		-- pattern table would poison self.events and blow up dispatch with a
		-- "table expected, got function" error from the main loop. Reject it
		-- here so the offender is named in the log instead.
		if(type(handlers) ~= 'table') then
			self:Log('error', 'Module %s: event %s must be a table of pattern -> handler, got %s. Skipping it.', moduleName, tostring(command), type(handlers))
			handlers = {} -- register a no-op set instead of a broken one
		end
		if(not self.events[command]) then self.events[command] = {} end
		self.events[command][moduleName] = handlers
		-- Inject a stable say/reply environment into the handlers. These
		-- closures are created once and live for the lifetime of the module;
		-- per-call context lives on the dispatch coroutine instead, so
		-- concurrent invocations of the same handler cannot overwrite
		-- each other's say/reply closures.
		for pattern, handler in next, handlers do
			if(type(handler) == 'function') then
				local env = {
					ivar2 = self,
					package = package,
					say = function(str, ...) return callContextSay(self, str, ...) end,
					reply = function(str, ...) return callContextReply(self, str, ...) end,
				}
				setmetatable(env, {__index = _G})
				setfenv(handler, env)
			end
		end
	end
end

function ivar2:DisableModule(moduleName)
	if(moduleName == 'core') then return end
	for command, modules in next, self.events do
		if(modules[moduleName]) then
			self:Log('info', 'Disabling module: %s', moduleName)
			modules[moduleName] = nil
			event:ClearModule(moduleName)
		end
	end
end

function ivar2:DisableAllModules()
	for command, modules in next, self.events do
		for module in next, modules do
			if(module ~= 'core') then
				self:Log('info', 'Disabling module: %s', module)
				modules[module] = nil
			end
		end
	end
end

function ivar2:LoadModule(moduleName)
	local moduleFile
	local moduleError
	local endings = {'.lua', '/init.lua', '.moon', '/init.moon'}

	for _, ending in ipairs(endings) do
		local fileName = 'modules/' .. moduleName .. ending
		-- Check if file exist and is readable before we try to loadfile it
		local access = lfs.attributes(fileName)
		if(access) then
			if(fileName:match('.lua')) then
				moduleFile, moduleError = loadfile(fileName)
			elseif(fileName:match('.moon') and moonlines) then
				moduleFile, moduleError = moonlines.loadfile(moonscript, fileName)
			end
			if(not moduleFile) then
				-- If multiple file matches exist and the first match has an error we still
				-- return here.
				return self:Log('error', 'Unable to load module %s: %s.', moduleName, moduleError)
			end
			break
		end
	end
	if(not moduleFile) then
		moduleError = 'File not found'
		return self:Log('error', 'Unable to load module %s: %s.', moduleName, moduleError)
	end

	local env = {
		ivar2 = self,
		package = package,
		say = function(str, ...) return callContextSay(self, str, ...) end,
		reply = function(str, ...) return callContextReply(self, str, ...) end,
	}
	setmetatable(env, {__index = _G })
	setfenv(moduleFile, env)

	local success, message
	if moonlines then
		success, message = moonlines.pcall(moduleFile, self)
	else
		success, message = pcall(moduleFile, self)
	end
	if(not success) then
		self:Log('error', 'Unable to execute module %s: %s.', moduleName, message)
	else
		self:EnableModule(moduleName, message)
	end
end

function ivar2:LoadModules()
	if(self.config.modules) then
		for _, moduleName in next, self.config.modules do
			self:LoadModule(moduleName)
		end
	end
end

function ivar2:CommandSplitter(command)
	local first, remainder

	local pipeStart, pipeEnd = command:match('()%s*|%s*()')
	if(pipeStart and pipeEnd) then
		first = command:sub(0,pipeStart-1)
		remainder = command:sub(pipeEnd)
	else
		first = command
	end

	return first, remainder
end

function ivar2:ModuleCall(command, func, source, destination, remainder, ...)
	-- Push a per-call context onto the dispatch coroutine. The say/reply
	-- closures in the handler read this stack (see callContextSay/Reply), so
	-- the call's destination/source/pipeline survive the handler's async
	-- suspension and concurrent invocations of the same handler never
	-- overwrite each other.
	--
	-- The yield inside the handler propagates through the pcall, so the
	-- stack entry stays on the coroutine across suspension and is popped
	-- when the handler eventually completes.
	local co = coroutine.running()
	local stack = call_contexts[co]
	if(not stack) then
		stack = {}
		call_contexts[co] = stack
	end
	table.insert(stack, {
		command = command,
		destination = destination,
		source = source,
		remainder = remainder,
	})

	local success, message
	if moonlines then
		success, message = moonlines.pcall(func, self, source, destination, ...)
	else
		success, message = pcall(func, self, source, destination, ...)
	end
	table.remove(stack)
	return success, message
end

function ivar2:Events()
	return self.events
end

-- Let modules register commands
function ivar2:RegisterCommand(handlerName, pattern, handler, verb)
	-- Default verb is PRIVMSG
	if(not verb) then
		verb = 'PRIVMSG'
	end
	local env = {
		ivar2 = self,
		package = package,
		say = function(str, ...) return callContextSay(self, str, ...) end,
		reply = function(str, ...) return callContextReply(self, str, ...) end,
	}
	setmetatable(env, {__index = _G })
	setfenv(handler, env)
	self:Log('info', 'Registering new pattern: %s, in command %s.', pattern, handlerName)

	if(not self.events[verb][handlerName]) then
		self.events[verb][handlerName] = {}
	end
	self.events[verb][handlerName][pattern] = handler
end

function ivar2:UnregisterCommand(handlerName, pattern, verb)
	-- Default verb is PRIVMSG
	if(not verb) then
		verb = 'PRIVMSG'
	end
	self.events[verb][handlerName][pattern] = nil
	self:Log('info', 'Clearing command with pattern: %s, in module %s.', pattern, handlerName)
end

function ivar2:Timer(id, interval, repeat_interval, callback)
	-- Check if invoked with repeat interval or not
	if not callback then
		callback = repeat_interval
		repeat_interval = nil
	end
	local func = function()
		local success, message = pcall(callback)
		if(not success) then
			self:Log('error', 'Error during timer callback %s: %s.', id, message)
		end
		-- Delete expired timer
		if(not repeat_interval and self.timers[id]) then
			self.timers[id] = nil
		end
	end
	-- Check for existing
	if self.timers[id] then
		-- Only allow one timer per id
		-- Cancel any running
		self:Log('info', 'Cancelling existing timer: %s', id)
		self.timers[id]:stop()
	end
	local is_cancelled = function()
		for i, t in ipairs(self.cancelled_timers) do
			if t.id == id then
				table.remove(self.cancelled_timers, i)
				return true
			end
		end
	end
	local timer = {
		id = id,
		cancelled = false,
		stop = function(timer)
			self.timers[id].cancelled = true
			table.insert(self.cancelled_timers, self.timers[id])
			self.timers[id] = nil
		end,
		run = function()
			cqueues.sleep(interval)
			if is_cancelled() then return end
			func()
			if repeat_interval then
				while true do
					cqueues.sleep(repeat_interval)
					if is_cancelled() then return end
					func()
				end
			end
		end
	}
	local controller = cqueues.running()
	timer.controller = controller:wrap(timer.run)
	self.timers[id] = timer
	return timer
end

function ivar2:Connect(config)
	self.config = config
	if(not self.config.uri) then
		self:Log('error', 'No URI defined in config, aborting.')
		return
	end

	if(not self.control) then
		self.control = assert(loadfile('core/control.lua'))(ivar2)
	end

	if(not self.x0) then
		self.x0 = assert(loadfile('core/x0.lua'))(ivar2)
	end

	if(not self.webserver) then
		self.webserver = assert(loadfile('core/webserver.lua'))(self)
		local cqueue = cqueues.running()
		cqueue:wrap(function()
			pcall(function()
				self.webserver.start(self.config.webserverhost, self.config.webserverport, cqueue)
			end)
		end)
	end

	self.timeout = self:Timer('_timeout', 60*10, 60*10, self.timeoutFunc(self))

	self:Log('info', 'Connecting to %s.', self.config.uri)
	local urip = util.uri_parse(self.config.uri)
	self.socket = assert(socket.connect(urip.host, urip.port))

	self.socket:onerror(function(err)
		self:handle_error(err)
	end)

	if urip.scheme == 'tls' then
		self.socket:starttls()
	end

	if(not self.persist) then
		-- Load persist library using config
		self.persist = require(config.persistbackend or 'sqlpersist')({
			path = config.kvsqlpath or 'cache/keyvaluestore.sqlite3',
			verbose = false,
			namespace = 'ivar2',
			clear = false
		})
	end
	self:DisableAllModules()
	self:LoadModules()

	self:handle_connected()

	for line in self.socket:lines() do
		self:ParseInput(line)
	end
end

function ivar2:Reconnect()
	self:Log('info', 'Reconnecting to servers.')

	-- Doesn't exist if connecting in :Connect() fails.
	if(self.socket) then
		self.socket:close()
	end

	self:Connect(self.config)
end

function ivar2:Reload()
	local coreFunc, coreError = loadfile('ivar2.lua')
	if(not coreFunc) then
		return self:Log('error', 'Unable to reload core: %s.', coreError)
	end

	local success, message = pcall(coreFunc, configFile, 'reload')
	if(not success) then
		return self:Log('error', 'Unable to execute new core: %s.', message)
	else
		if(self.control) then
			self.control.close()
		end
		pcall(function()
			self.webserver.stop()
		end)

		message.socket = self.socket
		-- reload configuration file
		local config, err = loadfile(configFile)
		if(not config) then
			self:Log('error', 'Unable to reload config file: %s.', err)
			message.config = self.config
		else
			local csuccess, mess = pcall(config)
			if(not csuccess) then
				self:Log('error', 'Unable to execute new config file: %s.', mess)
			else
				message.config = mess
			end
		end

		-- Store the config file name in the config so it can be accessed later
		message.config.configFile = configFile
		message.timers = self.timers
		message.cancelled_timers = self.cancelled_timers
		--message.Loop = self.Loop
		message.channels = self.channels
		message.event = self.event
		-- Reload IRC events
		package.loaded['core/ircevents'] = nil
		message.events = require'core/ircevents'
		-- The socket read loop and the signal handler keep running on the
		-- original ivar2, so it must see the same fresh table - otherwise
		-- the reloaded modules would never actually fire.
		self.events = message.events
		-- Reload utils
		package.loaded.util = nil
		package.loaded.simplehttp = nil
		message.util = require'util'
		-- Reload irclib
		package.loaded.irc = nil
		irc = require'irc'
		-- Reload webserver
		--XXX message.webserver = assert(loadfile('core/webserver.lua'))(message)
		--XXX message.webserver.start(message.config.webserverhost, message.config.webserverport)
		message.webserver = assert(loadfile('core/webserver.lua'))(message)
		local cqueue = cqueues.running()
		cqueue:wrap(function()
			pcall(function()
				message.webserver.start(message.config.webserverhost, message.config.webserverport, cqueue)
			end)
		end)
		-- Reload persist
		package.loaded[message.config.persistbackend or 'sqlpersist'] = nil
		message.persist = require(message.config.persistbackend or 'sqlpersist')({
				path = message.config.kvsqlpath or 'cache/keyvaluestore.sqlite3',
				verbose = false,
				namespace = 'ivar2',
				clear = false
		})

		message.network = self.network
		message.hostmask = self.hostmask
		message.maxNickLength = self.maxNickLength
		-- Clear the registered events
		message.event:ClearAll()

		message:LoadModules()
		message.updated = true

		self = message
		self.timeout = self:Timer('_timeout', 60*10, 60*10, self.timeoutFunc(self))

		self.x0 = assert(loadfile('core/x0.lua'))(self)
		self.control = assert(loadfile('core/control.lua'))(self)

		self:Log('info', 'Successfully update core.')
	end
end

function ivar2:ParseInput(line)
	self:Log('debug', line)
	local command, argument, source, destination = irc.parse(line)
	if(not self:IsIgnored(destination, source)) then
		-- Order on wrap execution is undefined,
		-- so do not rely on messages being processed in order
		local cqueue = cqueues.running()
		cqueue:wrap(function()
			self:DispatchCommand(command, argument, source, destination)
		end)
	end
end

function ivar2:SignalHandle()
	local TERM = signal.SIGTERM
	local INT = signal.SIGINT
	local HUP = signal.SIGHUP

	-- Block signals so they're delivered via signalfd, not as async interrupts
	signal.block(TERM, INT, HUP)
	-- Create the listener once; recreating it each iteration causes the signalfd
	-- to be closed and reopened, corrupting cqueues' epoll state
	local listener = assert(signal.listen(TERM, INT, HUP))

	while true do
		local signo = assert(listener:wait())

		if signo == HUP then
			self:Log('info', 'Got SIGHUP, reloading.')
			self:Reload()
		else
			self:Quit('Ouch. Someone handed me the '..signal[signo]..'. RIP!')
			io.stderr:write("exiting on signal ", signal[signo], "\n")
			shutting_down = true
			return
		end
	end
end

if(reload) then
	return ivar2
end

-- Attempt to create the cache folder.
lfs.mkdir('cache')

-- Load config and start the bot
if configFile then
	local ok, config = pcall(loadfile(configFile))
	if not ok then
		io.stderr:write("Unable to load config "..tostring(configFile)..': '..tostring(config)..'\n')
		os.exit(1)
	end
	-- Store the config file name in the config so it can be accessed later
	config.configFile = configFile
	queue:wrap(function()
			if(not ivar2:Connect(config)) then
				os.exit(0)
			end
	end)
	-- Install Linux signal handler
	queue:wrap(function ()
		ivar2:SignalHandle()
	end)
	-- Run the cqueues main loop through a stepping function to catch errors
	while not shutting_down do
		-- luacheck: ignore obj fd
		local stepok, err, ctx, ecode, thread, obj, fd = queue:step()
		if(not stepok) then
			ivar2:Log('error', 'Error in main loop: %s, %s, %s', err, ctx, ecode)
			ivar2:Log('debug', 'Traceback: %s', debug.traceback(thread, tostring(err)))
		end
	end
	os.exit(0)
else
	ivar2:Log('error', 'No config file specified')
end
