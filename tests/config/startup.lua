include "config.path"
include "nested/service.lua"

thread = (worker_floor + 3) / 2
harbor = 14 / 2
cpath = "./missing/?.so;./cservice/?.so"
bootstrap = "config_probe " .. launch_argument
