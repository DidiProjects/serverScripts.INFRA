
# Packages come from the internal mirror of Posit Package Manager, binaries for this image's
# Ubuntu (plan decision 12.24); set after the base image's own repos, so it wins.
local({
  codename <- sub("^VERSION_CODENAME=", "", grep("^VERSION_CODENAME=", readLines("/etc/os-release"), value = TRUE))
  options(repos = c(CRAN = sprintf("http://pacotes:8080/p3m/cran/__linux__/%s/latest", codename)))
})
