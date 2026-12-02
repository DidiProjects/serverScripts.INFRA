# Next to the shared /etc/jupyter config, which it adds to: notebooks run in the project's
# Python ("projeto" kernel, ~/.libs), never in the server's own environment in /opt/ide.
c = get_config()  # noqa: F821  (provided by Jupyter when it loads this file)

c.KernelSpecManager.ensure_native_kernel = False
c.MultiKernelManager.default_kernel_name = "projeto"
