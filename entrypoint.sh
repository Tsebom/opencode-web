#!/bin/bash
set -e

# GitHub CLI (gh): expose GITHUB_TOKEN as GH_TOKEN so that `gh` is
# authenticated out of the box for the agent (PRs, issues, API calls).
# `gh auth setup-git` additionally wires the gh credential helper into git
# config so plain `git push` over https works without a token in the URL.
if [ -n "${GITHUB_TOKEN}" ] && [ -z "${GH_TOKEN}" ]; then
    export GH_TOKEN="${GITHUB_TOKEN}"
fi

if [ -n "${GH_TOKEN}" ]; then
    if command -v gh > /dev/null 2>&1; then
        if ! gh auth setup-git >/dev/null 2>&1; then
            echo "WARN: 'gh auth setup-git' failed - gh itself still works via GH_TOKEN,"
            echo "      but plain 'git push' over https needs a token in the URL."
        fi
    else
        echo "WARN: GITHUB_TOKEN is set, but gh is not installed."
        echo "Fix on the host: docker compose up -d --build"
    fi
fi

# Configure git identity for commits made by the agent
# (values are provided via environment, see .env.example)
if [ -n "${GIT_USER_NAME}" ] && [ -n "${GIT_USER_EMAIL}" ]; then
    git config --global user.name "$GIT_USER_NAME"
    git config --global user.email "$GIT_USER_EMAIL"

    # Generate the global agent instructions from the connected account
    mkdir -p /home/agent/.config/opencode
    cat > /home/agent/.config/opencode/AGENTS.md <<EOF
# Global instructions

## Git identity (all projects)

You work as a contributor through your own personal Git account
(created specifically for you, the agent). It is YOUR account:
- Name: $GIT_USER_NAME
- Email: $GIT_USER_EMAIL

Rules:

- Use the personal account for all git operations: commits, tags,
  pushes, pull requests, and GitHub API calls. Commits and tags are
  made under the identity from git config (user.name / user.email).
- Before the first commit of a session, check git config user.name and
  git config user.email. If a value is empty, matches the agent built-in
  default identity, or clearly does not belong to the personal account,
  ask the user for the correct name/email and set it repo-locally with
  git config user.name "<name>" / git config user.email "<email>".
- Never use the agent built-in default identity or any other default
  identity; never commit under foreign accounts.

Do not write account names or emails into repository files (AGENTS.md,
README, configs) - keep them only in .env, git config, and this global
file, which is generated at container start and is not part of any
repository.
EOF
fi

# SSH bootstrap: ensure the directory and key exist.
# /home/agent/.ssh is a bind mount (.opencode/ssh on the host). If the host
# volume is not owned by the container user (UID 1050), chmod/keygen fail -
# warn and continue instead of crash-looping the container.
mkdir -p /home/agent/.ssh 2>/dev/null || true
if ! chmod 700 /home/agent/.ssh 2>/dev/null; then
    echo "WARN: cannot chmod /home/agent/.ssh - host volume is not owned by UID 1050."
    echo "Fix on the host: sudo chown -R 1050:1050 .opencode/ssh"
fi

if [ ! -f "/home/agent/.ssh/id_ed25519" ]; then
    # Generate the key without a passphrase
    if ! ssh-keygen -t ed25519 -f /home/agent/.ssh/id_ed25519 -N ""; then
        echo "WARN: could not generate SSH key - .opencode/ssh is not writable by UID 1050."
        echo "Fix on the host: sudo chown -R 1050:1050 .opencode/ssh"
    fi
fi

