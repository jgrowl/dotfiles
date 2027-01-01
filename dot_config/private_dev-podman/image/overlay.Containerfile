# Final step of every profile environment (see ../profiles/catalog.toml):
# the launcher's in-image files, the Neovim configuration when the editor
# profile is present, and a record of what the image contains.
#
# The launcher assembles the context: dev-podman/ (from image/dev-podman),
# nvim-config/ (a copy of ~/.config/nvim, or empty), shell-config/ (the host's
# zsh and prompt configuration, laid out as $HOME, or empty), environment/ (generated
# from the trusted profile definitions: environment.json, versions.sh). No
# secrets or project contents are ever part of it.

ARG DEVPOD_PARENT
FROM ${DEVPOD_PARENT}

COPY dev-podman/ /opt/dev-podman/
COPY nvim-config/ /opt/dev-podman/nvim-config/
COPY shell-config/ /opt/dev-podman/shell-config/
COPY environment/ /opt/dev-podman/environment/
RUN set -eu; \
    chmod 0755 /opt/dev-podman/bin/*; \
    find /opt/dev-podman -type d -exec chmod 0755 {} +; \
    find /opt/dev-podman -type f ! -path '*/bin/*' -exec chmod 0644 {} +; \
    sed "s#@IMAGE_PATH@#${PATH}#" /opt/dev-podman/profile.sh > /etc/profile.d/zz-dev-podman.sh; \
    chmod 0644 /etc/profile.d/zz-dev-podman.sh; ! grep -q @IMAGE_PATH@ /etc/profile.d/zz-dev-podman.sh; \
    printf '\n[ -r /opt/dev-podman/bashrc ] && . /opt/dev-podman/bashrc\n' >> /etc/bash.bashrc; \
    printf '\n[ -r /etc/profile.d/zz-dev-podman.sh ] && emulate sh -c ". /etc/profile.d/zz-dev-podman.sh"\n' >> /etc/zsh/zshenv; \
    ln -s /opt/dev-podman/bin/devpod-git /usr/local/bin/devpod-git; \
    if [ -e /usr/local/bin/nvim ]; then ln -s /opt/dev-podman/bin/devpod-nvim-test /usr/local/bin/devpod-nvim-test; fi; \
    { echo "image_built=$(date -u +%Y-%m-%dT%H:%M:%SZ)"; sh /opt/dev-podman/environment/versions.sh; } \
      > /opt/dev-podman/versions.txt; \
    cp /opt/dev-podman/environment/environment.json /opt/dev-podman/environment.json

USER dev
WORKDIR /home/dev
ENTRYPOINT ["/opt/dev-podman/bin/devpod-entrypoint"]
CMD ["sleep", "infinity"]
