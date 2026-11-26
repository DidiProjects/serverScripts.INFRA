
# The project's R library, ~/.libs/r/<R version> (Renviron.site), first on the path: R drops a
# library that does not exist yet, so it is made here.
local({
  lib <- Sys.getenv("R_LIBS_USER")
  if (nzchar(lib)) {
    dir.create(lib, recursive = TRUE, showWarnings = FALSE)
    .libPaths(c(lib, .libPaths()))
  }
})
