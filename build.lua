-- build.lua — libcurl for lde.
--
-- Feature flags pick the TLS backend and whether its library is built from
-- source or comes from the system:
--
--   mbedtls / openssl   exactly one TLS backend (the default is mbedtls)
--   vendored            link the library statically: mbedTLS comes from the
--                       optional mbedtls-sys dependency (one shared build for
--                       every package), OpenSSL from a pinned release built
--                       here; without it the system library is used dynamically
--
-- The default combination is ["mbedtls", "vendored"], so a build that names
-- no feature at all (a dependency entry written before these flags existed)
-- still gets a fully static mbedTLS. Windows ignores the TLS flags: it always
-- uses Schannel, as before.

local build = require("lde-build")

-- lde locks in what a build starts, and ninja does not work like that on Windows: it cannot open its own pipes.
local GENERATOR = jit.os == "Windows" and '-G "MinGW Makefiles" -DCMAKE_MAKE_PROGRAM="%MAKE%"' or "-GNinja"
-- Without a number, make starts everything at once.
local PARALLEL = jit.os == "Windows" and " --parallel %NUMBER_OF_PROCESSORS%" or " --parallel"

local isWindows = jit.os == "Windows"
local isMac = jit.os == "OSX"
local libName = isWindows and "libcurl.dll" or (isMac and "libcurl.dylib" or "libcurl.so")

local OPENSSL_VERSION = "3.5.9"

local url = "https://github.com/curl/curl/releases/download/curl-8_19_0/curl-8.19.0.tar.gz"
local tarball = "curl-8.19.0.tar.gz"

local content = build:fetch(url)
build:write(tarball, content)
build:extract(tarball, ".")
build:move("curl-8.19.0", "curl")

local srcDir = build.outDir .. "/curl"
local buildDir = srcDir .. "/build"

---@param message string
local function fail(message)
	error("curl-sys: " .. message, 0)
end

-- ── Feature validation ─────────────────────────────────────────────────────
--
-- One TLS backend, and `vendored` decides where its library comes from. The
-- flags are ignored on Windows, where curl's Schannel is the only backend.

local TLS_FLAGS = { "mbedtls", "openssl" }

