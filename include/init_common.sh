#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp

# Shared system initialisation for Debian and Ubuntu. init_Debian.sh /
# init_Ubuntu.sh set init_os and source this file; only the few genuinely
# distro-specific steps branch on it, everything else is written once.

case "${init_os:-}" in
  debian|ubuntu) ;;
  *)
    echo "init_common.sh: init_os must be debian or ubuntu" >&2
    return 1 2>/dev/null || exit 1
    ;;
esac

# Custom profile
{
  printf 'HISTSIZE=10000\n'
  # Debian's profile sets PS1 here; Ubuntu appends PS1 to ~/.bashrc instead.
  if [ "${init_os}" = "debian" ]; then
    cat << 'EOF'
PS1='${debian_chroot:+($debian_chroot)}\[\e[1;32m\]\u@\h\[\033[00m\]:\[\033[01;34m\]\w\[\033[00m\]\$ '
EOF
  fi
  cat << 'EOF'
HISTTIMEFORMAT="%F %T $(whoami) "

alias l='ls -AFhlt --color=auto'
alias lh='l | head'
alias ll='ls -l --color=auto'
alias ls='ls --color=auto'
alias vi=vim

GREP_OPTIONS="--color=auto"
alias grep='grep --color'
alias egrep='egrep --color'
alias fgrep='fgrep --color'
EOF
} > /etc/profile.d/lnmp.sh

sed -i 's@^"syntax on@syntax on@' /etc/vim/vimrc

if [ "${init_os}" = "ubuntu" ]; then
  # PS1
  # SC2028 is a false positive here: the backslashes must stay LITERAL in
  # ~/.bashrc so that bash expands \[ \] \e \u ... when it renders the prompt.
  # Using printf "%b" would bake real ESC bytes into .bashrc instead, which
  # works but is unreadable and inconsistent with the sibling lines below.
  # shellcheck disable=SC2028
  [ -z "$(grep ^PS1 ~/.bashrc)" ] && echo "PS1='\${debian_chroot:+(\$debian_chroot)}\\[\\e[1;32m\\]\\u@\\h\\[\\033[00m\\]:\\[\\033[01;34m\\]\\w\\[\\033[00m\\]\\$ '" >> ~/.bashrc
fi

# history
if [ "${init_os}" = "debian" ]; then
  [ -z "$(grep history-timestamp ~/.bashrc)" ] && echo "PROMPT_COMMAND='{ msg=\$(history 1 | { read x y; echo \$y; });user=\$(whoami); echo \$(date \"+%Y-%m-%d %H:%M:%S\"):\$user:\$(pwd)/:\$msg ---- \$(who am i); } >> ~/.history-timestamp'" >> ~/.bashrc
  # Set secure permissions for history file
  [ -e ~/.history-timestamp ] && chmod 600 ~/.history-timestamp
else
  [ -z "$(grep history-timestamp ~/.bashrc)" ] && echo "PROMPT_COMMAND='{ msg=\$(history 1 | { read x y; echo \$y; });user=\$(whoami); echo \$(date \"+%Y-%m-%d %H:%M:%S\"):\$user:\$(pwd)/:\$msg ---- \$(who am i); } >> /tmp/\$(hostname).\$(whoami).history-timestamp'" >> ~/.bashrc
fi

