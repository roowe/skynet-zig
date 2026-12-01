include "config.path"
include "nested/service.lua"

thread = worker_floor + 1
harbor = 7
cpath = "./missing/?.so;./cservice/?.so"
bootstrap = "config_probe " .. launch_argument
