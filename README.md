# MeshCentral Installer

A single script that sets up [MeshCentral](https://github.com/Ylianst/MeshCentral) on a fresh Ubuntu or Debian server: Node.js, MeshCentral, a systemd service, your choice of database, and (optionally) a Let's Encrypt certificate, branding and an admin account.

You can run it again at any time. It checks what's already there and only changes what's missing or different.

## Quick start

Run it as a normal user with sudo rights, not as root. MeshCentral will run as that user.

```bash
wget https://raw.githubusercontent.com/jessewolcott/Meshcentral-Installer/main/install.sh
chmod +x install.sh
./install.sh
```

It asks two things:

1. **Which database** to use: `nedb` (built in, fine for small setups), `mongodb` or `postgres`.
2. **Whether to apply the recommended settings.** If you say yes, it asks for your domain, email, company name and an admin username.

When it finishes it prints the URL, plus the admin login if it created one. **Save that password.** It isn't stored anywhere.

> If you're using the recommended settings, point your domain's DNS at the server and open ports **80** and **443** first. Let's Encrypt needs both.

## What it sets up

| | |
|---|---|
| **Node.js** | 24.x LTS from NodeSource (skipped if a new enough version is already installed) |
| **MeshCentral** | Latest release from npm, in `/opt/meshcentral` |
| **Service** | `meshcentral.service`, starts on boot and binds ports 80/443 without running as root |
| **Database** | NeDB, MongoDB 8.0 or PostgreSQL (distro version), set up with a dedicated user |
| **Recommended settings** | Let's Encrypt cert, server title, agent branding, new sign-ups off, login lockout after 5 failed tries, plugins on, an admin account and a default device group |

## Unattended install

Each prompt can be answered ahead of time with an environment variable:

```bash
MESH_DB=postgres \
MESH_PRECONFIGURE=yes \
MESH_DOMAIN=mesh.example.com \
MESH_EMAIL=you@example.com \
MESH_COMPANY="Example Co" \
MESH_ADMIN_USER=admin \
./install.sh
```

| Variable | What it does | Default |
|---|---|---|
| `MESH_DB` | `nedb`, `mongodb` or `postgres` | whatever is configured now, otherwise `nedb` |
| `MESH_PRECONFIGURE` | `yes` / `no` | `yes` on first run |
| `MESH_DOMAIN` | Public DNS name of the server | — |
| `MESH_EMAIL` | Let's Encrypt and admin email | — |
| `MESH_COMPANY` | Name used for the title and agent branding | — |
| `MESH_ADMIN_USER` | Admin account to create | — |
| `MESH_UPGRADE` | `1` to update MeshCentral to the latest release | off |
| `NODE_MAJOR` | Node.js major version | `24` |
| `MONGO_VERSION` | MongoDB release series | `8.0` |

## Running it again

- Your database credentials, settings and admin account are kept. Prompts default to the current values.
- MeshCentral is only upgraded when you set `MESH_UPGRADE=1`. You can also update it from the web UI.
- Switching databases doesn't move your data over. The script warns you and asks before doing it.
- The service only restarts if something actually changed.

## Handy commands

```bash
sudo systemctl status meshcentral          # is it running?
sudo journalctl -u meshcentral -f          # follow the logs
sudo systemctl restart meshcentral         # restart after editing the config

# Forgot the admin password? Stop the server first, then:
cd /opt/meshcentral
node node_modules/meshcentral --resetaccount <username> --pass <new-password>
```

The config file is `/opt/meshcentral/meshcentral-data/config.json`. See the [MeshCentral docs](https://docs.meshcentral.com/) for everything it can do.

## Requirements

- Ubuntu 22.04 / 24.04 or Debian 12 (other recent releases usually work)
- A user with sudo rights
- For MongoDB on x86: a CPU with AVX support

## License

MIT. See [LICENSE](LICENSE).
