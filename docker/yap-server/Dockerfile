# syntax=docker/dockerfile:1
# Yap Server alone: no model, and nothing that needs a compiler. Built from the root of the repository:
#   docker build -f docker/yap-server/Dockerfile -t yap-server .
FROM node:22-alpine

COPY --chown=node:node package.json LICENSE NOTICE /app/
COPY --chown=node:node bin /app/bin
COPY --chown=node:node lib/server /app/lib/server
COPY --chown=node:node scripts/source-hash.mjs /app/scripts/source-hash.mjs
RUN rm -rf /app/lib/server/test \
  && ln -s /app/bin/yap.js /usr/local/bin/yap \
  && install -d -o node -g node -m 700 /var/lib/yap-server

USER node
ENV NODE_ENV=production YAP_SERVER_HOME=/var/lib/yap-server
# The server's key and its paired devices. Never audio, never text.
VOLUME /var/lib/yap-server
EXPOSE 48391
HEALTHCHECK --interval=30s --timeout=5s --start-period=5s \
  CMD ["node", "-e", "fetch(`http://127.0.0.1:${process.env.YAP_SERVER_PORT || 48391}/v1/ping`).then((r) => process.exit(r.ok ? 0 : 1), () => process.exit(1))"]
ENTRYPOINT ["yap", "server"]
CMD ["start"]
