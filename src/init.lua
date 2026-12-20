local ffi = require("ffi")
local buffer = require("string.buffer")

ffi.cdef [[
  typedef struct CURL CURL;
  typedef int CURLcode;
  typedef int CURLoption;
  typedef int CURLINFO;
  typedef long long curl_off_t;

  typedef struct curl_slist {
    char *data;
    struct curl_slist *next;
  } curl_slist;

  typedef size_t (*curl_write_callback)(char *ptr, size_t size, size_t nmemb, void *userdata);
  typedef int (*curl_xferinfo_callback)(void *clientp, curl_off_t dltotal, curl_off_t dlnow, curl_off_t ultotal, curl_off_t ulnow);

  /* CURLoption values (CINIT macro: type*10000 + num) */
  /* OBJECTPOINT = 10000, FUNCTIONPOINT = 20000, LONG = 0, OFF_T = 30000 */

  CURL *curl_easy_init(void);
  CURLcode curl_easy_setopt(CURL *curl, CURLoption option, ...);
  CURLcode curl_easy_perform(CURL *curl);
  void curl_easy_cleanup(CURL *curl);
  CURLcode curl_easy_getinfo(CURL *curl, CURLINFO info, ...);
  void curl_easy_reset(CURL *curl);
  const char *curl_easy_strerror(CURLcode errornum);

  struct curl_slist *curl_slist_append(struct curl_slist *list, const char *string);
  void curl_slist_free_all(struct curl_slist *list);

  CURLcode curl_global_init(long flags);
  void curl_global_cleanup(void);

  typedef struct FILE FILE;
  FILE *fopen(const char *path, const char *mode);
  int fclose(FILE *f);

  struct curl_blob {
    void *data;
    size_t len;
    unsigned int flags;
  };
]]

local here = debug.getinfo(1, "S").source:sub(2):match("(.*[/\\])")
local libname = jit.os == "Windows" and "curl.dll" or (jit.os == "OSX" and "libcurl.dylib" or "libcurl.so")
-- From a directory the library sits beside this file. In a bundle the module has no directory, and
-- the bundle has written its native libraries out under `.lde-native` on package.cpath; in an APK
-- neither applies, and the loader finds the library by name in the app's native library directory.
local libStem = libname:match("^(.+)%.[^.]+$") or libname
local libPath = here ~= nil and here .. libname
	or package.searchpath("curl-sys/" .. libStem, package.cpath)
	or libname
local lib = ffi.load(libPath)

lib.curl_global_init(3) -- CURL_GLOBAL_ALL

-- CURLoption constants
local OPT = {
	URL              = 10002,
	WRITEFUNCTION    = 20011,
	WRITEDATA        = 10001,
	HTTPHEADER       = 10023,
	POSTFIELDS       = 10015,
	CUSTOMREQUEST    = 10036,
	FOLLOWLOCATION   = 52,
	TIMEOUT          = 13,
	VERBOSE          = 41,
	USERAGENT        = 10018,
	USERNAME         = 10173,
	PASSWORD         = 10174,
	SSL_VERIFYPEER   = 64,
	SSL_VERIFYHOST   = 81,
	CAINFO           = 10065,
	CAPATH           = 10097,
	CAINFO_BLOB      = 40309,
	NOPROGRESS       = 43,
	XFERINFOFUNCTION = 20219
}

-- The CA source is chosen here, at runtime, and never left to libcurl's compiled-in default.
-- CMake only auto-detects a bundle when it does not think it is cross-compiling; a cross build it
-- fails to recognize (no toolchain file, just a --target compiler) picks up the build machine's
-- /etc/ssl path, which does not exist on a phone, and every HTTPS transfer then fails with
-- CURLE_SSL_CACERT_BADFILE (77) -- "problem with the SSL CA cert (path? access rights?)".
-- `build.lua` also passes -DCURL_CA_BUNDLE=none/-DCURL_CA_PATH=none, but older or third-party
-- builds may still carry a path, so `applyCa` clears both before setting the real source.

--- @param path string
local function isFile(path)
	local file = io.open(path, "rb")
	if file == nil then return false end
	local readable = file:read(1) ~= nil
	file:close()
	return readable
end

--- @param path string
--- @return boolean
local function isDir(path)
	local file = io.open(path, "rb")
	if file == nil then return false end
	file:close()
	return true
