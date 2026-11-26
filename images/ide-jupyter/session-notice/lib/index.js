// Polls the single-user server's /exec/notice (exec_guard) and shows each new notice once, as a
// notification that stays until the person closes it.
const { Notification } = require('@jupyterlab/apputils');
const { ServerConnection } = require('@jupyterlab/services');

module.exports = {
  id: 'exec-session-notice:plugin',
  autoStart: true,
  activate: app => {
    const settings = app.serviceManager.serverSettings;
    let seen = '';
    const check = async () => {
      try {
        const response = await ServerConnection.makeRequest(
          settings.baseUrl + 'exec/notice',
          {},
          settings
        );
        if (!response.ok) {
          return;
        }
        const notice = await response.json();
        if (notice.id && notice.id !== seen) {
          seen = notice.id;
          Notification.warning(notice.message, { autoClose: false });
        }
      } catch (error) {
        // The next round tries again.
      }
    };
    void check();
    setInterval(check, 30000);
  }
};
