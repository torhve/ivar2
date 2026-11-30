-- Test fixture for spec/ivar2_reload_events_spec.lua: a trivial module that
-- stays in the config across the simulated reload. It records dispatches in a
-- global scratch table instead of calling say() so the spec can assert on
-- delivery without depending on the say/reply call-context plumbing.
return {
	PRIVMSG = {
		['^%pkeeps$'] = function(self, source, destination)
			local hits = rawget(_G, '__ivar2_reloadtest_hits')
			if(hits) then
				table.insert(hits, { destination = destination, nick = source and source.nick })
			end
		end,
	},
}