end

local ANDROID_CA_DIRS = { "/apex/com.android.conscrypt/cacerts", "/system/etc/security/cacerts" }
local CA_FILE_CANDIDATES = {
	"/etc/ssl/certs/ca-certificates.crt",
	"/etc/pki/tls/certs/ca-bundle.crt",
	"/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem",
	"/usr/local/share/certs/ca-root-nss.crt",
	"/etc/ssl/ca-bundle.pem",
	"/etc/ssl/cert.pem",
}

local isAndroid = rawget(_G, "LDE_ANDROID_APP") ~= nil or os.getenv("ANDROID_ROOT") ~= nil
	or isDir(ANDROID_CA_DIRS[1]) or isDir(ANDROID_CA_DIRS[2])

local caFile --- @type string? # handed to CURLOPT_CAINFO
local caPath --- @type string? # handed to CURLOPT_CAPATH
local caBlob --- @type curl_blob? # struct curl_blob storage
local caBlobPtr --- @type ffi.ptr<curl_blob>? # the struct curl_blob* libcurl is given
local caBlobPem --- @type string? # the PEM `caBlob` points into; kept alive for the process

if jit.os ~= "Windows" then
	local bundled = here and (here .. "cacert.pem")
	local envFile = os.getenv("CURL_CA_BUNDLE")
	if envFile == nil or envFile == "" then envFile = os.getenv("SSL_CERT_FILE") end
	local envDir = os.getenv("CURL_CA_PATH")
	if envDir == nil or envDir == "" then envDir = os.getenv("SSL_CERT_DIR") end

	if bundled ~= nil and isFile(bundled) then
		caFile = bundled
	elseif envFile ~= nil and isFile(envFile) then
		caFile = envFile
	elseif isAndroid then
		-- The Conscrypt APEX carries the current roots on Android 14+; /system is the base store.
		for _, dir in ipairs(ANDROID_CA_DIRS) do
			if isDir(dir) then
				caPath = dir
				break
			end
		end
		-- Termux without an Android system image (e.g. the termux-docker CI container) still ships
		-- its own maintained bundle under $PREFIX.
		if caPath == nil then
			local prefix = os.getenv("PREFIX")
			if prefix == nil or prefix == "" then prefix = "/data/data/com.termux/files/usr" end
			local termuxBundle = prefix .. "/etc/tls/cert.pem"
			if isFile(termuxBundle) then caFile = termuxBundle end
		end
	else
		for _, candidate in ipairs(CA_FILE_CANDIDATES) do
			if isFile(candidate) then
				caFile = candidate
				break
			end
		end

		if caFile == nil then
			if envDir ~= nil and isDir(envDir) then
				caPath = envDir
			elseif isDir("/etc/ssl/certs") then
				caPath = "/etc/ssl/certs"
			end
		end
	end

	if caFile == nil and caPath == nil then
		-- No usable store on this system after all: fall back to the Mozilla roots bundled next to
		-- the binding at build time.
		local ok, pem = pcall(require, "curl-sys.cacert")
		if ok and type(pem) == "string" and #pem > 0 then
			caBlobPem = pem
			caBlob = ffi.new("struct curl_blob")
			caBlob.data = ffi.cast("void *", caBlobPem)
			caBlob.len = #caBlobPem
			caBlob.flags = 0 -- CURL_BLOB_NOCOPY: the string in caBlobPem stays alive above
			caBlobPtr = ffi.cast("struct curl_blob *", caBlob)
		end
	end
end

--- Points an easy handle at this process's CA source. Setting CAINFO and CAPATH marks them as
--- custom even when the value is NULL, which is what stops libcurl from substituting
--- CURL_CA_BUNDLE/CURL_CA_PATH from its config header for the option left unset here.
---@param handle ffi.ptr<CURL>
local function applyCa(handle)
	if caFile ~= nil then
		lib.curl_easy_setopt(handle, OPT.CAINFO, caFile)
		lib.curl_easy_setopt(handle, OPT.CAPATH, ffi.cast("char *", nil))
	elseif caPath ~= nil then
		lib.curl_easy_setopt(handle, OPT.CAINFO, ffi.cast("char *", nil))
		lib.curl_easy_setopt(handle, OPT.CAPATH, caPath)
	elseif caBlobPtr ~= nil then
		lib.curl_easy_setopt(handle, OPT.CAINFO, ffi.cast("char *", nil))
		lib.curl_easy_setopt(handle, OPT.CAPATH, ffi.cast("char *", nil))
		lib.curl_easy_setopt(handle, OPT.CAINFO_BLOB, caBlobPtr)
	end
