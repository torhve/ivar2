-- Host side of the codemode RPC protocol: spawn sandbox.lua as a child,
-- speak frames over pipes, dispatch tool calls from an injected registry,
-- and never block the ivar2 event loop. Pure cqueues + LuaJIT FFI.
--
-- SIGCHLD rule (see the cqueues manual, Linux signalfd section): a blocked
-- signal is the only one signal.listen can receive, and only one listener
-- per signal works per process. This module owns the SIGCHLD listener for
-- the whole bot. No other code may signal.block/listen(SIGCHLD).

local cqueues = require 'cqueues'
local socket  = require 'cqueues.socket'
local signal  = require 'cqueues.signal'
local frame   = require 'codemode.frame'
local cjson   = require 'cjson'

local ffi = require 'ffi'
ffi.cdef[[
typedef unsigned long rl_t;
typedef struct { rl_t cur; rl_t max; } rlimit_t;
int fork(void);
int pipe(int[2]);
int dup2(int, int);
int close(int);
int execvp(const char *file, char *const *argv);
int kill(int pid, int sig);
int waitpid(int pid, int *status, int options);
int setrlimit(int resource, const rlimit_t *rlim);
void _exit(int status);
int mkdir(const char *path, unsigned long mode);
int getpid(void);
]]

local IS_OSX = jit.os == 'OSX'
local SIGKILL = 9
local SIGCHLD = IS_OSX and 20 or 17
-- RLIMIT numbers differ per OS. macOS has no RLIMIT_AS.
local RL = IS_OSX and {CPU = 0, CORE = 4} or {CPU = 0, CORE = 4, AS = 9}
-- RLIMIT_CPU is 0 on both platforms. AS deliberately unset on macOS: Darwin
-- enforces it against malloc in ways that kill LuaJIT at startup.

local M = {}
M.limits = {cpu = 3, core = 0, as = 25000000}
M.tool_timeout = 10
M.turn_timeout = 30
M.rpc_timeout = 30
M.tool_budget = 8
-- Sandbox backend. On Linux the child runs under bubblewrap: the validated
-- flag set from modules/lua/sandbox.sh (fresh user/PID/net/IPC/UTS/cgroup
-- namespaces + seccomp, --clearenv, /usr read-only). On macOS bwrap does not
-- exist, so 'none' runs the bare child and specs cover that path. 'none'
-- here never means production Linux: a Linux host without bwrap must fail
-- closed, which resolve_backend enforces.
M.backend = IS_OSX and 'none' or 'bwrap'
M.luajit = IS_OSX and (arg[-1] or '/opt/homebrew/bin/luajit') or '/usr/bin/luajit'
M.sandbox = 'modules/lua/sandbox.lua'
-- Script files live in a private directory (owner-only), not os.tmpname:
-- world-readable /tmp would let another local user read or swap a pending
-- script. Created on first use; a fresh pid+seq+token name per spawn avoids
-- any collision even across bot restarts sharing the directory.
-- Tests run as a second user without rights to the bot's private dir, so the
-- location is overridable; the bot never sets the variable and keeps 'cache'.
M.script_dir = os.getenv('CODEMODE_SCRIPT_DIR') or 'cache/codemode'
local script_dir_ready = false
local spawn_seq = 0

local function ensure_script_dir()
	if script_dir_ready then return true end
	ffi.C.mkdir('cache', 0x1c0)                 -- rwx------ ; EEXIST is fine
	if ffi.C.mkdir(M.script_dir, 0x1c0) == 0 or ffi.errno() == 17 then
		script_dir_ready = true
		return true
	end
	return false, 'cannot create ' .. M.script_dir
end

local BWRAP = {
	'bwrap',
	'--die-with-parent', '--unshare-all', '--unshare-user', '--clearenv',
	'--proc', '/proc', '--dev', '/dev', '--tmpfs', '/tmp',
	'--ro-bind', '/usr', '/usr',
	'--symlink', '/usr/lib', '/lib', '--symlink', '/usr/lib64', '/lib64',
	'--chdir', '/',
}

-- Reaping: one listener for the whole process.
local children = {}     -- pid -> callback
local argv_pins = {}    -- fork child pins its char** until exec returns
local reaper_running = false

