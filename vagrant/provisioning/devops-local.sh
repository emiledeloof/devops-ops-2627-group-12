#!/bin/bash

# Inject devops ssh-key 
echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIK09W/tn8sF8ghotn/Vm+KQi5jPK9WPbqENLhRAgdzTE" >> /home/vagrant/.ssh/authorized_keys


# Lokaal: afhankelijkheden die in productie al aanwezig zijn
apt-get update && apt-get install -y python3-debian
id vicuser &>/dev/null || useradd -m vicuser