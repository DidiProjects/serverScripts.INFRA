
# Session notices (end of session, inactivity) in RStudio, once each: a dialog and a line in the
# console. Written by the session's job at /run/exec/notice (decision 12.23). later runs the check
# whenever R is idle, so a running script delays the notice until it returns.
if (interactive() && nzchar(Sys.getenv("RSTUDIO")) && requireNamespace("later", quietly = TRUE)) {
  local({
    seen <- ""
    check <- function() {
      lines <- tryCatch(readLines("/run/exec/notice", warn = FALSE, encoding = "UTF-8"),
                        error = function(e) character())
      if (length(lines) >= 2 && nzchar(lines[1]) && lines[1] != seen) {
        seen <<- lines[1]
        message(lines[2])
        if (exists(".rs.api.showDialog")) {
          try(get(".rs.api.showDialog")("Sessão", lines[2], ""), silent = TRUE)
        }
      }
      later::later(check, 30)
    }
    later::later(check, 30)
  })
}