local function decode_status(s)
	if bit.band(s, 0x7f) == 0 then
		return 'exited', bit.rshift(s, 8)
	end
	return 'signal', bit.band(s, 0x7f)
end

local function reap_once()
	local status = ffi.new('int[1]')
	while true do
		local pid = ffi.C.waitpid(-1, status, 1)  -- WNOHANG = 1
		if pid <= 0 then return end
		local cb = children[pid]
		children[pid] = nil
		if cb then cb(decode_status(status[0])) end
	end
end

local function start_reaper(cq)
	if reaper_running then return end
	reaper_running = true
	signal.block(SIGCHLD)
	local listener = assert(signal.listen(SIGCHLD))
	cq:wrap(function()
		while true do
			listener:wait()
			reap_once()
		end
	end)
end

-- spawn(o) -> controller. o fields:
--   script  (string)   the code to run
--   token   (string)   per-run secret shared with the child
--   registry          map name -> handler(args, ctx) -> result table
--                     a handler may return {error=...}; a pcall error maps to
--                     {"tool failed"}; hangs hit M.tool_timeout
--   tools (bool)       default true; false leaves tool() out (future !lua)
--   argv_prefix       list placed before the luajit invocation (bwrap)
--   on_done(status, res)
--     status 'done'    res = {output, truncated, ok, error}
--     status 'died'/'violation'/'timeout'   res = {reason}
--     status 'ready'                         child compiled and started
--     status 'call'    res = {id, name, args} for logging/metrics
local function finish(turn, status, extra)
	if turn.finished then return end
	turn.finished = true
	if turn.child_exited then
		children[turn.pid] = nil
	else
		pcall(function() ffi.C.kill(turn.pid, SIGKILL) end)
	end
	pcall(function() turn.rsock:close() end)
	pcall(function() turn.wsock:close() end)
	turn.on_done(status, extra)
end

