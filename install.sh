#!/usr/bin/env bash

set -e  # Exit on error

# Check if running as root
if [ "$EUID" -eq 0 ]; then
   echo "Please do not run this script as root. Run as a normal user with sudo privileges."
   exit 1
fi

if ! which lsb_release >/dev/null 2>&1
then
sudo apt-get install -y lsb-core > /dev/null 2>&1
fi

sudo apt-get install -y curl sudo  > /dev/null 2>&1

echo "Installing MeshCentral"
curl -sL https://deb.nodesource.com/setup_22.x | sudo -E bash -
sudo apt update > /dev/null
sudo apt install -y gcc g++ make
sudo apt install -y nodejs
sudo npm install -g npm

sudo mkdir -p /opt/meshcentral/meshcentral-data
sudo chown ${USER}:${USER} -R /opt/meshcentral
cd /opt/meshcentral
npm install --save --save-exact meshcentral
sudo chown ${USER}:${USER} -R /opt/meshcentral

rm /opt/meshcentral/package.json

mesh_pkg="$(
  cat <<EOF
{
  "dependencies": {
    "acme-client": "^5.4.0",
    "archiver": "^7.0.1",
    "meshcentral": "latest",
    "otplib": "^12.0.1",
    "pg": "^8.13.1",
    "pgtools": "^1.0.0"
  }
}
EOF
)"
echo "${mesh_pkg}" >/opt/meshcentral/package.json

meshservice="$(cat << EOF
[Unit]
Description=MeshCentral Server
After=network.target
[Service]
Type=simple
LimitNOFILE=1000000
ExecStart=/usr/bin/node node_modules/meshcentral
Environment=NODE_ENV=production
WorkingDirectory=/opt/meshcentral
User=${USER}
Group=${USER}
Restart=always
RestartSec=10s
[Install]
WantedBy=multi-user.target
EOF
)"
echo "${meshservice}" | sudo tee /etc/systemd/system/meshcentral.service > /dev/null

sudo setcap 'cap_net_bind_service=+ep' `which node`
sudo systemctl daemon-reload
sudo systemctl enable meshcentral.service
sudo systemctl start meshcentral.service

echo "You will now be given a choice of what database you want to use"

# Choice for Database
PS3='Choose your preferred option for database server:'
DB=("NeDB" "MongoDB" "Postgres")
select DBOPT in "${DB[@]}"; do
case $DBOPT in
"NeDB")
break
;;

"MongoDB")
echo "Waiting for MeshCentral to be ready..."
timeout=60
while [ $timeout -gt 0 ]; do
  if sudo systemctl is-active --quiet meshcentral.service; then
    break
  fi
  echo -ne "Meshcentral not ready yet...\n"
  sleep 3
  timeout=$((timeout - 3))
done

sudo systemctl stop meshcentral

if [ $(lsb_release -si | tr '[:upper:]' '[:lower:]') = "ubuntu" ]
then
curl -fsSL https://www.mongodb.org/static/pgp/server-8.0.asc | sudo gpg --dearmor -o /usr/share/keyrings/mongodb-server-8.0.gpg
echo "deb [ arch=amd64,arm64 signed-by=/usr/share/keyrings/mongodb-server-8.0.gpg ] https://repo.mongodb.org/apt/ubuntu $(lsb_release -cs)/mongodb-org/8.0 multiverse" | sudo tee /etc/apt/sources.list.d/mongodb-org-8.0.list
elif [ $(lsb_release -si | tr '[:upper:]' '[:lower:]') = "debian" ]
then
curl -fsSL https://www.mongodb.org/static/pgp/server-8.0.asc | sudo gpg --dearmor -o /usr/share/keyrings/mongodb-server-8.0.gpg
echo "deb [ signed-by=/usr/share/keyrings/mongodb-server-8.0.gpg ] https://repo.mongodb.org/apt/debian $(lsb_release -cs)/mongodb-org/8.0 main" | sudo tee /etc/apt/sources.list.d/mongodb-org-8.0.list
fi

