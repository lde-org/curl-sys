local test = require("lde-test")
local curl = require("curl-sys")

test.it("GET returns 200 for lde.sh", function()
	local res, err = curl.get("https://lde.sh")
	test.falsy(err)
	test.truthy(res)
	test.equal(res.status, 200)
end)

test.it("GET returns 200 for httpbin.org", function()
	local res, err = curl.get("https://httpbin.org/get")
	test.falsy(err)
	test.truthy(res)
	test.equal(res.status, 200)
	test.truthy(res.body:find("url"))
end)

test.it("GET populates effectiveUrl and totalTime", function()
	local res, err = curl.get("https://httpbin.org/get")
	test.falsy(err)
	test.truthy(res)
	test.truthy(res.effectiveUrl)
	test.truthy(res.totalTime > 0)
end)

test.it("POST sends body and returns 200", function()
	local res, err = curl.post("https://httpbin.org/post", "hello=world", {
		headers = { ["Content-Type"] = "application/x-www-form-urlencoded" }
	})
	test.falsy(err)
	test.truthy(res)
	test.equal(res.status, 200)
	test.truthy(res.body:find("hello"))
end)

test.it("request follows redirects by default", function()
	local res, err = curl.get("http://example.com")
	test.falsy(err)
	test.truthy(res)
	test.equal(res.status, 200)
end)

test.it("request with custom method works", function()
	local res, err = curl.request({ url = "https://httpbin.org/put", method = "PUT", body = "{}", headers = { ["Content-Type"] = "application/json" } })
	test.falsy(err)
	test.truthy(res)
	test.equal(res.status, 200)
end)

