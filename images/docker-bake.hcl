# Every image of the platform, built together so images that extend others (jupyterhub on slurm)
# get them as build contexts in the right order and share one cache.
#
#   docker buildx bake -f images/docker-bake.hcl            (all)
#   docker buildx bake -f images/docker-bake.hcl sssd       (one)

variable "REGISTRY" {
  default = "ghcr.io/didiprojects"
}

variable "TAG" {
  default = "dev"
}

group "default" {
  targets = ["slurm", "sssd", "jupyterhub", "ide-jupyter", "ide-rstudio", "ide-vscode", "ide-terminal", "devpi", "egress-log", "git-gateway", "storage-gateway", "caddy"]
}

# Every image installs packages through images/shared/apt.sh (named context "shared"); the IDE
# images also share the single-user side (images/ide-common, named context "common").
target "slurm" {
  context  = "images/slurm"
  contexts = { shared = "images/shared" }
  tags     = ["${REGISTRY}/serverscripts-slurm:${TAG}"]
}

target "sssd" {
  context  = "images/sssd"
  contexts = { shared = "images/shared" }
  tags     = ["${REGISTRY}/serverscripts-sssd:${TAG}"]
}

target "jupyterhub" {
  context  = "images/jupyterhub"
  contexts = { slurm = "target:slurm", shared = "images/shared" }
  tags     = ["${REGISTRY}/serverscripts-jupyterhub:${TAG}"]
}

target "ide-jupyter" {
  context  = "images/ide-jupyter"
  contexts = { common = "images/ide-common", shared = "images/shared" }
  tags     = ["${REGISTRY}/serverscripts-ide-jupyter:${TAG}"]
}

target "ide-rstudio" {
  context  = "images/ide-rstudio"
  contexts = { common = "images/ide-common", shared = "images/shared" }
  tags     = ["${REGISTRY}/serverscripts-ide-rstudio:${TAG}"]
}

target "ide-vscode" {
  context  = "images/ide-vscode"
  contexts = { common = "images/ide-common", shared = "images/shared" }
  tags     = ["${REGISTRY}/serverscripts-ide-vscode:${TAG}"]
}

target "ide-terminal" {
  context  = "images/ide-terminal"
  contexts = { common = "images/ide-common", shared = "images/shared" }
  tags     = ["${REGISTRY}/serverscripts-ide-terminal:${TAG}"]
}

target "devpi" {
  context = "images/devpi"
  tags    = ["${REGISTRY}/serverscripts-devpi:${TAG}"]
}

target "egress-log" {
  context = "images/egress-log"
  tags    = ["${REGISTRY}/serverscripts-egress-log:${TAG}"]
}

# Own services (services/*) build here too.
target "git-gateway" {
  context  = "services/git-gateway"
  contexts = { shared = "images/shared" }
  tags     = ["${REGISTRY}/serverscripts-git-gateway:${TAG}"]
}

target "storage-gateway" {
  context  = "services/storage-gateway"
  contexts = { shared = "images/shared" }
  tags     = ["${REGISTRY}/serverscripts-storage-gateway:${TAG}"]
}

target "caddy" {
  context = "images/caddy"
  tags    = ["${REGISTRY}/serverscripts-caddy:${TAG}"]
}
