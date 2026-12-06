# From netbox-docker 5.1.2, like configuration/ and docker/. The lab changes: the build takes
# NetBox from this repository, the image runs as a non-root user in group 0 (OpenShift),
# the bases and uv are pinned by digest, python-json-logger and docker/granian-log.json give JSON logs.
# Base: Red Hat UBI 10. Everything is built in the builder stage; the runtime is ubi-micro with
# only Python 3.12, libpq and curl added: no package manager, no compiler, no build tools.
# Not in the image: LDAP, SAML and the cloud storage back-ends (MicroBox ADR 0007).
ARG UBI=registry.access.redhat.com/ubi10/ubi@sha256:63cb75cb0df7775e722843be050ed2cbd8dd8871d15dfd759b8c5014a42f62f0
ARG UBI_MICRO=registry.access.redhat.com/ubi10/ubi-micro@sha256:2ad0f98cb13160c4773c945ef93f88b25831c7f27cd3780d72a7e78b210ea72b

###
# Runtime root file system: ubi-micro plus the few packages NetBox needs at run time
###
FROM ${UBI_MICRO} AS micro
FROM ${UBI} AS rootfs
COPY --from=micro / /mnt/rootfs
RUN dnf install --installroot /mnt/rootfs --releasever 10 --setopt install_weak_deps=0 --nodocs -y \
      bash \
      ca-certificates \
      curl-minimal \
      libpq \
      python3 \
    && dnf --installroot /mnt/rootfs clean all \
    && rm -rf /mnt/rootfs/var/cache/* /mnt/rootfs/var/log/dnf* /mnt/rootfs/var/lib/dnf \
    && echo 'netbox:x:1001:0:netbox:/opt/netbox:/sbin/nologin' >> /mnt/rootfs/etc/passwd

###
# Builder: the virtual environment, the documentation and the static files
###
FROM ${UBI} AS builder

COPY --from=ghcr.io/astral-sh/uv:0.13.10@sha256:a3ea1357342c1a4bf9a0c53a3deb1b55379aefa037338d8113d5771efa01774f /uv /usr/local/bin/
RUN dnf install --setopt install_weak_deps=0 --nodocs -y \
      gcc \
      libpq-devel \
      python3 \
      python3-devel \
    && dnf clean all \
    && /usr/local/bin/uv venv --python /usr/bin/python3.12 /opt/netbox/venv

COPY requirements.txt requirements-container.txt /
ENV VIRTUAL_ENV=/opt/netbox/venv UV_NO_CACHE=1
# Gunicorn is not needed because we use Granian.
RUN sed -i -e '/gunicorn/d' /requirements.txt \
    && /usr/local/bin/uv pip install -r /requirements.txt -r /requirements-container.txt

COPY . /opt/netbox
# The requirements files actually used, in the image.
RUN cp /requirements.txt /requirements-container.txt /opt/netbox/
COPY docker/configuration.docker.py /opt/netbox/netbox/netbox/configuration.py
COPY docker/docker-entrypoint.sh /opt/netbox/docker-entrypoint.sh
COPY docker/launch-netbox.sh /opt/netbox/launch-netbox.sh
COPY docker/health.sh /opt/netbox/health.sh
COPY docker/super_user.py /opt/netbox/super_user.py
COPY configuration/ /etc/netbox/config/
COPY docker/granian.py /opt/netbox/netbox/netbox/granian.py

# The image tag, written in every access log line: the logs say which release runs.
ARG RELEASE=local

# Build the documentation and collect the static files, then drop what only the build needs:
# the documentation builder and its packages, the static sources (collected into static/), the translation
# sources (the compiled .mo files stay). Bytecode is compiled now, for a faster start.
# Group 0 gets the owner's permissions: OpenShift runs the image with a random UID in group 0.
WORKDIR /opt/netbox/netbox
RUN mkdir -p static media local \
    && cd /opt/netbox \
    && SECRET_KEY="dummyKeyWithMinimumLength-------------------------" /opt/netbox/venv/bin/zensical build \
        --config-file /opt/netbox/mkdocs.yml \
    && DEBUG="true" SECRET_KEY="dummyKeyWithMinimumLength-------------------------" \
        /opt/netbox/venv/bin/python /opt/netbox/netbox/manage.py collectstatic --no-input \
    && echo "build: Docker-$(cat /opt/netbox/VERSION)" > /opt/netbox/netbox/local/release.yaml \
    && sed -i "s/@RELEASE@/${RELEASE}/" /opt/netbox/docker/granian-log.json \
    && /usr/local/bin/uv pip uninstall zensical zensical-ui mkdocs mkdocs-autorefs mkdocs-get-deps \
        mkdocstrings mkdocstrings-python griffelib ghp-import pymdown-extensions watchdog \
    && rm -rf /opt/netbox/netbox/project-static/* /opt/netbox/docs /opt/netbox/scripts /opt/netbox/contrib \
    && find /opt/netbox/netbox/translations -name '*.po' -delete \
    && /opt/netbox/venv/bin/python -m compileall -q -j 0 /opt/netbox/netbox /opt/netbox/venv/lib \
    && chgrp -R 0 /opt/netbox \
    && chmod -R g=u /opt/netbox

###
# Main stage
###
FROM ${UBI_MICRO} AS main
COPY --from=rootfs /mnt/rootfs/ /
COPY --from=builder /opt/netbox /opt/netbox
COPY --from=builder /etc/netbox /etc/netbox

LABEL org.opencontainers.image.title="NetBox for MicroBox" \
      org.opencontainers.image.source="https://github.com/erre-ci/netbox" \
      org.opencontainers.image.licenses="Apache-2.0"

WORKDIR /opt/netbox/netbox
ENV LANG=C.utf8 PATH=/opt/netbox/venv/bin:$PATH VIRTUAL_ENV=/opt/netbox/venv
USER 1001

# No init process: Granian and the RQ worker handle SIGTERM themselves, and Kubernetes runs one
# process per container.
ENTRYPOINT [ "/opt/netbox/docker-entrypoint.sh" ]
CMD [ "/opt/netbox/launch-netbox.sh" ]
