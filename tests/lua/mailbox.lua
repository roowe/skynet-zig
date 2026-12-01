local first, second = ...
assert(SERVICE_NAME == "mailbox")
assert(preloaded_args == "mailbox:alpha:beta")
assert(first == "alpha" and second == "beta")

local skynet = require "skynet"
local increment = require "lua_probe"
assert(increment(41.5) == 42.5)
service_lifetime = setmetatable({}, { __gc = function()
	print("lua state closed")
end })

skynet.start(function()
	local self = skynet.self()
	assert(self == 0x07000001)
	local harbor, remote = skynet.harbor(self)
	assert(harbor == 7 and not remote)
	harbor, remote = skynet.harbor(0x08000001)
	assert(harbor == 8 and remote)

	skynet.dispatch("lua", function(session, source, tag, value)
		assert(session > 0 and source == self)
		assert(tag == "ping" and value[1] == 41)
		skynet.retpack("pong", value[1] + 1)
	end)
	local reply, number = skynet.call(skynet.address(self), "lua", "ping", { 41 })
	assert(reply == "pong" and number == 42)

	local before = skynet.now()
	skynet.sleep(1)
	assert(skynet.now() > before)
	skynet.error("lua core log", number)
	print("lua mailbox replied and timer fired")
	skynet.exit()
end)
