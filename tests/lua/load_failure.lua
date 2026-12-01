service_lifetime = setmetatable({}, { __gc = function()
	print("failed lua state closed")
end })

require "missing_snlua_extension"
