local skynet = require "skynet.manager"
local core = require "skynet.core"
local generation, first, second = ...
assert(first == "two" and second == "words")

skynet.start(function()
	skynet.register(".child")
	warn("named child ", "ready")
	skynet.dispatch("lua", function(_, source, command)
		if command == "retire" then
			-- Acknowledge after retirement so the parent can check name reuse.
			core.command("EXIT")
			skynet.retpack(true)
		else
			assert(command == "ping" and source == skynet.localname(".parent"))
			skynet.retpack(tonumber(generation), source)
		end
	end)
end)
