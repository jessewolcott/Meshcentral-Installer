#!/usr/bin/env bash
#
# MeshCentral installer for Ubuntu and Debian.
#
# Safe to re-run: each step checks the current state first and changes only what
# is missing or different. Re-running keeps the existing database credentials,
# admin account and settings unless you choose new values.
#
# Optional environment variables (each one skips its prompt, for unattended runs):
#   MESH_DB=nedb|mongodb|postgres  database backend (default: keep the current one, else nedb)
#   MESH_PRECONFIGURE=yes|no       apply recommended settings (domain, SSL, branding, admin)
#   MESH_DOMAIN                    public DNS name of the server
#   MESH_EMAIL                     email for Let's Encrypt and the admin account
#   MESH_COMPANY                   company name used for branding
#   MESH_ADMIN_USER                admin username to create
#   MESH_UPGRADE=1                 upgrade an existing MeshCentral to the latest release
#   NODE_MAJOR=24                  Node.js major version to install (MeshCentral needs >= 22.21.1)
#   MONGO_VERSION=8.0              MongoDB release series

set -Eeuo pipefail
trap 'echo "ERROR: command failed on line $LINENO: $BASH_COMMAND" >&2' ERR

NODE_MAJOR="${NODE_MAJOR:-24}"
MONGO_VERSION="${MONGO_VERSION:-8.0}"

MESH_DIR=/opt/meshcentral
DATA_DIR=$MESH_DIR/meshcentral-data
CONFIG=$DATA_DIR/config.json
MARKER=$DATA_DIR/.installer-admin        # holds the admin username once the installer has created it
UNIT=/etc/systemd/system/meshcentral.service
DROPIN=/etc/systemd/system/meshcentral.service.d/database.conf

SERVICE_RESTART=0   # 1 once something the running server reads has changed
UNIT_CHANGED=0      # 1 once a systemd file has changed
APT_UPDATED=0

# ---------------------------------------------------------------- helpers ---

