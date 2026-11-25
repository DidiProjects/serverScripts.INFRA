# JupyterHub + batchspawner on top of the Slurm image: the hub submits each IDE session with
# sbatch as the person, so it needs the same Slurm client, munge and NSS (sssd) as the queue.
# Built by images/docker-bake.hcl, which passes the slurm image as the "slurm" context.
# hadolint ignore=DL3006
FROM slurm

ARG JUPYTERHUB_VERSION=5.5.5
ARG BATCHSPAWNER_VERSION=1.3.0
ARG OAUTHENTICATOR_VERSION=17.5.0
ARG CHP_VERSION=5.4.0

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# hadolint ignore=DL3008,DL3016
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends python3 python3-venv nodejs npm \
 && npm install -g --omit=dev "configurable-http-proxy@${CHP_VERSION}" \
 && npm cache clean --force \
 && apt-get purge -y npm && apt-get autoremove -y \
 && rm -rf /var/lib/apt/lists/*

RUN python3 -m venv /opt/hub \
 && /opt/hub/bin/pip install --no-cache-dir \
      "jupyterhub==${JUPYTERHUB_VERSION}" "batchspawner==${BATCHSPAWNER_VERSION}" \
      "oauthenticator==${OAUTHENTICATOR_VERSION}"

ENV PATH=/opt/hub/bin:$PATH
WORKDIR /srv/jupyterhub
CMD ["client", "jupyterhub", "-f", "/etc/jupyterhub/jupyterhub_config.py"]
