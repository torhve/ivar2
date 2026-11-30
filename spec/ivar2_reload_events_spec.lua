-- Regression tests for the cross-core handover in Reload().
--
-- Reload re-executes the core file to build a new bot instance while the
-- message loop keeps running on the original one, so state the running loop
-- and the newly loaded modules share must be handed over explicitly:
--
--   * events: the old code cleared package.loaded.ircevents, a cache key that
--     is never set (the require is require'core/ircevents'), so the require
--     handed back the SAME table the original core was using. Modules removed
--     from the config kept firing, and the new core was not wired into the
--     table the running loop dispatches from. ivar2.lua, slack.lua and
--     zulip.lua all carried the same copy of this code.
--
--   * the per-coroutine say/reply call contexts (ivar2.lua only): as a
--     chunk-local each core got its own table, so the running loop pushed a
--     context into the old core's table while a reloaded handler's say()
--     looked in the new core's table -- every module went mute after a reload.

package.path = table.concat({
    'libs/?.lua',
    'libs/?/init.lua',

    '',
}, ';') .. package.path

local cqueues = require'cqueues'
local busted = require'busted'
local describe = busted.describe
local it = busted.it

local tmpdir = os.getenv('TMPDIR') or '/tmp'
local configPath = tmpdir .. '/ivar2_reload_events_spec_config.lua'
local dbPath = tmpdir .. '/ivar2_reload_events_spec.sqlite3'

local function writeConfig(moduleList)
    local f = assert(io.open(configPath, 'w'))
    f:write(table.concat({
        'return {\n',
        '    uri = "irc://localhost:1",\n',
        '    password = "not-a-real-token",\n',
        '    modules = { ', moduleList, ' },\n',
        '    kvsqlpath = "', dbPath, '",\n',
        '}\n',
    }))
    f:close()
end

-- Reload pulls the core subsystems in with loadfile(), not require(), so
-- package.loaded stubs never reach them. Shadow loadfile for those three
-- (core/control.lua would otherwise create a FIFO in the working directory)
-- and keep real behaviour for the core file itself and the config file.
local realLoadfile = loadfile
local function stubCoreLoadfile(controlCaptured)
    return function(path)
        if(path == 'core/control.lua') then
            return function(bot)
                controlCaptured.bot = bot
                return { close = function() end }
            end
        elseif(path == 'core/webserver.lua') then
            return function() return { start = function() end, stop = function() end } end
        elseif(path == 'core/x0.lua') then
            return function() return function() end end
        end
        return realLoadfile(path)
    end
end

-- Build a bot from `coreFile`, pre-register one module that stays in the
-- config and one that is dropped from it, then run a real Reload() and stash
-- everything the assertions need on `spec`.
local function reloadBot(spec, coreFile)
    local ivar2 = assert(realLoadfile(coreFile))(configPath, 'reload')
    spec.logs = {}
    ivar2.Log = function(self, level, msg, ...)
        table.insert(spec.logs, { level = level, msg = string.format(msg, ...) })
    end
    ivar2.config = { channels = {} }
    ivar2.timers = {}
    ivar2.Timer = function() end
    ivar2.webserver = { start = function() end, stop = function() end }
    ivar2.control = { close = function() end }
    ivar2.persist = {}

    -- The fixture module records deliveries in this global scratch table; the
    -- inline handlers below share it, so every delivery lands in one place.
    spec.hits = {}
    rawset(_G, '__ivar2_reloadtest_hits', spec.hits)
    spec.said = {}
    local captureSay = function(self, destination, source, msg)
        table.insert(spec.said, { destination = destination, nick = source and source.nick, msg = msg })
    end
    ivar2.Say = captureSay

    local controlCaptured = {}
    _G.loadfile = stubCoreLoadfile(controlCaptured)

    ivar2:EnableModule('reloadtest_keeps', {
        PRIVMSG = { ['^%pkeeps$'] = function(self, source, destination)
            table.insert(spec.hits, { destination = destination, nick = source and source.nick })
        end },
    })
    ivar2:EnableModule('reloadtest_stale', {
        PRIVMSG = { ['%pstale'] = function(self, source, destination)
            table.insert(spec.hits, { destination = destination, nick = source and source.nick })
        end },
    })

    spec.oldEvents = ivar2.events

    local cqueue = cqueues.new()
    cqueue:wrap(function()
        ivar2:Reload()
    end)
    spec.reloadOk, spec.reloadErr = pcall(assert_loop, cqueue, TEST_TIMEOUT)
    _G.loadfile = realLoadfile

    spec.newCore = controlCaptured.bot
    if(spec.newCore) then
        spec.newCore.Say = captureSay
    end

    return ivar2
