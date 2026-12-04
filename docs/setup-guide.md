> Detailed setup guide (manual install). For the one-command route, use `install.sh` from the [README](../README.md). For many servers, see [Install on many servers](#install-on-many-servers-ansible-terraform-cloud-init) in this guide.

# Infra Agent

A small shell script that runs on your server every 5 minutes (or less often), measures its health (CPU, memory, disks,
Docker, services, backups, security...) and sends it to the platform's **Infrastructure** section, where
you see it in the dashboard and get alerts.

**Contents**

1. [About the agent](#1-about-the-agent): what it is, why, what it sends, how it works
2. [Setup guide](#2-setup-guide): step by step, no Linux experience needed (about 10 minutes)
   1. [Log in](#step-1-log-in-to-your-server)
   2. [Install the helper tools](#step-2-install-the-helper-tools)
   3. [Put the agent in place](#step-3-put-the-agent-in-place)
   4. [Fill in your settings](#step-4-fill-in-your-settings): [system ID](#the-system-id), [disks](#which-disks-to-list)
   5. [Test it](#step-5-test-it-nothing-is-sent-yet)
   6. [Send one real report](#step-6-send-one-real-report)
   7. [**Make it run every 5 minutes (cron)**](#step-7-make-it-run-every-5-minutes-cron)
   8. [Check that it keeps working](#step-8-check-that-it-keeps-working)
   Many servers? [Ansible, Terraform and cloud-init](#install-on-many-servers-ansible-terraform-cloud-init), no manual steps on each server.
3. [Configuration reference](#3-configuration-reference): every option, [services](#services-which-ones-to-list), [paths](#watching-backups-and-directories), [custom checks](#custom-checks)
4. [Other ways to run it](#4-other-ways-to-run-it): `/etc/cron.d`, systemd timer, log rotation
5. [Troubleshooting](#5-troubleshooting): [install errors](#install-errors-apt), [problems table](#problems-table)
6. [Operating system differences](#6-operating-system-differences): macOS / BSD
7. [Stop or remove the agent](#7-stop-or-remove-the-agent)

---

## 1. About the agent

### What it is and why

The agent is a plain `bash` script, not a daemon. Nothing stays running, and it opens no ports. Cron starts
it every 5 minutes. It measures the machine, sends **one JSON document** over HTTPS to your platform
endpoint, and exits. This keeps it:

- **Easy to trust**: you can read the whole script, and it only needs `bash`, `jq` and `curl`.
- **Light**: a run takes 1–5 seconds, and a lock prevents runs from overlapping.
- **Central**: thresholds and alert rules (disk above 90%, backup older than 26 h...) live in the
  platform, so you can change them per server without touching the agent.

There is one script per OS family. Both read the same `config.json` and send the same JSON format:

| Script | Systems |
|---|---|
| `infra-metrics-linux.sh` | Linux with systemd: Ubuntu/Debian, RHEL/Rocky/Alma/Fedora/Amazon Linux, openSUSE |
| `infra-metrics-bsd.sh` | macOS (tested), FreeBSD, OpenBSD, NetBSD, DragonFly (BSDs untested) |

Not supported: Alpine / non-systemd Linux.

Files in this folder:

| File | What it is |
|---|---|
| `infra-metrics-linux.sh`, `infra-metrics-bsd.sh` | The agent |
| `config.example.json` | Sample settings, copy it to `config.json` |
| `example-payload.json` | A full sample of what the agent sends |

### What is sent

One JSON document per run, to a single endpoint (`https://{your-subdomain}.duktig.io/infra/mtr`). There
is no separate registration call. The platform knows the machine by its `system_id`: either one created
in the platform first, or one the agent creates, which registers itself on the first report when
auto-provisioning is on (see [The system ID](#the-system-id)).

| Block | Content | When |
|---|---|---|
| `schema_version`, `system_id`, `agent_version`, `collected_at`, `status`, `message` | identity and overall result | every run |
| `system` | server name/hostname, OS and kernel, CPU model and cores, Docker version, cloud provider/region/instance (DigitalOcean, AWS, Hetzner, GCP, Azure) | first run, when it changes, and every `reference_interval_seconds` (default 1 h) |
| `cpu`, `memory`, `swap`, `disks` | measurements and disk status | every run |
| `docker` | containers + summary; per container restart count, log size, CPU, memory | every run; `docker.disk` (images/volumes/reclaimable) hourly |
| `services` | MySQL, Postgres, Redis, MongoDB, Memcached, RabbitMQ, nginx, Apache, php-fpm, plus your own | every run |
| `health` | uptime, reboot detected, OOM kills, time sync, failed systemd units, pressure (PSI), disk I/O, network rates, top processes, pending updates | every run; `updates` hourly |
| `security` | failed SSH logins, SSH config, fail2ban, firewall, logged-in users, listening ports and new ones | every run |
| `paths` | size, file count, newest-file age of watched directories (backups...) | per path, default hourly |
| `checks` | certificate expiry and your own checks | certificates hourly, custom checks every run (or their own interval) |

Slow items are only included when they were measured, so a normal run is small. `--dry-run` measures and
prints everything. A full sample is in [`example-payload.json`](example-payload.json).

`null` always means "not measured here", never "zero".

### Status: `ok` / `nok`

The platform never has to parse free text. Every checkable item carries two fields:

- `status`: **strictly `"ok"` or `"nok"`**. This is the only field to branch on.
- `message`: human-readable detail for the UI, display only (for example `"Exited (1) 3 hours ago"`, or
  `"unit mysql: inactive, port 3306 closed"`). Empty string when there is nothing to add.

Structured details stay alongside for filtering (`state`, `health`, `exit_code`, `unit_state`,
`port_open`, ...).

| Item | `ok` when | `nok` when |
|---|---|---|
| Disk | path readable | path missing / `df` failed |
| Container | running (and not `unhealthy`), or exited with code 0 | unhealthy, restarting, paused, created, dead, exited non-zero |
| Docker (block) | not installed / disabled, or all containers ok | daemon not running, or any container `nok` |
| Service | `state` = `running` | `state` = `stopped` or `not_installed` |
| Failed units (Linux) | none failed | any `systemctl --failed` unit |
| Path | measured (an empty directory is `ok` with message "no files") | path missing, or measuring timed out |
| Certificate | not expired | expired or unreadable |
| Custom check | command exits 0 (and prints a number for `type: number`) | non-zero exit, timeout, or not a number |
| Top level | everything above is `ok` | anything above is `nok`; `message` lists what |

CPU, memory, swap, `health`, `security` and the numbers inside `paths` and certificates have **no**
status: they are measurements. Thresholds (disk above 90%, newest backup older than 26 h, certificate
under 14 days, SSH password login enabled, a new listening port...) are policy. They belong in the
platform's alert rules, so they can change per tenant without redeploying agents.

A container that exits with code 0 is treated as `ok` (one-shot jobs such as backups).

### State file

Cron starts a fresh process on every run, so the agent keeps a small JSON file
(`/var/tmp/infra-metrics.state.json`). It uses that file to turn counters into rates (network, disk I/O)
and deltas (OOM kills, failed SSH logins, new listening ports, reboots), and to remember when slow items
and the `system` block were last sent. Event-style deltas only advance after the server accepted the
payload, so a failed send is reported again on the next run. Deleting the file is always safe: the next
run simply measures and sends everything again. `--dry-run` never touches it.

---

## 2. Setup guide

This part is for people who just received the agent, **with no Linux experience needed**. You only copy
and paste commands. At the end, your server reports to the platform every 5 minutes.

### What you need before you start

1. **A server you can log in to** (Ubuntu, Debian, Rocky, Alma, Amazon Linux, or a Mac), and the ability
   to run commands as `root` (or with `sudo`).
2. **Two values from the platform** (copy them somewhere handy):
   - **Endpoint**: looks like `https://your-name.duktig.io/infra/mtr`
   - **Token**: a long secret text. Treat it like a password.
3. **The agent files**: `infra-metrics-linux.sh` for Linux, `infra-metrics-bsd.sh` for macOS / BSD, plus
   `config.example.json`.

The steps below use Linux. For macOS / BSD, see [section 6](#6-operating-system-differences).

### Step 1: Log in to your server

From your own computer, open a terminal and run (replace with your server's address):

```bash
ssh root@YOUR_SERVER_IP
```

If you log in as a normal user instead of `root`, switch to root first with `sudo -i`, or put `sudo` in
front of the commands below.

### Step 2: Install the helper tools

The agent needs `jq` and `curl`, and `cron` to run it every 5 minutes. Run **one** of these, depending on
your system. If you aren't sure, use the first one.

**Ubuntu / Debian**
```bash
apt update && apt install -y jq curl cron
```

**Rocky / Alma / RHEL / Amazon Linux / Fedora** (on RHEL, `jq` comes from EPEL)
```bash
dnf install -y jq curl cronie
systemctl enable --now crond
```

Check that it worked:
```bash
jq --version && curl --version | head -1
```
You should see two version lines and no errors.

If you see errors such as `NO_PUBKEY`, `404 Not Found` or `Could not connect`, see
[Install errors (apt)](#install-errors-apt). Usually the fix is just running `apt install -y jq curl cron`
on its own.

### Step 3: Put the agent in place

First copy the files to the server. Run this **on your own computer**, not the server:
```bash
scp infra-metrics-linux.sh config.example.json root@YOUR_SERVER_IP:~/
```

Then, **on the server**, create a folder and move them into it:
```bash
mkdir -p /opt/infra-agent
cp infra-metrics-linux.sh config.example.json /opt/infra-agent/
cd /opt/infra-agent
chmod +x infra-metrics-linux.sh
cp config.example.json config.json
chmod 600 config.json
```

These commands make the folder `/opt/infra-agent`, copy the script and the sample settings into it, make
the script runnable, and make `config.json` readable only by root, because it holds your token.

### Step 4: Fill in your settings

Open the settings file in a simple editor:

```bash
nano /opt/infra-agent/config.json
```

Replace the file with the **minimal** version below. Put in your own endpoint, token and a friendly name:

```json
{
  "endpoint": "https://your-name.duktig.io/infra/mtr",
  "token": "PASTE_YOUR_TOKEN_HERE",
  "system_id": "",
  "server_name": "my-first-server",
  "disks": ["/"]
}
```

Rules that trip up beginners:
- Keep the **double quotes** `"` and the **commas** exactly as shown (no comma after the last line).
- `server_name` is just the label you will see in the dashboard. Pick anything.
- `system_id` and `disks`: read the two short sections below.

How to use `nano`: type or paste your text. Press `Ctrl+O`, then `Enter` to save. Press `Ctrl+X` to exit.

Docker and the common services are detected automatically. You can add services to watch, backup folders
and your own checks later: see [Configuration reference](#3-configuration-reference).

#### The system ID

`system_id` is how the platform knows **which server** is sending. Each server needs its own, and it must
never change. You have two ways to set it.

**Way 1: the server already exists in the platform**

Use this when the system was created for you in advance, or when you reinstall the agent on a server that
reported before.

1. In the platform, open **Infrastructure** and find the system. Its ID is shown on its card, under the
   name.
2. Copy that **System ID**.
3. Paste it into `config.json`:
   ```json
   "system_id": "web-server-01",
   ```

**Way 2: let the agent create the ID**

Leave it empty: `"system_id": ""`. The agent builds a fixed ID from the machine itself, like
`sys-3130a47b78b08f15ae35e835`. It's a hash of `/etc/machine-id` on Linux, or the hardware UUID on
macOS/BSD. It stays the same after restarts and reinstalls, and the server appears in the platform by
itself on the first report.

This only works when **auto-provisioning** is on for your account, and your plan includes it. If it is
off, the platform refuses the report with `HTTP 403`. In that case, ask your platform administrator to
switch it on, or to create the system for you (then use Way 1).

To see the ID the agent created, run:
```bash
/opt/infra-agent/infra-metrics-linux.sh -c /opt/infra-agent/config.json --dry-run | jq -r .system_id
```

Rules for a system ID you choose yourself: letters, digits, `.` `_` `:` `-` only, no spaces, at most 128
characters, starting with a letter or digit. Use a **different ID on every server**. If you copy
`config.json` to another machine, change the ID there.

#### Which disks to list

The agent reports **only the disks you list** in `"disks"`. `"/"` (the main disk) is a good start, but
most servers have more. To see yours, run:

```bash
df -h -x tmpfs -x devtmpfs -x squashfs -x overlay -x efivarfs
```

Example output:
```
Filesystem      Size  Used Avail Use% Mounted on
/dev/vda1        78G   31G   44G  42% /
/dev/vda15      105M  6.1M   99M   6% /boot/efi
/dev/sda        200G   87G  113G  44% /mnt/volume_data
```

Copy the paths from the last column, **Mounted on**. Usually you want `/` and every data volume
(`/mnt/...`, `/data`, `/srv`...). `/boot` is worth adding if you have it: old kernels can fill it up.
`/boot/efi` is small and almost never changes, so you can skip it.

Shortcut: this command prints the whole list, ready to paste after `"disks":`
```bash
df -P -x tmpfs -x devtmpfs -x squashfs -x overlay -x efivarfs | awk 'NR>1{print $6}' | jq -R . | jq -sc .
```
It prints something like `["/","/boot/efi","/mnt/volume_data"]`. Remove any you don't want, then use it in
`config.json`:
```json
  "disks": ["/", "/mnt/volume_data"]
```

A disk that shows up in `lsblk` but not in `df` isn't mounted (not in use), so the agent can't measure it.

### Step 5: Test it (nothing is sent yet)

```bash
/opt/infra-agent/infra-metrics-linux.sh -c /opt/infra-agent/config.json --dry-run
```

You should see a block of JSON text with your CPU, memory and disks. That means the agent works.

Start the agent as shown (with its full path, `./infra-metrics-linux.sh`, or `bash infra-metrics-linux.sh`).
It is a bash script. If you start it with `sh`, it switches to bash by itself.

If you see an error, check [Troubleshooting](#5-troubleshooting).

### Step 6: Send one real report

```bash
/opt/infra-agent/infra-metrics-linux.sh -c /opt/infra-agent/config.json --debug
echo $?
```

If the last line prints `0`, the report was delivered. Open the platform. Your server should appear
within a minute.

If it prints `1`, something is wrong (bad config, send failed after retries, or the server refused the
report). Read the error message above it, then see [Troubleshooting](#5-troubleshooting).

### Step 7: Make it run every 5 minutes (cron)

"Cron" is the built-in Linux scheduler. We tell it to run the agent every 5 minutes (the fastest the platform accepts).

> Do this as **root**. The agent needs root to see all services and Docker. If you logged in as a
> normal user, run `sudo -i` first.

**Option A: one copy-paste command (easiest)**

```bash
( crontab -l 2>/dev/null | grep -v 'infra-metrics-linux.sh'; echo '*/5 * * * * /opt/infra-agent/infra-metrics-linux.sh -c /opt/infra-agent/config.json >>/var/log/infra-metrics.log 2>&1' ) | crontab -
```
This keeps your existing cron jobs and adds the agent line. It's safe to run again: it never adds the
line twice.

**Option B: add it by hand**

Open the scheduler:
```bash
crontab -e
```
(If it asks which editor to use, choose `nano`.)

Go to the very bottom of the file and add this **one line**:

```cron
*/5 * * * * /opt/infra-agent/infra-metrics-linux.sh -c /opt/infra-agent/config.json >>/var/log/infra-metrics.log 2>&1
```

Save and exit (`Ctrl+O`, `Enter`, `Ctrl+X`).

**Check that it was saved** (either option):
```bash
crontab -l
```
You should see the agent line.

Make sure cron itself is running:
```bash
systemctl status cron     # Rocky / Alma / RHEL / Fedora: systemctl status crond
```
It should say `active (running)`. If not, run `systemctl enable --now cron` (or `crond`).

Want it less often? Change the start of the line from `*/5 * * * *` to `*/15 * * * *` (every 15 minutes) or `0 * * * *` (every hour). Never run it faster than every 5 minutes: the platform refuses faster reports (HTTP 429).

For a `/etc/cron.d` file or a systemd timer instead, see [Other ways to run it](#4-other-ways-to-run-it).

### Step 8: Check that it keeps working

Wait 10 minutes, then:

```bash
cat /var/log/infra-metrics.log
```

- **Empty or "No such file"**: good. The agent prints nothing when everything is fine.
- **Error lines**: see [Troubleshooting](#5-troubleshooting).

Finally, check the dashboard: the "last seen" time of your server should be no older than your interval (5 minutes by default).

**You are done.** Everything below is for when you want more.

---

### Install on many servers (Ansible, Terraform, cloud-init)

Steps 1 to 7 are for one server. For many, do not repeat them by hand: these three tools do the same work for you, using `install.sh`. They all need an **endpoint** and an **infra token** (see Step 4), and each server registers itself on its first report.

| Situation | Use |
|---|---|
| Servers already exist | [Ansible](#with-ansible) |
| You create servers with Terraform | [Terraform](#with-terraform) |
| You create servers by hand or with another tool | [cloud-init](#with-cloud-init) |

#### With Ansible

1. Copy the role: `cp -r infra-agent/deploy/ansible/roles/duktig_infra_agent roles/` (clone `https://github.com/duktig-solutions/infra-agent` first).
2. Put the token in Ansible Vault: `ansible-vault create group_vars/all/vault.yml` with `vault_duktig_infra_token: "YOUR_TOKEN"`.
3. Use the playbook in [deploy/ansible/examples/playbook.yml](../deploy/ansible/examples/playbook.yml), set your endpoint, and run `ansible-playbook -i inventory.ini infra.yml --ask-vault-pass`.
4. Pin `duktig_infra_agent_version` to a release tag. Remove the agent with `duktig_infra_agent_enabled: false`.

The role installs the helper tools (Step 2), puts the agent in place (Step 3), writes the settings (Step 4) and adds the cron entry (Step 7). Details and every variable: [README](../README.md#ansible).

#### With Terraform

1. Copy [deploy/terraform/main.tf](../deploy/terraform/main.tf) and `cloud-init.yaml.tftpl` into your project.
2. `export TF_VAR_duktig_infra_token="YOUR_TOKEN"`.
3. Set `user_data = local.duktig_agent_user_data` on your server resource (AWS, Hetzner, DigitalOcean; Google Cloud uses `metadata = { user-data = ... }`).
4. `terraform apply -var duktig_endpoint="https://YOUR-SUBDOMAIN.duktig.io/infra/mtr" -var server_name="web-01"`.

Treat the Terraform state as a secret, because the rendered user data contains the token. Examples for each cloud: [README](../README.md#terraform).

#### With cloud-init

1. Open [deploy/cloud-init/cloud-init.yaml](../deploy/cloud-init/cloud-init.yaml) and replace `YOUR-SUBDOMAIN` and `YOUR_TOKEN`.
2. Paste it as user data when you create the server.
3. After a minute or two the server appears in **Infrastructure**. If not, run `cloud-init status --wait` and `sudo tail -50 /var/log/cloud-init-output.log` on it.

#### After any of the three

Check the first report in **Infrastructure**, then tune the settings (Step 4 and the [configuration reference](#3-configuration-reference)): for Ansible in the role variables, for Terraform and cloud-init by editing the generated `config.json` or re-running with the changes you need. To stop or remove the agent, see [section 7](#7-stop-or-remove-the-agent).

## 3. Configuration reference

Edit `/opt/infra-agent/config.json` (`nano`). Keep the JSON valid (commas between entries, none after
the last one). Test with `--dry-run` after each change.

A fuller example:

```json
{
  "endpoint": "https://<your-subdomain>.duktig.io/infra/mtr",
  "token": "<infra token from the platform>",
  "system_id": "",
  "server_name": "agency-cloud-fra-01",
  "timeout_seconds": 15,
  "retries": 2,
  "disks": ["/", "/mnt/volume_data"],
  "docker": true,
  "services": {
    "autodetect": true,
    "custom": [
      { "name": "my-mysql", "type": "mysql", "unit": "mysql", "port": 3306 }
    ]
  },
  "paths": ["/var/backups"],
  "checks": [
    { "name": "queue-depth", "command": "redis-cli llen jobs", "type": "number" }
  ]
}
```

Only `endpoint` and `token` are required. Everything else has a default.

| Field | Meaning |
|---|---|
| `endpoint`, `token` | Where to send and the Bearer token. Overridable with `INFRA_ENDPOINT`, `INFRA_TOKEN`. |
| `system_id` | Identifies this machine in the platform. Either the ID of a system created in the platform, or `""` / left out to let the agent derive one (`sys-` + 24 hex), which needs auto-provisioning. See [The system ID](#the-system-id). Overridable with `INFRA_SYSTEM_ID`. |
| `server_name` | Human label shown in the dashboard. Empty = machine hostname. |
| `timeout_seconds`, `retries` | HTTP timeout per attempt (default `15`) and extra attempts after a failure (default `2`). A `4xx` answer is not retried. |
| `disks` | Mount points to report. Nothing is reported if empty. See [Which disks to list](#which-disks-to-list). On macOS use `/System/Volumes/Data`. |
| `docker` | `false` to skip Docker. |
| `docker_stats` | `false` to skip per-container CPU/memory (`docker stats` can take seconds with many containers). |
| `services.autodetect` | Report common services found on the machine. Default `true`. |
| `services.custom` | Services that **must** run. Linux: `unit` (systemd) and/or `port`. macOS/BSD: `process` and/or `port`. See [Services](#services-which-ones-to-list). |
| `paths` | Directories or files to watch: a string, or `{ "path", "interval_seconds" (default 3600), "timeout_seconds" (default 30) }`. |
| `certificates` | Extra certificate files or globs to check. Let's Encrypt (`/etc/letsencrypt/live/*/cert.pem`) is found automatically unless `certificates_autodetect` is `false`. |
| `checks` | Your own checks, see [Custom checks](#custom-checks). |
| `security` | `false` to skip the `security` block. |
| `reference_interval_seconds` | How often the `system` block is re-sent when unchanged. Default `3600`. `0` = every run. |
| `slow_interval_seconds` | How often slow items are measured: pending updates, certificates, Docker disk usage, cloud inventory. Default `3600`. |
| `state_file` | Where the agent keeps its [state](#state-file). Default `/var/tmp/infra-metrics.state.json`. Overridable with `INFRA_STATE_FILE`. Safe to delete. |

The config file path itself can be given with `-c` or the `INFRA_CONFIG` environment variable. Default:
`config.json` next to the script.

### Services: which ones to list

There are two kinds of service reporting. Understand the difference before you add anything:

- **`autodetect`** (on by default) finds MySQL/MariaDB, PostgreSQL, Redis, MongoDB, Memcached,
  RabbitMQ, nginx, Apache and php-fpm by itself. It only **reports** them: what is running, or (Linux)
  enabled at boot. If one is missing, nothing turns red, so an installed but unused package doesn't make
  the host look broken.
- **`custom`** is your list of services that **must** run. If one is stopped or missing, the server
  is shown as having a problem.

So list a service under `custom` when you want an alert if it stops, or when autodetect doesn't find it.

**1. See what the agent already finds**
```bash
/opt/infra-agent/infra-metrics-linux.sh -c /opt/infra-agent/config.json --dry-run | jq -c '.services[] | {name, state, message}'
```
Example:
```
{"name":"mysql","state":"running","message":"unit mysql: active, port 3306 open"}
{"name":"nginx","state":"running","message":"unit nginx: active, port 80 open"}
```

**2. List the services running on the server**
```bash
systemctl list-units --type=service --state=running --no-pager --no-legend | awk '{print $1}'
```
Example:
```
cron.service
mysql.service
nginx.service
php8.4-fpm.service
postgresql@16-main.service
ssh.service
my-app-worker.service
```
The **unit** for `config.json` is the name **without `.service`**, for example `php8.4-fpm` or
`my-app-worker`.

Ignore the system ones, which every server has: `cron`, `ssh`, `dbus`, `systemd-*`, `getty@*`,
`polkit`, `rsyslog`, `snapd`, `unattended-upgrades`, `networkd-dispatcher` and so on. Keep the things
your business depends on: databases, web servers, PHP, queue workers, your own apps.

**3. See which ports they listen on** (optional, but recommended)
```bash
ss -ltnp
```
Look at the **Local Address:Port** column and the program name in `users:(("mysqld",...))`. For example,
`0.0.0.0:3306 ... "mysqld"` means MySQL listens on port `3306`. To find the unit behind a port, take
the `pid=` number from that line and run `systemctl status <pid> | head -1`.

**4. Add them to `config.json`**

Each entry has:
- `name`: your label in the dashboard.
- `type`: the kind of service, for example `mysql`, `postgres`, `redis`, `nginx`, `php-fpm`, or your own
  word. Optional; defaults to `name`.
- `unit`: the systemd name from step 2.
- `port`: the port from step 3. Optional. Leave it out rather than writing `0`.

The service counts as running if the unit is active **or** the port answers on `127.0.0.1`.

```json
"services": {
  "autodetect": true,
  "custom": [
    { "name": "mysql",      "type": "mysql",    "unit": "mysql",              "port": 3306 },
    { "name": "postgres",   "type": "postgres", "unit": "postgresql@16-main", "port": 5432 },
    { "name": "php-fpm",    "type": "php-fpm",  "unit": "php8.4-fpm" },
    { "name": "app-worker", "type": "worker",   "unit": "my-app-worker" }
  ]
}
```

Tips:
- **Versioned names** (`php8.4-fpm`, `postgresql@16-main`, `postgresql-16`) are the most common reason
  autodetect misses something. Add them under `custom` with the exact unit.
- A `custom` entry with the same `type` as a built-in one (for example `"type": "mysql"`) replaces
  autodetect for that type, so it isn't reported twice.
- **Services running in Docker** have no systemd unit. Leave out `unit` and use only `port`, as long
  as the port is published on the server. The containers themselves are already reported in the Docker
  section.
- After editing, run step 1 again. Every `custom` service should show `"state":"running"`.

For macOS / BSD, see [section 6](#6-operating-system-differences).

### Watching backups and directories

```json
"paths": ["/var/backups", { "path": "/mnt/volume_data/uploads", "interval_seconds": 21600 }]
```

For each path the agent reports `size_bytes`, `files` and `newest_file_age_seconds` (size is the sum of
file sizes). The age is the useful one: a 234 GB backup folder whose newest file is 9 days old is a
failed backup. Walking a big tree is expensive, so each path has its own interval (default 1 hour) and a
time limit (default 30 s). A path that cannot be measured in time is reported `nok` with a hint to raise
`timeout_seconds` or `interval_seconds`. Point it at the backup folder itself, not at a whole disk.

### Custom checks

```json
"checks": [
  { "name": "wp-cron", "command": "test -n \"$(find /var/www/site/cron.lock -mmin -10)\"" },
  { "name": "queue-depth", "command": "redis-cli llen jobs", "type": "number" }
]
```

The command runs through `bash -c` with a `timeout_seconds` limit (default 10; macOS needs `gtimeout`
from coreutils, otherwise a built-in fallback is used) and an optional `interval_seconds`. Exit 0 =
`ok`, anything else = `nok` with the first 200 characters of output as the message. With
`"type": "number"`, the last output line is stored as the value, so the platform can alert on
thresholds. `config.json` is root-only (`chmod 600`), so these commands carry no extra exposure.

The two checks above are examples. Don't copy them to a server that has no such file or no `redis-cli`:
they would report a problem on every run. If you have no checks, use `"checks": []`.

---

## 4. Other ways to run it

### Command line

```bash
infra-metrics-linux.sh [-c /path/config.json] [--dry-run] [--debug]
```

- `--dry-run`: print the JSON, send nothing. Measures all slow items and includes the `system` block.
- `--debug`: send, and print what happens.

Exit codes: `0` sent (or skipped because a previous run is still active), `1` error (bad config, send
failed after retries, or server answered `4xx`, which is not retried).

Notes:
- A run takes about 1–5 s (CPU is sampled for 1 s; macOS `top` takes ~2 s). Overlapping runs are
  prevented by a lock, so a slow run never stacks up. The lock is per user: `/run/infra-metrics.lock`
  for root, otherwise `$TMPDIR/infra-metrics.<uid>.lock` (override with `INFRA_LOCK_FILE`). So a test run
  as one user never blocks cron running as another.
- Test and run as the **same user** as cron (root). The [state file](#state-file) in `/var/tmp` is shared:
  a normal user can't update a state file that root created. That isn't fatal (the agent still sends),
  but rates and deltas then stay empty for that user's runs.
- Successful runs print nothing; only errors are logged.

### Cron drop-in file

Instead of `crontab -e`, you can create `/etc/cron.d/infra-metrics` (note the extra `root` user column):

```cron
*/5 * * * * root /opt/infra-agent/infra-metrics-linux.sh -c /opt/infra-agent/config.json >>/var/log/infra-metrics.log 2>&1
```

### systemd timer (Linux)

`/etc/systemd/system/infra-metrics.service`:

```ini
[Unit]
Description=Infra metrics push

[Service]
Type=oneshot
ExecStart=/opt/infra-agent/infra-metrics-linux.sh -c /opt/infra-agent/config.json
```

`/etc/systemd/system/infra-metrics.timer`:

```ini
[Unit]
Description=Run infra metrics every 5 minutes

[Timer]
OnCalendar=*:0/5
AccuracySec=5s

[Install]
WantedBy=timers.target
```

```bash
systemctl daemon-reload && systemctl enable --now infra-metrics.timer
journalctl -u infra-metrics.service -n 20     # check the output
```

### Log rotation

`/etc/logrotate.d/infra-metrics`:

```
/var/log/infra-metrics.log {
    weekly
    rotate 4
    compress
    missingok
    notifempty
}
```

---

## 5. Troubleshooting

### Install errors (apt)

Most errors in [Step 2](#step-2-install-the-helper-tools) come from **another program's download source**
on your server (Chrome, an old Ubuntu mirror...), not from `jq`, `curl` or `cron`. Because the command
uses `&&`, one broken source stops the install. So first try the install on its own:

```bash
apt install -y jq curl cron
jq --version && curl --version | head -1
```

If you now see the two version lines, you are done: go to Step 3. Lines that start with `W:` are only
warnings and can be ignored. If it still fails, find your error below.

**A. `NO_PUBKEY ...` or `signatures couldn't be verified`**

A program's vendor changed its signing key. The `Err:` line just above the message names the source, for
example `https://dl.google.com/linux/chrome/deb` (Google Chrome).

Easiest fix: if this server doesn't need that program, turn the source off. Find its file, then move it
away (replace `dl.google.com` and the file name with what you see):
```bash
grep -rl 'dl.google.com' /etc/apt/sources.list.d/
mv /etc/apt/sources.list.d/google-chrome.list /root/google-chrome.list.disabled
apt update && apt install -y jq curl cron
```

To keep the program instead, install the vendor's new key. For Google Chrome:
```bash
cat /etc/apt/sources.list.d/google-chrome.list
curl -fsSL https://dl.google.com/linux/linux_signing_key.pub | gpg --dearmor --yes -o /etc/apt/trusted.gpg.d/google-chrome.gpg
apt update
```
If the `cat` output contains `signed-by=/some/path.gpg`, use that path after `-o` instead. For other
vendors, follow their current install instructions.

**B. `404 Not Found` and `no longer has a Release file` on `ubuntu.com` lines**

Your Ubuntu version is no longer supported (for example 21.10 "impish"), and its packages have moved to
`old-releases.ubuntu.com`. Check your version with `cat /etc/os-release`. Only when you see these 404s,
point apt at the new address:
```bash
cp /etc/apt/sources.list /root/sources.list.bak
sed -i -E 's#https?://([a-z]+\.)?(archive|security)\.ubuntu\.com/ubuntu#http://old-releases.ubuntu.com/ubuntu#g' /etc/apt/sources.list
grep -rn 'ubuntu.com' /etc/apt/sources.list.d/
apt update && apt install -y jq curl cron
```
If the `grep` line prints anything, run the same `sed` on those files too. Then plan an upgrade of the
server (`do-release-upgrade`): an unsupported version gets no security fixes.

**C. `Could not connect to archive.canonical.com` / `connection timed out`**

This is Canonical's old "partner" source. It is harmless: the install still works. To stop the warning:
```bash
sed -i -E 's#^(deb.*archive\.canonical\.com.*)#\# \1#' /etc/apt/sources.list
```

**D. Still stuck? Install `jq` without apt**

`curl` and `cron` are almost always installed already (`curl --version`, `crontab -l`). `jq` is a single
file you can download. Check your CPU type with `uname -m`: `x86_64` uses `amd64`, `aarch64` uses `arm64`.
```bash
curl -fsSL -o /usr/local/bin/jq https://github.com/jqlang/jq/releases/download/jq-1.7.1/jq-linux-amd64
chmod +x /usr/local/bin/jq
jq --version
```

### Problems table

| What you see | What to do |
|---|---|
| `command not found: jq` / `missing required tool: jq` | Redo [Step 2](#step-2-install-the-helper-tools). |
| `Bad substitution` or `Syntax error: redirection unexpected` | You started it with `sh infra-metrics-linux.sh` using an old copy of the script. Run it as `./infra-metrics-linux.sh` or `bash infra-metrics-linux.sh`, or get the latest script, which switches to bash by itself. |
| `config is not valid JSON` | A quote or comma is wrong in `config.json`. Paste its contents into any "JSON validator" website (remove the token first), or compare with [Step 4](#step-4-fill-in-your-settings). |
| `Permission denied` when running the script | Run `chmod +x /opt/infra-agent/infra-metrics-linux.sh`, and make sure you are root. |
| `rejected by server (HTTP 400)` | The platform could not accept the report's content. Usually the `system_id` has a space or a character that isn't allowed: see the rules in [The system ID](#the-system-id). If it looks fine, update the agent to the latest version. |
| `rejected by server (HTTP 401)` | The token is wrong. Copy it again from the platform, with no spaces around it. |
| `rejected by server (HTTP 403)` | The platform doesn't accept this server yet. Either the `system_id` is unknown and auto-provisioning is off (see [The system ID](#the-system-id)), or the system is pending approval, disabled, archived or over your plan's limit. Check it in the platform's Infrastructure page. |
| `rejected by server (HTTP 404)` | The endpoint is wrong. Check the address and that it ends with `/infra/mtr`. |
| `send failed after 3 attempts` | The server cannot reach the internet or the platform. Test: `curl -v https://your-name.duktig.io` |
| `could not derive system_id` | No SHA-256 tool found (`sha256sum`, `shasum`, `openssl`). Install one, or set `system_id` yourself (Way 1). |
| Two machines show up as one | They share a machine id (cloned image). Regenerate it: `rm /etc/machine-id && systemd-machine-id-setup` (cloud-init does this on first boot), or set a different `system_id` per machine. |
| Server never appears in the dashboard | Run [Step 6](#step-6-send-one-real-report) again and read the output. Then confirm `crontab -l` shows your line and `systemctl status cron` (or `crond`) says "active". |
| `--dry-run` output has `"disks": []` (no disks) | Add your disks to `"disks"` in `config.json` (see [Which disks to list](#which-disks-to-list)). |
| A disk shows `path not found` | The path in `"disks"` is wrong. Copy it again from the **Mounted on** column of `df -h`. |
| A service shows "stopped" or "not_installed" but it is running | The `unit` name is wrong, or the service has a versioned name. See [Services](#services-which-ones-to-list). |
| A service you run is missing from the report | Autodetect only knows common services. Add it under `services.custom` (see [Services](#services-which-ones-to-list)). |
| Docker shows "daemon not running" / `daemon_running: false` | The cron user cannot reach the Docker socket. Run the agent as root (Step 7), or add the user to the `docker` group. |
| Path shows `measuring timed out` | Raise `timeout_seconds` or `interval_seconds` for that path, or point it at a smaller folder. |
| A custom check is always `nok` | Run its `command` by hand as root and look at the output. Example checks copied from this page usually don't fit your server. |
| A run takes several seconds | Normal: CPU is sampled for 1 s. `docker stats` can take longer with many containers (`"docker_stats": false`); slow paths and custom checks add their own time. |
| `previous run still active, skipping` | Normal once in a while under load. If it appears on **every run**, look at the line just above it: with `Permission denied` on `/tmp/infra-metrics.lock`, see the next row. Otherwise the host is too slow for the interval: use `*/5 * * * *`. |
| `/tmp/infra-metrics.lock: Permission denied` (and `flock: 9: Bad file descriptor`), then `previous run still active, skipping` on every run | An **older agent version**: the lock file was created by another user (for example a test run as yourself, while cron runs as root). Linux doesn't let one user open another user's file in `/tmp`, not even root. The agent then stops reporting. Fix: `rm -f /tmp/infra-metrics.lock`, and update the script: the current version uses a lock per user (`/run/infra-metrics.lock` for root) and keeps reporting even if the lock can't be opened. |
| `warning: cannot open lock file ...` | The current agent couldn't open its lock, but still reports. Run the `rm -f` command shown in the message. |
| Firewall shows `none` but the host is protected | A provider-level (cloud) firewall is invisible from inside the machine. Treat `firewall.active` as host firewall only. |
| `ssh_failed_logins` is `null` | First run (no previous run to compare with), no `journalctl`, or not running as root. |

---

## 6. Operating system differences

### What is measured where

| | Linux | macOS / BSD |
|---|---|---|
| CPU, memory, swap, disks, Docker, services | yes | yes |
| `system` block, state file, paths, custom checks, certificates | yes | yes |
| Network rates, reboot detection, top processes | yes | yes (network: macOS and FreeBSD only; top: decaying average, not a 1 s sample) |
| Failed systemd units, OOM kills, PSI, disk I/O, NTP sync, pending updates | yes | not available (`null`) |
| Failed SSH logins, `sshd -T` posture, fail2ban | yes | `sshd -T` and fail2ban if present; no failed-login count |
| Firewall, listening ports, logged-in users | ufw / firewalld / nftables / iptables, `ss` | macOS firewall, pf/ipfw, `lsof` |
| Cloud inventory (provider metadata) | yes (best effort, untested against real clouds) | not available |

On macOS/BSD, `iowait_percent` and some memory fields can be `null`, and services carry
`process_running` instead of a systemd `unit_state`.

Optional tools, used when present (otherwise that part is skipped): `openssl` (certificate expiry), `ss`
from iproute2 (listening ports), `top`/`ps` from procps (top processes), `journalctl` (failed SSH logins).

### Linux distributions

| System | Install the tools |
|---|---|
| Ubuntu / Debian | `apt install -y jq curl cron` |
| RHEL / Rocky / Alma / Fedora | `dnf install -y jq curl cronie && systemctl enable --now crond` (jq is in EPEL on RHEL) |
| Amazon Linux 2023 | No cron by default: `dnf install -y jq curl cronie && systemctl enable --now crond`, or use the [systemd timer](#systemd-timer-linux). |

### macOS / BSD

- Use `infra-metrics-bsd.sh` instead of `infra-metrics-linux.sh` in every command.
- Install the tools: macOS `brew install jq` (install Homebrew first from brew.sh); FreeBSD
  `pkg install bash jq curl`; OpenBSD `pkg_add bash jq curl`.
- Use `/usr/local/infra-agent` instead of `/opt/infra-agent` if `/opt` is not available, and change the
  paths accordingly.
- **Disks:** on macOS, use `/System/Volumes/Data` in `disks` to see real disk usage. To list disks, use
  plain `df -h` (the `-x` options are Linux-only). On macOS, ignore the many `/System/Volumes/...` and
  `/private/var/vm` lines.
- **Services:** there is no systemd, so autodetect only reports what is running. List must-run services in
  `custom` with `process` (the exact program name) instead of `unit`. To list program names, run
  `ps -axco command | sort -u`. To see ports, run `lsof -nP -iTCP -sTCP:LISTEN`. Check a name with
  `pgrep -lx mysqld`: if it prints a line, the name is right.
  ```json
  { "name": "mysql", "type": "mysql", "process": "mysqld", "port": 3306 }
  ```
- **Cron:** same line with `infra-metrics-bsd.sh`. On macOS, cron may need **Full Disk Access** (System
  Settings, Privacy & Security) to read some paths. `launchd` is the native alternative.
- **Custom check timeouts:** macOS needs `gtimeout` (`brew install coreutils`). Otherwise a built-in
  fallback is used.

---

## 7. Stop or remove the agent

Stop it: `crontab -e`, delete the agent line, save. (Or `systemctl disable --now infra-metrics.timer` if
you used the systemd timer.)

Remove it completely:
```bash
rm -rf /opt/infra-agent /var/log/infra-metrics.log /var/tmp/infra-metrics.state.json
```