end

-- CURLINFO constants
local INFO      = {
	RESPONSE_CODE = 0x200002,
	TOTAL_TIME    = 0x300003,
	CONTENT_TYPE  = 0x100012,
	EFFECTIVE_URL = 0x100001
}

--- @alias curl.CurlProgressCallback fun(dltotal: number, dlnow: number, ultotal: number, ulnow: number): boolean|number|nil

--- @class curl.CurlResponse
--- @field status number HTTP status code
--- @field body string Response body
--- @field contentType string|nil Content-Type header value
--- @field effectiveUrl string|nil Final URL after redirects
--- @field totalTime number Total request time in seconds

--- @class curl.CurlOptions
--- @field url? string Request URL
--- @field method? string HTTP method (default: GET)
--- @field headers? table<string,string> Extra request headers
--- @field body? string Request body (sets POST if method not specified)
--- @field timeout? number Timeout in seconds
--- @field followRedirects? boolean Follow redirects (default: true)
--- @field verbose? boolean Enable verbose output
--- @field useragent? string User-Agent string
--- @field username? string Username for auth
--- @field password? string Password for auth
--- @field verifySsl? boolean Verify SSL cert (default: true)
--- @field progress? curl.CurlProgressCallback Progress callback; return truthy to abort

-- pre-allocated output slots reused across requests
local statusOut = ffi.new("long[1]")
local timeOut   = ffi.new("double[1]")
local ctOut     = ffi.new("char*[1]")
local urlOut    = ffi.new("char*[1]")

-- persistent write buffer and callback
local buf       = buffer.new()
local writeCb   = ffi.cast("curl_write_callback", function(ptr, size, nmemb, _)
	local len = size * nmemb
	buf:putcdata(ptr, len)
	return len
end)

-- persistent curl handle reused across requests
local handle    = lib.curl_easy_init()
assert(handle ~= nil, "curl_easy_init failed")

---@param opt number
---@param val number
local function setlong(opt, val)
	lib.curl_easy_setopt(handle, opt, ffi.cast("long", val))
end

--- Perform an HTTP request.
--- @param opts curl.CurlOptions
--- @return curl.CurlResponse|nil, string|nil
local function request(opts)
	lib.curl_easy_reset(handle)
	buf:reset()

	lib.curl_easy_setopt(handle, OPT.URL, opts.url)
	lib.curl_easy_setopt(handle, OPT.WRITEFUNCTION, writeCb)
	setlong(OPT.FOLLOWLOCATION, (opts.followRedirects == false) and 0 or 1)
	setlong(OPT.SSL_VERIFYPEER, (opts.verifySsl == false) and 0 or 1)
	setlong(OPT.SSL_VERIFYHOST, (opts.verifySsl == false) and 0 or 2)
	applyCa(handle)

	if opts.timeout then setlong(OPT.TIMEOUT, opts.timeout) end
	if opts.verbose then setlong(OPT.VERBOSE, 1) end
	if opts.useragent then lib.curl_easy_setopt(handle, OPT.USERAGENT, opts.useragent) end
	if opts.username then lib.curl_easy_setopt(handle, OPT.USERNAME, opts.username) end
	if opts.password then lib.curl_easy_setopt(handle, OPT.PASSWORD, opts.password) end

	local progressCb
	if opts.progress then
		local progress = opts.progress
		progressCb = ffi.cast("curl_xferinfo_callback", function(_, dltotal, dlnow, ultotal, ulnow)
			if progress(assert(tonumber(dltotal)), assert(tonumber(dlnow)),
				assert(tonumber(ultotal)), assert(tonumber(ulnow))) then
				return 1
			end
			return 0
		end)
		setlong(OPT.NOPROGRESS, 0)
		lib.curl_easy_setopt(handle, OPT.XFERINFOFUNCTION, progressCb)
	end

	-- headers
	local slist = nil
	if opts.headers then
		for k, v in pairs(opts.headers) do
			slist = lib.curl_slist_append(slist, k .. ": " .. v)
		end
		lib.curl_easy_setopt(handle, OPT.HTTPHEADER, slist)
	end

	-- method / body
	local method = opts.method and opts.method:upper()
	if opts.body then
		lib.curl_easy_setopt(handle, OPT.POSTFIELDS, opts.body)
		if method and method ~= "POST" then
			lib.curl_easy_setopt(handle, OPT.CUSTOMREQUEST, method)
		end
	elseif method and method ~= "GET" then
		lib.curl_easy_setopt(handle, OPT.CUSTOMREQUEST, method)
	end

	local code = lib.curl_easy_perform(handle)
	-- A callback holds one of the few slots LuaJIT has for them until it is freed, and the handle is
	-- reset before it is used again, so nothing calls this one after the transfer.
	if progressCb then progressCb:free() end
	if code ~= 0 then
		if slist then lib.curl_slist_free_all(slist) end
		return nil, ffi.string(lib.curl_easy_strerror(code))
	end

	lib.curl_easy_getinfo(handle, INFO.RESPONSE_CODE, statusOut)
	lib.curl_easy_getinfo(handle, INFO.TOTAL_TIME, timeOut)
	lib.curl_easy_getinfo(handle, INFO.CONTENT_TYPE, ctOut)
	lib.curl_easy_getinfo(handle, INFO.EFFECTIVE_URL, urlOut)

	local result = {
		status       = assert(tonumber(statusOut[0])),
		body         = buf:tostring(),
		totalTime    = assert(tonumber(timeOut[0])),
		contentType  = ctOut[0] ~= nil and ffi.string(ctOut[0]) or nil,
		effectiveUrl = urlOut[0] ~= nil and ffi.string(urlOut[0]) or nil
	}

	if slist then lib.curl_slist_free_all(slist) end

	return result, nil
