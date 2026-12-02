FROM node:25-alpine@sha256:bdf2cca6fe3dabd014ea60163eca3f0f7015fbd5c7ee1b0e9ccb4ced6eb02ef4 AS dependencies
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
FROM node:25-alpine@sha256:bdf2cca6fe3dabd014ea60163eca3f0f7015fbd5c7ee1b0e9ccb4ced6eb02ef4 AS runtime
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
