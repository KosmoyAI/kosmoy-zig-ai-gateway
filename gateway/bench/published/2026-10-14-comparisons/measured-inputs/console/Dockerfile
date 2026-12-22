FROM node:22-alpine@sha256:0a7108bf6c7bf5de370ffb1a3ed6be93d405b43ff159f681a8d18c0e2bc2e402 AS dependencies
WORKDIR /app
COPY console/package.json console/package-lock.json ./
RUN npm ci
COPY console/scripts/collect-licenses.mjs ./scripts/collect-licenses.mjs
RUN node scripts/collect-licenses.mjs node_modules /licenses/npm

FROM dependencies AS build
ENV NEXT_TELEMETRY_DISABLED=1
COPY console/ .
RUN npm run build

# The standalone output carries server.js and the traced production
# dependencies; the static assets are copied next to it.
FROM node:22-alpine@sha256:0a7108bf6c7bf5de370ffb1a3ed6be93d405b43ff159f681a8d18c0e2bc2e402 AS runtime
ENV NODE_ENV=production \
    NEXT_TELEMETRY_DISABLED=1 \
    HOSTNAME=0.0.0.0 \
    PORT=3000
WORKDIR /app
RUN apk upgrade --no-cache && rm -rf /usr/local/lib/node_modules/npm /opt/yarn*
COPY --from=build --chown=node:node /app/.next/standalone ./
COPY --from=build --chown=node:node /app/.next/static ./.next/static
COPY --from=dependencies /licenses /usr/share/licenses
COPY LICENSE NOTICE /usr/share/licenses/kosmoy/
USER node
EXPOSE 3000
CMD ["node", "server.js"]
