# Renovate with all the tools it calls included in the image so nothing is downloaded at runtime.
# install-tool checks each download against the checksum in the image's own tool-versions data
# for integrity.

FROM renovate/renovate:44.263.3@sha256:7866a93dda59fff4f7d6ab500e1fdf9fe426f136e458fa2d123f0f2236c7c629

# renovate: datasource=github-releases depName=cli/cli extractVersion=^v(?<version>.+)$
ARG GH_VERSION=2.105.0
# renovate: datasource=github-releases depName=jdx/mise extractVersion=^v(?<version>.+)$
ARG MISE_VERSION=2026.11.10
# renovate: datasource=github-releases depName=containerbase/nix-prebuild
ARG NIX_VERSION=2.35.6
# renovate: datasource=rust-version depName=rust
ARG RUST_VERSION=1.100.0
# renovate: datasource=github-releases depName=github/gh-actions-lock
ARG GH_ACTIONS_LOCK_VERSION=v0.5.1

USER root
RUN for tool in "gh $GH_VERSION" "mise $MISE_VERSION" "nix $NIX_VERSION" "rust $RUST_VERSION"; do \
        set -- $tool; \
        if [ ! -f "/usr/local/containerbase/tool-versions/v1/$1/$2.json" ]; then \
            echo "no pinned hash for $1 $2 in base image. Bump base image?" >&2; exit 1; \
        fi; \
        install-tool "$1" "$2"; \
    done

RUN --mount=type=bind,source=mise.toml,target=/tmp/nu/mise.toml \
    --mount=type=bind,source=mise.lock,target=/tmp/nu/mise.lock \
    --mount=type=secret,id=gh,env=GH_TOKEN \
    GITHUB_TOKEN="$GH_TOKEN" MISE_SAFE=1 MISE_DATA_DIR=/tmp/mise-data mise -C /tmp/nu install --locked aqua:nushell/nushell \
    && install -m 0755 "$(MISE_SAFE=1 MISE_DATA_DIR=/tmp/mise-data mise -C /tmp/nu which nu)" /usr/local/bin/nu \
    && rm -rf /tmp/mise-data /root/.cache/mise /root/.local/state/mise

RUN mkdir -m 0755 -p /etc/renovate/keys
COPY --chmod=0755 scripts/run-signed /usr/local/bin/run-signed
COPY --chmod=0644 keys/ /etc/renovate/keys/

USER 12021
WORKDIR /home/ubuntu/gh-actions-lock
RUN --mount=type=secret,id=gh,env=GH_TOKEN,uid=12021 \
    gh release download "$GH_ACTIONS_LOCK_VERSION" --repo github/gh-actions-lock --pattern linux-amd64 \
    && gh release verify-asset "$GH_ACTIONS_LOCK_VERSION" linux-amd64 --repo github/gh-actions-lock \
    && mv linux-amd64 gh-actions-lock && chmod +x gh-actions-lock \
    && gh extension install . \
    && gh actions-lock --version
WORKDIR /home/ubuntu