function M.spawn(o)
	assert(o.script and o.token and o.on_done)
	local cq = o.controller or cqueues.running()
	start_reaper(cq)

	local turn = {
		on_done = o.on_done,
		state = frame.new_host(o.token),
		output = {},
		calls = 0,
		finished = false,
		child_exited = false,
	}

	-- Pipes first: they are the only resource here with no on-disk side
	-- effect. A failure after this point must close what it opened, remove
	-- what it wrote, and report through on_done — raising instead would
	-- die inside the model callback's coroutine, where the core's pcall
	-- swallows the error and the user waits forever for an answer.
	local to_child, from_child = ffi.new('int[2]'), ffi.new('int[2]')
	local script_path        -- declared before spawn_fail: the cleanup closes over it
	local pipe1, pipe2 = false, false
	local function spawn_fail(reason)
		if pipe2 then
			ffi.C.close(from_child[0]); ffi.C.close(from_child[1])
		end
		if pipe1 then
			ffi.C.close(to_child[0]); ffi.C.close(to_child[1])
		end
		pcall(os.remove, script_path)
		turn.finished = true
		turn.on_done('spawn-failed', {reason = reason})
		return nil
	end

	spawn_seq = spawn_seq + 1
	script_path = o.script_path
	if not script_path then
		local okd, dir_err = ensure_script_dir()
		if not okd then
			return spawn_fail(dir_err or 'no script directory')
		end
		script_path = ('%s/%d_%d_%s.lua'):format(M.script_dir, ffi.C.getpid(), spawn_seq, o.token)
	end

	if ffi.C.pipe(to_child) ~= 0 then
		return spawn_fail('cannot create sandbox pipe')
	end
	pipe1 = true
	if ffi.C.pipe(from_child) ~= 0 then
		return spawn_fail('cannot create sandbox pipe')
	end
	pipe2 = true

	local f = io.open(script_path, 'w')
	if not f then
		return spawn_fail('cannot write the script file')
	end
	f:write(o.script)
	f:close()

	local luajit = o.luajit or M.luajit
	local sandbox = o.sandbox or M.sandbox
	local backend = o.backend or M.backend
	local prefix
	if backend == 'bwrap' then
		prefix = BWRAP
	elseif backend == 'none' then
		prefix = nil
	elseif type(backend) == 'table' then
		prefix = backend          -- explicit wrapper argv (specs, experiments)
	else
		return spawn_fail('unknown sandbox backend')
	end

	local argv = {}
	local sandbox_exec, script_exec = sandbox, script_path
	if prefix then
		for _, v in ipairs(prefix) do argv[#argv + 1] = v end
		-- The wrapper builds a fresh filesystem view: bind the two host
		-- files into it, then exec through the in-view paths.
		argv[#argv + 1] = '--ro-bind'
		argv[#argv + 1] = sandbox
		argv[#argv + 1] = '/sandbox.lua'
		argv[#argv + 1] = '--ro-bind'
		argv[#argv + 1] = script_path
		argv[#argv + 1] = '/script.lua'
		argv[#argv + 1] = '--'
		sandbox_exec, script_exec = '/sandbox.lua', '/script.lua'
	end
	argv[#argv + 1] = luajit
	argv[#argv + 1] = sandbox_exec
	argv[#argv + 1] = script_exec
	argv[#argv + 1] = o.token
	argv[#argv + 1] = 'framed'
	if o.tools == false then argv[#argv + 1] = 'notools' end

	if os.getenv('CODEMODE_DEBUG') then
		io.stderr:write('ARGV: ' .. table.concat(argv, ' | ') .. '  luajit=' .. tostring(luajit) .. ' sandbox=' .. tostring(sandbox) .. ' script=' .. tostring(script_path) .. '\n')
	end
	local pid = ffi.C.fork()
	if pid < 0 then
		return spawn_fail('cannot start the sandbox (fork failed)')
	end
	if pid == 0 then
		ffi.C.dup2(to_child[0], 0)
		ffi.C.dup2(from_child[1], 1)
		ffi.C.close(to_child[1]); ffi.C.close(to_child[0])
		ffi.C.close(from_child[0]); ffi.C.close(from_child[1])
		local lim = o.limits or M.limits
		local rl = ffi.new('rlimit_t')
		if lim.cpu then
			rl.cur, rl.max = lim.cpu, (lim.cpu or 3) + 1
			ffi.C.setrlimit(RL.CPU, rl)
		end
		if lim.core then
			rl.cur, rl.max = lim.core, lim.core
			ffi.C.setrlimit(RL.CORE, rl)
		end
		if lim.as and RL.AS then
			rl.cur, rl.max = lim.as, lim.as
			ffi.C.setrlimit(RL.AS, rl)
		end
		local av = ffi.new('char *[?]', #argv + 1)
		for i = 1, #argv do av[i - 1] = ffi.cast('char *', argv[i]) end
		av[#argv] = nil
		argv_pins[1] = av
		ffi.C.execvp(argv[1], av)
		argv_pins[1] = nil
		ffi.C._exit(127)  -- execvp failed; nothing else runs in this child
		return -- unreachable
	end
	ffi.C.close(to_child[0]); ffi.C.close(from_child[1])
	turn.pid = pid

	turn.rsock = socket.dup(from_child[0])
	turn.wsock = socket.dup(to_child[1])
	turn.rsock:setmaxline(frame.MAX_LINE)

	children[pid] = function(how, code)
		turn.child_exited = true
		turn.exit_how, turn.exit_code = how, code
		-- Clean exit: let the reader drain frames, then EOF ends the turn.
		-- Abnormal exit: report at once; output is gone anyway.
		if not turn.finished and not (how == 'exited' and code == 0) then
			finish(turn, 'died', {reason = how .. ':' .. tostring(code)})
		end
	end

	local function reply(id, res)
		local ok, raw = pcall(cjson.encode, res)
		if not ok then raw = '{"error":"result not encodable"}' end
		pcall(function()
			turn.wsock:write(frame.format(o.token, {t = 'R', id = id, raw = raw}))
			turn.wsock:write('\n')
			turn.wsock:flush()
		end)
		turn.state:answered()
	end

	local function dispatch(ev)
		turn.calls = turn.calls + 1
		local okd, call = pcall(cjson.decode, ev.raw)
		local name = okd and type(call) == 'table' and call.name
		local args = okd and type(call) == 'table' and call.args or {}
		if not okd or type(call) ~= 'table' or type(name) ~= 'string' then
			return reply(ev.id, {error = 'call must be {name=..., args={...}}'})
		end
		if turn.calls > M.tool_budget then
			return reply(ev.id, {error = 'tool budget exceeded'})
		end
		local names = {}
		for k in pairs(o.registry) do names[#names + 1] = k end
		table.sort(names)
		local entry = o.registry[name]
		if not entry or type(entry.handler) ~= 'function' then
			return reply(ev.id, {error = ("unknown tool '%s'; available: %s"):format(name, table.concat(names, ', '))})
		end
		if o.on_status then o.on_status('call', {id = ev.id, name = name, args = args}) end
		local answered = false
		local function once(res)
			if answered then return end
			answered = true
			-- Wire format: {error = text} or {result = value}. The wrapper is
			-- invisible to handlers; it only exists between host and child.
			if type(res) == 'table' and res.error ~= nil then
				reply(ev.id, res)
			else
				reply(ev.id, {result = res})
			end
		end
		cq:wrap(function()
			-- once doubles as the async reply: a handler may return a table
			-- to answer now, or return nil after starting a simplehttp job
			-- and call reply(...) from its callback. The watchdog bounds both.
			local okp, res = pcall(entry.handler, args, o.ctx or {}, once)
			if not okp then return once({error = 'tool failed'}) end
			if res ~= nil then
				if type(res) == 'table' then once(res) else once({error = 'tool failed'}) end
			end
		end)
		cq:wrap(function()
			local secs = (entry.timeout_ms and entry.timeout_ms / 1000) or M.tool_timeout
			cqueues.sleep(secs)
			if not answered then once({error = 'tool timed out'}) end
		end)
	end

	cq:wrap(function()
		-- cqueues: read("*l", n) would treat n as ANOTHER read pattern (it
		-- consumes n bytes!). The timeout must go through settimeout instead.
		turn.rsock:settimeout(M.rpc_timeout)
		while true do
			local line = turn.rsock:read("*l")
			if os.getenv('CODEMODE_DEBUG') then
				io.stderr:write('READER: line=' .. tostring(line and line:sub(1,20))
					.. ' err=' .. tostring(turn.rsock:error()) .. ' eof=' .. tostring(turn.rsock:eof()) .. '\n')
			end
			if turn.finished then return end
			if not line then
				local code = turn.rsock:error()
				if code == 'ETIMEDOUT' then
					return finish(turn, 'timeout', {reason = 'no frame within rpc timeout'})
				end
				-- EOF, or ECONNRESET/EPIPE (macOS unix sockets report resets):
				-- the child is gone. Prefer the reaper's recorded reason.
				if turn.exit_how == 'exited' and turn.exit_code == 0 then
					return finish(turn, 'exited-ok-noend', {reason = 'exit 0 without end frame'})
				end
				if turn.exit_how then
					return finish(turn, 'died', {reason = turn.exit_how .. ':' .. tostring(turn.exit_code)})
				end
				return finish(turn, 'died', {reason = 'stdout closed'})
			end
			local ev, err = turn.state:feed(line)
			if not ev then
				return finish(turn, 'violation', {reason = err})
			end
			if ev == 'start' then
				if o.on_status then o.on_status('ready') end
			elseif ev.call then
				dispatch(ev)
			elseif ev == 'output-begin' then
				-- nothing to do; raw lines follow
			elseif ev.output then
				if ev.text then turn.output[#turn.output + 1] = ev.text end
			elseif ev.fin then
				local oke, data = pcall(cjson.decode, ev.raw)
				local res = {
					output = table.concat(turn.output, '\n'),
					truncated = turn.state.truncated,
					ok = oke and data.ok or false,
					error = oke and data.error,
				}
				return finish(turn, 'done', res)
			end
		end
	end)

	-- Turn wall.
	cq:wrap(function()
		cqueues.sleep(M.turn_timeout)
		finish(turn, 'timeout', {reason = 'turn wall exceeded'})
	end)

	-- Script file cleanup on completion.
	local function cleanup() pcall(os.remove, script_path) end
	local wrap_done = turn.on_done
	turn.on_done = function(status, res) cleanup(); wrap_done(status, res) end

	return turn
end
-- Nonblocking reap, exposed for tests that use their own controllers.
M.poll_reap = reap_once

return M
