#!/bin/bash

# Inject devops ssh-key 
echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIK09W/tn8sF8ghotn/Vm+KQi5jPK9WPbqENLhRAgdzTE" >> /home/vagrant/.ssh/authorized_keys
ssh-keyscan 10.11.2.114 >> ~/.ssh/known_hosts