-- Test fixture for spec/ivar2_reload_events_spec.lua: a module loaded by the
-- reloaded core whose handler answers through the injected say(), so the spec
-- can prove the say/reply call context survives the core handover.
return {
	PRIVMSG = {
		['^%psays$'] = function(self, source, destination)
			say('hello from the reloaded core')
		end,
	},
}