end

-- Dispatch the way the message loops do: inside a coroutine of a cqueues loop.
local function dispatch(ivar2, message, destination)
    local source = { nick = 'u', mask = 'u!a@b' }
    local cqueue = cqueues.new()
    cqueue:wrap(function()
        ivar2:DispatchCommand('PRIVMSG', message, source, destination)
    end)
    assert_loop(cqueue, TEST_TIMEOUT)
end

local function assertNoErrorLogs(spec)
    for _, entry in ipairs(spec.logs) do
        assert.is_not.equal('error', entry.level, 'unexpected error log: ' .. entry.msg)
    end
end

describe('Reload core handover', function()
    local spec

    before_each(function()
        spec = {}
    end)

    teardown(function()
        os.remove(configPath)
        os.remove(dbPath)
        rawset(_G, '__ivar2_reloadtest_hits', nil)
    end)

    for _, coreFile in ipairs({ 'ivar2.lua', 'slack.lua', 'zulip.lua' }) do
        it(coreFile .. ': replaces the events table so removed modules stop firing', function()
            writeConfig('"reloadtest_keeps"')
            local ivar2 = reloadBot(spec, coreFile)

            assert.is_true(spec.reloadOk, 'Reload raised: ' .. tostring(spec.reloadErr))
            assertNoErrorLogs(spec)

            local newCore = spec.newCore
            assert.is.table(newCore, 'control stub was never constructed -- Reload did not complete')

            -- The running core and the new core must share one fresh events table.
            assert.is_true(ivar2.events ~= spec.oldEvents, 'events table was not replaced')
            assert.is_true(ivar2.events == newCore.events, 'running core not wired to refreshed table')

            -- Core events survive the refresh.
            assert.is.table(newCore.events.PING, 'core events missing from refreshed table')
            assert.is.table(newCore.events.PING.core)

            -- The kept module is registered fresh from the config module file.
            assert.is.table(newCore.events.PRIVMSG.reloadtest_keeps)
            -- The module removed from the config is gone from the table.
            assert.is_nil(newCore.events.PRIVMSG.reloadtest_stale,
                'stale module handlers survived the reload')

            -- End-to-end through the running core: the reloaded handler is
            -- reachable, the dropped one is not.
            dispatch(ivar2, '!keeps', '#chan')
            dispatch(ivar2, '!stale', '#chan')
            assert.are_equal(1, #spec.hits, 'unexpected deliveries: ' .. #spec.hits)
            assert.are_equal('#chan', spec.hits[1] and spec.hits[1].destination)
        end)
    end

    it('ivar2.lua: keeps say() working for handlers loaded by the reloaded core', function()
        writeConfig('"reloadtest_sayer"')
        local ivar2 = reloadBot(spec, 'ivar2.lua')

        assert.is_true(spec.reloadOk, 'Reload raised: ' .. tostring(spec.reloadErr))
        assert.is.table(spec.newCore, 'control stub was never constructed -- Reload did not complete')

        dispatch(ivar2, '!says', '#chan')
        assertNoErrorLogs(spec)

        assert.are_equal(1, #spec.said,
            'handler from the reloaded core could not say() (call contexts not shared across cores)')
        assert.are_equal('hello from the reloaded core', spec.said[1] and spec.said[1].msg)
        assert.are_equal('#chan', spec.said[1] and spec.said[1].destination)
        assert.are_equal('u', spec.said[1] and spec.said[1].nick)
    end)
end)
