#!/bin/bash
# tune.sh 纯函数测试：只测档位选择、配置矩阵与参数解析，不碰系统。
# Git Bash 即可跑：bash release/tune_test.sh
set -u
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tune.sh
. "$DIR/tune.sh"

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); }
bad() {
  FAIL=$((FAIL + 1))
  echo "FAIL: $1" >&2
}
expect_eq() {
  local desc="$1" want="$2" got="$3"
  if [[ "$want" == "$got" ]]; then ok; else bad "$desc: want [$want] got [$got]"; fi
}

# --- profile 自动选择 ---
PROFILE=auto
MEM_MB=1024
CORES=1
VIRT=none
resolve_profile
expect_eq '1GB KVM -> small' small "$PROFILE"

PROFILE=auto
MEM_MB=4096
VIRT=kvm
resolve_profile
expect_eq '4GB KVM -> standard' standard "$PROFILE"

PROFILE=auto
MEM_MB=16384
VIRT=kvm
resolve_profile
expect_eq '16GB KVM -> large' large "$PROFILE"

PROFILE=auto
MEM_MB=1024
VIRT=docker
resolve_profile
expect_eq 'docker -> container' container "$PROFILE"

PROFILE=auto
MEM_MB=1024
VIRT=openvz
resolve_profile
expect_eq 'openvz -> container' container "$PROFILE"

# --- 配置矩阵 ---
PROFILE=small
ROLE=proxy
profile_values
expect_eq 'small buffer' 16777216 "$SOCK_BUF_MAX"
expect_eq 'small somaxconn' 32768 "$SOMAXCONN"
expect_eq 'small conntrack' 131072 "$CONNTRACK_MAX"
expect_eq 'small fd' 524288 "$FILE_MAX"
expect_eq 'small nr_open' 2097152 "$NR_OPEN"
expect_eq 'small proxy autocorking' 0 "$TCP_AUTOCORKING"
expect_eq 'small proxy ip_forward' 0 "$IP_FORWARD"

PROFILE=standard
ROLE=web
profile_values
expect_eq 'standard buffer' 33554432 "$SOCK_BUF_MAX"
expect_eq 'standard web autocorking' 1 "$TCP_AUTOCORKING"
expect_eq 'standard web ip_forward' 0 "$IP_FORWARD"

PROFILE=standard
ROLE=forward
profile_values
expect_eq 'forward conntrack x2' 524288 "$CONNTRACK_MAX"
expect_eq 'forward ip_forward' 1 "$IP_FORWARD"

PROFILE=large
ROLE=proxy
CORES=16
profile_values
expect_eq 'large buffer' 67108864 "$SOCK_BUF_MAX"
expect_eq 'large fd' 2097152 "$FILE_MAX"
expect_eq 'large nr_open' 4194304 "$NR_OPEN"
expect_eq 'backlog capped' 100000 "$NETDEV_MAX_BACKLOG"
expect_eq 'budget by cores' 620 "$NETDEV_BUDGET"
expect_eq 'large syn backlog' 32768 "$SYN_BACKLOG"

PROFILE=container
ROLE=proxy
profile_values
expect_eq 'container conntrack skipped' 0 "$CONNTRACK_MAX"
expect_eq 'container buffer' 16777216 "$SOCK_BUF_MAX"

# --- 参数默认值与覆盖 ---
PROFILE=auto
ROLE=proxy
parse_args
expect_eq 'default profile auto' auto "$PROFILE"
expect_eq 'default role proxy' proxy "$ROLE"

parse_args --profile small --role web
expect_eq 'cli profile' small "$PROFILE"
expect_eq 'cli role' web "$ROLE"

parse_args --profile=large --role=forward
expect_eq 'cli profile=' large "$PROFILE"
expect_eq 'cli role=' forward "$ROLE"

RESTART=0
parse_args -r
expect_eq '-r sets restart' 1 "$RESTART"

echo "PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