end

local curl = {}

--- @param opts curl.CurlOptions
--- @return curl.CurlResponse|nil, string|nil
curl.request = request

--- @param url string
--- @param opts curl.CurlOptions|nil
--- @return curl.CurlResponse|nil, string|nil
function curl.get(url, opts)
	local o = opts or {}
	o.url = url
	o.method = "GET"

	return request(o)
end

--- @param url string
--- @param body string
--- @param opts curl.CurlOptions|nil
--- @return curl.CurlResponse|nil, string|nil
function curl.post(url, body, opts)
	local o = opts or {}
	o.url = url
	o.method = "POST"
	o.body = body

	return request(o)
end

--- @param url string
--- @param path string
--- @param opts curl.CurlOptions|nil
--- @return boolean, string|nil
function curl.download(url, path, opts)
	local f = ffi.C.fopen(path, "wb")
	if f == nil then
		return false, "fopen failed: " .. path
	end

	lib.curl_easy_reset(handle)
	lib.curl_easy_setopt(handle, OPT.URL, url)
	setlong(OPT.FOLLOWLOCATION, 1)
	setlong(OPT.SSL_VERIFYPEER, (opts and opts.verifySsl == false) and 0 or 1)
	setlong(OPT.SSL_VERIFYHOST, (opts and opts.verifySsl == false) and 0 or 2)
	applyCa(handle)
	lib.curl_easy_setopt(handle, OPT.WRITEDATA, f)

	if opts and opts.timeout then setlong(OPT.TIMEOUT, opts.timeout) end

	local progressCb
	if opts and opts.progress then
		local progress = opts.progress
		progressCb = ffi.cast("curl_xferinfo_callback", function(_, dltotal, dlnow, ultotal, ulnow)
			if progress(assert(tonumber(dltotal)), assert(tonumber(dlnow)),
				assert(tonumber(ultotal)), assert(tonumber(ulnow))) then
				return 1
			end
			return 0
		end)

		setlong(OPT.NOPROGRESS, 0)
		lib.curl_easy_setopt(handle, OPT.XFERINFOFUNCTION, progressCb)
	end

	local code = lib.curl_easy_perform(handle)
	if progressCb then progressCb:free() end
	ffi.C.fclose(f)

	if code ~= 0 then
		return false, ffi.string(lib.curl_easy_strerror(code))
	end

	return true, nil
end

