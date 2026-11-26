// Reads the notice the session's job writes at /run/exec/notice (first line an id, second the
// message) and shows each new one once.
const fs = require('fs');
const vscode = require('vscode');

const NOTICE = '/run/exec/notice';

function activate(context) {
  let seen = '';
  const check = () => {
    let lines;
    try {
      lines = fs.readFileSync(NOTICE, 'utf8').split('\n');
    } catch (error) {
      return;
    }
    if (lines.length >= 2 && lines[0] && lines[0] !== seen) {
      seen = lines[0];
      void vscode.window.showWarningMessage(lines[1]);
    }
  };
  check();
  const timer = setInterval(check, 30000);
  context.subscriptions.push({ dispose: () => clearInterval(timer) });
}

module.exports = { activate, deactivate: () => {} };