log()  { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '    WARNING: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

apt_update_once() {
  ((APT_UPDATED)) && return 0
  sudo DEBIAN_FRONTEND=noninteractive apt-get update -q >/dev/null
  APT_UPDATED=1
}

# Install only the packages that are not installed yet.
ensure_pkgs() {
  local p need=()
  for p in "$@"; do
    dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'install ok installed' || need+=("$p")
  done
  ((${#need[@]})) || return 0
  info "Installing packages: ${need[*]}"
  apt_update_once
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends "${need[@]}" >/dev/null
}

# install_file <dest> [mode] < content
# Writes stdin to a root-owned file only when the content differs. Returns 0 if it changed.
install_file() {
  local dest=$1 mode=${2:-0644} tmp
  tmp=$(mktemp)
  cat >"$tmp"
  if sudo cmp -s "$tmp" "$dest" 2>/dev/null; then rm -f "$tmp"; return 1; fi
  sudo install -D -o root -g root -m "$mode" "$tmp" "$dest"
  rm -f "$tmp"
}

# ask <VAR> <question> [default] [regex]
# Prompts only when VAR is not already set in the environment.
ask() {
  local var=$1 question=$2 def=${3:-} re=${4:-.} ans
  if [[ -n ${!var:-} ]]; then
    [[ ${!var} =~ $re ]] || die "Invalid value for $var: '${!var}'"
    return 0
  fi
  [[ -r /dev/tty ]] || die "No terminal for prompts; set $var in the environment."
  while :; do
    read -r -p "    $question${def:+ [$def]}: " ans </dev/tty
    ans=${ans:-$def}
    [[ -n $ans && $ans =~ $re ]] && break
    echo "    Please enter a valid value."
  done
  printf -v "$var" '%s' "$ans"
}

# wait_until <seconds> <description> <command...>
wait_until() {
  local end=$((SECONDS + $1)) desc=$2
  shift 2
  until "$@" >/dev/null 2>&1; do
    ((SECONDS < end)) || die "Timed out waiting for $desc. Check: sudo journalctl -u meshcentral -n 50"
    sleep 2
  done
}

port_listening() { ss -Hltn "sport = :$1" | grep -q .; }

# jq helpers. MeshCentral reads config keys case-insensitively and ignores keys starting
# with "_", so set/delete every case variant (and the "_disabled" one) of a key at once.
JQ_LIB='
def keyis(k): (.key | ascii_downcase) as $x | (k | ascii_downcase) as $k | ($x == $k or $x == "_" + $k);
def delci(k): (. // {}) | with_entries(select(keyis(k) | not));
def setci(k; v): delci(k) + {(k): v};
def getci(k): first((. // {}) | to_entries[] | select((.key | ascii_downcase) == (k | ascii_downcase)) | .value) // null;
'

cfg_get() { jq -r "$JQ_LIB $1 // empty" "$CONFIG"; }

# cfg_set <jq filter> [jq options...]: rewrites config.json only if the result differs.
cfg_set() {
  local filter=$1 tmp
  shift
  tmp=$(mktemp "$DATA_DIR/.config.XXXXXX")
  jq --indent 2 "$@" "$JQ_LIB $filter" "$CONFIG" >"$tmp"
  if cmp -s "$tmp" "$CONFIG"; then rm -f "$tmp"; return 0; fi
  chmod 600 "$tmp"
  mv "$tmp" "$CONFIG"
  SERVICE_RESTART=1
}

mesh_port() {
  local p
  p=$(cfg_get '.settings | getci("port")')
  [[ $p =~ ^[0-9]+$ ]] && echo "$p" || echo 443
}

run_mesh() { (cd "$MESH_DIR" && node node_modules/meshcentral "$@"); }

reload_units() {
  ((UNIT_CHANGED)) || return 0
  sudo systemctl daemon-reload
  UNIT_CHANGED=0
  SERVICE_RESTART=1
}

start_mesh() {
  reload_units
  if ! systemctl is-active --quiet meshcentral; then
    sudo systemctl start meshcentral
  elif ((SERVICE_RESTART)); then
    sudo systemctl restart meshcentral
  fi
  SERVICE_RESTART=0
  # The first start installs Node modules and creates certificates, so allow time.
  wait_until 300 "MeshCentral to listen on port $(mesh_port)" port_listening "$(mesh_port)"
}

# --------------------------------------------------------------- preflight ---

preflight() {
  [[ $EUID -ne 0 ]] || die "Do not run this script as root. Run it as the user MeshCentral should run as (with sudo rights)."
  [[ -r /etc/os-release ]] || die "Cannot detect the OS (/etc/os-release missing)."
  # shellcheck disable=SC1091
  . /etc/os-release
  OS_ID=$ID
  OS_LIKE=${ID_LIKE:-}
  OS_CODENAME=${VERSION_CODENAME:-}
  UBUNTU_CODE=${UBUNTU_CODENAME:-}
  [[ " $OS_ID $OS_LIKE " =~ \ (ubuntu|debian)\  ]] || die "Unsupported OS '$OS_ID'. This script supports Ubuntu and Debian."
  command -v sudo >/dev/null || die "sudo is required."
  sudo -v || die "This user needs sudo rights."
  MESH_GROUP=$(id -gn)
}

install_base() {
  log "Checking base packages"
  ensure_pkgs ca-certificates curl gnupg jq openssl iproute2 gcc g++ make
}

install_node() {
  local cur=""
  command -v node >/dev/null && cur=$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || true)
  if [[ -n $cur ]] && ((cur >= NODE_MAJOR)); then
    info "Node.js $(node -v) is already installed"
    return 0
  fi
  log "Installing Node.js ${NODE_MAJOR}.x from NodeSource"
  sudo install -d -m 0755 /etc/apt/keyrings
  curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key |
    sudo gpg --dearmor --yes -o /etc/apt/keyrings/nodesource.gpg
  echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_${NODE_MAJOR}.x nodistro main" |
    install_file /etc/apt/sources.list.d/nodesource.list || true
  APT_UPDATED=0
  apt_update_once
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q nodejs >/dev/null
  info "Installed Node.js $(node -v)"
  SERVICE_RESTART=1
}

install_meshcentral() {
  log "Checking MeshCentral"
  sudo install -d -o "$USER" -g "$MESH_GROUP" -m 0755 "$MESH_DIR"
  sudo install -d -o "$USER" -g "$MESH_GROUP" -m 0700 "$DATA_DIR"
  # Repair ownership only when something is not ours (e.g. after a stray "sudo npm").
  if [[ -n $(sudo find "$MESH_DIR" ! -user "$USER" -print -quit) ]]; then
    sudo chown -R "$USER:$MESH_GROUP" "$MESH_DIR"
  fi

  local pkg=$MESH_DIR/node_modules/meshcentral/package.json before="" after
  [[ -f $pkg ]] && before=$(jq -r .version "$pkg")
  if [[ -z $before || ${MESH_UPGRADE:-0} == 1 ]]; then
    info "Installing the latest MeshCentral from npm"
    (cd "$MESH_DIR" && npm install --save --save-exact --no-audit --no-fund --loglevel=error meshcentral@latest)
    after=$(jq -r .version "$pkg")
    [[ $before == "$after" ]] || SERVICE_RESTART=1
    info "MeshCentral $after installed"
  else
    info "MeshCentral $before is already installed (set MESH_UPGRADE=1 to upgrade)"
  fi

  if [[ ! -s $CONFIG ]]; then
    install -m 0600 "$MESH_DIR/node_modules/meshcentral/sample-config.json" "$CONFIG"
    info "Created $CONFIG from the sample config"
  fi
  jq empty "$CONFIG" 2>/dev/null || die "$CONFIG is not valid JSON. Fix it (or remove it to start over) and re-run."
}

install_service() {
  log "Checking the systemd service"
  local node_bin
  node_bin=$(command -v node)
  install_file "$UNIT" <<EOF && UNIT_CHANGED=1 || true
[Unit]
Description=MeshCentral Server
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=$USER
Group=$MESH_GROUP
WorkingDirectory=$MESH_DIR
ExecStart=$node_bin node_modules/meshcentral
Environment=NODE_ENV=production
# Lets MeshCentral bind ports 80/443 without root. Unlike setcap on the node binary,
# this survives Node.js upgrades and does not apply to every node process on the host.
AmbientCapabilities=CAP_NET_BIND_SERVICE
LimitNOFILE=1000000
Restart=always
RestartSec=10s

[Install]
WantedBy=multi-user.target
EOF

  # Older versions of this script used setcap on the node binary; the unit above replaces it.
  if command -v getcap >/dev/null && getcap "$node_bin" 2>/dev/null | grep -q cap_net_bind_service; then
    sudo setcap -r "$node_bin" && info "Removed the old setcap from $node_bin"
  fi

  reload_units
  systemctl is-enabled --quiet meshcentral 2>/dev/null || sudo systemctl enable --quiet meshcentral
}

# ---------------------------------------------------------------- database ---

current_db() {
  if [[ -n $(cfg_get '.settings | getci("postgres") | objects | "x"') ]]; then echo postgres
  elif [[ -n $(cfg_get '.settings | getci("mongodb")') ]]; then echo mongodb
  else echo nedb; fi
}

set_db_dependency() { # set_db_dependency [unit]: start MeshCentral after its database
  if [[ -z ${1:-} ]]; then
    if [[ -e $DROPIN ]]; then sudo rm -f "$DROPIN"; UNIT_CHANGED=1; fi
    return 0
  fi
  printf '[Unit]\nWants=%s\nAfter=%s\n' "$1" "$1" | install_file "$DROPIN" && UNIT_CHANGED=1 || true
}

setup_nedb() {
  cfg_set '.settings |= (delci("postgres") | delci("mongodb") | delci("mongodbcol"))'
  set_db_dependency
}

setup_mongodb() {
  local distro codename comp arch=""
  if [[ " $OS_ID $OS_LIKE " == *" ubuntu "* ]]; then
    distro=ubuntu codename=${UBUNTU_CODE:-$OS_CODENAME} comp=multiverse arch="arch=amd64,arm64 "
  else
    distro=debian codename=$OS_CODENAME comp=main
  fi
  if [[ $(uname -m) == x86_64 ]] && ! grep -qw avx /proc/cpuinfo; then
    die "MongoDB 5.0+ needs a CPU with AVX, which this machine lacks. Choose NeDB or PostgreSQL."
  fi

  if ! dpkg-query -W -f='${Status}' mongodb-org 2>/dev/null | grep -q 'install ok installed'; then
    local repo="https://repo.mongodb.org/apt/$distro"
    curl -fsSI -o /dev/null "$repo/dists/$codename/mongodb-org/$MONGO_VERSION/Release" ||
      die "MongoDB $MONGO_VERSION has no packages for $distro '$codename'. Choose another database or set MONGO_VERSION."
    local key=/usr/share/keyrings/mongodb-server-$MONGO_VERSION.gpg
    [[ -s $key ]] || curl -fsSL "https://www.mongodb.org/static/pgp/server-$MONGO_VERSION.asc" |
      sudo gpg --dearmor --yes -o "$key"
    echo "deb [ ${arch}signed-by=$key ] $repo $codename/mongodb-org/$MONGO_VERSION $comp" |
      install_file "/etc/apt/sources.list.d/mongodb-org-$MONGO_VERSION.list" && APT_UPDATED=0 || true
    ensure_pkgs mongodb-org
  fi
  sudo systemctl enable --now --quiet mongod
  wait_until 60 "MongoDB to listen on port 27017" port_listening 27017

  cfg_set '.settings |= (delci("postgres") | setci("mongoDb"; "mongodb://127.0.0.1:27017/meshcentral") | setci("mongoDbCol"; "meshcentral"))'
  set_db_dependency mongod.service
}

setup_postgres() {
  ensure_pkgs postgresql
  sudo systemctl enable --now --quiet postgresql
  wait_until 60 "PostgreSQL" pg_isready -q -h localhost

  # Reuse the credentials already in config.json so re-runs do not break a working install.
  local user pass
  user=$(cfg_get '.settings | getci("postgres") | .user')
  pass=$(cfg_get '.settings | getci("postgres") | .password')
  user=${user:-meshcentral}
  if [[ -z $pass ]]; then
    pass=$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9')
    pass=${pass:0:24}
  fi
  [[ $user =~ ^[a-z_][a-z0-9_]*$ ]] || die "Unexpected PostgreSQL user name '$user' in $CONFIG."
  local q="'" qpass
  qpass=${pass//$q/$q$q}   # escape single quotes for psql

  # Idempotent: create the role and database only if missing, and make the role the database
  # owner (PostgreSQL 15+ no longer lets other roles create tables in the public schema).
  (cd / && sudo -u postgres psql -X -q -v ON_ERROR_STOP=1 -d postgres >/dev/null) <<SQL
\set mc_user '$user'
\set mc_pass '$qpass'
\set mc_db 'meshcentral'
SELECT format('CREATE ROLE %I LOGIN', :'mc_user')
  WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = :'mc_user') \gexec
SELECT format('ALTER ROLE %I WITH LOGIN PASSWORD %L', :'mc_user', :'mc_pass') \gexec
SELECT format('ALTER ROLE %I SET client_encoding TO %L', :'mc_user', 'utf8') \gexec
SELECT format('ALTER ROLE %I SET default_transaction_isolation TO %L', :'mc_user', 'read committed') \gexec
SELECT format('ALTER ROLE %I SET timezone TO %L', :'mc_user', 'UTC') \gexec
SELECT format('CREATE DATABASE %I OWNER %I', :'mc_db', :'mc_user')
  WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = :'mc_db') \gexec
SELECT format('ALTER DATABASE %I OWNER TO %I', :'mc_db', :'mc_user') \gexec
SELECT format('GRANT ALL PRIVILEGES ON DATABASE %I TO %I', :'mc_db', :'mc_user') \gexec
SQL

  cfg_set '.settings |= (delci("mongodb") | delci("mongodbcol")
             | setci("postgres"; ({host: "localhost", port: 5432} + (getci("postgres") // {}) + {user: $u, password: $p})))' \
    --arg u "$user" --arg p "$pass"
  set_db_dependency postgresql.service
}

choose_database() {
  log "Database"
  local cur choice from_env=${MESH_DB:+1}
  cur=$(current_db)
  info "Options: nedb (built-in, fine for small installs), mongodb, postgres. Current: $cur"
  ask MESH_DB "Database to use" "$cur" '^(nedb|mongodb|postgres)$'
  choice=$MESH_DB

  if [[ $choice != "$cur" && -f $MARKER ]]; then
    warn "Switching from $cur to $choice does not copy existing data (devices, users, groups)."
    if [[ -z $from_env ]]; then
      local MESH_CONFIRM_SWITCH=""
      ask MESH_CONFIRM_SWITCH "Switch anyway? (yes/no)" "no" '^(yes|no)$'
      [[ $MESH_CONFIRM_SWITCH == yes ]] || { info "Keeping $cur"; choice=$cur; }
    fi
  fi

  case $choice in
    nedb) setup_nedb ;;
    mongodb) setup_mongodb ;;
    postgres) setup_postgres ;;
  esac
  info "Using $choice"
}

# ------------------------------------------------------------ preconfigure ---

preconfigure() {
  log "Recommended settings (domain, Let's Encrypt SSL, branding, admin account)"
  local def=yes prev_admin=""
  [[ -f $MARKER ]] && { def=no; prev_admin=$(<"$MARKER"); }
  ask MESH_PRECONFIGURE "Apply recommended settings? (yes/no)" "$def" '^(yes|no)$'
  [[ $MESH_PRECONFIGURE == yes ]] || return 0

  ask MESH_DOMAIN "Domain / DNS name of this server" \
    "$(cfg_get '.settings | getci("cert")')" '^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$'
  ask MESH_EMAIL "Email address (Let's Encrypt and admin account)" \
    "$(cfg_get 'getci("letsencrypt") | .email')" '^[^@[:space:]]+@[^@[:space:]]+$'
  ask MESH_COMPANY "Company name" \
    "$(cfg_get '.domains | getci("") | getci("agentCustomization") | .companyName')" '.'
  ask MESH_ADMIN_USER "Admin username" "$prev_admin" '^[A-Za-z0-9._-]+$'
  MESH_ADMIN_USER=${MESH_ADMIN_USER,,}   # MeshCentral stores usernames in lower case

  cfg_set '
    .settings |= (setci("cert"; $dns) | setci("redirPort"; 80)
                  | setci("plugins"; {enabled: true})
                  | setci("maxInvalidLogin"; {time: 5, count: 5, coolofftime: 30}))
    | setci("letsencrypt"; {email: $email, names: $dns, production: true})
    | .domains |= (. // {})
    | .domains[""] |= (setci("title"; $co + " Support")
                       | setci("newAccounts"; false)
                       | setci("agentInviteCodes"; true)
                       | setci("agentCustomization"; {
                           displayName: ($co + " Support"),
                           description: ($co + " Remote Agent"),
                           companyName: $co,
                           serviceName: (($co | gsub("[^A-Za-z0-9]"; "")) + "Remote")
                         }))' \
    --arg dns "$MESH_DOMAIN" --arg email "$MESH_EMAIL" --arg co "$MESH_COMPANY"

  if [[ $prev_admin == "$MESH_ADMIN_USER" ]]; then
    info "Admin account '$MESH_ADMIN_USER' was already created by this script; leaving it alone"
    return 0
  fi

  # Start once so MeshCentral installs its modules and creates the database, then stop it:
  # account commands need exclusive access to NeDB.
  start_mesh
  sudo systemctl stop meshcentral

  local pass out
  pass=$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9')
  pass=${pass:0:20}
  out=$(run_mesh --createaccount "$MESH_ADMIN_USER" --pass "$pass" --email "$MESH_EMAIL" 2>&1) || true
  if grep -qi 'already exists' <<<"$out"; then
    warn "Account '$MESH_ADMIN_USER' already exists; its password was not changed."
    pass=""
  elif ! run_mesh --listuserids 2>/dev/null | grep -qx "user//$MESH_ADMIN_USER"; then
    die "Creating the admin account failed: $out"
  fi
  run_mesh --adminaccount "$MESH_ADMIN_USER" >/dev/null
  SERVICE_RESTART=0
  start_mesh

  if [[ -n $pass ]]; then
    log "Creating the default device group"
    local url
    url="wss://localhost:$(mesh_port)"
    meshctrl() {
      local i
      for i in 1 2 3 4 5; do
        (cd "$MESH_DIR" && node node_modules/meshcentral/meshctrl.js --url "$url" \
          --loginuser "$MESH_ADMIN_USER" --loginpass "$pass" "$@") >/dev/null 2>&1 && return 0
        sleep 5   # the server may be restarting after fetching its Let's Encrypt certificate
      done
      warn "meshctrl $1 failed; you can do this step in the web UI."
    }
    meshctrl AddDeviceGroup --name "$MESH_COMPANY"
    meshctrl EditDeviceGroup --group "$MESH_COMPANY" --desc "$MESH_COMPANY Support Group" --consent 71
    meshctrl EditUser --userid "user//$MESH_ADMIN_USER" --realname "$MESH_COMPANY Support"
  fi

  echo "$MESH_ADMIN_USER" >"$MARKER"
  chmod 600 "$MARKER"
  ADMIN_PASS=$pass
}

# -------------------------------------------------------------------- main ---

main() {
  ADMIN_PASS=""
  preflight
  install_base
  install_node
  install_meshcentral
  install_service
  choose_database
  preconfigure
  start_mesh

  local host port
  host=$(cfg_get '.settings | getci("cert")')
  [[ -n $host ]] || host=$(hostname -f 2>/dev/null || hostname)
  port=$(mesh_port)
  log "MeshCentral is running"
  info "URL:  https://$host$([[ $port == 443 ]] || echo ":$port")"
  if [[ -n $ADMIN_PASS ]]; then
    info "Login: $MESH_ADMIN_USER / $ADMIN_PASS"
    info "Save this password now; it is not stored anywhere."
  fi
  info "Logs: sudo journalctl -u meshcentral -f"
}

main "$@"