sudo apt-get update > /dev/null
sudo apt-get install -y mongodb-org > /dev/null
sudo systemctl enable mongod
sudo systemctl start mongod
sed -i '/"settings": {/a "MongoDb": "mongodb://127.0.0.1:27017/meshcentral",\n"MongoDbCol": "meshcentral",' /opt/meshcentral/meshcentral-data/config.json

echo "Waiting for MongoDB to be ready..."
timeout=60
while [ $timeout -gt 0 ]; do
  if sudo systemctl is-active --quiet mongod.service; then
    break
  fi
  echo -ne "MongoDB is not ready yet...\n"
  sleep 3
  timeout=$((timeout - 3))
done

sudo systemctl start meshcentral.service
break
;;

"Postgres")
echo "Waiting for MeshCentral to be ready..."
timeout=60
while [ $timeout -gt 0 ]; do
  if sudo systemctl is-active --quiet meshcentral.service; then
    break
  fi
  echo -ne "Meshcentral not ready yet...\n"
  sleep 3
  timeout=$((timeout - 3))
done

sudo systemctl stop meshcentral
sudo apt-get install -y postgresql  > /dev/null
sudo systemctl enable postgresql
sudo systemctl start postgresql

echo "Waiting for PostgreSQL to be ready..."
timeout=60
while [ $timeout -gt 0 ]; do
  if sudo systemctl is-active --quiet postgresql.service; then
    break
  fi
  echo -ne "PostgreSQL is not ready yet...\n"
  sleep 3
  timeout=$((timeout - 3))
done

DBUSER=$(openssl rand -base64 12 | tr -dc 'a-z' | head -c 8)
DBPWD=$(openssl rand -base64 32 | tr -dc 'a-zA-Z0-9' | head -c 20)

sudo -u postgres psql -c "CREATE DATABASE meshcentral"
sudo -u postgres psql -c "CREATE USER ${DBUSER} WITH PASSWORD '${DBPWD}'"
sudo -u postgres psql -c "ALTER ROLE ${DBUSER} SET client_encoding TO 'utf8'"
sudo -u postgres psql -c "ALTER ROLE ${DBUSER} SET default_transaction_isolation TO 'read committed'"
sudo -u postgres psql -c "ALTER ROLE ${DBUSER} SET timezone TO 'UTC'"
sudo -u postgres psql -c "GRANT ALL PRIVILEGES ON DATABASE meshcentral TO ${DBUSER}"

if ! which jq >/dev/null
then
sudo apt-get install -y jq > /dev/null
fi

cat "/opt/meshcentral/meshcentral-data/config.json" |
    jq " .settings.postgres.user |= \"${DBUSER}\" " |
    jq " .settings.postgres.password |= \"${DBPWD}\" " |
    jq " .settings.postgres.port |= \"5432\" " |
    jq " .settings.postgres.host |= \"localhost\" " > "/opt/meshcentral/meshcentral-data/configdb.json"

mv /opt/meshcentral/meshcentral-data/configdb.json /opt/meshcentral/meshcentral-data/config.json

sudo systemctl start meshcentral.service
sleep 10
break
;;

*) echo "invalid option $REPLY";;
esac
done

# Choice for Setup

PS3='Would you like this script to preconfigure best options:'
DB=("Yes" "No")
select DBOPT in "${DB[@]}"; do
case $DBOPT in
"Yes")

if ! which jq >/dev/null
then
sudo apt-get install -y jq > /dev/null
fi

# DNS/SSL Setup
echo -ne "Enter your preferred domain/dns address: "
read dnsnames

echo -ne "Enter your email address: "
read letsemail

echo -ne "Enter your company name: "
read coname

echo -ne "Enter your preferred username: "
read meshuname

meshpwd=$(openssl rand -base64 32 | tr -dc 'a-zA-Z0-9' | head -c 20)

echo "Waiting for MeshCentral to be ready..."
timeout=60
while [ $timeout -gt 0 ]; do
  if sudo systemctl is-active --quiet meshcentral.service; then
    break
  fi
  echo -ne "Meshcentral not ready yet...\n"
  sleep 3
  timeout=$((timeout - 3))
