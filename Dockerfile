# syntax=docker/dockerfile:1
# slack-multi as a stdio MCP server. The image holds no config and no token:
# mount your config directory and pass each token as an environment variable
# (see "Install" in README.md). Without a config the server still starts and
# answers initialize and tools/list.
FROM ruby:3.4.11-slim@sha256:71363b823df5bdec8330f98578a2d16b6a43f6ca2aafe4321e478ba2362521c8

LABEL io.modelcontextprotocol.server.name="io.github.jpr5/slack-multi" \
      org.opencontainers.image.source="https://github.com/jpr5/slack-multi" \
      org.opencontainers.image.description="Search, read and post across all your Slack workspaces at once (stdio MCP server)" \
      org.opencontainers.image.licenses="MIT"

RUN useradd --create-home --uid 10001 --shell /usr/sbin/nologin app

WORKDIR /app
COPY bin/ bin/
COPY lib/ lib/
COPY LICENSE workspaces.example.yml slack-app-manifest.json ./

USER app
ENV HOME=/home/app
# The default config path is $HOME/.config/slack-multi/workspaces.yml.
ENTRYPOINT ["ruby", "/app/bin/slack-multi-mcp"]
