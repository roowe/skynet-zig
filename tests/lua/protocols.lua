local skynet = require "skynet.manager"
local loader = require "sprotoloader"

skynet.start(function()
	local launcher = assert(skynet.launch("snlua", "launcher"))
	skynet.name(".launcher", launcher)
	local loaded, err = pcall(loader.load, 1)
	assert(not loaded and err:find("nil sproto at index 1", 1, true))
	assert(skynet.newservice("protoloader"))

	local c2s = loader.load(1)
	local s2c = loader.load(2)
	local server = c2s:host "package"
	local client = s2c:host "package"
	local request = client:attach(c2s)
	local push = server:attach(s2c)

	local packet = request("get", { what = "key" }, 42)
	-- These three packets were encoded by the pinned upstream Lua CLI and C modules.
	assert(packet == "\x55\x02\x06\x56\x01\xc4\x03\x6b\x65\x01\x79")
	local kind, name, args, respond = server:dispatch(packet)
	assert(kind == "REQUEST" and name == "get" and args.what == "key")
	local reply = respond({ result = "value" })
	assert(reply == "\x55\x02\x01\x56\x01\xc4\x05\x76\x61\x07\x6c\x75\x65")
	local reply_kind, session, result = client:dispatch(reply)
	assert(reply_kind == "RESPONSE" and session == 42 and result.result == "value")

	local heartbeat = push("heartbeat")
	assert(heartbeat == "\x05\x01\x04")
	local event, method, payload, callback = client:dispatch(heartbeat)
	assert(event == "REQUEST" and method == "heartbeat" and payload == nil and callback == nil)
	print("example protocols passed")
	skynet.exit()
end)
