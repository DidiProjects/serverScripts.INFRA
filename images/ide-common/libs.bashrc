
# The project's own packages, in ~/.libs (plan 5.3): pip and python from its venv, npm's global
# installs in its prefix. R finds its library through Renviron.site.
if __exec_venv=$(/opt/ide/libexec/project-venv 2>/dev/null); then
  export VIRTUAL_ENV=$__exec_venv
  case ":$PATH:" in *":$__exec_venv/bin:"*) ;; *) PATH=$__exec_venv/bin:$PATH ;; esac
fi
unset __exec_venv
export NPM_CONFIG_PREFIX=$HOME/.libs/node
case ":$PATH:" in *":$NPM_CONFIG_PREFIX/bin:"*) ;; *) PATH=$NPM_CONFIG_PREFIX/bin:$PATH ;; esac
export PATH
