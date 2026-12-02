# Keep the official PostgreSQL entrypoint/data layout, applying available Alpine
# fixes between upstream image rebuilds (notably the zlib security update).
FROM postgres:17-alpine@sha256:b0f9560a2de083e2cc7382e75f808c7381a32852a7ec49117deedb300e552b24
RUN apk upgrade --no-cache
COPY LICENSE NOTICE /usr/share/licenses/kosmoy/
