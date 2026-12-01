local skynet = require "skynet.manager"
local socket = require "skynet.socket"
local driver = require "skynet.socketdriver"
local role = ...
local body = ("\0ab\255"):rep(64 * 1024)

local function info(id)
	for _, entry in ipairs(socket.netstat()) do
		if entry.id == id then return entry end
	end
end

skynet.start(function()
	if role == "peer" then
		skynet.dispatch("lua", function(_, _, id)
			local started = skynet.now()
			assert(socket.start(id))
			driver.nodelay(id)
			assert(socket.readline(id) == "request")
			socket.pause(id)
			assert(not info(id).reading)
			assert(socket.write(id, "ready\n"))
			assert(socket.read(id, #body) == body)
			local peer = assert(info(id))
			assert(peer.address == skynet.self() and peer.read == #body + 8)
			assert(peer.rtime >= started and peer.rtime <= skynet.now())
			assert(socket.lwrite(id, {"done", "\n"}))
			socket.close(id)
			skynet.retpack(true)
		end)
		return
	end

	-- Keep a stuck wait or a failed assertion in either service bounded.
	skynet.timeout(500, function() os.exit(1) end)
	local stdin = assert(socket.stdin())
	assert(socket.readline(stdin) == "socket stdin")
	socket.close(stdin)
	assert(not socket.bind(-1))
	assert(not pcall(socket.udp))
	assert(not pcall(socket.open, "127.0.0.1", 65536))
	assert(not pcall(driver.listen, "127.0.0.1\0suffix", 0))
	assert(not pcall(driver.listen, "[::1]suffix:0"))
	assert(not pcall(driver.unpack, nil, 0))

	skynet.name(".launcher", assert(skynet.launch("snlua", "launcher")))
	local peer = assert(skynet.newservice("tcp", "peer"))
	local listener, host, port = socket.listen("127.0.0.1", 0)
	assert(host == "127.0.0.1" and port > 0)
	assert(not pcall(socket.listen, host, port))
	local finished = false
	local completion = {}
	assert(socket.start(listener, function(id, addr)
		assert(addr:match("^127%.0%.0%.1:%d+$"))
		assert(skynet.call(peer, "lua", id))
		finished = true
		skynet.wakeup(completion)
	end))
	local client = assert(socket.open(host .. ":" .. port))
	assert(socket.write(client, {"request", "\n"}))
	assert(socket.readline(client) == "ready")
	assert(socket.write(client, body))
	assert(socket.readline(client) == "done")
	assert(socket.read(client, 1) == false)
	socket.close(client)
	if not finished then skynet.wait(completion) end
	assert(info(listener).accept == 1)
	socket.close(listener)
	local refused, err = socket.open(host, port)
	assert(not refused and type(err) == "string")
	assert(#socket.netstat() == 0)
	print("lua TCP passed")
	skynet.exit()
end)
