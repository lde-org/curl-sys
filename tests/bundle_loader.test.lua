-- Runs in its own Lua state so the module's ffi.cdef declarations are not already present: this
-- is a separate process from curl.test.lua and can load the source as an `@curl-sys` chunk, the
-- way a bundle does.
local test = require("lde-test")

test.it("loads the library from package.cpath when the module has no directory", function()
	local sourcePath = assert(package.searchpath("curl-sys.init", package.path)) --[[@as string]]
	local file = assert(io.open(sourcePath, "rb"))
	local source = file:read("*a")
	file:close()
	local chunk = assert(loadstring(source, "@curl-sys"))
	local shadow = chunk() --[[@as { get: function }]]
	test.equal(type(shadow.get), "function")
end)