---@return string[]
local function enabledTlsFlags()
	local found = {}
	for _, flag in ipairs(TLS_FLAGS) do
		if build:feature(flag) then found[#found + 1] = flag end
	end
	return found
end

local tlsFlags = enabledTlsFlags()
-- A caller that names no TLS flag (e.g. an older dependency entry) gets the
-- manifest's default combination, mbedtls + vendored. Once a caller names a
-- backend, `vendored` is exactly what it asked for.
local tls = tlsFlags[1] or "mbedtls"
local vendored = #tlsFlags == 0 or build:feature("vendored")

if not isWindows and #tlsFlags > 1 then
	fail("more than one TLS backend feature is enabled (" .. table.concat(tlsFlags, ", ")
		.. "); enable exactly one of mbedtls, openssl")
end

-- ── Vendored library builds ────────────────────────────────────────────────

--- Absolute path to a pinned static OpenSSL install.
---@return string prefix
local function buildOpenssl()
	local name = "openssl-" .. OPENSSL_VERSION
	local opensslSrc = build.outDir .. "/" .. name
	local prefix = build.outDir .. "/openssl-install"

	build:write("openssl.tar.gz", build:fetch(
		"https://github.com/openssl/openssl/releases/download/openssl-" .. OPENSSL_VERSION
			.. "/" .. name .. ".tar.gz"))
	build:extract("openssl.tar.gz", ".")

	local configureArgs = 'no-shared no-tests no-docs no-apps no-zlib -fPIC --prefix="' .. prefix .. '" --libdir=lib'
	local configure
	if (build.target or ""):find("android", 1, true) then
		-- Configure's Android targets pick the NDK compiler and sysroot themselves, but
		-- only see an NDK through ANDROID_NDK_ROOT (or ANDROID_NDK); lde finds it under
		-- its own names, so bridge them across.
		local arch = (build.target or ""):match("^([^-]+)")
		local ndkArch
		if arch == "aarch64" or arch == "arm64" then
			ndkArch = "arm64"
		elseif arch == "x86_64" then
			ndkArch = "x86_64"
		elseif arch == "i686" or arch == "x86" then
			ndkArch = "x86"
		elseif arch == "arm" then
			ndkArch = "arm"
		elseif arch == "riscv64" then
			ndkArch = "riscv64"
		end
		if not ndkArch then
			fail("no OpenSSL Android target for architecture '" .. tostring(arch) .. "'")
		end

		local ndk = nil
		if build.env then
			ndk = build:env("LDE_ANDROID_NDK") or build:env("ANDROID_NDK_HOME") or build:env("ANDROID_NDK_ROOT")
		else -- lde up to 0.11
			ndk = os.getenv("LDE_ANDROID_NDK") or os.getenv("ANDROID_NDK_HOME") or os.getenv("ANDROID_NDK_ROOT")
		end
		local ndkEnv = (ndk and ndk ~= "") and ('ANDROID_NDK_ROOT="' .. ndk .. '" ') or ""
		configure = ndkEnv .. 'cd "' .. opensslSrc .. '" && ./Configure android-' .. ndkArch
			.. " " .. configureArgs
	else
		configure = 'cd "' .. opensslSrc .. '" && ./Configure ' .. configureArgs
	end

	build:sh(configure)
	build:sh('cd "' .. opensslSrc .. '" && make -j$(nproc 2>/dev/null || sysctl -n hw.ncpu)'
		.. ' && make install_sw')
	build:delete("openssl.tar.gz")

	return prefix
end

-- ── libcurl ────────────────────────────────────────────────────────────────

if isWindows then
	---@format disable-next
	build:sh('cmake -S "' .. srcDir .. '" -B "' .. buildDir .. '" ' .. GENERATOR .. ' -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=ON -DBUILD_CURL_EXE=OFF -DENABLE_MANUAL=OFF -DCURL_USE_LIBPSL=OFF -DCURL_USE_SCHANNEL=ON -DCURL_ZLIB=OFF')
	build:sh('cmake --build "' .. buildDir .. '"' .. PARALLEL)
	build:copy("curl/build/lib/libcurl.dll", libName)
else
	local tlsArgs
	local hostDeps = "OFF"

	if tls == "mbedtls" then
		local libArgs = ""
		if vendored then
			-- Built once by the mbedtls-sys dependency; both curl and libgit2 link
			-- these same archives, so the final image carries one mbedTLS copy.
			local dep = build:dependency("mbedtls-sys")
			local lib = dep .. "/lib/"
			libArgs = ' -DMBEDTLS_INCLUDE_DIR="' .. dep .. '/include"'
				.. ' -DMBEDTLS_LIBRARY="' .. lib .. 'libmbedtls.a" -DMBEDX509_LIBRARY="' .. lib .. 'libmbedx509.a"'
				.. ' -DMBEDCRYPTO_LIBRARY="' .. lib .. 'libmbedcrypto.a"'
		end
		tlsArgs = ' -DCURL_USE_OPENSSL=OFF -DCURL_USE_MBEDTLS=ON' .. libArgs
	elseif vendored then
		local prefix = buildOpenssl()
		tlsArgs = ' -DCURL_USE_OPENSSL=ON -DOPENSSL_ROOT_DIR="' .. prefix .. '" -DOPENSSL_USE_STATIC_LIBS=ON'
	else
		-- The historical host build: system OpenSSL, and pkg-config/libssh2 left to the
		-- build machine, exactly as older releases configured it.
		tlsArgs = " -DCURL_USE_OPENSSL=ON"
		hostDeps = "ON"
	end

	-- CMake's "auto" CA detection looks at the machine running the build, and it only skips the
	-- search when it knows it is cross-compiling (a toolchain file); a plain --target compiler
	-- hides that, so a host /etc/ssl path landed in curl_config.h and a phone tried to read it
	-- (CURLE_SSL_CACERT_BADFILE, 77). Pick the target's store at runtime and bake no path.
	local caArgs = " -DCURL_CA_BUNDLE=none -DCURL_CA_PATH=none"

	-- Xcode 27's SDKs declare pipe2, new in macOS 27 and iOS 27. CMake finds it by linking alone,
	-- whatever system the build is for, and an older one does not have it: curl's -Werror refuses
	-- the call, and without that it would be a null one. curl falls back to pipe.
	local platformArgs = isMac and " -DHAVE_PIPE2=0" or ""

	-- For each connection, libcurl's mbedTLS backend reads the file with the root certificates again: 3 ms, which is a
	-- third of what a connection costs. Here a thread keeps what it has read last.
	local backendFile = "curl/lib/vtls/mbedtls.c"
	local source = build:read(backendFile)
	---@param old string
	---@param new string
	local function patch(old, new)
		local first, last = source:find(old, 1, true)
		if not first then fail("curl's mbedtls.c is another one than expected: " .. old) end
		source = source:sub(1, first - 1) .. new .. source:sub(last + 1)
	end
	patch("static CURLcode mbed_load_cacert(struct Curl_cfilter *cf,", [[
static __thread mbedtls_x509_crt kept_roots;
static __thread char kept_file[1024];

static int keep_roots(const char *file)
{
  int ret;
  if(!strcmp(kept_file, file))
    return 0;
  if(kept_file[0])
    return 1; /* Connections may still use the others. */
  if(strlen(file) >= sizeof(kept_file))
    return 1;
  mbedtls_x509_crt_init(&kept_roots);
  ret = mbedtls_x509_crt_parse_file(&kept_roots, file);
  if(ret < 0) {
    mbedtls_x509_crt_free(&kept_roots);
    return 1; /* It is read again, for its error. */
  }
  strcpy(kept_file, file);
  return 0;
}

static CURLcode mbed_load_cacert(struct Curl_cfilter *cf,]])
	patch("  mbedtls_x509_crt cacert;", "  mbedtls_x509_crt cacert;\n  bool uses_kept_roots;")
	patch("  mbedtls_x509_crt_init(&backend->cacert);\n", [[
  mbedtls_x509_crt_init(&backend->cacert);
  backend->uses_kept_roots = verifypeer && ssl_cafile && !ssl_capath &&
                             !keep_roots(ssl_cafile);
]])
	patch("if(ssl_cafile && verifypeer) {", "if(ssl_cafile && verifypeer && !backend->uses_kept_roots) {")
	patch("mbedtls_ssl_conf_ca_chain(&backend->config, &backend->cacert,",
		"mbedtls_ssl_conf_ca_chain(&backend->config,\n    backend->uses_kept_roots ? &kept_roots : &backend->cacert,")
	build:write(backendFile, source)

	---@format disable-next
	build:sh('cmake -S "' .. srcDir .. '" -B "' .. buildDir .. '" ' .. GENERATOR .. ' -DCMAKE_BUILD_TYPE=Release -DCMAKE_C_FLAGS=-g0 -DBUILD_SHARED_LIBS=ON -DBUILD_CURL_EXE=OFF -DENABLE_CURL_MANUAL=OFF -DBUILD_LIBCURL_DOCS=OFF' .. tlsArgs .. ' -DCURL_USE_LIBSSH2=' .. hostDeps .. ' -DCURL_USE_PKGCONFIG=' .. hostDeps .. ' -DCURL_USE_LIBPSL=OFF -DCURL_ZSTD=OFF -DCURL_BROTLI=OFF -DCURL_ZLIB=OFF -DUSE_NGHTTP2=OFF -DUSE_LIBIDN2=OFF -DCURL_DISABLE_LDAP=ON -DCURL_DISABLE_FTP=ON -DCURL_DISABLE_FILE=ON -DCURL_DISABLE_TELNET=ON -DCURL_DISABLE_TFTP=ON -DCURL_DISABLE_SMTP=ON -DCURL_DISABLE_POP3=ON -DCURL_DISABLE_IMAP=ON -DCURL_DISABLE_GOPHER=ON -DCURL_DISABLE_MQTT=ON -DCURL_DISABLE_RTSP=ON -DCURL_DISABLE_DICT=ON -DCURL_DISABLE_COOKIES=ON' .. caArgs .. platformArgs)
	build:sh('cmake --build "' .. buildDir .. '"' .. PARALLEL)
	build:copy("curl/build/lib/" .. libName, libName)

	-- Strip only for a native build. `strip` on PATH is the host's and rejects
	-- a cross-compiled object ("Unable to recognise the architecture");
	-- build.target is the target triple, jit.arch the host's.
	local hostArch = jit.arch == "arm64" and "aarch64" or jit.arch == "x64" and "x86_64" or jit.arch
	local targetArch = (build.target or ""):match("^([^-]+)")
	if targetArch == hostArch then
		local stripEhFrame = (build.target or ""):find("musl", 1, true) and "" or " --remove-section=.eh_frame --remove-section=.eh_frame_hdr"
		local stripFlags = isMac and "-x" or ("--strip-unneeded" .. stripEhFrame)

		-- strip rewrites in place; write to a temp sibling and move it into place
		-- (build:move -> fs.move -> rename, atomic) so a copy the process has
		-- dlopen'd (mapped) is never modified underneath it.
		build:sh('strip ' .. stripFlags .. ' -o "' .. build.outDir .. '/' .. libName .. '.stripped" "' .. build.outDir .. '/' .. libName .. '"')
		build:move(libName .. '.stripped', libName)
	end

	if not build:exists("cacert.lua") then
		build:write("cacert.lua", "return [=[\n" .. build:fetch("https://curl.se/ca/cacert.pem") .. "]=]\n")
	end
end
