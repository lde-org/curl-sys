local build = require("lde-build")

local isWindows = jit.os == "Windows"
local isMac = jit.os == "OSX"
local libName = isWindows and "curl.dll" or (isMac and "libcurl.dylib" or "libcurl.so")

local url = "https://github.com/curl/curl/releases/download/curl-8_19_0/curl-8.19.0.tar.gz"
local tarball = "curl-8.19.0.tar.gz"

local content = build:fetch(url)
build:write(tarball, content)
build:extract(tarball, ".")
build:move("curl-8.19.0", "curl")

local srcDir = build.outDir .. "/curl"
local buildDir = srcDir .. "/build"

if isWindows then
	---@format disable-next
	build:sh('cmake -S "' .. srcDir .. '" -B "' .. buildDir .. '" -GNinja -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=ON -DBUILD_CURL_EXE=OFF -DENABLE_MANUAL=OFF -DCURL_USE_LIBPSL=OFF -DCURL_USE_SCHANNEL=ON -DCURL_ZLIB=OFF')
	build:sh('cmake --build "' .. buildDir .. '" --parallel')
	build:copy("curl/build/lib/libcurl.dll", libName)
else
	-- The NDK ships no OpenSSL, so a cross build for Android brings its own TLS: mbedTLS, built
	-- here with the same compiler as a static library and linked into libcurl, which is what
	-- makes https work on a phone. Android also has no libssh2, and pkg-config would otherwise
	-- find the host's and add /usr/include to the include path. Build without those instead of
	-- mixing host libraries into the target binary.
	local isAndroid = (build.target or ""):find("android", 1, true) ~= nil
	local hostDeps = isAndroid and "OFF" or "ON"
	local tlsArgs = " -DCURL_USE_OPENSSL=ON"
	-- CMake's "auto" CA detection looks at the machine running the build, and it only skips the
	-- search when it knows it is cross-compiling (a toolchain file); a plain --target compiler
	-- hides that, so a host /etc/ssl path landed in curl_config.h and a phone tried to read it
	-- (CURLE_SSL_CACERT_BADFILE, 77). Pick the target's store at runtime and bake no path.
	local caArgs = " -DCURL_CA_BUNDLE=none -DCURL_CA_PATH=none"

	if isAndroid then
		local version = "3.6.2"
		local mbedSrc = build.outDir .. "/mbedtls-" .. version
		local mbedPrefix = build.outDir .. "/mbedtls-install"
		build:write("mbedtls.tar.bz2", build:fetch(
			"https://github.com/Mbed-TLS/mbedtls/releases/download/mbedtls-" .. version .. "/mbedtls-" .. version .. ".tar.bz2"))
		build:sh("tar -xjf mbedtls.tar.bz2")
		-- Its warnings are not fatal here: a newer clang than its release knew warns about code
		-- that is correct, and that is not this build's to fail on.
		---@format disable-next
		build:sh('cmake -S "' .. mbedSrc .. '" -B "' .. mbedSrc .. '/build" -GNinja -DCMAKE_BUILD_TYPE=Release -DCMAKE_C_FLAGS=-g0 -DMBEDTLS_FATAL_WARNINGS=OFF -DENABLE_PROGRAMS=OFF -DENABLE_TESTING=OFF -DUSE_SHARED_MBEDTLS_LIBRARY=OFF -DUSE_STATIC_MBEDTLS_LIBRARY=ON -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DCMAKE_INSTALL_LIBDIR=lib -DCMAKE_INSTALL_PREFIX="' .. mbedPrefix .. '"')
		build:sh('cmake --build "' .. mbedSrc .. '/build" --parallel --target install')
		build:delete("mbedtls.tar.bz2")

		local lib = mbedPrefix .. "/lib/"
		tlsArgs = ' -DCURL_USE_OPENSSL=OFF -DCURL_USE_MBEDTLS=ON -DMBEDTLS_INCLUDE_DIR="' .. mbedPrefix .. '/include"'
			.. ' -DMBEDTLS_LIBRARY="' .. lib .. 'libmbedtls.a" -DMBEDX509_LIBRARY="' .. lib .. 'libmbedx509.a"'
			.. ' -DMBEDCRYPTO_LIBRARY="' .. lib .. 'libmbedcrypto.a"'
	end
	---@format disable-next
	build:sh('cmake -S "' .. srcDir .. '" -B "' .. buildDir .. '" -GNinja -DCMAKE_BUILD_TYPE=Release -DCMAKE_C_FLAGS=-g0 -DBUILD_SHARED_LIBS=ON -DBUILD_CURL_EXE=OFF -DENABLE_CURL_MANUAL=OFF -DBUILD_LIBCURL_DOCS=OFF' .. tlsArgs .. ' -DCURL_USE_LIBSSH2=' .. hostDeps .. ' -DCURL_USE_PKGCONFIG=' .. hostDeps .. ' -DCURL_USE_LIBPSL=OFF -DCURL_ZSTD=OFF -DCURL_BROTLI=OFF -DCURL_ZLIB=OFF -DUSE_NGHTTP2=OFF -DUSE_LIBIDN2=OFF -DCURL_DISABLE_LDAP=ON -DCURL_DISABLE_FTP=ON -DCURL_DISABLE_FILE=ON -DCURL_DISABLE_TELNET=ON -DCURL_DISABLE_TFTP=ON -DCURL_DISABLE_SMTP=ON -DCURL_DISABLE_POP3=ON -DCURL_DISABLE_IMAP=ON -DCURL_DISABLE_GOPHER=ON -DCURL_DISABLE_MQTT=ON -DCURL_DISABLE_RTSP=ON -DCURL_DISABLE_DICT=ON -DCURL_DISABLE_COOKIES=ON' .. caArgs)
	build:sh('cmake --build "' .. buildDir .. '" --parallel')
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

	local cacertLua = build.outDir .. "/cacert.lua"
	if not io.open(cacertLua, "rb") then
		local tmp = build.outDir .. "/cacert.pem"
		build:sh('curl -sSL https://curl.se/ca/cacert.pem -o "' .. tmp .. '"')
		local pem = build:read("cacert.pem")
		build:write("cacert.lua", "return [=[\n" .. pem .. "]=]\n")
		build:delete("cacert.pem")
	end
end
