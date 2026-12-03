-- https://github.com/jnwhiteh/luasandbox
-- License: MIT

-- Arguments: <script-file> [run-token]. The token marks the end-of-run
-- markers so script output that prints a literal ":END" is not mistaken for
-- one. Run under sandbox.sh, which applies ulimits and bwrap namespaces.
-- The sandbox has no persistent state. This is intentional.

local filename = arg[1]
local framed = arg[3] == 'framed'   -- RPC protocol, see modules/codemode/frame.lua
local notools = arg[4] == 'notools'
local tok = arg[2] or ''
local token = tok
if token ~= '' then token = ' ' .. token end

-- Save what we need to have access to in order to run
local genv = getfenv(0)
local os = {
	date = genv.os.date,
	time = genv.os.time,
	difftime = genv.os.difftime,
	clock = genv.os.clock,
}
local os_exit = genv.os.exit
local string = genv.string
local table = genv.table
local type = genv.type
local print = genv.print
local floor = genv.math.floor
local loadstring = genv.loadstring
local getmetatable = genv.getmetatable
local setmetatable = genv.setmetatable
local pcall = genv.pcall
local tostring = genv.tostring
local pairs = genv.pairs
local error = genv.error
local stdout = genv.io.stdout
local open = genv.io.open
local select = genv.select
local rawset = genv.rawset
local xpcall = genv.xpcall
local traceback = genv.debug.traceback
local unpack = genv.unpack
local stderr = genv.io.stderr
local ok_cjson, cjson = pcall(require, "cjson")

-- Make a copy of the true global environment
local penv = {}
for k,v in pairs(genv) do penv[k] = v end
setmetatable(penv, getmetatable(genv))

-- Clear the true global environment so we can build it from scratch
for k,v in pairs(genv) do genv[k] = nil end
local genv_mt = {__metatable = {}}
setmetatable(genv, genv_mt)

-- This function allows you to expose global variables, as well as namespace functions
-- i.e. it accepts keys such as "tostring", as well as "string.format".

local function expose(tbl)
	for idx,key in pairs(tbl) do
		if type(key) ~= "string" then
			error("Attempt to expose a non-string key: " .. tostring(key))
		end

		-- If the key matches directly then copy it
		if penv[key] then
			genv[key] = penv[key]
			-- TODO: Error if the key isn't there
		else
			local namespace,subkey = key:match("^([^%.]+)%.(.+)$")
			local nsTbl = penv[namespace]
			if type(nsTbl) == "table" and type(nsTbl[subkey]) ~= "nil" then
				genv[namespace] = genv[namespace] or {}
				genv[namespace][subkey] = penv[namespace][subkey]
			else
				error("Attempt to expose a non-existant namespace value: " .. tostring(key))
			end
		end
	end
end

expose{
	"assert",
	"collectgarbage",		-- Should be safe in our throwaway environment, due to ulimit
	"error",
	"getfenv",				-- We should be fine with this, since they can't outside of it
	"getmetatable",
	"ipairs",
	--"load",               -- Corsix broke this one
	--"loadstring",         -- Corsix broke this one
	"next",
	"pairs",
	"pcall",
	"print",				-- Expose this as a backup, but we redefine it below
	"rawequal",
	"rawget",
	"rawset",
	"select",
	"setfenv",
	"setmetatable",
	"tonumber",
	"tostring",				-- This is REQUIRED for print to work properly
	"type",
	"unpack",
	"_VERSION",
	"xpcall",
	"os.clock",
	"os.date",
	"os.difftime",
	"os.time",
}

-- Export the strings,math and table libraries
local libs = {}
for k,v in pairs(penv.string) do table.insert(libs, "string."..k) end
for k,v in pairs(penv.math) do table.insert(libs, "math."..k) end
for k,v in pairs(penv.table) do table.insert(libs, "table."..k) end
for k,v in pairs(penv.coroutine) do table.insert(libs, "coroutine."..k) end
expose(libs)

genv._G = genv

-- Add the following lua-space split/join/concat/trim functions

local function quotemeta(i)
		return string.gsub(i, "[%%%[%]%*%.%-%?%$%^%(%)]", "%%%1")
end

local function __strsplit(re, str, lim)
	if (lim and lim <= 1) then return str end
	local pre, post = string.match(str, re)
	if (not pre) then
		return str
	end
	if (lim == 2) then
		return pre, post
	end
	return pre, __strsplit(re, post, lim and (lim - 1))
end

function genv.strsplit(del, str, lim)
	if (lim and lim <= 1) then return str end
	return __strsplit("^(.-)[" .. quotemeta(del) .. "](.*)$", str, lim)
end

function genv.strconcat(...)
	return table.concat({...})
end

function genv.strjoin(sep, ...)
	local l = select("#", ...)
	if (l == 0) then
		return
	elseif (l == 1) then
		return (...)
	end

	local t = {(...)}
	for i=2,l do
		table.insert(t, sep)
		table.insert(t, (select(i, ...)))
	end
	return table.concat(t)
end

function genv.strtrim(str)
		return str:match("%s*(.*)%s*")
end

genv.string.concat = genv.strconcat
genv.string.join = genv.strjoin
genv.string.split = genv.strsplit
genv.string.trim = genv.strtrim

-- Let's properly sandbox the string metatable
getmetatable("").__metatable = {}

-- Utility functions that let us capture and release output
local hijacknil = setmetatable({}, {__tostring=function() return "nil" end})
local function capture(...)
	local tbl = {}
	for i=1,select("#", ...) do
		local item = select(i, ...)
		if type(item) == nil then
			tbl[i] = hijacknil
		else
			tbl[i] = item
		end
	end

	return tbl
