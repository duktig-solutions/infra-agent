# Duktig Infra Agent

**Lightweight server monitoring agent for [Duktig](https://duktig.io) Infrastructure.** One small script, no daemon, no open ports. It measures your server's health every 5 minutes and sends one JSON report over HTTPS to your Duktig dashboard, where you get status, history and alerts.

> ## Built for fleets: Ansible, Terraform and cloud-init
>
> No hand-made setup on each server. Install the agent the same way you build the rest of your infrastructure ([compare the three](#deploy-to-many-servers)):
>
> | Tool | Use it for | Guide |
> |---|---|---|
> | **Ansible** | Existing servers. A role installs and configures the agent, idempotent, token in Ansible Vault | [Ansible](#ansible) |
> | **Terraform** | New servers. Every server you create installs the agent at first boot | [Terraform](#terraform) |
> | **cloud-init** | New servers on any cloud. Paste a ready file as user data | [cloud-init](#cloud-init) |

**Single server?** Clone and run the installer:

```bash
git clone https://github.com/duktig-solutions/infra-agent.git
cd infra-agent
sudo ./install.sh --endpoint https://YOUR-SUBDOMAIN.duktig.io/infra/mtr --token YOUR_TOKEN
```

Or without cloning:

```bash
curl -fsSL https://raw.githubusercontent.com/duktig-solutions/infra-agent/main/install.sh | sudo bash -s -- --endpoint https://YOUR-SUBDOMAIN.duktig.io/infra/mtr --token YOUR_TOKEN
```

That's the whole setup. Your server shows up in **Infrastructure** after its first report.

## What it monitors

| Area | Examples |
|---|---|
| **Resources** | CPU, memory, swap, disks and mount points, disk I/O, network rates, pressure (PSI) |
| **Docker** | Container state and health, restarts, log size, CPU and memory per container, image and volume disk use |
| **Services** | MySQL, PostgreSQL, Redis, MongoDB, Memcached, RabbitMQ, nginx, Apache, php-fpm, plus your own |
| **Health** | Uptime, unexpected reboots, OOM kills, time sync, failed systemd units, pending updates |
| **Security** | Failed SSH logins, SSH configuration, fail2ban, firewall, logged-in users, new listening ports |
| **Backups and paths** | Size, file count and age of the newest file in directories you watch |
| **Certificates** | Expiry of TLS certificate files |
| **Custom checks** | Any shell command, pass/fail or a number |
| **Cloud context** | Detects DigitalOcean, AWS, Hetzner, GCP and Azure (provider, region, instance) |

Every checkable item reports a strict `ok` / `nok` plus a human message. Thresholds and alert rules live in Duktig, so you change them per server without touching the agent. See a full sample report in [docs/example-payload.json](docs/example-payload.json).

## Why this design

- **Easy to trust.** A readable bash script. Needs only `bash`, `jq` and `curl`. No binaries, no kernel modules.
- **Light.** A run takes 1 to 5 seconds, then exits. A lock prevents overlapping runs.
- **Safe by default.** Outbound HTTPS only, nothing listens. The token never appears in the process list. Process names are sent, never command lines.
- **Resilient.** Event counters only advance after the server accepted the report, so a failed send is repeated on the next run.

## Requirements

- Linux with systemd (Ubuntu, Debian, RHEL, Rocky, Alma, Fedora, Amazon Linux, openSUSE) or macOS. BSD variants use the same script and are untested.
- `bash`, `jq`, `curl`, and `cron` (the installer checks for them, and offers to install them if missing).
- Root access, to read system state.
- An endpoint and an infra token from your Duktig **Infrastructure** section.

Not supported: Alpine and other non-systemd Linux.

## Install

```bash
git clone https://github.com/duktig-solutions/infra-agent.git
cd infra-agent
sudo ./install.sh --endpoint https://YOUR-SUBDOMAIN.duktig.io/infra/mtr --token YOUR_TOKEN
```

| Option | Meaning |
|---|---|
| `--endpoint URL` | Ingest endpoint (required) |
| `--token TOKEN` | Infra token (required, or set `INFRA_TOKEN`) |
| `--system-id ID` | System ID from Duktig. Empty means the agent registers itself on the first report |
| `--name NAME` | Server name shown in the dashboard (default: hostname) |
| `--dir PATH` | Install directory (default `/opt/infra-agent`) |
| `--yes`, `-y` | Do not ask: install missing `jq`, `curl`, `cron` and start cron automatically. Without it, the installer asks first |
| `--no-cron` | Do not add the 5-minute cron entry |
| `--uninstall` | Remove the cron entry and the install directory |

The installer first checks that `bash`, `jq`, `curl` and `cron` are installed **and that the cron service is running**. If something is missing it tells you what and asks before installing it (apt, dnf, yum or zypper). Then it copies the right script for your OS, writes `config.json` (mode 600), runs a dry run (nothing is sent), and adds one cron line. It is safe to run again: it keeps your `config.json` and never duplicates the cron entry.

Then tune `/opt/infra-agent/config.json` (disks, services, watched paths, certificates, custom checks) and send a first report by hand:

```bash
sudo /opt/infra-agent/infra-metrics-linux.sh -c /opt/infra-agent/config.json --debug
```

Preview the report without sending it:

```bash
sudo /opt/infra-agent/infra-metrics-linux.sh -c /opt/infra-agent/config.json --dry-run | jq .
```

Prefer to do it by hand? The [step-by-step setup guide](docs/setup-guide.md) covers manual install, the full configuration reference, systemd timer and cron.d alternatives, log rotation, troubleshooting and removal.

## Configuration

A short example (full reference in the [setup guide](docs/setup-guide.md#3-configuration-reference)):

```json
{
  "endpoint": "https://YOUR-SUBDOMAIN.duktig.io/infra/mtr",
  "token": "REPLACE_WITH_INFRA_TOKEN",
  "server_name": "web-fra-01",
  "disks": ["/", "/mnt/data"],
  "docker": true,
  "services": { "autodetect": true },
  "paths": ["/var/backups"],
  "checks": [
    { "name": "queue-depth", "command": "redis-cli llen jobs", "type": "number" }
  ]
}
```

Environment overrides: `INFRA_CONFIG`, `INFRA_ENDPOINT`, `INFRA_TOKEN`, `INFRA_SYSTEM_ID`.

## Deploy to many servers

Three ready-made ways to install the agent without logging in to each server. All of them use the same `install.sh` and the same agent, and all are safe to repeat.

| | Ansible | Terraform | cloud-init |
|---|---|---|---|
| Best for | Servers that already exist | Servers you create with Terraform | Servers you create by hand or with any cloud tool |
| When it runs | Whenever you run the playbook | At the first boot of each new server | At the first boot of each new server |
| Configures disks, paths, checks | Yes, per group or per host | Edit the template | Edit the file |
| Updates or removes the agent later | Yes (`version`, `enabled: false`) | Recreate the server, or use Ansible | Recreate the server, or use Ansible |
| Needs | Ansible and SSH access | Terraform | A cloud that supports user data |

A common setup: Terraform or cloud-init for new servers, Ansible to keep the whole fleet configured.

In every case you need your **endpoint** (`https://YOUR-SUBDOMAIN.duktig.io/infra/mtr`) and an **infra token** from the Duktig **Infrastructure** section. Keep the token in a secret store (Ansible Vault, a Terraform variable from the environment, your cloud's secret manager), never in git. Servers can register themselves on their first report, so you do not need to create each one in Duktig first.

### Ansible

The role in [deploy/ansible](deploy/ansible) installs `jq`, `curl` and cron, makes sure cron is running, downloads the agent, writes a root-only `config.json` and adds the cron entry. It works on Debian, Ubuntu and RHEL-family servers, and running it again changes nothing that is already correct.

**1. Get the role** into your Ansible project:

```bash
git clone https://github.com/duktig-solutions/infra-agent.git
cp -r infra-agent/deploy/ansible/roles/duktig_infra_agent roles/
```

**2. Store the token in Ansible Vault:**

```bash
ansible-vault create group_vars/all/vault.yml
# inside: vault_duktig_infra_token: "YOUR_TOKEN"
```

**3. Write a playbook** (`infra.yml`). The same file as [deploy/ansible/examples/playbook.yml](deploy/ansible/examples/playbook.yml):

```yaml
- name: Monitor servers with Duktig Infrastructure
  hosts: all
  become: true
  roles:
    - role: duktig_infra_agent
      vars:
        duktig_infra_agent_endpoint: "https://YOUR-SUBDOMAIN.duktig.io/infra/mtr"
        duktig_infra_agent_token: "{{ vault_duktig_infra_token }}"
        duktig_infra_agent_version: v1.1.0      # pin a release tag in production
        duktig_infra_agent_disks: ["/", "/var/lib/mysql"]
        duktig_infra_agent_paths: ["/var/backups"]
```

**4. Run it:**

```bash
ansible-playbook -i inventory.ini infra.yml --ask-vault-pass
```

Each server appears in **Infrastructure** after its first report, named after its inventory name.

Different settings per group: put the variables in `group_vars/<group>.yml` or `host_vars/<host>.yml` instead of the playbook. For example, database servers can watch the data disk and the backup directory while web servers watch only `/`.

Main variables (all of them are in [defaults/main.yml](deploy/ansible/roles/duktig_infra_agent/defaults/main.yml)):

| Variable | Meaning | Default |
|---|---|---|
| `duktig_infra_agent_endpoint` | Ingest endpoint (required) | |
| `duktig_infra_agent_token` | Infra token (required, keep in Vault) | |
| `duktig_infra_agent_version` | Release tag or branch to download the agent from | `main` |
| `duktig_infra_agent_server_name` | Name shown in the dashboard | inventory name |
| `duktig_infra_agent_interval_minutes` | How often the agent reports | `5` |
| `duktig_infra_agent_disks` | Mount points to list | `["/"]` |
| `duktig_infra_agent_docker` | Monitor Docker containers | `true` |
| `duktig_infra_agent_services_autodetect` | Detect MySQL, Redis, nginx and others | `true` |
| `duktig_infra_agent_paths`, `_certificates`, `_checks` | Watched directories, certificate files, custom checks | empty |
| `duktig_infra_agent_enabled` | `false` removes the agent | `true` |

To remove the agent everywhere, set `duktig_infra_agent_enabled: false` and run the playbook again.

### Terraform

The files in [deploy/terraform](deploy/terraform) turn your endpoint, token and agent version into a cloud-init file. You pass that file as the user data of your server resource, so every server Terraform creates installs the agent at its first boot. Terraform does not log in to the server: the server installs the agent itself.

| File | What it is |
|---|---|
| `main.tf` | The variables and `local.duktig_agent_user_data` (the rendered cloud-init file) |
| `cloud-init.yaml.tftpl` | The cloud-init template. It downloads `install.sh` from the release tag and runs it with `--yes` |

**1. Copy** both files into your Terraform project, or put them in a folder and use it as a module.

**2. Set the variables.**

| Variable | Meaning | Default |
|---|---|---|
| `duktig_endpoint` | Ingest endpoint, `https://YOUR-SUBDOMAIN.duktig.io/infra/mtr` | |
| `duktig_infra_token` | Infra token. Marked `sensitive` | |
| `duktig_agent_version` | Release tag of the agent. Pin it in production | `v1.1.0` |
| `server_name` | Name shown in the Duktig dashboard | |

Give the token through the environment, not a file in git:

```bash
export TF_VAR_duktig_infra_token="YOUR_TOKEN"
```

**3. Use the user data** in your server resource. The idea is the same on every cloud:

```hcl
# AWS
resource "aws_instance" "web" {
  ami           = "ami-xxxxxxxx"
  instance_type = "t3.small"
  user_data     = local.duktig_agent_user_data
}

# Hetzner
resource "hcloud_server" "web" {
  name        = var.server_name
  server_type = "cx22"
  image       = "ubuntu-24.04"
  user_data   = local.duktig_agent_user_data
}

# DigitalOcean
resource "digitalocean_droplet" "web" {
  name      = var.server_name
  size      = "s-1vcpu-1gb"
  image     = "ubuntu-24-04-x64"
  region    = "fra1"
  user_data = local.duktig_agent_user_data
}

# Google Cloud: metadata = { user-data = local.duktig_agent_user_data }
```

**4. Apply:**

```bash
terraform apply -var duktig_endpoint="https://YOUR-SUBDOMAIN.duktig.io/infra/mtr" -var server_name="web-01"
```

**Several servers.** Give each its own name, so they are easy to tell apart in the dashboard. The template takes one name, so render it per server:

```hcl
locals {
  web_servers = toset(["web-01", "web-02", "web-03"])
}

resource "aws_instance" "web" {
  for_each      = local.web_servers
  ami           = "ami-xxxxxxxx"
  instance_type = "t3.small"
  user_data = templatefile("${path.module}/cloud-init.yaml.tftpl", {
    endpoint      = var.duktig_endpoint
    token         = var.duktig_infra_token
    agent_version = var.duktig_agent_version
    name          = each.key
  })
  tags = { Name = each.key }
}
```

**After the apply.** Each server appears in **Infrastructure** a minute or two after it boots. To check one that does not, see [cloud-init](#cloud-init) below for the commands.

**Good to know:**
- The install runs only at the **first boot**. Changing the template later does not change servers that already exist. Use [Ansible](#ansible) to change or update a running fleet.
- Changing `user_data` makes some clouds replace the server (AWS can, depending on settings). Pin `duktig_agent_version` once, and change it only when you mean to.
- The rendered user data contains the token, and so does the Terraform state. Keep the state in an encrypted remote backend, and limit who can read it. You can rotate the token in Duktig if it was exposed.
- Disks, watched paths and custom checks use the defaults (`/` and autodetected services). To change them, see the customization example under [cloud-init](#cloud-init), or use Ansible.

More: [deploy/terraform/README.md](deploy/terraform/README.md).

### cloud-init

[deploy/cloud-init/cloud-init.yaml](deploy/cloud-init/cloud-init.yaml) is a ready file for any cloud, or any image that runs cloud-init. When the server boots for the first time it:

1. writes a small install script to `/root` (mode 700),
2. downloads `install.sh` from your pinned release tag and runs it with `--yes`, which installs missing `jq`, `curl` and cron, starts cron, writes `config.json` (mode 600) and adds the 5-minute cron entry,
3. deletes the script, because it holds the token.

The token goes to the installer as an environment variable, so it does not show in the process list. The server name defaults to its hostname.

**Steps**

1. Open the file and replace `YOUR-SUBDOMAIN` and `YOUR_TOKEN`. Keep the version pinned to a release tag.
2. Paste it into the user data field when you create the server. After a minute or two it appears in **Infrastructure**.

**Where to paste it**

| Cloud | Field |
|---|---|
| AWS EC2 | Advanced details, **User data** (plain text) |
| Hetzner | **Cloud config** when creating the server |
| DigitalOcean | **Add initialization scripts (free)**, **User data** |
| Google Cloud | Metadata key `user-data` |
| Azure | Advanced, **Custom data** |
| Other | Any "user data", "custom data" or "cloud config" field. The file must start with `#cloud-config` |

It needs an image with cloud-init, such as the standard Ubuntu, Debian, Rocky, Alma, Fedora and Amazon Linux images.

**Check a server that did not appear**

```bash
cloud-init status --wait                       # "status: done" when finished
sudo tail -50 /var/log/cloud-init-output.log   # the installer output and any error
ls /opt/infra-agent                             # the agent is in place
sudo crontab -l | grep infra-metrics            # the cron entry exists
```

Common causes: a typo in the endpoint or token, no outbound HTTPS from the server, or an image without cloud-init.

**Customize the settings.** The installer writes a default `config.json`. To change it on first boot, add a command after the install in `runcmd`. For example, to watch two disks and a backup directory:

```yaml
runcmd:
  - [bash, /root/install-duktig-agent.sh]
  - [bash, -c, "jq '.disks=[\"/\",\"/mnt/data\"] | .paths=[\"/var/backups\"]' /opt/infra-agent/config.json > /tmp/config.json && install -m 600 /tmp/config.json /opt/infra-agent/config.json && rm /tmp/config.json"]
  - [rm, -f, /root/install-duktig-agent.sh]
```

The options you can set are listed in the [configuration reference](docs/setup-guide.md#3-configuration-reference). For many different groups of servers, Ansible is easier.

**Remove the agent later:**

```bash
curl -fsSL https://raw.githubusercontent.com/duktig-solutions/infra-agent/v1.1.0/install.sh | sudo bash -s -- --uninstall
```

More: [deploy/cloud-init/README.md](deploy/cloud-init/README.md).

## Repository layout

```
install.sh               one-command installer / uninstaller
deploy/ansible/          Ansible role (duktig_infra_agent)
deploy/terraform/        Terraform variables and cloud-init template
deploy/cloud-init/       ready cloud-init user data
.github/workflows/       CI (shellcheck, ansible-lint) and release automation
bash/                    the agent: infra-metrics-linux.sh, infra-metrics-bsd.sh, config.example.json
docs/setup-guide.md      full guide and configuration reference
docs/example-payload.json  sample of what the agent sends
```

## Security

The agent only makes outbound HTTPS requests. Keep `config.json` readable by root only (the installer does this). To report a vulnerability, please open a private security advisory on this repository instead of a public issue.

## License

[MIT](LICENSE)
