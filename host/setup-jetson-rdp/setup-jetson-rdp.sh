#!/usr/bin/env bash
set +x
set -euo pipefail

usage() {
    printf 'Usage: bash %s HOST USER [SSH_USER]\n' "${0##*/}"
    printf '       sudo bash %s --local HOST USER\n' "${0##*/}"
    printf 'HOST is the Jetson DNS hostname or IPv4 address. USER is the desktop account.\n'
    printf 'SSH_USER defaults to USER. Set it separately if you connect with another sudo-capable account.\n'
    printf 'After successful SSH setup, a Windows .rdp shortcut is saved next to this script.\n'
}

die() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

mode=ssh
if [[ ${1:-} == --local ]]; then
    mode=local
    shift
fi
if [[ ${1:-} == --help || ${1:-} == -h ]]; then
    usage
    exit 0
fi
if [[ $# -lt 2 || $# -gt 3 || ( $mode == local && $# -ne 2 ) ]]; then
    usage >&2
    exit 2
fi

address=$1
username=$2
ssh_user=${3:-$username}
label='[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?'
if [[ ! $address =~ ^($label\.)*$label$ || ${#address} -gt 253 ]]; then
    printf 'Enter a DNS hostname or IPv4 address without a port.\n' >&2
    exit 2
fi
account_name='^[A-Za-z_][A-Za-z0-9_.-]*[$]?$'
if [[ ! $username =~ $account_name || ! $ssh_user =~ $account_name ]]; then
    printf 'Enter valid Ubuntu account names for USER and SSH_USER.\n' >&2
    exit 2
fi

if [[ $mode == ssh ]]; then
    command -v ssh >/dev/null || die 'Install the OpenSSH client in WSL (sudo apt install openssh-client).'
    command -v iconv >/dev/null || die 'Install iconv in WSL to write the Windows shortcut.'
    rdp_dir=$(cd -- "$(dirname -- "$0")" && pwd -P)
    rdp_file="$rdp_dir/Jetson-$address-$username.rdp"

    # Keep SSH's stdin attached to the terminal for the login, sudo, and hidden RDP prompts.
    payload=$(base64 < "$0" | tr -d '\n')
    remote_command="setup_script=\$(printf %s '$payload' | base64 -d) &&
        [ -n \"\$setup_script\" ] &&
        sudo bash -c \"\$setup_script\" -- --local '$address' '$username'"
    ssh -t -- "$ssh_user@$address" "$remote_command"

    if [[ ! -e $rdp_file && ! -L $rdp_file ]]; then
        rdp_temp=$(mktemp -- "$rdp_dir/.jetson-rdp.XXXXXXXX")
        trap 'rm -f -- "$rdp_temp"' EXIT
        {
            # Match the Windows client format: UTF-16LE with a BOM and CRLF lines.
            printf '\377\376'
            printf '%s\r\n' \
                "full address:s:$address:3389" \
                "username:s:$username" \
                'prompt for credentials:i:1' \
                'authentication level:i:2' \
                'enablecredsspsupport:i:1' \
                'screen mode id:i:1' \
                'desktopwidth:i:1600' \
                'desktopheight:i:900' \
                'redirectclipboard:i:1' \
                'redirectprinters:i:0' \
                'drivestoredirect:s:' \
                'smart sizing:i:1' | iconv -f UTF-8 -t UTF-16LE
        } > "$rdp_temp"
        mv -n -- "$rdp_temp" "$rdp_file"
    fi

    if [[ -n ${rdp_temp:-} && ! -e $rdp_temp ]]; then
        printf '\nCreated Windows shortcut.\n'
    else
        printf '\nUsing existing Windows shortcut.\n'
    fi
    if windows_path=$(wslpath -w "$rdp_file" 2>/dev/null); then
        printf 'Open in Windows: %s\n' "$windows_path"
    else
        printf 'Windows shortcut: %s\n' "$rdp_file"
    fi
    exit 0
fi

[[ $EUID -eq 0 ]] || die 'Run this script with sudo.'
[[ -t 0 ]] || die 'Run from an interactive terminal (use ssh -t if launching it remotely).'

source /etc/os-release
[[ $ID == ubuntu && $VERSION_ID == 24.04 ]] || die 'This script targets Ubuntu 24.04 with GNOME.'
account=$(getent passwd "$username") || die "Ubuntu account '$username' does not exist."
[[ ${account%%:*} == "$username" ]] || die 'Enter the account name rather than a UID.'
systemctl is-active --quiet gdm.service || die 'GNOME Display Manager (GDM) must be active.'

listener=$(ss -H -ltnp 'sport = :3389')
if [[ -n $listener && $listener != *gnome-remote-de* ]]; then
    die 'TCP port 3389 is already in use by another service.'
fi

if ! command -v grdctl >/dev/null || ! command -v openssl >/dev/null; then
    apt-get update
    apt-get install -y gnome-remote-desktop openssl
fi

IFS= read -rs -p "RDP password for $username (enter the Ubuntu password to use it at both prompts): " password
printf '\n'
IFS= read -rs -p 'Confirm RDP password: ' confirmation
printf '\n'
[[ -n $password && $password == "$confirmation" ]] || die 'Passwords must be nonempty and match.'
unset confirmation

tls_dir=/var/lib/gnome-remote-desktop/jetson-remote-login
cert=$tls_dir/tls.crt
key=$tls_dir/tls.key
install -d -m 0700 -o gnome-remote-desktop -g gnome-remote-desktop "$tls_dir"

san="DNS:$address"
verify_option=-verify_hostname
if [[ $address =~ ^[0-9]+(\.[0-9]+){3}$ ]]; then
    san="IP:$address"
    verify_option=-verify_ip
fi

if ! { [[ -s $key && -s $cert ]] &&
    openssl verify -CAfile "$cert" "$verify_option" "$address" "$cert" >/dev/null 2>&1 &&
    [[ $(openssl x509 -in "$cert" -noout -pubkey) == $(openssl pkey -in "$key" -pubout) ]]; }; then
    umask 077
    temp_dir=$(mktemp -d)
    trap 'rm -f -- "$temp_dir/tls.key" "$temp_dir/tls.crt"; rmdir -- "$temp_dir"' EXIT
    openssl req -x509 -newkey rsa:3072 -noenc -days 825 \
        -keyout "$temp_dir/tls.key" -out "$temp_dir/tls.crt" \
        -subj '/CN=Jetson Remote Desktop' -addext "subjectAltName=$san"
    install -m 0600 -o gnome-remote-desktop -g gnome-remote-desktop "$temp_dir/tls.key" "$key"
    install -m 0600 -o gnome-remote-desktop -g gnome-remote-desktop "$temp_dir/tls.crt" "$cert"
fi

grdctl --system rdp set-tls-key "$key"
grdctl --system rdp set-tls-cert "$cert"
grdctl --system rdp set-port 3389
grdctl --system rdp disable-port-negotiation
grdctl --system rdp set-credentials "$username" "$password"
unset password
grdctl --system rdp enable
systemctl enable gnome-remote-desktop.service
systemctl restart gnome-remote-desktop.service

for attempt in {1..10}; do
    listener=$(ss -H -ltnp 'sport = :3389')
    if [[ $listener == *gnome-remote-de* ]]; then
        printf '\nRemote Login is listening. Use these values in your Windows .rdp file.\n'
        printf 'full address:s:%s:3389\nusername:s:%s\n' "$address" "$username"
        openssl x509 -in "$cert" -noout -fingerprint -sha256
        exit 0
    fi
    sleep 1
done
die 'GNOME Remote Desktop did not listen on TCP 3389. Check journalctl -u gnome-remote-desktop.service -n 30.'
