local skynet = require "skynet.manager"

assert(skynet.launch("idle_probe"))
error("bootstrap failed after launching a child")
