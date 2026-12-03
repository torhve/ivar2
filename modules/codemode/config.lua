-- codemode config: read and validate ivar2.config.codemode. Fail closed: a
-- missing or broken section means the act path never triggers.
--
-- Scope: this section is sandbox and tool policy only. The act path shares
-- laiko's single model request, so the model route comes from laiko_* config
-- (laiko_api_url / laiko_api_key / laiko_model) and the request settings stay
-- fixed there: thinking enabled at low effort, server default temperature and
-- max tokens.
--
-- The older design asked a second model for a script, with its own endpoint,
-- reasoning and temperature. Those keys are still read but ignored, and laiko
-- logs one warning when a config carries them, so a stale setting does not
-- look like it still works.
--
-- Config shape (instance config file, like channels = {...}):
--   codemode = {
--     enabled      = false,           -- switch for the whole act path
--     max_rounds   = 3,               -- model -> scripts -> model cycles per turn
--     turn_timeout = 120,             -- wall-clock seconds for one turn
--     channels     = { "#halla" },    -- optional; nil = every channel allowed
--   }

local M = {}

-- Keys the two-request design used. Ignored, but worth naming in the log.
M.LEGACY_KEYS = {
	'endpoint', 'api_key', 'model', 'reasoning', 'temperature', 'max_tokens',
	'timeout', 'max_attempts', 'history_lines',
}

-- Returns (conf, nil) or (nil, reason). Never raises.
function M.read(config)
	local c = config and config.codemode
	if type(c) ~= 'table' then
		return nil, 'no codemode config section'
	end
	if c.enabled ~= true then
		return nil, 'codemode not enabled'
	end
	-- One round is one batch of scripts the model asked for, followed by a
	-- fresh model call. The cap bounds a model that keeps retrying.
	local max_rounds = tonumber(c.max_rounds) or 3
	if max_rounds < 1 or max_rounds > 8 then
		return nil, 'codemode.max_rounds must be between 1 and 8'
	end
	-- Wall clock for one turn. Rounds are capped above, but a round can spend
	-- a whole model timeout on the request plus sandbox time, so the round cap
	-- alone allows minutes. The turn stops with the exhaustion line past this.
	local turn_timeout = tonumber(c.turn_timeout) or 120
	if turn_timeout < 1 or turn_timeout > 900 then
		return nil, 'codemode.turn_timeout must be between 1 and 900 seconds'
	end
	local channels
	if c.channels ~= nil then
		if type(c.channels) ~= 'table' then
			return nil, 'codemode.channels must be a list of channel names'
		end
		channels = {}
		for _, ch in ipairs(c.channels) do
			if type(ch) ~= 'string' then return nil, 'codemode.channels entries must be strings' end
			channels[ch] = true
		end
	end
	local legacy
	for _, key in ipairs(M.LEGACY_KEYS) do
		if c[key] ~= nil then
			legacy = legacy or {}
			legacy[#legacy + 1] = key
		end
	end
	return {
		enabled = true,
		max_rounds = max_rounds,
		turn_timeout = turn_timeout,
		channels = channels,   -- nil = no allowlist
		legacy_keys = legacy,  -- nil when the config is current
	}, nil
end

-- True if destination may trigger. PMs default off (handled by the caller);
-- this only applies the channel allowlist.
function M.channel_allowed(conf, destination)
	if not conf.channels then return true end
	return conf.channels[destination] == true
end

return M