-- ── Multi (parallel) transfers ────────────────────────────────────────────
--
-- libcurl's multi interface lets several transfers share one socket-poll
-- loop and reuse connections, so N independent downloads complete in roughly
-- the time of the slowest one instead of the sum.

ffi.cdef [[
  typedef struct CURLM CURLM;
  typedef int CURLMcode;
  typedef int curl_socket_t;

  typedef enum { CURLMSG_NONE = 0, CURLMSG_DONE = 1 } CURLMSG;
  typedef struct {
    CURLMSG msg;
    CURL *easy_handle;
    union { void *whatever; CURLcode result; } data;
  } CURLMsg;
  typedef struct curl_waitfd { curl_socket_t fd; short events; short revents; } curl_waitfd;

  CURLM *curl_multi_init(void);
  CURLMcode curl_multi_add_handle(CURLM *multi_handle, CURL *easy_handle);
  CURLMcode curl_multi_remove_handle(CURLM *multi_handle, CURL *easy_handle);
  CURLMcode curl_multi_perform(CURLM *multi_handle, int *running_handles);
  CURLMcode curl_multi_poll(CURLM *multi_handle, struct curl_waitfd extra_fds[], unsigned int extra_nfds, int timeout_ms, int *numfds);
  CURLMsg *curl_multi_info_read(CURLM *multi_handle, int *msgs_in_queue);
  CURLMcode curl_multi_cleanup(CURLM *multi_handle);
  const char *curl_multi_strerror(CURLMcode errornum);
]]

local CURLMSG_DONE = 1

--- Stable table key for a CURL* handle. LuaJIT hashes cdata by identity, not
--- pointer value, so two cdata objects for the same handle would miss each
--- other as table keys. Using the raw address as a number sidesteps that.
---@param easy ffi.ptr<CURL>
local function easyKey(easy)
	return assert(tonumber(ffi.cast("intptr_t", easy)))
end

--- Set a long-valued option on an arbitrary easy handle.
---@param easy ffi.ptr<CURL>
---@param opt number
---@param val number
local function setLong(easy, opt, val)
	lib.curl_easy_setopt(easy, opt, ffi.cast("long", val))
end

--- Apply the shared options block to a transfer's easy handle.
---@param easy ffi.ptr<CURL>
---@param state curl.TransferState
---@param o curl.BatchOptions
local function setupTransferEasy(easy, state, o)
	lib.curl_easy_setopt(easy, OPT.URL, o.url)
	setLong(easy, OPT.FOLLOWLOCATION, (o.followRedirects == false) and 0 or 1)
	setLong(easy, OPT.SSL_VERIFYPEER, (o.verifySsl == false) and 0 or 1)
	setLong(easy, OPT.SSL_VERIFYHOST, (o.verifySsl == false) and 0 or 2)
	applyCa(easy)
	if o.timeout then setLong(easy, OPT.TIMEOUT, o.timeout) end
	if o.useragent then lib.curl_easy_setopt(easy, OPT.USERAGENT, o.useragent) end
	if o.username then lib.curl_easy_setopt(easy, OPT.USERNAME, o.username) end
	if o.password then lib.curl_easy_setopt(easy, OPT.PASSWORD, o.password) end

	if o.headers then
		---@type ffi.ptr<curl_slist>?
		local slist = nil
		for k, v in pairs(o.headers) do
			slist = lib.curl_slist_append(slist, k .. ": " .. v)
		end
		lib.curl_easy_setopt(easy, OPT.HTTPHEADER, slist)
		state.slist = slist
	end

	local method = o.method and o.method:upper()
	if o.body then
		lib.curl_easy_setopt(easy, OPT.POSTFIELDS, o.body)
		if method and method ~= "POST" then
			lib.curl_easy_setopt(easy, OPT.CUSTOMREQUEST, method)
		end
	elseif method and method ~= "GET" then
		lib.curl_easy_setopt(easy, OPT.CUSTOMREQUEST, method)
	end
end

---@class curl.BatchOptions
---@field url string?
---@field path string?
---@field method string?
---@field headers table<string, string>?
---@field body? string?
---@field timeout number?
---@field useragent string?
---@field username string?
---@field password string?
---@field verifySsl boolean?
---@field followRedirects boolean?
---@field progress curl.CurlProgressCallback?

---@alias curl.BatchProgressCallback fun(done: integer, total: integer): boolean|number|nil

