# shellcheck shell=bash
# Run in an interactive shell of a session (VS Code image) after a preparation: the terminal's
# python is the project's venv and R's library the project's, with what the preparation put there.
python -c 'import six; print(six.__file__)'
Rscript -e 'library(jsonlite); cat(.libPaths()[1], "\n")'
ls "$(npm root --global)/left-pad/package.json"
