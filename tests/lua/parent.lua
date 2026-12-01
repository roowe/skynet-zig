local skynet = require "skynet.manager"
local core = require "skynet.core"

skynet.start(function()
	assert(core.command("REG", ".parent") == "parent")
	local launcher = assert(skynet.launch("snlua", "launcher"))
	skynet.name(".launcher", launcher)
	assert(skynet.localname(".launcher") == launcher)
	assert(not pcall(skynet.newservice, "absent_child"))
	assert(not skynet.launch("absent_module"))

	for i = 1, 2 do
		local child = assert(skynet.newservice("named_child", i, "two words"))
		assert(skynet.localname(".child") == child)
		assert(not core.command("REG", ".child"))
		skynet.name(".alias", child)
		local reply, sender = skynet.call(".alias", "lua", "ping")
		assert(reply == i and sender == skynet.self())
		assert(skynet.call(".child", "lua", "retire"))
		assert(not skynet.localname(".child") and not skynet.localname(".alias"))
		assert(not skynet.send(".alias", "lua", "gone"))
		assert(not core.command("NAME", ".retired " .. skynet.address(child)))
	end

	assert(not skynet.launch("named_probe", "fail"))
	assert(not skynet.localname(".native"))
	local native = assert(skynet.launch("named_probe", "run"))
	assert(skynet.localname(".native") == native)
	print("local services passed")
	skynet.exit()
end)
