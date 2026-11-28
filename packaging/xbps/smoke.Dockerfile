ARG VOID_IMAGE
FROM ${VOID_IMAGE}

COPY . /packages/
RUN xbps-install -Suy xbps && \
    xbps-install -uy && \
    xbps-install -y findutils && \
    xbps-install -y --repository=/packages diff-inbox xvfb-run dejavu-fonts-ttf gawk util-linux && \
    xbps-pkgdb diff-inbox && \
    install -d -m 1777 /tmp/.X11-unix && \
    rm -rf /packages /var/cache/xbps/*

USER 65534:65534
