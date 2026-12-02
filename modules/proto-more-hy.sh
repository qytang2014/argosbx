# hypt more instances (private module, loop). Inserted into
# installsb() after the first instance. Sing-box-only since upstream
# 2025152 (hy2 has no Xray inbound anymore): always appends to
# sb.json. Shares uuid and the TLS certificate pair, own port and
# tag hy2-sb-N.
# fallback: port_get/port_set 未定义时（孤立测试），用旧文件方式
if ! command -v port_get >/dev/null 2>&1; then
port_get(){ local key="$1"; cat "$HOME/agsbx/port_$key" 2>/dev/null; }
fi
if ! command -v port_set >/dev/null 2>&1; then
port_set(){ local key="$1" val="$2"; echo "$val" > "$HOME/agsbx/port_$key"; }
fi
if [ -n "${hypt_more:-}" ]; then
  _pm_idx=2; _pm_rest="$hypt_more"
  while :; do
    case "$_pm_rest" in *,*) _pm_p="${_pm_rest%%,*}"; _pm_rest="${_pm_rest#*,}";; *) _pm_p="$_pm_rest"; _pm_rest="__DONE__";; esac
    _pm_p=$(printf '%s' "$_pm_p" | xargs 2>/dev/null || printf '%s' "$_pm_p")
    case "$_pm_p" in ''|random)
      _pm_p=$(port_get "hy2$_pm_idx" 2>/dev/null); if [ -z "$_pm_p" ]; then _pm_p=$(shuf -i 10000-65535 -n 1); fi
      case "$_pm_p" in ''|*[!0-9]*) echo "hypt 更多实例随机端口失败，已跳过第 $_pm_idx 个实例"; _pm_idx=$((_pm_idx + 1)); [ "$_pm_rest" = "__DONE__" ] && break || continue;; esac ;;
    *[!0-9]*) echo "hypt 更多实例端口格式错误，已跳过：$_pm_p"; _pm_idx=$((_pm_idx + 1)); [ "$_pm_rest" = "__DONE__" ] && break || continue;; esac
    port_set "hy2$_pm_idx" "$_pm_p"
    echo "Hysteria2${_pm_idx}端口：$_pm_p"
    cat >> "$HOME/agsbx/sb.json" <<EOF
    {
        "type": "hysteria2",
        "tag": "hy2-sb-$_pm_idx",
        "listen": "::",
        "listen_port": ${_pm_p},
        "users": [
            {
                "password": "${uuid}"
            }
        ],
        "ignore_client_bandwidth":false,
        "tls": {
            "enabled": true,
            "alpn": [
                "h3"
            ],
            "certificate_path": "$certificateHTA",
            "key_path": "$keyHTA"
        }
    },
EOF
    _pm_idx=$((_pm_idx + 1)); [ "$_pm_rest" = "__DONE__" ] && break
  done
fi