---@class curl.BatchConfig
---@field progress? curl.BatchProgressCallback called when a transfer finishes

---@class curl.TransferState
---@field url string
---@field opts curl.BatchOptions
---@field easy ffi.ptr<CURL>?
---@field file ffi.ptr<FILE>?
---@field slist ffi.ptr<curl_slist>?
---@field buf string.buffer?
---@field writeCb curl_write_callback?
---@field progressCb curl_xferinfo_callback?
---@field statusOut ffi.array<ffi.long, 1>
---@field timeOut ffi.array<ffi.double, 1>
---@field ctOut ffi.array<ffi.ptr<ffi.char>, 1>
---@field urlOut ffi.array<ffi.ptr<ffi.char>, 1>
---@field result curl.BatchResult?

---@class curl.BatchResult
---@field ok boolean
---@field status? number
---@field body string?
---@field totalTime? number
---@field err string?
---@field path string?
---@field contentType string?
---@field effectiveUrl string?

---@class curl.CurlBatch
---@field m ffi.ptr<CURLM>?
---@field transfers table<number, curl.TransferState>
---@field order curl.TransferState[]
---@field doneCount integer
---@field opts curl.BatchConfig
local Batch = {}
Batch.__index = Batch

---@param opts curl.BatchConfig?
---@return curl.CurlBatch?, string?
function Batch.new(opts)
	local m = lib.curl_multi_init()
	if m == nil then return nil, "curl_multi_init failed" end
	return setmetatable({
		m = m,
		transfers = {},
		order = {},
		doneCount = 0,
		opts = opts or {},
	}, Batch)
end

--- Frees a transfer's callbacks once its handle is gone. LuaJIT has room for only so many C
--- callbacks at once and never takes one back on its own, so a batch that kept them ran out after
--- some hundreds of transfers and every later `add` failed with "too many callbacks".
---@param state curl.TransferState
local function freeCallbacks(state)
	if state.writeCb then
		state.writeCb:free()
		state.writeCb = nil
	end
	if state.progressCb then
		state.progressCb:free()
		state.progressCb = nil
	end
end

