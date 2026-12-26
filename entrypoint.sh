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

# Scheduled cleanup of stale session uploads.
# OpenCode stages file attachments under /tmp/opencode/uploads/<message-id>/
# and never removes them: the files outlive deleted sessions and nothing
# prunes the directory (see anomalyco/opencode#64664). Anything untouched
# for more than a month (30 days) is no longer referenced by an active
# session and is safe to drop.
uploads_cleanup() {
    if [ ! -d /tmp/opencode/uploads ]; then
        return 0
    fi
    # -maxdepth 1: only the per-upload directories, never their contents
    # -mtime +30: last modified more than 30 days ago
    local removed
    removed=$(find /tmp/opencode/uploads -mindepth 1 -maxdepth 1 -mtime +30 \
        -printf '%f\n' 2>/dev/null | wc -l)
    if [ "$removed" -gt 0 ]; then
        echo "$(date '+%F %T') removed $removed stale upload(s)" >&2
        find /tmp/opencode/uploads -mindepth 1 -maxdepth 1 -mtime +30 \
            -exec rm -rf -- {} + 2>/dev/null || true
    fi
}

uploads_cleanup_loop() {
    # First pass right away (covers leftovers from before this change), then
    # once a day at 00:00 local time. Runs in the background: exec of the
    # main command keeps this child alive, reparented to init.
    while true; do
        uploads_cleanup
        now=$(date +%s)
        next=$(date -d 'tomorrow 00:00' +%s)
        sleep $((next - now))
    done
}

uploads_cleanup_loop >> /tmp/uploads-cleanup.log 2>&1 &

# Execute the original command passed as arguments
exec "$@"
