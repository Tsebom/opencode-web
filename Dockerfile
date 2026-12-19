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

# Subordinate UIDs/GIDs for the agent user: required to map user namespaces
# for rootless Docker (useradd normally adds these; kept explicit so the
# image does not depend on base-image defaults)
RUN echo "agent:165536:65536" >> /etc/subuid && \
    echo "agent:165536:65536" >> /etc/subgid

# Docker CE from the official apt repository (Debian): dockerd + CLI +
# buildx/compose plugins for the agent's temporary test environments, plus
# rootless extras (rootlesskit, dockerd-rootless.sh) and their dependencies.
# The daemon runs rootless as the agent user (started by the entrypoint when
# ENABLE_DOCKER=1, see README "Docker inside the container").
RUN install -m 0755 -d /etc/apt/keyrings && \
    curl -fsSL https://download.docker.com/linux/debian/gpg \
        -o /etc/apt/keyrings/docker.asc && \
    chmod a+r /etc/apt/keyrings/docker.asc && \
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian $(grep VERSION_CODENAME /etc/os-release | cut -d= -f2) stable" \
        > /etc/apt/sources.list.d/docker.list && \
    apt-get update && \
    apt-get install -y --no-install-recommends \
        docker-ce docker-ce-cli containerd.io \
        docker-buildx-plugin docker-compose-plugin \
        docker-ce-rootless-extras uidmap fuse-overlayfs slirp4netns && \
    rm -rf /var/lib/apt/lists/*

# Environment variables
ENV HOME=/home/agent
ENV XDG_CONFIG_HOME=/home/agent/.config
ENV XDG_DATA_HOME=/home/agent/.local/share
ENV XDG_CACHE_HOME=/home/agent/.cache
# Fixed socket path of the rootless daemon (started by the entrypoint when
# ENABLE_DOCKER=1); makes `docker` work in any shell, including docker exec
ENV DOCKER_HOST=unix:///tmp/rootless-docker/docker.sock

# Create necessary directories and set permissions
# /home/agent/.local/share/opencode, /home/agent/.local/share/code-server,
# /home/agent/.local/share/docker and /workspace must exist in the image so
# that the opencode-data, code-server-data, docker-data and
# opencode-workspace named volumes are initialized with the agent's ownership
# (Docker creates missing volume mount points as root)
RUN mkdir -p /home/agent/.config/opencode /home/agent/.local/share/opencode \
              /home/agent/.local/share/code-server \
              /home/agent/.local/share/docker /workspace && \
    chown -R agent:agent /home/agent /workspace

# Copy and setup entrypoint script
COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh

# Switch to the non-root user
USER agent
WORKDIR /workspace

# Exec form: no shell, no env interpolation. The container always listens on
# 4096 (Web UI / API) and 8080 (code-server); the host-side ports are
# configured via the ports mapping in docker-compose.yaml.
EXPOSE 4096 8080
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["opencode", "serve", "--hostname", "0.0.0.0", "--port", "4096"]
