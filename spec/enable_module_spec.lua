-- Regression tests for EnableModule: a module returning an event name mapped
-- to a bare function (instead of a pattern -> handler table) used to take
-- down the cqueues main loop with
--   "bad argument #1 to '(for generator)' (table expected, got function)".
-- It must now be rejected with a named log message instead.

package.path = table.concat({
	'libs/?.lua',
	'libs/?/init.lua',

	'',
}, ';') .. package.path

local busted = require'busted'
local describe = busted.describe
local it = busted.it

local ivar2 = assert(loadfile('ivar2.lua'))(nil, 'reload')
ivar2.config.channels = {}

local logs
ivar2.Log = function(self, level, msg, ...)
	table.insert(logs, { level = level, msg = string.format(msg, ...) })
end

describe('EnableModule', function()
	it('rejects an event mapped to a function instead of a handler table', function()
		logs = {}
		assert.has_no.errors(function()
			ivar2:EnableModule('broken_test', {
				PRIVMSG = function(self, source, destination) end,
			})
		end)

		-- The registered handler set must be a table so dispatch can iterate it.
		assert.is.table(ivar2.events.PRIVMSG.broken_test)
		assert.is_nil(next(ivar2.events.PRIVMSG.broken_test))

		local found
		for _, entry in ipairs(logs) do
			if(entry.level == 'error' and entry.msg:find('broken_test')) then found = true end
		end
		assert.is_true(found)

		ivar2:DisableModule('broken_test')
	end)

	it('keeps registering the good events of a partly broken module', function()
		logs = {}
		assert.has_no.errors(function()
			ivar2:EnableModule('mixed_test', {
				PRIVMSG = function(self, source, destination) end,
				NOTICE = { ['^hi$'] = function(self, source, destination) end },
			})
		end)
		assert.is.table(ivar2.events.NOTICE.mixed_test)
		assert.is_not_nil(ivar2.events.NOTICE.mixed_test['^hi$'])

		ivar2:DisableModule('mixed_test')
	end)

	it('still ignores modules that return no handlers at all', function()
		logs = {}
		assert.has_no.errors(function()
			ivar2:EnableModule('no_handlers', nil)
			ivar2:EnableModule('timer_only', {})
		end)
	end)
end)
