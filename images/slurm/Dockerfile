# One image for every Slurm role (slurmctld, slurmd, slurmdbd, slurmrestd), chosen by the
# Compose command. Slurm is built from source: Ubuntu's package is several releases behind and
# slurmrestd v0.0.45, the API the platform talks to, needs 26.05.
#
# Neither SchedMD nor Apptainer publish checksums, so the SHA256 below were recorded on first
# download (2026-11-25); a changed artifact fails the build.

ARG UBUNTU=ubuntu:24.04

FROM ${UBUNTU} AS build

ARG SLURM_VERSION=26.05.6
ARG SLURM_SHA256=386a0d624fa7c730cf4dfa9171bf6dc66b6816b5683242c5271879999a54a9a7

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

RUN --mount=type=bind,from=shared,target=/tmp/shared \
    /tmp/shared/apt.sh build-essential bzip2 ca-certificates curl pkg-config python3 \
      libmunge-dev libjwt-dev libjson-c-dev libhttp-parser-dev libyaml-dev libmariadb-dev \
      libdbus-1-dev libhwloc-dev liblz4-dev libbpf-dev

WORKDIR /src
RUN curl -fsSL -o slurm.tar.bz2 "https://download.schedmd.com/slurm/slurm-${SLURM_VERSION}.tar.bz2" \
 && echo "${SLURM_SHA256}  slurm.tar.bz2" | sha256sum -c - \
 && tar -xjf slurm.tar.bz2 --strip-components=1 \
 && ./configure --prefix=/usr --sysconfdir=/etc/slurm --libdir=/usr/lib \
      --with-jwt --with-json --with-http-parser --with-yaml --enable-slurmrestd \
      --without-pmix --disable-debug \
 && make -j"$(nproc)" \
 && make install DESTDIR=/out \
 && rm -rf /out/usr/share/doc /out/usr/share/man \
 && find /out \( -name '*.a' -o -name '*.la' \) -delete


FROM ${UBUNTU}

ARG APPTAINER_VERSION=1.5.5
ARG APPTAINER_SHA256=25095d3711504b3e8657dbb2e172ef8db9db43c4503d940c9c36b105db8dce77
# Setuid starter: unprivileged Apptainer needs user namespaces, which Docker's seccomp and Ubuntu
# 24.04's AppArmor deny (CI, 2026-11-25: "Failed to create container process: Operation not
# permitted"). The setuid starter is the standard HPC setup; slurmd already holds SYS_ADMIN and
# the VM is the security boundary.
ARG APPTAINER_SUID_SHA256=d9dd6b26540f200f394465bf870dcf7c3a392effa57d5786f8682cde2dafa493

LABEL org.opencontainers.image.source=https://github.com/DidiProjects/serverScripts.INFRA

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# Fixed ids: the munge key and the state directories are shared across containers by uid.
# scripts-api is the operator identity the API uses for reservations and admin calls; it is a
# local user of the queue, never a person, and runs no jobs (accounting.sh).
RUN groupadd --system --gid 990 slurm && useradd --system --uid 990 --gid slurm --no-create-home slurm  && groupadd --system --gid 991 slurmrestd  && useradd --system --uid 991 --gid slurmrestd --no-create-home slurmrestd  && groupadd --system --gid 992 scripts-api  && useradd --system --uid 992 --gid scripts-api --no-create-home --shell /usr/sbin/nologin scripts-api

RUN --mount=type=bind,from=shared,target=/tmp/shared \
    /tmp/shared/apt.sh ca-certificates curl gettext-base tzdata munge libmunge2 libjwt2 libjson-c5 libhttp-parser2.9 libyaml-0-2 \
      libmariadb3 libdbus-1-3 libhwloc15 libnuma1 liblz4-1 libbpf1 nftables libnss-sss \
      gocryptfs fuse3 python3 \
 && base="https://github.com/apptainer/apptainer/releases/download/v${APPTAINER_VERSION}" \
 && curl -fsSL -o /tmp/apptainer.deb "$base/apptainer_${APPTAINER_VERSION}_amd64.deb" \
 && curl -fsSL -o /tmp/apptainer-suid.deb "$base/apptainer-suid_${APPTAINER_VERSION}_amd64.deb" \
 && echo "${APPTAINER_SHA256}  /tmp/apptainer.deb" | sha256sum -c - \
 && echo "${APPTAINER_SUID_SHA256}  /tmp/apptainer-suid.deb" | sha256sum -c - \
 && /tmp/shared/apt.sh /tmp/apptainer.deb /tmp/apptainer-suid.deb \
 && rm -f /tmp/apptainer*.deb

COPY --from=build /out/ /

# People and project groups come from the sssd container through the shared socket; local
# files stay first so the service users can never be shadowed.
RUN sed -i -E 's/^(passwd|group):.*/\1: files sss/' /etc/nsswitch.conf

RUN install -d -o slurm -g slurm /var/spool/slurmctld /var/spool/slurmd /var/log/slurm /run/slurm \
 && install -d /etc/slurm \
 && ldconfig

COPY --chmod=0755 entrypoint.sh /usr/local/bin/entrypoint.sh
# PrologSlurmctld / EpilogSlurmctld (slurm.conf): in the image, so nothing at runtime can swap it.
COPY --chmod=0755 job-event.sh /usr/local/libexec/exec/job-event.sh
# Run by each session job in the background: the end-of-session and inactivity notices.
COPY --chmod=0755 session-notice.sh /usr/local/libexec/exec/session-notice.sh
COPY --chmod=0755 session-activity.sh /usr/local/libexec/exec/session-activity.sh
# Prolog / Epilog of the compute node (slurm.conf): each job's notice folder.
COPY --chmod=0755 session-prolog.sh session-epilog.sh /usr/local/libexec/exec/
# The job script of a package preparation, submitted by the scripts-api (roadmap 3.6).
COPY --chmod=0755 prep.sh /usr/local/libexec/exec/prep.sh
# The job script of an AI batch, submitted by the scripts-api as scripts-llm (API roadmap 8.2).
COPY --chmod=0755 llm-batch.sh llm-batch.py /usr/local/libexec/exec/
# The job script of a service session, submitted by the scripts-api (roadmap 9.1).
COPY --chmod=0755 service-run.sh /usr/local/libexec/exec/service-run.sh
# The Prolog's way to an encrypted project's key (roadmap 4.2).
COPY --chmod=0700 project-key.py /usr/local/libexec/exec/project-key.py
# The compute node's network rules for sessions, loaded by entrypoint.sh (roadmap 3.1).
COPY session-firewall.nft /usr/local/libexec/exec/session-firewall.nft
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
