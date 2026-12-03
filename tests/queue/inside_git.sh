# shellcheck shell=sh
# Run inside a session without internet (VS Code image) as ana: git is configured to go straight to
# the remote, which this session cannot reach. Prints "git" when all hold.
set -u
fail() { echo "GIT FAIL: $*"; exit 1; }
export GIT_TERMINAL_PROMPT=0
! git config --system --get-regexp '^url\..*insteadof' | grep -q git-gateway || fail "addresses still go to the git-gateway"
[ "$(git config --system credential.helper)" = "cache --timeout=43200 --socket /tmp/git-credential-cache/socket" ] || fail "credentials are not kept in memory only"
git config --system --get-regexp '^url\.https://github\.com/\.insteadof' | grep -q 'git@github.com:' || fail "SSH addresses are not rewritten to HTTPS"
! timeout 20 git ls-remote https://github.com/org/app >/tmp/git.log 2>&1 || fail "a remote was reached from a session without internet"
grep -q "github.com" /tmp/git.log || fail "git did not try github.com: $(tail -2 /tmp/git.log)"
! grep -q git-gateway /tmp/git.log || fail "git went to the git-gateway: $(tail -2 /tmp/git.log)"
echo git
