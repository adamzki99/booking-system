# syntax=docker/dockerfile:1
FROM python:3.12-slim-bookworm

ARG GH_VERSION=2.83.2

ENV DEBIAN_FRONTEND=noninteractive \
    PATH="/root/.opencode/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

RUN apt-get update && apt-get install -y --no-install-recommends \
    bash ca-certificates cron curl docker-cli git jq openssh-client tini \
  && rm -rf /var/lib/apt/lists/*

# GitHub CLI
RUN arch="$(dpkg --print-architecture)" \
  && case "$arch" in amd64|arm64) ;; *) echo "unsupported arch: $arch" >&2; exit 1 ;; esac \
  && curl -fsSL "https://github.com/cli/cli/releases/download/v${GH_VERSION}/gh_${GH_VERSION}_linux_${arch}.tar.gz" -o /tmp/gh.tgz \
  && tar -xzf /tmp/gh.tgz -C /tmp \
  && install -m 0755 "/tmp/gh_${GH_VERSION}_linux_${arch}/bin/gh" /usr/local/bin/gh \
  && rm -rf /tmp/gh.tgz "/tmp/gh_${GH_VERSION}_linux_${arch}"

# OpenCode (used by worker sessions)
RUN curl -fsSL https://opencode.ai/install | bash || true

WORKDIR /opt/factory
COPY dev-ops/factory/requirements.txt /tmp/factory-requirements.txt
RUN python3 -m pip install --no-cache-dir -r /tmp/factory-requirements.txt && rm -f /tmp/factory-requirements.txt

COPY dev-ops/factory/docker/ticker-entrypoint.sh /usr/local/bin/factory-ticker-entrypoint
COPY dev-ops/factory/docker/worker-entrypoint.sh /usr/local/bin/factory-worker-entrypoint
COPY dev-ops/factory/docker/run-worker.sh /usr/local/bin/factory-run-worker
RUN chmod +x /usr/local/bin/factory-ticker-entrypoint /usr/local/bin/factory-worker-entrypoint /usr/local/bin/factory-run-worker

ENTRYPOINT ["/usr/bin/tini", "--"]
CMD ["/usr/local/bin/factory-ticker-entrypoint"]
