# syntax=docker/dockerfile:1
FROM python:3.12-slim-bookworm

ARG GH_VERSION=2.83.2
ARG SUPERCRONIC_VERSION=v0.2.33
ARG DOCKER_CLI_VERSION=27.5.1

ENV DEBIAN_FRONTEND=noninteractive \
    PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

RUN apt-get update && apt-get install -y --no-install-recommends \
    bash ca-certificates curl git jq openssh-client tini \
  && rm -rf /var/lib/apt/lists/*

# GitHub CLI
RUN arch="$(dpkg --print-architecture)" \
  && case "$arch" in amd64|arm64) ;; *) echo "unsupported arch: $arch" >&2; exit 1 ;; esac \
  && curl -fsSL "https://github.com/cli/cli/releases/download/v${GH_VERSION}/gh_${GH_VERSION}_linux_${arch}.tar.gz" -o /tmp/gh.tgz \
  && tar -xzf /tmp/gh.tgz -C /tmp \
  && install -m 0755 "/tmp/gh_${GH_VERSION}_linux_${arch}/bin/gh" /usr/local/bin/gh \
  && rm -rf /tmp/gh.tgz "/tmp/gh_${GH_VERSION}_linux_${arch}"

# Supercronic (cron scheduler that runs as non-root)
RUN arch="$(dpkg --print-architecture)" \
  && case "$arch" in amd64) sc_arch=linux-amd64 ;; arm64) sc_arch=linux-arm64 ;; *) echo "unsupported arch: $arch" >&2; exit 1 ;; esac \
  && curl -fsSL "https://github.com/aptible/supercronic/releases/download/${SUPERCRONIC_VERSION}/supercronic-${sc_arch}" -o /usr/local/bin/supercronic \
  && chmod +x /usr/local/bin/supercronic

# Docker CLI (talks to DinD sidecar)
RUN arch="$(dpkg --print-architecture)" \
  && case "$arch" in amd64) docker_arch=x86_64 ;; arm64) docker_arch=aarch64 ;; *) echo "unsupported arch: $arch" >&2; exit 1 ;; esac \
  && curl -fsSL "https://download.docker.com/linux/static/stable/${docker_arch}/docker-${DOCKER_CLI_VERSION}.tgz" -o /tmp/docker.tgz \
  && tar -xzf /tmp/docker.tgz -C /tmp \
  && install -m 0755 /tmp/docker/docker /usr/local/bin/docker \
  && rm -rf /tmp/docker.tgz /tmp/docker

# OpenCode V2 (used by worker sessions)
ENV OPENCODE_INSTALL_DIR=/opt/opencode
RUN mkdir -p /opt/opencode/bin \
  && curl -fsSL https://opencode.ai/v2/install | bash -s -- --no-modify-path \
  && install -m 0755 /root/.opencode/bin/opencode /opt/opencode/bin/opencode \
  && /opt/opencode/bin/opencode --version \
  && chmod -R a+rX /opt/opencode
ENV PATH="/opt/opencode/bin:${PATH}"

WORKDIR /opt/factory
COPY dev-ops/factory/requirements.txt /tmp/factory-requirements.txt
RUN python3 -m pip install --no-cache-dir -r /tmp/factory-requirements.txt && rm -f /tmp/factory-requirements.txt
COPY dev-ops/factory/temporal/requirements.txt /tmp/factory-temporal-requirements.txt
RUN python3 -m pip install --no-cache-dir -r /tmp/factory-temporal-requirements.txt && rm -f /tmp/factory-temporal-requirements.txt

COPY dev-ops/factory/docker/ticker-entrypoint.sh /usr/local/bin/factory-ticker-entrypoint
COPY dev-ops/factory/docker/worker-entrypoint.sh /usr/local/bin/factory-worker-entrypoint
COPY dev-ops/factory/docker/run-worker.sh /usr/local/bin/factory-run-worker
RUN chmod 755 /usr/local/bin/factory-ticker-entrypoint /usr/local/bin/factory-worker-entrypoint /usr/local/bin/factory-run-worker

RUN useradd --create-home --uid 10001 --shell /bin/bash factory \
  && mkdir -p /var/lib/factory /tmp/factory-sessions /tmp/factory-claims \
  && chown -R factory:factory /var/lib/factory /tmp/factory-sessions /tmp/factory-claims

USER factory

ENTRYPOINT ["/usr/bin/tini", "--"]
CMD ["/usr/local/bin/factory-ticker-entrypoint"]
