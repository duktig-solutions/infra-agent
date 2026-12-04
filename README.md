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

The files in [deploy/terraform](deploy/terraform) turn your endpoint, token and agent version into a cloud-init file. You pass that file as the user data of your server resource, so every server Terraform creates installs the agent at its first boot.

**1. Copy** `main.tf` and `cloud-init.yaml.tftpl` into your Terraform project (or use them as a module). They define the variables `duktig_endpoint`, `duktig_infra_token`, `duktig_agent_version` and `server_name`, and the value `local.duktig_agent_user_data`.

**2. Give the token through the environment**, not a file in git:

```bash
export TF_VAR_duktig_infra_token="YOUR_TOKEN"
```

**3. Use the user data** in your server resource. It is the same idea on every cloud:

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

For several servers, use `for_each` or `count` and give each a different `server_name`. The rendered user data contains the token, so treat the Terraform state as a secret and keep it in an encrypted remote backend. Details: [deploy/terraform/README.md](deploy/terraform/README.md).

### cloud-init

[deploy/cloud-init/cloud-init.yaml](deploy/cloud-init/cloud-init.yaml) is a ready file for any cloud, or any image that runs cloud-init. It downloads `install.sh` from a release tag and runs it with `--yes`, so missing `jq`, `curl` and cron are installed automatically.

1. Open the file and replace `YOUR-SUBDOMAIN` and `YOUR_TOKEN`. Keep the version pinned to a release tag.
2. Paste it into the **user data** (sometimes called "custom data" or "startup script") field when you create the server.
3. Boot the server. After a minute or two it appears in **Infrastructure**.

The token is given to the installer as an environment variable, so it does not show in the process list, and the temporary script that holds it is deleted when the install ends.

To check on the server if something looks wrong:

```bash
cloud-init status --wait
sudo tail -50 /var/log/cloud-init-output.log
sudo crontab -l | grep infra-metrics
```

Details: [deploy/cloud-init/README.md](deploy/cloud-init/README.md).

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
