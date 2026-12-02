
# R and RStudio start in home, the project's .ide folder (the IDE's own files); the person works in
# the project folder, which the session's job gives as EXEC_PROJECT_DIR.
local({
  project <- Sys.getenv("EXEC_PROJECT_DIR")
  if (nzchar(project) && dir.exists(project)) setwd(project)
})

# The project's R library, ~/.libs/r/<R version> (Renviron.site), first on the path: R drops a
# library that does not exist yet, so it is made here.
local({
  lib <- Sys.getenv("R_LIBS_USER")
  if (nzchar(lib)) {
    dir.create(lib, recursive = TRUE, showWarnings = FALSE)
    .libPaths(c(lib, .libPaths()))
  }
})
