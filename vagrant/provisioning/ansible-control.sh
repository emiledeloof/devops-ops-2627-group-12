#!/bin/bash

# Inject devops ssh-key 
echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIK09W/tn8sF8ghotn/Vm+KQi5jPK9WPbqENLhRAgdzTE" >> /home/vagrant/.ssh/authorized_keys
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

usermod -aG docker $USER

# Rights: this scripts needs to run as root, ansible runs as vagrant
chown vagrant:vagrant /home/vagrant/.ssh/id_ed25519 /home/vagrant/.ssh/id_ed25519.pub /home/vagrant/.vault_pass

rm -rf /home/vagrant/ansible
cp -r /ansible-src /home/vagrant/ansible
chown -R vagrant:vagrant /home/vagrant/ansible

# postgresql_version=18: Ubuntu 26.04 installs local 18, standard =  17
sudo -u vagrant -H bash -c 'cd ~/ansible && ANSIBLE_HOST_KEY_CHECKING=False ansible-playbook -i inventory.yaml playbook.yaml -e postgresql_version=18'

# if your db server uses postgresql version 17 =>
# sudo -u vagrant -H bash -c 'cd ~/ansible && ANSIBLE_HOST_KEY_CHECKING=False ansible-playbook -i inventory.yaml playbook.yaml'