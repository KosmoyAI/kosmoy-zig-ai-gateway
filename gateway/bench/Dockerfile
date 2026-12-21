# The benchmark's load generator: wrk from Alpine's package, run by
# scripts/bench.py as the compose `wrk` service once per pass, on the compose
# network. ca-certificates for the direct pass to a real provider over TLS.
FROM alpine:3.24@sha256:294b683cb724975bec92580e1e685676bd4b50bda910ddb8c51d4cabeaec77e6
RUN apk add --no-cache wrk ca-certificates
COPY gateway/bench/wrk_chat.lua /bench/wrk_chat.lua
COPY LICENSE NOTICE /usr/share/licenses/kosmoy/
USER 65532:65532
ENTRYPOINT ["wrk"]
