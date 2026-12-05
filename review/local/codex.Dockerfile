FROM node:24-slim

ARG CODEX_VERSION=0.174.0
RUN apt-get update \
  && apt-get install -y --no-install-recommends bubblewrap ca-certificates git jq \
  && rm -rf /var/lib/apt/lists/* \
  && npm install -g "@openai/codex@${CODEX_VERSION}" \
  && install -d -m 0700 -o node -g node /home/node/.codex

COPY --chmod=755 assemble.sh /opt/review/assemble.sh
COPY core.md /opt/review/core.md
COPY local/return-structured.md local/schema.json /opt/review/local/
COPY --chmod=755 local/codex.sh /opt/review/local/codex.sh

ENV CODEX_HOME=/home/node/.codex
USER node
WORKDIR /home/node
ENTRYPOINT ["/opt/review/local/codex.sh"]