# Rootless Docker: lets the agent run temporary containers (test environments,
# docker build, docker compose) inside this container. The daemon runs as the
# non-root agent user in a user namespace, so it needs no host privileges -
# only unprivileged user namespaces (see README "Docker inside the container").
# Opt-in via ENABLE_DOCKER=1; existing setups are unaffected. The socket path
# is fixed (DOCKER_HOST in the Dockerfile); logs go to /tmp/dockerd.log.
start_rootless_docker() {
    mkdir -p /tmp/rootless-docker /home/agent/.local/share/docker
    chmod 700 /tmp/rootless-docker
    # Exported inside the background subshell only, so the main shell
    # environment (and the exec'd command) stay untouched
    export XDG_RUNTIME_DIR=/tmp/rootless-docker
    dockerd-rootless.sh > /tmp/dockerd.log 2>&1
}

if [ "${ENABLE_DOCKER}" = "1" ]; then
    if command -v dockerd-rootless.sh > /dev/null 2>&1 && \
       command -v rootlesskit > /dev/null 2>&1 && \
       command -v newuidmap > /dev/null 2>&1; then
        if grep -qE "^agent:|^$(id -u):" /etc/subuid && \
           grep -qE "^agent:|^$(id -u):" /etc/subgid; then
            if [ ! -e /dev/fuse ]; then
                echo "WARN: /dev/fuse is not available - the inner Docker falls back"
                echo "      to the slow 'vfs' storage driver."
                echo "Fix on the host: uncomment the 'devices' line in docker-compose.yaml"
            fi
            start_rootless_docker &
            # Bounded readiness wait so the agent's first docker call succeeds
            n=0
            until docker info > /dev/null 2>&1 || [ "${n}" -ge 20 ]; do
                n=$((n + 1))
                sleep 1
            done
            if docker info > /dev/null 2>&1; then
                echo "Rootless Docker is ready (temporary test environments enabled)."
            else
                echo "WARN: rootless Docker did not become ready in 20s - see /tmp/dockerd.log:"
                echo "      docker exec opencode-standalone tail -n 50 /tmp/dockerd.log"
                # Name the most common cause explicitly: host-side hardening
                # (Ubuntu 24.04+) blocks uid_map writes for unprivileged user
                # namespaces, which makes newuidmap fail with
                # "Operation not permitted" (see README "Host requirements").
                if [ "$(cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns 2>/dev/null)" = "1" ]; then
                    echo "      Cause detected: the host restricts unprivileged user namespaces"
                    echo "      (kernel.apparmor_restrict_unprivileged_userns=1)."
                    echo "      Fix on the host: sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0"
                    echo "      Persist it: echo 'kernel.apparmor_restrict_unprivileged_userns=0' | sudo tee /etc/sysctl.d/99-rootless-docker.conf"
                fi
            fi
        else
            echo "WARN: no subordinate UIDs/GIDs for the agent user in /etc/subuid, /etc/subgid."
            echo "Fix on the host: docker compose up -d --build"
        fi
    else
        echo "WARN: ENABLE_DOCKER=1, but rootless Docker is not installed."
        echo "Fix on the host: docker compose up -d --build"
    fi
fi

# Start code-server (VS Code in the browser) in the background.
# Skipped when CODE_SERVER_PASSWORD is not set: code-server must not run
# without authentication, and existing setups should stay unaffected.
# The container always listens on 8080; the host-side port is mapped in
# docker-compose.yaml (CODE_SERVER_PORT). State (VS Code server cache,
# extensions) lives in the code-server-data named volume.
start_code_server() {
    # New code-server releases dropped the --password CLI flag: the password
    # must come from the $PASSWORD env var or the config file. Env is the
    # container-local equivalent of the old flag.
    PASSWORD="${CODE_SERVER_PASSWORD}" code-server /workspace \
        --bind-addr 0.0.0.0:8080 \
        --auth password \
        --extensions-dir /home/agent/.local/share/code-server/extensions \
        > /tmp/code-server.log 2>&1
}

if [ -n "${CODE_SERVER_PASSWORD}" ]; then
    if command -v code-server > /dev/null 2>&1; then
        start_code_server &
    else
        echo "WARN: CODE_SERVER_PASSWORD is set, but code-server is not installed."
        echo "Fix on the host: docker compose up -d --build"
    fi
fi

# Execute the original command passed as arguments
exec "$@"
