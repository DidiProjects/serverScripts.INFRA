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
  targets = ["slurm", "sssd", "jupyterhub", "ide-jupyter"]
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

target "ide-jupyter" {
  context = "images/ide-jupyter"
  tags    = ["${REGISTRY}/serverscripts-ide-jupyter:${TAG}"]
}
