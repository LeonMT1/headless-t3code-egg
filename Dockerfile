# syntax=docker/dockerfile:1

FROM ubuntu:24.04 AS system
ARG TARGETARCH
ARG NODE_VERSION=26.15.1
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get upgrade -y \
 && apt-get install -y --no-install-recommends \
      bash-completion build-essential ca-certificates curl dnsutils dropbear-bin file gh git git-lfs gnupg \
      iproute2 iputils-ping jq less locales lsof man-db nano openssh-client openssh-sftp-server pkg-config procps \
      psmisc python3 python3-pip python3-venv ripgrep rsync sqlite3 tree tzdata unzip vim-tiny \
      wget xz-utils zip zstd \
 && locale-gen en_US.UTF-8
RUN set -eu; \
    case "$TARGETARCH" in \
      amd64) arch=x64;   sum=382e7f8a496c242fcfa2063d23d7904cb5b0629a6cb059e26548f047511e41ae ;; \
      arm64) arch=arm64; sum=47740c479c839dec174bfffccda8207540211c4d33031759fa168472f2fa6420 ;; \
      *) echo "unsupported architecture: $TARGETARCH" >&2; exit 1 ;; \
    esac; \
    curl -fsSL -o /opt/node.tar.xz "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-${arch}.tar.xz"; \
    echo "$sum  /opt/node.tar.xz" | sha256sum -c -; \
    tar -xJf /opt/node.tar.xz -C /usr/local --strip-components=1 --no-same-owner \
      --exclude='*/CHANGELOG.md' --exclude='*/README.md' --exclude='*/LICENSE'; \
    rm /opt/node.tar.xz
RUN rm -f /etc/apt/apt.conf.d/docker-clean \
 && echo 'APT::Sandbox::User "root"; DPkg::Lock::Timeout "600"; APT::Keep-Downloaded-Packages "false";' > /etc/apt/apt.conf.d/99t3vm \
 && printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d && chmod 755 /usr/sbin/policy-rc.d
RUN echo 'export PATH=/root/.local/bin:/root/.cargo/bin:/root/.bun/bin:/root/go/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin' > /etc/profile.d/t3vm.sh
COPY --chmod=755 vm/sudo vm/ps vm/df /usr/local/bin/
RUN ln -s /opt/t3vm/vm /usr/local/bin/vm
COPY vm/diskspace.c vm/dumpable.c vm/chmod.c /opt/
RUN for name in diskspace dumpable chmod; do \
      gcc -O2 -Wall -Wextra -Werror -shared -fPIC -o "/usr/local/lib/t3vm-$name.so" "/opt/$name.c" && rm "/opt/$name.c" || exit 1; \
    done \
 && echo /usr/local/lib/t3vm-chmod.so > /etc/ld.so.preload
RUN dpkg-divert --local --rename --divert /usr/lib/openssh/sftp-server.real --add /usr/lib/openssh/sftp-server
COPY --chmod=755 vm/sftp-server /usr/lib/openssh/sftp-server
RUN mkdir -p /usr/libexec && ln -sf /usr/lib/openssh/sftp-server /usr/libexec/sftp-server

FROM ubuntu:24.04 AS archive
RUN apt-get update && apt-get install -y --no-install-recommends zstd
COPY --from=system / /system
RUN mkdir -p /system/root/projects \
 && : > /system/etc/resolv.conf && : > /system/etc/hosts && : > /system/etc/hostname \
 && tar --numeric-owner -C /system \
      --exclude='./dev/*' --exclude='./proc/*' --exclude='./sys/*' --exclude='./tmp/*' \
      --exclude='./run/*' --exclude='./var/lib/apt/lists/*' --exclude='./var/cache/apt/*' \
      -cf - . | zstd -q -T0 -12 -o /system.tar.zst \
 && cd /system && tar --numeric-owner -cf /helpers.tar usr/local/bin/sudo usr/local/bin/ps usr/local/bin/df \
      usr/local/lib/t3vm-*.so etc/apt/apt.conf.d/99t3vm usr/lib/openssh/sftp-server

FROM ubuntu:24.04
ARG TARGETARCH
ARG PROOT_VERSION=5.5.0
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl jq zstd
RUN set -eu; \
    case "$TARGETARCH" in \
      amd64) arch=x86_64;  sum=bbf1aa4565d7bad99c3817621eaa591bd3d4300efb4144a5887dcf5b83818588 ;; \
      arm64) arch=aarch64; sum=2b2276e92332ff1391e82ea281dd8a797ed0c197464442bfbe4b2af4f59a63f0 ;; \
      *) echo "unsupported architecture: $TARGETARCH" >&2; exit 1 ;; \
    esac; \
    curl -fsSL -o /usr/local/bin/proot "https://github.com/ysdragon/proot-static/releases/download/v${PROOT_VERSION}/proot-${arch}-static"; \
    echo "$sum  /usr/local/bin/proot" | sha256sum -c -; \
    chmod 755 /usr/local/bin/proot
COPY --from=archive /system.tar.zst /helpers.tar /opt/t3vm/
COPY --chmod=755 vm/start.sh vm/provision.sh vm/vm vm/clean.py /opt/t3vm/
COPY vm/agent-note.md /opt/t3vm/
RUN userdel ubuntu && useradd -u 1000 -d /home/container -m container
USER container
ARG BUILD=
ENV USER=container HOME=/home/container T3VM_BUILD=$BUILD
WORKDIR /home/container
STOPSIGNAL SIGINT
CMD ["/opt/t3vm/start.sh"]