end

local function release(tbl, s)
	s = s or 1

	if s > #tbl then
		return
	end

	local item = tbl[s]
	if item == hijacknil then
		return nil, release(tbl, s + 1)
	else
		return item, release(tbl, s + 1)
	end
end



-- Framed mode: sandbox.lua owns stdout. Script print() goes to a bounded
-- buffer; only frame lines below ever reach the host stdout. tool() blocks
-- reading the host reply from stdin. See modules/codemode/ for the host side.
local MAX_OUT = 16384
local outbuf, outlen, outtrunc = {}, 0, false

local function out_push(line)
	if outlen >= MAX_OUT then
		outtrunc = true
		return
	end
	local room = MAX_OUT - outlen
	if #line > room then
		line = line:sub(1, room)
		outtrunc = true
	end
	outbuf[#outbuf + 1] = line
	outlen = outlen + #line
end

local function frame_write(s)
	stdout:write(s, "\n")
	stdout:flush()
end

if framed and not ok_cjson then
	stderr:write("framed mode requires cjson\n")
	os_exit(1)
end

local stdin_file
local call_id = 0

local function tool(name, args)
	if type(name) ~= "string" then return {error = "tool name must be a string"} end
	call_id = call_id + 1
	local okj, req = pcall(cjson.encode, {name = name, args = args or {}})
	if not okj then return {error = "args are not encodable"} end
	frame_write(("#C %d %s %s"):format(call_id, tok, req))
	local line = stdin_file and stdin_file:read("l")
	if not line then return {error = "host closed"} end
	-- #R <id> <tok> <raw>
	local id, t2, raw = line:match("^#R (%d+) (%S+) (.+)$")
	if not id or t2 ~= tok then return {error = "bad host reply"} end
	local okd, resp = pcall(cjson.decode, raw)
	if not okd or type(resp) ~= "table" then return {error = "bad host reply"} end
	if resp.error then return {error = resp.error} end
	return resp.result
end

local function capture_print(...)
	local n = select("#", ...)
	local parts = {}
	for i = 1, n do parts[i] = tostring(select(i, ...)) end
	out_push(table.concat(parts, "\t") .. "\n")
end

local function framed_fail(msg)
	frame_write(("#E %s %s"):format(tok, cjson.encode({ok = false, error = tostring(msg)})))
	os_exit(0)
end

local function main()
	if not framed then
		-- Legacy marker: shows the host that the script file opened OK.
		stdout:write("RUN:"); stdout:flush();
	end

	local file = open(filename, "r")
	if type(file) ~= "userdata" then
		if framed then framed_fail("file error") end
		print("ERR:Unexpected error running sandboxed code: file error")
		os_exit(1)
	end

	local script,err = file:read("*all")
	if type(err) ~= "nil" then
		if framed then framed_fail("read error") end
		print("ERR:Unexpected error running sandbox code: read error")
		os_exit(1)
	end

	-- A model that returns a table instead of printing it must not be handed
	-- back its own address: "table: 0x…" teaches it nothing and buys a wasted
	-- round. Framed mode renders table return values as JSON, the same shape
	-- the lookup returned them in.
	local function render_value(v)
		if type(v) == 'table' then
			local ok, encoded = pcall(cjson.encode, v)
			if ok then return encoded end
			return '<table>'
		end
		return tostring(v)
	end

	if framed then frame_write("#S " .. tok) end
	local func, err = loadstring(script, "=lua")
	if type(func) ~= "function" then
		if framed then framed_fail(err) end
		-- We officially have nothing to run, bail out with the first error
		print("ERR:" .. tostring(err))
		os_exit(1)
	else
		if framed then
			-- Framed mode (codemode) runs untrusted model output: drop the
			-- 5.1 env introspection pair so the registry-reach escape class
			-- is closed. Legacy !lua keeps them for compatibility.
			genv.getfenv, genv.setfenv = nil, nil
			genv.print = capture_print
			if not notools then genv.tool = tool end
			stdin_file = open("/dev/stdin", "r")
		end

		-- Run this script, and hope it prints something

		local handler = function(msg)
			local stack = traceback()
			stack = stack:gsub("%S+sputnik%-lua[^\n]+%s+", "")
			stack = stack:gsub("%s+%[C%]: in function 'xpcall'.+$", "")
			return tostring(msg) .. stack
		end

		local results = capture(xpcall(func, handler))
		if results[1] then
			-- pcall ran successfully; the returned values print like print()
			if framed then
				local vals = {select(2, release(results))}
				for i = 1, #vals do vals[i] = render_value(vals[i]) end
				if #vals > 0 then capture_print(unpack(vals)) end
				frame_write("#O " .. tok)
				for i = 1, #outbuf do stdout:write(outbuf[i]) end
				frame_write(("#E %s %s"):format(tok,
					cjson.encode({ok = true, truncated = outtrunc})))
			else
				stdout:flush()
				print(select(2, release(results)))
				stdout:write("\n:END" .. token)
			end
		else
			if framed then
				frame_write("#O " .. tok)
				for i = 1, #outbuf do stdout:write(outbuf[i]) end
				frame_write(("#E %s %s"):format(tok,
					cjson.encode({ok = false, error = tostring(results[2])})))
			else
				print(tostring(results[2]))
				stdout:write(":ERR" .. token)
			end
		end
	end
end

return main()

