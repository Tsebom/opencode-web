FROM node:20-slim

# Install OpenCode CLI, Playwright (browser automation for the agent)
# and curl for healthchecks. ca-certificates provides the system root CA
# bundle (/etc/ssl/certs) so git/curl can verify TLS server certificates
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl openssh-client git && \
    rm -rf /var/lib/apt/lists/* && \
    npm install -g @opencode/cli playwright @playwright/mcp

# code-server (VS Code in the browser) from the official .deb release.
# Not installed via npm: the npm package requires --unsafe-perm to run its
# postinstall as root, and under Node 20 npm silently resolves an old
# release whose postinstall refuses to run without that flag. The .deb is
# self-contained: it bundles its own Node.js and prebuilt native modules,
# so the base image Node version does not matter. The package has no
# dependencies and no maintainer scripts, dpkg -i just unpacks
# /usr/bin/code-server. Pinned version; bump the ARG to upgrade.
# ($(...) command substitution stays for the shell; ${CODE_SERVER_VERSION}
# is expanded by Docker from the ARG.)
ARG CODE_SERVER_VERSION=4.151.0
RUN curl -fsSL \
        "https://github.com/coder/code-server/releases/download/v${CODE_SERVER_VERSION}/code-server_${CODE_SERVER_VERSION}_$(dpkg --print-architecture).deb" \
        -o /tmp/code-server.deb && \
    dpkg -i /tmp/code-server.deb && \
    rm -f /tmp/code-server.deb

# GitHub CLI (gh) from the official apt repository (Debian), see
# https://cli.github.com/ - used by the agent for PRs, issues and API calls
RUN mkdir -p -m 755 /etc/apt/keyrings && \
    curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
        -o /etc/apt/keyrings/githubcli-archive-keyring.gpg && \
    chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg && \
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
        > /etc/apt/sources.list.d/github-cli.list && \
    apt-get update && \
    apt-get install -y --no-install-recommends gh && \
    rm -rf /var/lib/apt/lists/*

# Headless Chromium for the agent (launched by the playwright MCP server).
# --with-deps installs the required apt dependencies. The browsers are
# installed to a shared world-readable path so the non-root agent user
# can use them.
ENV PLAYWRIGHT_BROWSERS_PATH=/opt/playwright
RUN npx playwright install --with-deps chromium

# Create a non-root user for security with non-standard UID/GID
RUN groupadd -g 1050 agent && useradd -u 1050 -g agent -m -s /bin/bash agent

# Environment variables
ENV HOME=/home/agent
ENV XDG_CONFIG_HOME=/home/agent/.config
ENV XDG_DATA_HOME=/home/agent/.local/share
ENV XDG_CACHE_HOME=/home/agent/.cache

# Create necessary directories and set permissions
# /home/agent/.local/share/opencode, /home/agent/.local/share/code-server
# and /workspace must exist in the image so that the opencode-data,
# code-server-data and opencode-workspace named volumes are initialized
# with the agent's ownership
# (Docker creates missing volume mount points as root)
RUN mkdir -p /home/agent/.config/opencode /home/agent/.local/share/opencode \
              /home/agent/.local/share/code-server /workspace && \
    chown -R agent:agent /home/agent /workspace

# /tmp/opencode is where OpenCode writes session file uploads
# (/tmp/opencode/uploads/...). It must exist and be owned by the agent user:
# if it is missing, a root-owned leftover from an earlier container can
# block uploads with EACCES.
RUN mkdir -p /tmp/opencode && chown agent:agent /tmp/opencode

# Copy and setup entrypoint script
COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh

# Switch to the non-root user
USER agent
WORKDIR /workspace

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
# Exec form: no shell, no env interpolation. The container always listens on
# 4096; the host-side port is configured via the ports mapping in
# docker-compose.yaml (OPENCODE_PORT).
CMD ["opencode", "serve", "--hostname", "0.0.0.0", "--port", "4096"]

# Expose the fixed internal ports (host mapping is set in docker-compose)
EXPOSE 4096 8080