--- Queue a transfer. Returns the 1-based index in add order (used to index `results()`).
---@param url string
---@param opts curl.BatchOptions?
---@return integer
function Batch:add(url, opts)
	opts = opts or {}
	opts.url = opts.url or url

	---@type curl.TransferState
	local state = { url = url, opts = opts, statusOut = ffi.new("long[1]"),
		timeOut = ffi.new("double[1]"), ctOut = ffi.new("char*[1]"), urlOut = ffi.new("char*[1]") }

	local easy = lib.curl_easy_init()
	if easy == nil then
		state.result = { ok = false, err = "curl_easy_init failed" }
		self.order[#self.order + 1] = state
		return #self.order
	end

	if opts.path then
		local f = ffi.C.fopen(opts.path, "wb")
		if f == nil then
			lib.curl_easy_cleanup(easy)
			state.result = { ok = false, err = "fopen failed: " .. opts.path }
			self.order[#self.order + 1] = state
			self.doneCount = self.doneCount + 1
			return #self.order
		end
		state.file = f
		lib.curl_easy_setopt(easy, OPT.WRITEDATA, f)
	else
		state.buf = buffer.new()
		state.writeCb = ffi.cast("curl_write_callback", function(ptr, size, nmemb, _)
			local len = size * nmemb
			assert(state.buf):putcdata(ptr, len)
			return len
		end)
		lib.curl_easy_setopt(easy, OPT.WRITEFUNCTION, state.writeCb)
	end

	if opts.progress then
		local progress = opts.progress
		state.progressCb = ffi.cast("curl_xferinfo_callback", function(_, dltotal, dlnow, ultotal, ulnow)
			if progress(assert(tonumber(dltotal)), assert(tonumber(dlnow)),
				assert(tonumber(ultotal)), assert(tonumber(ulnow))) then
				return 1
			end
			return 0
		end)
		setLong(easy, OPT.NOPROGRESS, 0)
		lib.curl_easy_setopt(easy, OPT.XFERINFOFUNCTION, state.progressCb)
	end

	setupTransferEasy(easy, state, opts)

	local code = lib.curl_multi_add_handle(self.m, easy)
	if code ~= 0 then
		if state.file then ffi.C.fclose(state.file) end
		if state.slist then lib.curl_slist_free_all(state.slist) end
		lib.curl_easy_cleanup(easy)
		freeCallbacks(state)
		state.result = { ok = false, err = "curl_multi_add_handle failed: " .. tostring(tonumber(code)) }
		self.order[#self.order + 1] = state
		self.doneCount = self.doneCount + 1
		return #self.order
	end

	state.easy = easy
	self.transfers[easyKey(easy)] = state
	self.order[#self.order + 1] = state
	return #self.order
end

---@param self curl.CurlBatch
---@param easy ffi.ptr<CURL>
---@param state curl.TransferState
local function cleanupTransfer(self, easy, state)
	if state.file then ffi.C.fclose(state.file) end
	if state.slist then lib.curl_slist_free_all(state.slist) end
	lib.curl_multi_remove_handle(self.m, easy)
	lib.curl_easy_cleanup(easy)
	freeCallbacks(state)
end

--- Pump the multi handle and collect finished transfers.
---@return integer number of transfers still running
function Batch:pump()
	local running = ffi.new("int[1]")
	local code = lib.curl_multi_perform(self.m, running)
	if code ~= 0 then
		error("curl_multi_perform failed: " .. ffi.string(lib.curl_multi_strerror(code)))
	end

	-- drain completion messages
	local msgs = ffi.new("int[1]")
	while true do
		local msg = lib.curl_multi_info_read(self.m, msgs)
		if msg == nil then break end
		if msg.msg == CURLMSG_DONE then
			local state = self.transfers[easyKey(msg.easy_handle)]
			if state then
				local easy = state.easy
				local code2 = tonumber(msg.data.result)
				if code2 ~= 0 then
					state.result = { ok = false, err = ffi.string(lib.curl_easy_strerror(assert(tonumber(code2)))) }
				elseif state.file then
					state.result = { ok = true, path = state.opts.path }
				else
					lib.curl_easy_getinfo(easy, INFO.RESPONSE_CODE, state.statusOut)
					lib.curl_easy_getinfo(easy, INFO.TOTAL_TIME, state.timeOut)
					lib.curl_easy_getinfo(easy, INFO.CONTENT_TYPE, state.ctOut)
					lib.curl_easy_getinfo(easy, INFO.EFFECTIVE_URL, state.urlOut)
					state.result = {
						ok           = true,
						status       = tonumber(state.statusOut[0]),
						body         = state.buf and state.buf:tostring(),
						totalTime    = tonumber(state.timeOut[0]),
						contentType  = state.ctOut[0] ~= nil and ffi.string(state.ctOut[0]) or nil,
						effectiveUrl = state.urlOut[0] ~= nil and ffi.string(state.urlOut[0]) or nil,
					}
				end
				self.transfers[easyKey(easy)] = nil
				self.doneCount = self.doneCount + 1
				local progress = self.opts.progress
				if progress then progress(self.doneCount, #self.order) end
				cleanupTransfer(self, easy, state)
			end
		end
	end

	return assert(tonumber(running[0]))
end

--- Block until a transfer makes progress or `ms` elapses.
---@param ms integer?
---@return nil
function Batch:wait(ms)
	local numfds = ffi.new("int[1]")
	lib.curl_multi_poll(self.m, nil, 0, ms or 100, numfds)
end

--- Run until all queued transfers finish.
---@return curl.BatchResult[] results in add order
function Batch:runAll()
	while self:pump() > 0 do
		self:wait(100)
	end
	return self:results()
end

---@return curl.BatchResult[] results in add order
function Batch:results()
	---@type curl.BatchResult[]
	local out = {}
	for i, state in ipairs(self.order) do
		out[i] = state.result or { ok = false, err = "transfer not finished" }
	end
	return out
end

--- Free the multi handle and any transfers still attached.
---@return nil
function Batch:close()
	for key, state in pairs(self.transfers) do
		cleanupTransfer(self, state.easy, state)
	end
	self.transfers = {}
	if self.m then
		lib.curl_multi_cleanup(self.m)
		self.m = nil
	end
end

---@param opts curl.BatchConfig?
---@return curl.CurlBatch?, string?
function curl.batch(opts)
	return Batch.new(opts)
end


return curl
