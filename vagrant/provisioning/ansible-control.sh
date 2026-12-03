#!/bin/bash
set -euo pipefail

# Check that the shared devops key is present in the vagrant folder
if [ ! -f /vagrant/devops ] || [ ! -f /vagrant/devops.pub ]; then
  echo "ERROR: put the devops private key (devops) and public key (devops.pub) in the vagrant folder" >&2
  exit 1
fi

# Inject devops ssh-key 
DEVOPS_PUBKEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIK09W/tn8sF8ghotn/Vm+KQi5jPK9WPbqENLhRAgdzTE"
grep -qxF "$DEVOPS_PUBKEY" /home/vagrant/.ssh/authorized_keys || echo "$DEVOPS_PUBKEY" >> /home/vagrant/.ssh/authorized_keys
cp /vagrant/devops /home/vagrant/.ssh/id_ed25519
cp /vagrant/devops.pub /home/vagrant/.ssh/id_ed25519.pub

chmod 600 /home/vagrant/.ssh/id_ed25519

# Install pipx
apt update && apt install -y pipx

# Install ansible
pipx install --global --include-deps ansible
pipx ensurepath --global

# Create ansible-vault password file
echo "password" > /home/vagrant/.vault_pass

# Install act
curl --proto '=https' --tlsv1.2 -sSf https://raw.githubusercontent.com/nektos/act/master/install.sh |  bash -s -- -b /usr/local/bin

# Create docker group with a GID usable for act
if ! getent group docker >/dev/null; then
  groupadd -g 999 docker || groupadd -r docker
fi

usermod -aG docker vagrant

# vicuser group exists on the real build server (restore-test reads backups via this group)
getent group vicuser >/dev/null || groupadd vicuser
usermod -aG vicuser vagrant

# Install Docker 
# Add Docker's official GPG key:
apt update
apt install -y ca-certificates curl
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc

# Add the repository to Apt sources:
tee /etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: $(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF

apt update

apt install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin


# Rights: this scripts needs to run as root, ansible runs as vagrant
chown vagrant:vagrant /home/vagrant/.ssh/id_ed25519 /home/vagrant/.ssh/id_ed25519.pub /home/vagrant/.vault_pass

rm -rf /home/vagrant/ansible
cp -r /ansible-src /home/vagrant/ansible
chown -R vagrant:vagrant /home/vagrant/ansible

# Helper: copy the latest ansible files from the host to ~/ansible
cat > /usr/local/bin/sync-ansible <<'EOF'
#!/bin/bash
rm -rf ~/ansible
cp -r /ansible-src ~/ansible
chmod -R go-w ~/ansible
echo "~/ansible synced with /ansible-src"
EOF
chmod +x /usr/local/bin/sync-ansible

# Add the host keys of all VMs, so ansible can be run manually afterwards
for ip in 10.11.2.112 10.11.2.113 10.11.2.114 10.11.3.70 10.11.3.71; do
  ssh-keygen -f /home/vagrant/.ssh/known_hosts -R "$ip" >/dev/null 2>&1 || true
  ssh-keyscan -H "$ip" >> /home/vagrant/.ssh/known_hosts 2>/dev/null
done
chown vagrant:vagrant /home/vagrant/.ssh/known_hosts
# Run the full playbook (PostgreSQL version is detected automatically by the db role)
# Its exit code is kept, so `vagrant up` still reports a failure, but the local monitoring
# below runs anyway.
set +e
sudo -u vagrant -H bash -c 'cd ~/ansible && ansible-playbook -i inventory.yaml playbook.yaml'
full_playbook_rc=$?
set -e
if [ "$full_playbook_rc" -ne 0 ]; then
  echo "WARNING: the full playbook failed (exit $full_playbook_rc); running the local monitoring anyway" >&2
fi

# Local monitoring, logging and alerting (ansible/local, local environment only). Runs after
# the full playbook: that one removes the native node_exporter from the k3s nodes.
sudo -u vagrant -H bash -c 'cd ~/ansible/local && ansible-playbook monitoring.yaml'

exit "$full_playbook_rc"