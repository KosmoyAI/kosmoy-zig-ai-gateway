# The benchmark's load generator: wrk from Alpine's package, run by
# scripts/bench.py as the compose `wrk` service once per pass, on the compose
# network. ca-certificates for the direct pass to a real provider over TLS.
FROM alpine:3.24@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf
RUN apk add --no-cache wrk ca-certificates
COPY gateway/bench/wrk_chat.lua /bench/wrk_chat.lua
COPY LICENSE NOTICE /usr/share/licenses/kosmoy/
USER 65532:65532
ENTRYPOINT ["wrk"]
