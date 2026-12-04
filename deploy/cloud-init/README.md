# cloud-init

[cloud-init.yaml](cloud-init.yaml) installs the agent when a new server boots for the first time. Paste it as user data when you create the server, after replacing `YOUR-SUBDOMAIN` and `YOUR_TOKEN`.

The token is passed to the installer as an environment variable, so it does not show up in the process list. The script that holds it is deleted after the install. Pin the version to a release tag in production.