test.it("HEAD has no body, and does not wait for one", function()
	const url = "https://lde.sh/"
	const res = assert(curl.request({ url = url, method = "HEAD", timeout = 10 }))
	test.equal(res.status, 200)
	test.equal(res.body, "")
	test.greater(#assert(curl.request({ url = url })).body, 0, "the next request has one again")
	const batch = curl.batch()
	batch:add(url, { method = "head", timeout = 10 })
	const results = batch:runAll()
	test.equal(results[1].status, 200)
	test.equal(results[1].body, "")
end)

test.it("download writes file to disk", function()
	local path = os.tmpname()
	local ok, err = curl.download("https://httpbin.org/get", path)
	test.falsy(err)
	test.truthy(ok)
	local f = io.open(path, "r")
	test.truthy(f)
	local content = f:read("*a")
	f:close()
	os.remove(path)
	test.truthy(content:find("url"))
end)

test.it("download gives the status, also of an error page", function()
	local path = os.tmpname()
	local ok, err, status = curl.download("https://github.com/lde-org/curl-sys/no-such-page", path)
	os.remove(path)
	test.truthy(ok, err)
	test.equal(status, 404)
end)

test.it("download follows redirects and writes a non-empty tar.gz", function()
	local path = os.tmpname() .. ".tar.gz"
	local ok, err = curl.download("https://github.com/hoelzro/lua-term/archive/0.08.tar.gz", path)
	test.falsy(err)
	test.truthy(ok)
	local f = io.open(path, "rb")
	test.truthy(f)
	local magic = f:read(2)
	f:close()
	os.remove(path)
	-- gzip magic bytes: 0x1f 0x8b
	test.equal(magic, "\31\139")
end)

test.it("request calls progress callback", function()
	local called = 0
	---@param dltotal number
	---@param dlnow number
	---@param ultotal number
	---@param ulnow number
	---@type curl.CurlProgressCallback
	local progress = function(dltotal, dlnow, ultotal, ulnow)
		called = called + 1
		return nil
	end
	local res, err = curl.request({
		url = "https://httpbin.org/get",
		progress = progress,
	})
	test.falsy(err)
	test.truthy(res)
	test.equal(res.status, 200)
	test.truthy(called > 0)
end)

test.it("request progress callback can abort", function()
	local count = 0
	local res, err = curl.request({
		url = "https://httpbin.org/get",
		---@param dltotal number
		---@param dlnow number
		---@param ultotal number
		---@param ulnow number
		progress = function(dltotal, dlnow, ultotal, ulnow)
			count = count + 1
			return true -- abort immediately
		end,
	})
	test.truthy(err)
	test.falsy(res)
	test.equal(count, 1)
end)

test.it("request progress survives more requests than LuaJIT has callback slots", function()
	-- No network: the transfer fails at once, but a callback cast per request would still run out.
	for _ = 1, 5000 do
		local res, err = curl.request({ url = "nosuch://x", progress = function() end })
		test.falsy(res)
		test.equal(err, "Unsupported protocol")
	end
end)

test.it("download calls progress callback", function()
	local path = os.tmpname()
	local called = 0
	---@param dltotal number
	---@param dlnow number
	---@param ultotal number
	---@param ulnow number
	---@type curl.CurlProgressCallback
	local progress = function(dltotal, dlnow, ultotal, ulnow)
		called = called + 1
		return nil
	end
	local ok, err = curl.download("https://httpbin.org/get", path, { progress = progress })
	os.remove(path)
	test.falsy(err)
	test.truthy(ok)
	test.truthy(called > 0)
end)

test.it("download progress callback can abort", function()
	local path = os.tmpname()
	local count = 0
	local ok, err = curl.download("https://httpbin.org/get", path, {
		---@param dltotal number
		---@param dlnow number
		---@param ultotal number
		---@param ulnow number
		progress = function(dltotal, dlnow, ultotal, ulnow)
			count = count + 1
			return true -- abort immediately
		end,
	})
	os.remove(path)
	test.truthy(err)
	test.falsy(ok)
	test.equal(count, 1)
end)

test.it("download honors opts.timeout instead of hanging", function()
	-- A blackhole IP drops the SYN, so the connect blocks until the total
	-- timeout fires. Without the timeout option this transfer would hang
	-- forever (regression: curl.download used to ignore opts.timeout).
	local path = os.tmpname()
	local ok, err = curl.download("http://10.255.255.1:81/stall", path, { timeout = 5 })
	os.remove(path)
	test.falsy(ok)
	test.truthy(err)
	test.truthy(err:find("Timeout"), "expected a timeout error, got: " .. tostring(err))
end)

-- ── Batch (multi) transfers ────────────────────────────────────────────────

test.it("batch runs parallel GETs and preserves add order", function()
	local b, err = curl.batch()
	test.falsy(err)
	test.truthy(b)
	test.equal(b:add("https://httpbin.org/get"), 1)
	test.equal(b:add("https://httpbin.org/get"), 2)
	test.equal(b:add("https://httpbin.org/get"), 3)

	local results = b:runAll()
	b:close()

	test.equal(#results, 3)
	for _, r in ipairs(results) do
		test.equal(r.ok, true)
		test.equal(r.status, 200)
		test.truthy(assert(r.body):find("url"))
		test.truthy(r.effectiveUrl)
		test.truthy(r.totalTime and r.totalTime > 0)
	end
end)

test.it("batch POST sends body and returns 200", function()
	local b = curl.batch()
	test.truthy(b)
	b:add("https://httpbin.org/post", {
		method = "POST",
		body = "hello=world",
		headers = { ["Content-Type"] = "application/x-www-form-urlencoded" },
	})
	local results = b:runAll()
	b:close()

	local first = assert(results[1])
	test.equal(first.ok, true)
	test.equal(first.status, 200)
	test.truthy(assert(first.body):find("hello"))
end)

test.it("batch request with custom method works", function()
	local b = curl.batch()
	test.truthy(b)
	b:add("https://httpbin.org/put", {
		method = "PUT",
		body = "{}",
		headers = { ["Content-Type"] = "application/json" },
	})
	local results = b:runAll()
	b:close()

	local first = assert(results[1])
	test.equal(first.ok, true)
	test.equal(first.status, 200)
end)

test.it("batch follows redirects by default", function()
	local b = curl.batch()
	test.truthy(b)
	b:add("http://example.com")
	local results = b:runAll()
	b:close()

	local first = assert(results[1])
	test.equal(first.ok, true)
	test.equal(first.status, 200)
end)

test.it("batch download writes files to disk", function()
	local path1 = os.tmpname()
	local path2 = os.tmpname()
	local b = curl.batch()
	test.truthy(b)
	b:add("https://httpbin.org/get", { path = path1 })
	b:add("https://httpbin.org/get", { path = path2 })
	local results = b:runAll()
	b:close()

	local first = assert(results[1])
	local second = assert(results[2])
	test.equal(first.ok, true)
	test.equal(first.path, path1)
	test.equal(second.ok, true)
	test.equal(second.path, path2)

	for _, p in ipairs({ path1, path2 }) do
		local f = io.open(p, "r")
		test.truthy(f)
		if f then
			local content = f:read("*a")
			f:close()
			os.remove(p)
			test.truthy(content:find("url"))
		end
	end
end)

test.it("batch reports per-transfer errors", function()
	local b = curl.batch()
	test.truthy(b)
	b:add("https://httpbin.org/get")
	b:add("http://nonexistent.invalid.host/get", { timeout = 5 })
	local results = b:runAll()
	b:close()

	local first = assert(results[1])
	local second = assert(results[2])
	test.equal(first.ok, true)
	test.equal(first.status, 200)
	test.equal(second.ok, false)
	test.truthy(second.err)
end)

test.it("batch add with unwritable path reports error", function()
	local b = curl.batch()
	test.truthy(b)
	b:add("https://httpbin.org/get", { path = "/nonexistent-dir/foo.bin" })
	local results = b:runAll()
	b:close()

	local first = assert(results[1])
	test.equal(first.ok, false)
	test.truthy(assert(first.err):find("fopen"))
end)

test.it("batch progress callback reports done/total", function()
	local done, total = 0, 0
	local b = curl.batch({
		---@param d number
		---@param t number
		progress = function(d, t)
			done = d
			total = t
		end,
	})
	test.truthy(b)
	b:add("https://httpbin.org/get")
	b:add("https://httpbin.org/get")
	local results = b:runAll()
	b:close()

	test.equal(#results, 2)
	test.equal(total, 2)
	test.equal(done, 2)
end)

test.it("batch per-transfer progress callback can abort", function()
	local count = 0
	local b = curl.batch()
	test.truthy(b)
	b:add("https://httpbin.org/get", {
		---@param dltotal number
		---@param dlnow number
		---@param ultotal number
		---@param ulnow number
		progress = function(dltotal, dlnow, ultotal, ulnow)
			count = count + 1
			return true -- abort immediately
		end,
	})
	local results = b:runAll()
	b:close()

	local first = assert(results[1])
	test.equal(first.ok, false)
	test.truthy(first.err)
	test.equal(count, 1)
end)

test.it("batch pump/wait drive transfers incrementally", function()
	local b = curl.batch()
	test.truthy(b)
	b:add("https://httpbin.org/get")
	b:add("https://httpbin.org/get")

	local running = b:pump()
	while running > 0 do
		b:wait(50)
		running = b:pump()
	end

	local results = b:results()
	b:close()
	local first = assert(results[1])
	local second = assert(results[2])
	test.equal(first.ok, true)
	test.equal(first.status, 200)
	test.equal(second.ok, true)
	test.equal(second.status, 200)
end)

test.it("batch results before completion report unfinished transfers", function()
	local b = curl.batch()
	test.truthy(b)
	b:add("https://httpbin.org/get")
	local results = b:results()
	b:close()

	local first = assert(results[1])
	test.equal(first.ok, false)
	test.equal(first.err, "transfer not finished")
end)

test.it("batch has the headers and the status of a download", function()
	local path = os.tmpname()
	local batch = curl.batch()
	batch:add("https://lde.sh", { path = path })
	local result = batch:runAll()[1]
	batch:close()
	os.remove(path)
	test.equal(result.status, 200)
	test.truthy(result.headers["content-type"]:find("text/html", 1, true))
end)

test.it("sends a body with zero bytes", function()
	local opts = { headers = { ["Content-Type"] = "application/octet-stream" } }
	local single = assert(curl.post("https://httpbin.org/post", "a\0b", opts))
	test.truthy(single.body:find('"Content-Length": "3"', 1, true))

	local batch = curl.batch()
	batch:add("https://httpbin.org/post", { method = "POST", body = "a\0b", headers = opts.headers })
	test.truthy(batch:runAll()[1].body:find('"Content-Length": "3"', 1, true))
	batch:close()
end)

test.it("batch cancels one transfer and goes on with the others", function()
	local batch = curl.batch()
	local cancelled = batch:add("https://httpbin.org/delay/5")
	local other = batch:add("https://lde.sh")
	batch:pump()
	batch:cancel(cancelled)
	local results = batch:runAll()
	test.equal(results[cancelled].err, "cancelled")
	test.equal(results[other].status, 200)
	test.equal(batch.doneCount, 2)
	batch:close()
end)

test.it("batch survives more transfers than LuaJIT has callback slots", function()
	local batch = curl.batch()
	for _ = 1, 5000 do
		local index = batch:add("nosuch://x", { progress = function() end })
		while batch:pump() > 0 do end
		local result = batch:take(index)
		test.equal(result.err, "Unsupported protocol")
	end
	batch:close()
end)

test.it("a certificate is checked for each connection, also after a good one", function()
	local function get(url)
		local batch = assert(curl.batch())
		batch:add(url)
		local result = assert(batch:runAll()[1])
		batch:close()
		return result
	end
	test.truthy(get("https://example.com").ok)
	for _, host in ipairs({ "expired", "wrong.host", "self-signed", "untrusted-root" }) do
		local result = get("https://" .. host .. ".badssl.com/")
		test.falsy(result.ok, host)
		test.equal(result.code, 60, host .. ": " .. tostring(result.err))
	end
	test.truthy(get("https://www.wikipedia.org").ok)
end)

test.it("more transfers than connections all arrive", function()
	local batch = assert(curl.batch({ maxHostConnections = 2 }))
	for _ = 1, 8 do batch:add("https://example.com") end
	for _, result in ipairs(batch:runAll()) do test.equal(result.status, 200) end
	batch:close()
end)
