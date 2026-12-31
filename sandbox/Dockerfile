FROM node:22-slim AS gateway
COPY gateway.js /gateway.js
CMD ["node", "/gateway.js"]

FROM node:22-slim AS agent
ARG OPENCODE_VERSION
RUN apt-get update \
 && apt-get install -y --no-install-recommends git ripgrep ca-certificates python3 \
 && rm -rf /var/lib/apt/lists/* \
 && npm install -g "opencode-ai@${OPENCODE_VERSION}" \
 && npm cache clean --force \
 && find / -xdev -type f -perm /6000 -exec chmod a-s {} +
COPY check.sh /check.sh
WORKDIR /work
