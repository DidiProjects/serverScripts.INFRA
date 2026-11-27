# shellcheck shell=sh
# Run inside a session (VS Code image) as ana: GitHub addresses go to the git-gateway, which knows
# the session by its job's token. A linked repository clones and takes a push; a data file is
# refused; a repository not linked to the project is not served. Prints "git" when all hold.
set -u
fail() { echo "GIT FAIL: $*"; exit 1; }
cd /tmp || fail "no /tmp"
export GIT_TERMINAL_PROMPT=0 GIT_AUTHOR_NAME=Ana GIT_AUTHOR_EMAIL=ana@example.org \
  GIT_COMMITTER_NAME=Ana GIT_COMMITTER_EMAIL=ana@example.org
git clone -q https://github.com/org/app app >/tmp/git.log 2>&1 || fail "clone: $(tail -3 /tmp/git.log)"
cd app || fail "no clone"
echo "print('ok')" >analysis.py
git add analysis.py && git commit -qm analysis
git push -q origin HEAD:main >/tmp/git.log 2>&1 || fail "push: $(tail -5 /tmp/git.log)"
echo "a,b" >vendas.csv
git add vendas.csv && git commit -qm data
! git push -q origin HEAD:main >/tmp/git.log 2>&1 || fail "a data file was pushed"
grep -q "data extension" /tmp/git.log || fail "data file refused without the reason: $(tail -5 /tmp/git.log)"
cd /tmp || fail "no /tmp"
! git clone -q https://github.com/org/other other >/tmp/git.log 2>&1 || fail "an unlinked repository was served"
grep -q "not linked" /tmp/git.log || fail "unlinked repository refused without the reason: $(tail -3 /tmp/git.log)"
echo git
