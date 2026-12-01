# Versions are pinned so every build produces the same image. To update, bump
# the value here (or pass --build-arg NAME=version) and rebuild.
ARG DEBIAN_TAG=trixie-20261123-slim
ARG NODE_VERSION=26.14.0
ARG UV_VERSION=0.13.10

# Node and uv come from their official images (multi-arch, exact version).
FROM node:${NODE_VERSION}-trixie-slim AS node
FROM ghcr.io/astral-sh/uv:${UV_VERSION} AS uv

FROM debian:${DEBIAN_TAG}

ARG GH_VERSION=2.106.0
ARG CLAUDE_CODE_VERSION=2.1.333
ARG PI_VERSION=1.7.0
ARG AGENT_BROWSER_VERSION=0.45.0

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    bash \
    build-essential \
    curl \
    wget \
    git \
    vim \
    nano \
    jq \
    less \
    ripgrep \
    tree \
    tmux \
    sudo \
    python3 \
    python3-pip \
    python3-venv \
    ca-certificates \
    gnupg \
    libatomic1 \
    && rm -rf /var/lib/apt/lists/*

# Browser for agent-browser. Chrome for Testing (agent-browser's own download)
# has no Linux ARM64 build, so Debian's Chromium is used on every architecture.
RUN apt-get update && apt-get install -y --no-install-recommends \
    chromium \
    fonts-liberation \
    fonts-noto-color-emoji \
    && rm -rf /var/lib/apt/lists/*

# GitHub CLI from GitHub's apt repository (Debian's own package is years old).
RUN curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
        -o /usr/share/keyrings/githubcli-archive-keyring.gpg \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
        > /etc/apt/sources.list.d/github-cli.list \
    && apt-get update && apt-get install -y --no-install-recommends "gh=${GH_VERSION}" \
    && rm -rf /var/lib/apt/lists/*

COPY --from=node /usr/local/bin/node /usr/local/bin/node
COPY --from=node /usr/local/lib/node_modules /usr/local/lib/node_modules
RUN ln -s ../lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm \
    && ln -s ../lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx

COPY --from=uv /uv /uvx /usr/local/bin/

# pi requires Node >= 22.19.
RUN npm install -g "@earendil-works/pi-coding-agent@${PI_VERSION}" \
    && npm cache clean --force

# agent-browser: browser automation CLI, used by the pi extension
# pi-agent-browser-native. Its postinstall links the native binary.
RUN npm install -g --allow-scripts=agent-browser "agent-browser@${AGENT_BROWSER_VERSION}" \
    && npm cache clean --force
ENV AGENT_BROWSER_EXECUTABLE_PATH=/usr/bin/chromium

# --system so the identity applies to the agent user (a --global set here,
# while still root, would land in /root/.gitconfig).
RUN git config --system user.email "agent@agent-sandbox.local" \
    && git config --system user.name "Agent"

RUN groupadd -g 1000 agent \
    && useradd -m -u 1000 -g agent -s /bin/bash agent \
    && echo "agent ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/agent

# Tells the agents they run in this sandbox and what that means (no Docker,
# shared project folder, ...); `sandbox-info` prints the details of the running
# container. pi reads AGENTS.md from every parent directory of its working
# directory, up to /; Claude Code reads the managed /etc/claude-code/CLAUDE.md.
# Neither can be overridden by the config volume or a project.
COPY image/AGENTS.md /AGENTS.md
COPY image/sandbox-info /usr/local/bin/sandbox-info
RUN mkdir -p /etc/claude-code && ln -s /AGENTS.md /etc/claude-code/CLAUDE.md

USER agent

# Claude Code via Anthropic's native installer, as the agent user, at the
# pinned version (the installer verifies the binary's checksum). It lands in
# ~/.local/bin and ~/.local/share/claude, which are part of the image. The
# config the installer writes is dropped: config lives in the volume.
RUN curl -fsSL https://claude.ai/install.sh | bash -s "${CLAUDE_CODE_VERSION}" \
    && rm -rf /home/agent/.claude /home/agent/.claude.json
ENV PATH="/home/agent/.local/bin:${PATH}"

# All agent config lives in the agent-sandbox-config volume, mounted at
# /home/agent/.agent-config. Each agent is pointed at its subdirectory by its
# own variable, so nothing needs symlinking. The directories exist in the
# image, owned by agent, so Docker seeds a new volume with them and with that
# ownership.
ENV CLAUDE_CONFIG_DIR=/home/agent/.agent-config/claude \
    PI_CODING_AGENT_DIR=/home/agent/.agent-config/pi
# The skills folders are created here, owned by agent, because vm.sh may mount
# host skills into them (HOST_SKILLS) and Docker would otherwise create them as
# root. pi also reads ~/.agents/skills.
RUN mkdir -p "$CLAUDE_CONFIG_DIR/skills" "$PI_CODING_AGENT_DIR" /home/agent/.agents/skills

# Some pi extensions ignore PI_CODING_AGENT_DIR and write under ~/.pi (e.g.
# pi-agent-browser-native: ~/.pi/config and the browser profile with your
# logins in ~/.pi/agent-browser). ~/.pi points into the volume so that persists.
RUN mkdir -p /home/agent/.agent-config/pi-home \
    && ln -s /home/agent/.agent-config/pi-home /home/agent/.pi

# Personal starting config for a new volume, e.g. seed/pi/settings.json with
# the pi packages to install (see seed/README.md). .dockerignore leaves out the
# examples, so with no personal files this copies nothing.
COPY --chown=agent:agent seed/ /home/agent/.agent-config/

# Pinned agents only change on a rebuild: updates done inside a container
# would be lost with it. Update by bumping the versions above.
ENV DISABLE_AUTOUPDATER=1

WORKDIR /home/agent
CMD ["bash"]
