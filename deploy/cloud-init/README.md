# cloud-init

[cloud-init.yaml](cloud-init.yaml) installs the agent when a new server boots for the first time. Paste it as user data when you create the server, after replacing `YOUR-SUBDOMAIN` and `YOUR_TOKEN`. Keep the version pinned to a release tag.

The token is passed to the installer as an environment variable, so it does not show up in the process list. The script that holds it is deleted after the install.

The full guide, with where to paste it on each cloud, how to check a server, and how to customize or remove the agent, is in the [main README](../../README.md#cloud-init).
