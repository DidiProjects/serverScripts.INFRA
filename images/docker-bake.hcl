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
  targets = ["slurm", "sssd", "jupyterhub", "ide-jupyter", "ide-rstudio", "ide-vscode"]
}

target "slurm" {
  context = "images/slurm"
  tags    = ["${REGISTRY}/serverscripts-slurm:${TAG}"]
}

target "sssd" {
  context = "images/sssd"
  tags    = ["${REGISTRY}/serverscripts-sssd:${TAG}"]
}

target "jupyterhub" {
  context  = "images/jupyterhub"
  contexts = { slurm = "target:slurm" }
  tags     = ["${REGISTRY}/serverscripts-jupyterhub:${TAG}"]
}

# The IDE images share the single-user side (images/ide-common) as a named context.
target "ide-jupyter" {
  context  = "images/ide-jupyter"
  contexts = { common = "images/ide-common" }
  tags     = ["${REGISTRY}/serverscripts-ide-jupyter:${TAG}"]
}

target "ide-rstudio" {
  context  = "images/ide-rstudio"
  contexts = { common = "images/ide-common" }
  tags     = ["${REGISTRY}/serverscripts-ide-rstudio:${TAG}"]
}

target "ide-vscode" {
  context  = "images/ide-vscode"
  contexts = { common = "images/ide-common" }
  tags     = ["${REGISTRY}/serverscripts-ide-vscode:${TAG}"]
}
