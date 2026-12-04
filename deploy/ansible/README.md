# Ansible role: duktig_infra_agent

Installs and configures the Duktig Infra Agent on Debian/Ubuntu and RHEL-family servers: packages (`jq`, `curl`, cron), the agent script, a root-only `config.json`, and a cron entry.

## Use

Copy `roles/duktig_infra_agent` into your project's `roles/` directory (or reference this repository's path), then:

```yaml
- hosts: all
  become: true
  roles:
    - role: duktig_infra_agent
      vars:
        duktig_infra_agent_endpoint: "https://YOUR-SUBDOMAIN.duktig.io/infra/mtr"
        duktig_infra_agent_token: "{{ vault_duktig_infra_token }}"
```

Keep the token in Ansible Vault. Pin `duktig_infra_agent_version` to a release tag (for example `v1.1.0`) in production. See [defaults/main.yml](roles/duktig_infra_agent/defaults/main.yml) for every variable. Set `duktig_infra_agent_enabled: false` to remove the agent.