done
sudo systemctl stop meshcentral.service

sed -i 's|"_letsencrypt": |"letsencrypt": |g' /opt/meshcentral/meshcentral-data/config.json
sed -i 's|"_redirPort": |"redirPort": |g' /opt/meshcentral/meshcentral-data/config.json
sed -i 's|"_cert": |"cert": |g' /opt/meshcentral/meshcentral-data/config.json
sed -i 's|    "production": false|    "production": true|g' /opt/meshcentral/meshcentral-data/config.json
sed -i 's|      "_title": "MyServer",|      "title": "'"${coname}"' Support",|g' /opt/meshcentral/meshcentral-data/config.json
sed -i 's|      "_newAccounts": true,|      "newAccounts": false,|g' /opt/meshcentral/meshcentral-data/config.json
sed -i 's|      "_userNameIsEmail": true|      "_userNameIsEmail": true,|g' /opt/meshcentral/meshcentral-data/config.json
sed -i '/     "_userNameIsEmail": true,/a "agentInviteCodes": true,\n "agentCustomization": {\n"displayname": "'"$coname"' Support",\n"description": "'"$coname"' Remote Agent",\n"companyName": "'"$coname"'",\n"serviceName": "'"$coname"'Remote"\n}' /opt/meshcentral/meshcentral-data/config.json
sed -i '/"settings": {/a "plugins":{\n"enabled": true\n},' /opt/meshcentral/meshcentral-data/config.json
sed -i '/"settings": {/a "MaxInvalidLogin": {\n"time": 5,\n"count": 5,\n"coolofftime": 30\n},' /opt/meshcentral/meshcentral-data/config.json

   cat "/opt/meshcentral/meshcentral-data/config.json" |     
jq " .settings.cert |= \"$dnsnames\" " |
jq " .letsencrypt.email |= \"$letsemail\" " |
jq " .letsencrypt.names |= \"$dnsnames\" " > /opt/meshcentral/meshcentral-data/config2.json
mv /opt/meshcentral/meshcentral-data/config2.json /opt/meshcentral/meshcentral-data/config.json

echo "Getting MeshCentral SSL Cert"
sudo systemctl start meshcentral

echo "Waiting for MeshCentral to be ready for SSL certificate..."
sleep 15
timeout=120
while [ $timeout -gt 0 ]; do
  if sudo systemctl is-active --quiet meshcentral.service; then
    break
  fi
  echo -ne "Meshcentral not ready yet...\n"
  sleep 3
  timeout=$((timeout - 3))
done
sleep 3

sudo systemctl stop meshcentral

echo "Creating Username"

node node_modules/meshcentral --createaccount $meshuname --pass $meshpwd --email $letsemail
sleep 1
node node_modules/meshcentral --adminaccount $meshuname
sleep 3
sudo systemctl start meshcentral

echo "Waiting for MeshCentral to be ready..."
timeout=60
while [ $timeout -gt 0 ]; do
  if sudo systemctl is-active --quiet meshcentral.service; then
    break
  fi
  echo -ne "Meshcentral not ready yet...\n"
  sleep 3
  timeout=$((timeout - 3))
done

echo "Setting up defaults on MeshCentral"
node node_modules/meshcentral/meshctrl.js --url wss://$dnsnames:443 --loginuser $meshuname --loginpass $meshpwd AddDeviceGroup --name "$coname"
node node_modules/meshcentral/meshctrl.js --url wss://$dnsnames:443 --loginuser $meshuname --loginpass $meshpwd EditDeviceGroup --group "$coname" --desc ''"$coname"' Support Group' --consent 71
node node_modules/meshcentral/meshctrl.js --url wss://$dnsnames:443 --loginuser $meshuname --loginpass $meshpwd EditUser --userid $meshuname --realname ''"$coname"' Support'
sudo systemctl restart meshcentral

echo "You can now go to https://$dnsnames and login with "
echo "$meshuname and $meshpwd"
echo "Enjoy :)"

break
;;

"No")
break
;;

*) echo "invalid option $REPLY";;
esac
done
