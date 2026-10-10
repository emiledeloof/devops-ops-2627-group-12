#!/bin/bash

# Inject devops ssh-key 
echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIK09W/tn8sF8ghotn/Vm+KQi5jPK9WPbqENLhRAgdzTE" >> /home/vagrant/.ssh/authorized_keys
ssh-keygen -t ed25519 -N "" -f ~/.ssh/id_ed25519
ssh-keyscan 10.11.2.114 >> ~/.ssh/known_hosts

# Install pipx
apt update && apt install -y pipx

# Install ansible
pipx install --global --include-deps ansible
pipx ensurepath --global