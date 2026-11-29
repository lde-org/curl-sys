# curl-sys

Bindings to `curl` for [lde](https://lde.sh).

## Usage

```
lde add curl-sys --git https://github.com/lde-org/curl-sys
```

## Features

`curl-sys` builds libcurl against a TLS library chosen by two feature flags:

| Feature            | Effect                                                                 |
| ------------------ | ---------------------------------------------------------------------- |
| `mbedtls`          | link mbedTLS (default)                                                 |
| `openssl`          | link OpenSSL instead                                                   |
| `vendored`         | build the chosen TLS library from a pinned release and link it statically |

The defaults are `["mbedtls", "vendored"]`, so a plain install gets a static
mbedTLS 3.6.8 build with no runtime OpenSSL dependency. The static library is
built once by the optional [`mbedtls-sys`](https://github.com/lde-org/mbedtls-sys)
dependency and shared with `git2-sys`. `mbedtls` and `openssl` are mutually
exclusive; naming neither means `mbedtls`. Without `vendored`, the system
library is linked dynamically (libmbedtls/libmbedx509/libmbedcrypto, or
libssl/libcrypto). With `openssl` and `vendored`, OpenSSL 3.5.9 is built from
source and linked statically.

Windows always uses curl's Schannel backend; the TLS features are ignored there.

```
# system OpenSSL, as older releases linked by default
"curl-sys": { "version": "^0.1", "features": ["openssl"] }

# static OpenSSL instead of static mbedTLS
"curl-sys": { "version": "^0.1", "features": ["openssl", "vendored"] }
```
