#!/bin/bash -e

if ! command -v sdkmanager &> /dev/null; then
    sudo apt update

    ubuntu_version=$(lsb_release -rs | sed 's/\.//g')
    formatted_version="ubuntu${ubuntu_version}"

    wget https://developer.download.nvidia.com/compute/cuda/repos/$formatted_version/x86_64/cuda-keyring_1.1-1_all.deb
    sudo dpkg -i cuda-keyring_1.1-1_all.deb
    rm -rf cuda-keyring_1.1-1_all.deb
    sudo apt update
    sudo apt -y install sdkmanager
fi

sdkmanager