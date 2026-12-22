# The benchmark's load generator: wrk from Alpine's package, run by
# scripts/bench.py as the compose `wrk` service once per pass, on the compose
# network. ca-certificates for the direct pass to a real provider over TLS.
FROM alpine:3.25@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e
RUN apk add --no-cache wrk ca-certificates
COPY gateway/bench/wrk_chat.lua /bench/wrk_chat.lua
COPY LICENSE NOTICE /usr/share/licenses/kosmoy/
USER 65532:65532
ENTRYPOINT ["wrk"]