# /etc/security/limits.conf
# A glob handed to `test` fails with "too many arguments" as soon as two files
# match, which silently skipped the rename; walk the matches one at a time.
for _nproc_conf in /etc/security/limits.d/*nproc.conf; do
  [ -e "${_nproc_conf}" ] || continue
  rename nproc.conf nproc.conf_bk "${_nproc_conf}"
done
[ -z "$(grep 'session required pam_limits.so' /etc/pam.d/common-session)" ] && echo "session required pam_limits.so" >> /etc/pam.d/common-session
sed -i '/^# End of file/,$d' /etc/security/limits.conf
cat >> /etc/security/limits.conf <<EOF
# End of file
* soft nproc 65535
* hard nproc 65535
* soft nofile 65535
* hard nofile 65535
root soft nproc 65535
root hard nproc 65535
root soft nofile 65535
root hard nofile 65535
EOF

# /etc/hosts
if [ "${init_os}" = "debian" ]; then
  if [ "$(hostname -i | awk '{print $1}')" != "127.0.0.1" ]; then
    [ -z "$(grep "$(hostname)" /etc/hosts)" ] && sed -i "s@127.0.0.1.*localhost@&\n127.0.0.1 $(hostname)@g" /etc/hosts
  fi
else
  [ "$(hostname -i | awk '{print $1}')" != "127.0.0.1" ] && sed -i "s@127.0.0.1.*localhost@&\n127.0.0.1 $(hostname)@g" /etc/hosts
fi

# Set timezone
if [ "${init_os}" = "debian" ]; then
  ln -sf /usr/share/zoneinfo/${timezone} /etc/localtime
else
  rm -rf /etc/localtime
  ln -s /usr/share/zoneinfo/${timezone} /etc/localtime
fi

# /etc/sysctl.conf
[ -z "$(grep 'fs.file-max' /etc/sysctl.conf)" ] && cat >> /etc/sysctl.conf << EOF
fs.file-max = 1000000
fs.inotify.max_user_instances = 16384
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_fin_timeout = 30
net.ipv4.tcp_tw_reuse = 1
net.ipv4.ip_local_port_range = 1024 65535
net.ipv4.tcp_max_syn_backlog = 16384
net.ipv4.tcp_max_tw_buckets = 100000
net.ipv4.route.gc_timeout = 100
net.ipv4.tcp_syn_retries = 1
net.ipv4.tcp_synack_retries = 1
net.core.somaxconn = 32768
net.core.netdev_max_backlog = 32768
net.ipv4.tcp_timestamps = 1
net.ipv4.tcp_max_orphans = 32768
EOF
if ! sysctl -p > /dev/null 2>&1; then
  echo "Warning: Failed to apply sysctl settings" >&2
fi

sed -i 's@^ACTIVE_CONSOLES.*@ACTIVE_CONSOLES="/dev/tty[1-2]"@' /etc/default/console-setup
if [ "${init_os}" = "debian" ]; then
  sed -i 's@^# en_US.UTF-8@en_US.UTF-8@' /etc/locale.gen
  has_systemd && systemctl daemon-reload || init q
else
  locale-gen en_US.UTF-8
  [ -d "/var/lib/locales/supported.d" ] && echo "en_US.UTF-8 UTF-8" > /var/lib/locales/supported.d/local
  cat > /etc/default/locale << EOF
LANG=en_US.UTF-8
LANGUAGE=en_US:en
EOF
fi

# ufw
if [[ "${firewall_flag}" == 'y' ]]; then
  ufw allow 22/tcp || echo "Warning: Failed to configure ufw for port 22" >&2
  # Plain if instead of the A&&B||C anti-pattern: that form printed the
  # "Failed to configure" warning on every run where ssh_port is 22
  if [ "${ssh_port}" != "22" ]; then
    ufw allow ${ssh_port}/tcp || echo "Warning: Failed to configure ufw for port ${ssh_port}" >&2
  fi
  ufw allow 80/tcp || echo "Warning: Failed to configure ufw for port 80" >&2
  ufw allow 443/tcp || echo "Warning: Failed to configure ufw for port 443" >&2
  ufw --force enable || echo "Warning: Failed to enable ufw" >&2
else
  ufw --force disable || echo "Warning: Failed to disable ufw" >&2
fi
svc_restart rsyslog || echo "Warning: Failed to restart rsyslog" >&2
svc_restart ssh || echo "Warning: Failed to restart ssh" >&2

. /etc/profile
# Source bashrc for this session but do NOT let its last command's exit
# status become the step's status: run_step would abort the whole install
# over an unrelated line in the user's bashrc
# shellcheck disable=SC1090  # the path is a user file, not a constant
. ~/.bashrc || true
