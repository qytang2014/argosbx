# HTTPS domain subscription (private module, main script only).
# Current subscription is plain HTTP on a random port, served from
# $HOME/websbx/<token>/, protected only by the token in the URL.
# This module adds an HTTPS domain subscription on top, without
# breaking the HTTP fallback:
#   mode https:       ym + domain cert ready + (mem >= 256MB or our
#                     subscription Caddy already running) + caddy
#                     available + Caddy starts on 443. Caddy serves
#                     $HOME/websbx directly (file_server) with the
#                     domain cert in $HOME/agsbx/cert, so no separate
#                     subscription server is needed in this mode.
#   mode https-merged: https 决议后独立 Caddy 绑不上 443，但 443 正被我们自己的
#                     证书流程 Caddy（/etc/caddy/Caddyfile）占用时，把订阅
#                     handle 块自动合并进系统 Caddyfile 并 reload，不新增进程。
#   mode http-domain: ym set, but cert not ready, or memory gate
#                     fails, or caddy missing / 443 busy. Plain HTTP
#                     on ym:port/token, via the existing websbx server.
#   mode http-ip:     no ym. Original plain HTTP on IP:port/token.
# Rules, all deliberate:
# - Never self-signed HTTPS: a cert that does not parse or does not
#   match ym is not HTTPS, it is http-domain. Most subscription
#   clients reject self-signed HTTPS on update, so faking it would
#   break updates, not secure them.
# - Never start a second Caddy on 443 if one already binds it: a
#   failed start falls back to http-domain with a warning, it never
#   kills an existing Caddy (which may be the user's own service).
# - Auto-merge: when the domain cert was obtained via Caddy (the cert flow
#   wrote /etc/caddy/argosbx.caddyfile), the subscription handle block is
#   merged into that config automatically and the service reloaded, instead
#   of asking the user to paste snippets. No probing of who holds 443.
#   Insert -> caddy validate -> reload -> loopback verify; any failure
#   strips the block back out and falls back to http-domain + snippets.
# - Memory gate uses the same detection as detect_certsrc
#   (/proc/meminfo MemTotal, < 262144 KB = 256MB), with an override
#   SUBHTTPS_MEM_KB for tests. The exception is only our own
#   subscription Caddy already running (no new process cost), not
#   any Caddy process, and not a system Caddy (which we must not
#   reconfigure or kill).
# - When https is up, the external plain-HTTP websbx server is
#   stopped and its @reboot cron removed, otherwise the same token
#   and files would still be fetchable in plain text and HTTPS
#   would gain nothing. The subscription Caddy gets its own
#   @reboot cron (subhttpsync) instead. When https falls back to
#   HTTP, the subscription Caddy is stopped, its cron removed, and
#   websbx (already started by the sub block before display) keeps
#   serving, as before.
# - Port 443 is managed separately from node ports (ufw.rules):
#   subhttps.443 is a marker file, present only while 443 was opened
#   by this module. Node ufw_sync never touches 443, and this module
#   never touches node rules, so a standalone subhttpsync on reboot
#   cannot delete node rules (it has no protocol variables in scope).
# - The subscription port (subpt, else the random port in subport.log)
#   is managed the same way, but only for HTTP subscriptions: when
#   websbx actually serves externally (http IP or http domain), its
#   port must be open or the subscription is unreachable behind ufw.
#   It is tracked by subhttps.subport (content "port/tcp"), NOT by
#   ufw.rules, because the port is only known after the sub block
#   runs (ufw_sync runs before it, so a first install would record
#   a stale port, and a port change on rep would be missed). When
#   the mode switches to https, websbx is stopped, so the old
#   subscription port is deleted; when the port changes, the old
#   rule is deleted and the new one opened. ufw_apply_saved calls
#   this manager too, so enabling ufw later and running ufwsync
#   opens the subscription port as well as the node ports.
# - All failures fall back, never abort: sync returns 0 even when
#   HTTPS is unavailable, so install/display/list never break.
subhttps_trim(){
  tr -d ' \t\r\n' 2>/dev/null
}
subhttps_read(){
  cat "$1" 2>/dev/null | subhttps_trim
}
subhttps_mem_kb(){
  if [ -n "${SUBHTTPS_MEM_KB:-}" ]; then echo "$SUBHTTPS_MEM_KB"; return; fi
  awk '/MemTotal/{print $2}' /proc/meminfo 2>/dev/null
}
subhttps_mem_ok(){
  local mem
  mem=$(subhttps_mem_kb)
  if [ -z "$mem" ]; then return 1; fi
  case "$mem" in ''|*[!0-9]*) return 1;; esac
  [ "$mem" -ge 262144 ]
}
subhttps_cert_ok(){
  local ym_c="$1" crt="$HOME/agsbx/cert/cert.crt" key="$HOME/agsbx/cert/private.key" txt=""
  [ -n "$ym_c" ] || return 1
  [ -s "$crt" ] && [ -s "$key" ] || return 1
  command -v openssl >/dev/null 2>&1 || return 1
  txt=$(openssl x509 -in "$crt" -noout -subject -ext subjectAltName 2>/dev/null || openssl x509 -in "$crt" -noout -subject 2>/dev/null)
  [ -n "$txt" ] || return 1
  case "$txt" in *"$ym_c"*) return 0;; *) return 1;; esac
}
subhttps_caddy_running(){
  local pid=""
  [ -f "$HOME/agsbx/subhttps.pid" ] || return 1
  pid=$(subhttps_read "$HOME/agsbx/subhttps.pid")
  case "$pid" in ''|*[!0-9]*) return 1;; esac
  kill -0 "$pid" 2>/dev/null || return 1
  if [ -f "/proc/$pid/cmdline" ]; then
    tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -q "Caddyfile.sub" || return 1
  fi
  return 0
}
subhttps_decide_mode(){
  local token="" ym_c="" code="" oldmode=""
  token=$(subhttps_read "$HOME/agsbx/subtoken.log")
  ym_c=$(subhttps_read "$HOME/agsbx/ym")
  if [ -z "$token" ]; then echo "http-ip"; return; fi
  if [ -z "$ym_c" ]; then echo "http-ip"; return; fi
  if ! subhttps_cert_ok "$ym_c"; then echo "http-domain"; return; fi
  # 自动合并模式优先（系统 Caddy 已在运行）：内存门不拦截，可合并时直接走 https
  if subhttps_merge_eligible "$ym_c"; then echo "https"; return; fi
  # 用户已手动在自有 Web 服务器上配好 https 订阅：仅当上次已是 http-domain（自动方式已试过失败）
  # 时才做回环检测，避免干扰正常的自动流程和测试 mock
  oldmode=$(subhttps_read "$HOME/agsbx/subhttps.mode")
  if [ "$oldmode" = "http-domain" ]; then
    code=$(curl -sk --noproxy '*' --max-time 8 --resolve "$ym_c:443:127.0.0.1" -o /dev/null -w "%{http_code}" "https://$ym_c/$token/clmi.yaml" 2>/dev/null)
    if [ "$code" = "200" ]; then echo "https-manual"; return; fi
  fi
  if ! subhttps_mem_ok && ! subhttps_https_active; then echo "http-domain"; return; fi
  if ! command -v caddy >/dev/null 2>&1 && ! subhttps_https_active; then echo "http-domain"; return; fi
  echo "https"
}
subhttps_write_conf(){
  local ym_c="$1" token="" _webroot=""
  [ -n "$ym_c" ] || return 1
  token=$(subhttps_read "$HOME/agsbx/subtoken.log")
  _webroot="${webroot:-/var/www/html}"
  mkdir -p "$HOME/agsbx" 2>/dev/null || true
  {
    echo "{"
    echo "  admin off"
    echo "}"
    echo "https://$ym_c {"
    echo "  tls \"$HOME/agsbx/cert/cert.crt\" \"$HOME/agsbx/cert/private.key\""
    if [ -n "$token" ]; then
      # 必须用 handle（不剥路径）：handle_path 会剥掉 /$token 前缀，导致 file_server
      # 去 $HOME/websbx/ 下找文件而 404；文件实际在 $HOME/websbx/$token/ 下
      echo "  handle /$token/* {"
      echo "    root * \"$HOME/websbx\""
      echo "    file_server"
      echo "  }"
    fi
    if command -v should_deploy_camouflage_blog >/dev/null 2>&1 && should_deploy_camouflage_blog; then
      echo "  handle {"
      echo "    root * \"$_webroot\""
      echo "    file_server"
      echo "  }"
    else
      echo "  handle {"
      echo "    respond 404"
      echo "  }"
    fi
    echo "}"
  } > "$HOME/agsbx/Caddyfile.sub" 2>/dev/null || return 1
  return 0
}
# --- 自动合并到系统 Caddy ---
# 场景：证书是 Caddy 申请的（certsrc=caddy，写入系统 /etc/caddy/Caddyfile）。
# 这个文件就是系统 Caddy 的主配置，直接把订阅的 handle 块合并进去并 reload。
# 安全由结果校验兜底：插入→全量 validate→reload→回环验证 200，任何一步失败都
# 摘除合并块恢复原文件，并回退到原来的 http-domain + 片段流程。
# 路径用环境变量覆盖（SUBHTTPS_MERGE_SYSFILE/MAINFILE），主要给测试用。
subhttps_merge_sysfile(){ echo "${SUBHTTPS_MERGE_SYSFILE:-/etc/caddy/Caddyfile}"; }
subhttps_merge_mainfile(){ echo "${SUBHTTPS_MERGE_MAINFILE:-/etc/caddy/Caddyfile}"; }
subhttps_ensure_websbx_readable(){
  # 系统 Caddy 以 caddy 用户运行（官方包默认 User=caddy），而 HOME=/root
  # 默认 700，caddy 用户无法进入 $HOME/websbx，订阅地址会 403。
  # 放开到可遍历即可：/root 给 711（可 cd 不可 ls），websbx 下目录 755 文件 644。
  # 新文件默认 umask 022 本来就是 644，主要是修 /root 和已存在的目录。
  local websbx="$HOME/websbx"
  [ -d "$websbx" ] || return 0
  if [ "$HOME" = "/root" ]; then
    chmod 711 /root 2>/dev/null || true
  else
    chmod o+x "$HOME" 2>/dev/null || true
  fi
  find "$websbx" -type d -exec chmod 755 {} + 2>/dev/null || true
  find "$websbx" -type f -exec chmod 644 {} + 2>/dev/null || true
  return 0
}
# Determine which managed Web server engine is active for HTTPS subscription merging (caddy | nginx | empty).
subhttps_merge_engine(){
  local cs=""
  cs="${certsrc:-}"
  [ -z "$cs" ] && cs=$(subhttps_read "$HOME/agsbx/certsrc")
  if [ "$cs" = "caddy" ]; then echo "caddy"; return 0; fi
  if [ "$cs" = "acme" ] || [ "$cs" = "nginx" ]; then echo "nginx"; return 0; fi
  local cur_cf
  cur_cf=$(subhttps_read "$HOME/agsbx/caddyfile_path")
  if [ "$cur_cf" = "$(subhttps_merge_sysfile)" ] || [ "$cur_cf" = "/etc/caddy/Caddyfile" ]; then
    echo "caddy"; return 0
  fi
  echo ""
}
subhttps_merge_eligible(){
  # Managed Web server (Caddy via caddy_proxy.sh or Nginx via nginx_proxy.sh) is eligible for auto-merge.
  local ym_c="$1" eng="" sysfile="" nconf=""
  [ -n "$ym_c" ] || return 1
  eng=$(subhttps_merge_engine)
  if [ "$eng" = "caddy" ]; then
    sysfile=$(subhttps_merge_sysfile)
    local cur_cf
    cur_cf=$(subhttps_read "$HOME/agsbx/caddyfile_path")
    [ "$cur_cf" = "$sysfile" ] || [ "$cur_cf" = "/etc/caddy/Caddyfile" ] || return 1
    [ -f "$sysfile" ] || return 1
    return 0
  elif [ "$eng" = "nginx" ]; then
    nconf="${SUBHTTPS_NGINX_CONF_DIR:-/etc/nginx/conf.d}/${ym_c}.conf"
    [ -f "$nconf" ] || return 1
    return 0
  fi
  return 1
}
subhttps_merge_active(){
  # Read-only check whether the current subscription token route is already mounted in Caddy or Nginx.
  local ym_c="$1" token="" eng="" sysfile="" nconf=""
  [ -n "$ym_c" ] || return 1
  token=$(subhttps_read "$HOME/agsbx/subtoken.log"); [ -n "$token" ] || return 1
  eng=$(subhttps_merge_engine)
  if [ "$eng" = "nginx" ]; then
    nconf="${SUBHTTPS_NGINX_CONF_DIR:-/etc/nginx/conf.d}/${ym_c}.conf"
    [ -f "$nconf" ] || return 1
    grep -qE "location[[:space:]]+(\^~[[:space:]]+)?/$token/" "$nconf" 2>/dev/null
    return $?
  fi
  sysfile=$(subhttps_merge_sysfile)
  [ -f "$sysfile" ] || return 1
  grep -qE "(handle|handle_path)[[:space:]]+/$token(\*|/)" "$sysfile" 2>/dev/null
}
subhttps_merge_serving(){
  # Check that the route is mounted and the managed web service is running.
  local eng=""
  subhttps_merge_active "$1" || return 1
  eng=$(subhttps_merge_engine)
  if [ "$eng" = "nginx" ]; then
    if command -v systemctl >/dev/null 2>&1; then
      systemctl is-active --quiet nginx 2>/dev/null && return 0
    fi
    pgrep -x nginx >/dev/null 2>&1
    return $?
  fi
  if command -v systemctl >/dev/null 2>&1; then
    systemctl is-active --quiet caddy 2>/dev/null && return 0
  fi
  pgrep -x caddy >/dev/null 2>&1 || pgrep -f "caddy run" >/dev/null 2>&1 || pgrep -f "caddy start" >/dev/null 2>&1
}
subhttps_https_active(){
  # https 已生效：独立 Caddy 在跑，或已合并到系统 Caddy/Nginx（内存门/缺 caddy 二进制时豁免）
  subhttps_caddy_running && return 0
  subhttps_merge_active "$(subhttps_read "$HOME/agsbx/ym")"
}
subhttps_merge_verify(){
  # 本机回环验证订阅地址返回 200（443 共存模式下 Web HTTPS 实际监听在 web_port，如 8443）
  local ym_c="$1" token="$2" code="" wp=""
  command -v curl >/dev/null 2>&1 || return 1
  wp="${web_port:-$(subhttps_read "$HOME/agsbx/web_port")}"
  case "$wp" in ''|*[!0-9]*) wp="443" ;; esac
  code=$(curl -sk --noproxy '*' --max-time 10 --resolve "$ym_c:$wp:127.0.0.1" -o /dev/null -w "%{http_code}" "https://$ym_c:$wp/$token/clmi.yaml" 2>/dev/null)
  [ "$code" = "200" ] && return 0
  if [ "$wp" != "443" ]; then
    code=$(curl -sk --noproxy '*' --max-time 10 --resolve "$ym_c:443:127.0.0.1" -o /dev/null -w "%{http_code}" "https://$ym_c/$token/clmi.yaml" 2>/dev/null)
    [ "$code" = "200" ] && return 0
  fi
  return 1
}
subhttps_merge_system_caddy(){
  # Strictly delegate subscription subpath mount/rollback to caddy_proxy.sh or nginx_proxy.sh.
  local ym_c="$1" token="" eng="" proxy_bin="" script_name=""
  [ -n "$ym_c" ] || return 1
  token=$(subhttps_read "$HOME/agsbx/subtoken.log"); [ -n "$token" ] || return 1
  subhttps_merge_eligible "$ym_c" || return 1
  if subhttps_merge_active "$ym_c"; then return 0; fi
  # Web worker user (caddy/www-data/nginx) needs traversal permission on $HOME/websbx
  subhttps_ensure_websbx_readable

  eng=$(subhttps_merge_engine)
  if [ "$eng" = "nginx" ]; then
    script_name="nginx_proxy.sh"
  else
    script_name="caddy_proxy.sh"
  fi
  proxy_bin="$HOME/.local/bin/$script_name"
  if command -v ensure_proxy_script >/dev/null 2>&1; then
    ensure_proxy_script "$script_name" || true
  fi
  if [ ! -x "$proxy_bin" ]; then
    echo "合并失败：未找到可执行脚本 $proxy_bin，无法自动挂载订阅路径"
    return 1
  fi

  local websbx="$HOME/websbx"
  # Run proxy script from / so su caddy inside caddy_validate never inherits a 0700 caller cwd (e.g. /root).
  if ! (cd / && "$proxy_bin" site --domain "$ym_c" --subpath "/$token*=${websbx}:nostrip:static" --append); then
    echo "合并失败：${script_name} 挂载订阅子路由失败"
    return 1
  fi
  sleep 1
  if subhttps_merge_verify "$ym_c" "$token"; then
    echo "订阅成功合并到系统 ${eng}（通过 ${script_name}）：https://$ym_c/$token/"
    return 0
  fi
  echo "合并失败：订阅地址验证未通过（非 200），正在通过 ${script_name} 回滚订阅路由"
  (cd / && "$proxy_bin" site --domain "$ym_c" --subpath "/$token*" --remove >/dev/null 2>&1) || true
  return 1
}
_subhttps_run_timeout(){
  local sec="$1"; shift
  if command -v run_with_timeout >/dev/null 2>&1; then
    run_with_timeout "$sec" "$@"
  elif command -v timeout >/dev/null 2>&1; then
    timeout "$sec" "$@" </dev/null
  else
    "$@" </dev/null
  fi
}
_subhttps_proxy_supports(){
  local bin="$1" cmd="$2"
  if command -v proxy_script_supports_cmd >/dev/null 2>&1; then
    proxy_script_supports_cmd "$bin" "$cmd"
    return $?
  fi
  [ -f "$bin" ] && [ -r "$bin" ] || return 1
  if [ "$cmd" = "site-remove" ]; then
    grep -qE -- '--remove' "$bin" 2>/dev/null && grep -qE '^[[:space:]]*site\)' "$bin" 2>/dev/null && return 0
  fi
  if grep -qE 'read -p|while true' "$bin" 2>/dev/null; then
    return 1
  fi
  return 0
}
subhttps_unmerge_system_caddy(){
  # Strictly delegate subscription subpath removal to caddy_proxy.sh or nginx_proxy.sh.
  local ym_c="" token="" eng="" script_name="" proxy_bin=""
  ym_c=$(subhttps_read "$HOME/agsbx/ym")
  token=$(subhttps_read "$HOME/agsbx/subtoken.log")
  [ -n "$ym_c" ] && [ -n "$token" ] || return 0
  eng=$(subhttps_merge_engine)
  if [ "$eng" = "nginx" ]; then
    script_name="nginx_proxy.sh"
  else
    script_name="caddy_proxy.sh"
  fi
  proxy_bin="$HOME/.local/bin/$script_name"
  if [ -x "$proxy_bin" ] && command -v ensure_proxy_script >/dev/null 2>&1; then
    ensure_proxy_script "$script_name" || true
  fi
  if [ -x "$proxy_bin" ]; then
    if _subhttps_proxy_supports "$proxy_bin" "site-remove"; then
      (cd / && _subhttps_run_timeout "${AGSBX_UNINSTALL_TIMEOUT:-20}" "$proxy_bin" site --domain "$ym_c" --subpath "/$token*" --remove >/dev/null 2>&1) || true
    else
      echo "警告: 本地 ${script_name} 不支持 --remove，跳过订阅子路由清理以避免阻塞" >&2
    fi
  fi
  return 0
}
# subhttps_write_snippets: 为用户自有 Nginx/Caddy 生成配置片段（脚本不能绑 443 时手动加）
subhttps_write_snippets(){
  local ym_c="$1" token="" _webroot=""
  [ -n "$ym_c" ] || return 1
  # 片段是给用户自有 Nginx/Caddy 手动贴的，它们的 worker 用户（www-data/nginx/
  # caddy）同样读不到 700 的 $HOME，先放开权限，和自动合并保持一致
  subhttps_ensure_websbx_readable
  token=$(subhttps_read "$HOME/agsbx/subtoken.log")
  _webroot="${webroot:-/var/www/html}"
  mkdir -p "$HOME/agsbx" 2>/dev/null || true
  # Caddy 片段
  {
    echo "# 加到你现有 Caddyfile 的 $ym_c 站点块内（handle 顺序：订阅优先，博客兜底）"
    echo "# 注意必须用 handle（不剥路径）：handle_path 会剥掉 /$token 前缀导致 404"
    echo "# 权限：Caddy worker 用户需能读 $HOME/websbx，脚本已自动放开（/root→711）；若仍 403 请检查 SELinux/AppArmor"
    if [ -n "$token" ]; then
      echo "handle /$token/* {"
      echo "  root * \"$HOME/websbx\""
      echo "  file_server"
      echo "}"
    fi
    echo "# 博客（已由 deploy_camouflage_blog 部署到 $_webroot）："
    echo "# root * $_webroot"
    echo "# file_server"
  } > "$HOME/agsbx/caddy-snippet.txt" 2>/dev/null || true
  # Nginx 片段
  {
    echo "# 加到你现有 nginx 的 server { listen 443 ssl; server_name $ym_c; } 块内"
    echo "# 注意：location 顺序 matters，订阅路径优先"
    echo "# 权限：nginx worker 用户（www-data/nginx）需能读 $HOME/websbx，脚本已自动放开（/root→711）；若仍 403 请检查 SELinux"
    if [ -n "$token" ]; then
      echo "location ^~ /$token/ {"
      # 必须用 root（拼接完整 URI）：alias 会把 /$token/ 替换掉导致 404；
      # 文件实际在 $HOME/websbx/$token/ 下
      echo "  root $HOME/websbx;"
      echo "}"
    fi
    echo "# 博客根目录（已部署到 $_webroot）："
    echo "# location / {"
    echo "#   root $_webroot;"
    echo "#   index index.html;"
    echo "# }"
    echo "#"
    echo "# HTTP（80 端口）只保留 ACME 验证 + 跳转 HTTPS："
    echo "# server {"
    echo "#   listen 80; server_name $ym_c;"
    echo "#   location ^~ /.well-known/acme-challenge/ { root $_webroot; }"
    echo "#   location / { return 301 https://\$host\$request_uri; }"
    echo "# }"
  } > "$HOME/agsbx/nginx-snippet.txt" 2>/dev/null || true
  echo "配置片段已生成：$HOME/agsbx/caddy-snippet.txt / $HOME/agsbx/nginx-snippet.txt"
  return 0
}
subhttps_cert_hash(){
  sha256sum "$HOME/agsbx/cert/cert.crt" 2>/dev/null | awk '{print $1}'
}
subhttps_start_caddy(){
  local ym_c="$1" cur="" old=""
  if subhttps_caddy_running; then
    cur=$(subhttps_cert_hash)
    old=$(subhttps_read "$HOME/agsbx/subhttps.cert.hash")
    if [ -n "$cur" ] && [ "$cur" = "$old" ]; then return 0; fi
    subhttps_stop_caddy
  fi
  subhttps_write_conf "$ym_c" || return 1
  command -v caddy >/dev/null 2>&1 || return 1
  nohup caddy run --config "$HOME/agsbx/Caddyfile.sub" --adapter caddyfile > "$HOME/agsbx/subhttps.log" 2>&1 &
  echo $! > "$HOME/agsbx/subhttps.pid" 2>/dev/null || true
  sleep 2
  if subhttps_caddy_running; then
    cur=$(subhttps_cert_hash); [ -n "$cur" ] && echo "$cur" > "$HOME/agsbx/subhttps.cert.hash" 2>/dev/null || true
    return 0
  fi
  rm -f "$HOME/agsbx/subhttps.pid" 2>/dev/null || true
  return 1
}
subhttps_stop_caddy(){
  local pid=""
  if [ -f "$HOME/agsbx/subhttps.pid" ]; then
    pid=$(subhttps_read "$HOME/agsbx/subhttps.pid")
    case "$pid" in ''|*[!0-9]*) ;; *) kill "$pid" 2>/dev/null || true; sleep 1; kill -0 "$pid" 2>/dev/null && kill -9 "$pid" 2>/dev/null || true;; esac
    rm -f "$HOME/agsbx/subhttps.pid" "$HOME/agsbx/subhttps.cert.hash" 2>/dev/null || true
  fi
  if command -v pgrep >/dev/null 2>&1; then
    pgrep -f "Caddyfile.sub" 2>/dev/null | while IFS= read -r p || [ -n "$p" ]; do
      case "$p" in ''|*[!0-9]*) continue;; esac
      kill "$p" 2>/dev/null || true
    done
  fi
  return 0
}
subhttps_stop_websbx(){
  if command -v pgrep >/dev/null 2>&1; then
    pgrep -f "websbx" 2>/dev/null | while IFS= read -r p || [ -n "$p" ]; do
      case "$p" in ''|*[!0-9]*) continue;; esac
      kill "$p" 2>/dev/null || true
    done
  fi
  if command -v crontab >/dev/null 2>&1; then
    local tmp=""; tmp=$(mktemp 2>/dev/null) || return 0
    crontab -l 2>/dev/null | grep -v "websbx" > "$tmp" 2>/dev/null || true
    crontab "$tmp" 2>/dev/null || true
    rm -f "$tmp" 2>/dev/null || true
  fi
  return 0
}
subhttps_cron_install(){
  command -v crontab >/dev/null 2>&1 || return 0
  local tmp=""; tmp=$(mktemp 2>/dev/null) || return 0
  crontab -l 2>/dev/null | grep -v "argosbx-subhttps" > "$tmp" 2>/dev/null || true
  printf '@reboot sleep 10 && bash "$HOME/.local/bin/agsbx" subhttpsync >/dev/null 2>&1  # argosbx-subhttps\n' >> "$tmp"
  crontab "$tmp" 2>/dev/null || true
  rm -f "$tmp" 2>/dev/null || true
  return 0
}
subhttps_cron_remove(){
  command -v crontab >/dev/null 2>&1 || return 0
  local tmp=""; tmp=$(mktemp 2>/dev/null) || return 0
  crontab -l 2>/dev/null | grep -v "argosbx-subhttps" > "$tmp" 2>/dev/null || true
  crontab "$tmp" 2>/dev/null || true
  rm -f "$tmp" 2>/dev/null || true
  return 0
}
subhttps_ufw_active(){
  if type ufw_is_active >/dev/null 2>&1; then ufw_is_active; return; fi
  command -v ufw >/dev/null 2>&1 || return 1
  ufw status 2>/dev/null | grep -q "Status: active"
}
# Multi-backend helpers for 443/subport. Markers are per backend:
# ufw keeps the old names (subhttps.443, subhttps.subport) for
# backward compat, firewalld uses subhttps.firewalld.*. When the
# firewall module is loaded, backends come from fw_active_backends;
# when this module is tested alone, fall back to the ufw check only,
# so the old sub-https tests (mock ufw, no firewall-cmd) still pass.
subhttps_fw_backends(){
  if type fw_active_backends >/dev/null 2>&1; then fw_active_backends; return; fi
  if subhttps_ufw_active; then echo "ufw"; fi
}
subhttps_fw_marker(){
  local kind="$1" backend="$2"
  case "$backend" in firewalld) echo "$HOME/agsbx/subhttps.firewalld.$kind";; *) echo "$HOME/agsbx/subhttps.$kind";; esac
}
subhttps_fw_zone(){
  local z=""; if type fw_firewalld_zone >/dev/null 2>&1; then fw_firewalld_zone; return; fi; z=$(firewall-cmd --get-default-zone 2>/dev/null | tr -d ' \t\r\n'); [ -n "$z" ] || z="public"; echo "$z"
}
subhttps_fw_allow(){
  local backend="$1" rule="$2"
  case "$backend" in
    ufw) ufw allow "$rule" >/dev/null 2>&1;;
    firewalld) firewall-cmd --permanent --zone="$(subhttps_fw_zone)" --add-port="$rule" >/dev/null 2>&1 && firewall-cmd --reload >/dev/null 2>&1;;
  esac
}
subhttps_fw_delete(){
  local backend="$1" rule="$2"
  case "$backend" in
    ufw) _subhttps_run_timeout 15 ufw --force delete allow "$rule" >/dev/null 2>&1;;
    firewalld) _subhttps_run_timeout 15 firewall-cmd --permanent --zone="$(subhttps_fw_zone)" --remove-port="$rule" >/dev/null 2>&1 && _subhttps_run_timeout 15 firewall-cmd --reload >/dev/null 2>&1;;
  esac
}
subhttps_fw_backend_cmd(){
  case "$1" in ufw) command -v ufw >/dev/null 2>&1;; firewalld) command -v firewall-cmd >/dev/null 2>&1;; esac
}
subhttps_manage_443(){
  local mode="$1" backend="" marker=""
  # https-merged 与 https 同等对待（443 保持放行）
  if [ "$mode" = "https-merged" ]; then mode="https"; fi
  if [ "$mode" = "https" ]; then
    if [ -z "$(subhttps_fw_backends)" ]; then
      echo "ufw/firewalld 未运行，https 订阅的 443/tcp 未自动放行，开启后运行 agsbx fwsync 或 subhttpsync 重新同步"
      return 0
    fi
    for backend in $(subhttps_fw_backends); do
      marker=$(subhttps_fw_marker 443 "$backend")
      if [ -f "$marker" ]; then continue; fi
      if subhttps_fw_allow "$backend" "443/tcp"; then echo "443/tcp" > "$marker" 2>/dev/null || true; else echo "$backend 放行 443/tcp 失败（已忽略）"; fi
    done
  else
    for backend in ufw firewalld; do
      marker=$(subhttps_fw_marker 443 "$backend")
      if [ ! -f "$marker" ]; then continue; fi
      if subhttps_fw_backend_cmd "$backend"; then
        if subhttps_fw_delete "$backend" "443/tcp"; then rm -f "$marker" 2>/dev/null || true; else echo "$backend 删除 443/tcp 失败（已忽略，下次同步重试）"; fi
      else
        rm -f "$marker" 2>/dev/null || true
      fi
    done
  fi
  return 0
}
subhttps_manage_subport(){
  local mode="$1" subport="" desired="" backend="" marker="" old=""
  # https-merged 与 https 同等对待（websbx 已停，订阅端口保持关闭）
  if [ "$mode" = "https-merged" ]; then mode="https"; fi
  # HTTPS or no subscription: websbx is stopped (or never started),
  # so any previously opened subscription port must go, not stay
  # open for a server that no longer listens. This branch runs
  # before the token check on purpose, so del also cleans it up.
  # Delete from both backends regardless of active status: a stored
  # rule would become active again when that backend is enabled.
  if [ "$mode" = "https" ] || [ -z "$(subhttps_read "$HOME/agsbx/subtoken.log")" ]; then
    for backend in ufw firewalld; do
      marker=$(subhttps_fw_marker subport "$backend")
      if [ ! -f "$marker" ]; then continue; fi
      old=$(subhttps_read "$marker")
      if [ -z "$old" ]; then rm -f "$marker" 2>/dev/null || true; continue; fi
      if subhttps_fw_backend_cmd "$backend"; then
        if subhttps_fw_delete "$backend" "$old"; then rm -f "$marker" 2>/dev/null || true; else echo "$backend 删除订阅端口失败（已忽略，下次同步重试）"; fi
      else
        rm -f "$marker" 2>/dev/null || true
      fi
    done
    return 0
  fi
  subport=$(subhttps_read "$HOME/agsbx/subport.log")
  case "$subport" in ''|*[!0-9]*) return 0;; esac
  if [ "$subport" -lt 1 ] 2>/dev/null || [ "$subport" -gt 65535 ] 2>/dev/null; then return 0; fi
  desired="$subport/tcp"
  if [ -z "$(subhttps_fw_backends)" ]; then
    echo "ufw/firewalld 未运行，订阅端口 $desired 未自动放行，开启后运行 agsbx fwsync 或 subhttpsync 重新同步"
    return 0
  fi
  for backend in $(subhttps_fw_backends); do
    marker=$(subhttps_fw_marker subport "$backend")
    old=""; if [ -f "$marker" ]; then old=$(subhttps_read "$marker"); fi
    if [ "$old" = "$desired" ]; then continue; fi
    if [ -n "$old" ] && subhttps_fw_backend_cmd "$backend"; then
      subhttps_fw_delete "$backend" "$old" >/dev/null 2>&1 || echo "$backend 删除旧订阅端口失败（已忽略）：$old"
      rm -f "$marker" 2>/dev/null || true
    fi
    if subhttps_fw_allow "$backend" "$desired"; then echo "$desired" > "$marker" 2>/dev/null || true; else echo "$backend 放行订阅端口失败（已忽略）"; fi
  done
  return 0
}
sub_https_sync(){
  local token="" ym_c="" mode=""
  token=$(subhttps_read "$HOME/agsbx/subtoken.log")
  if [ -z "$token" ]; then return 0; fi
  ym_c=$(subhttps_read "$HOME/agsbx/ym")
  mode=$(subhttps_decide_mode)
  if [ "$mode" = "https-manual" ]; then
    # 用户已在自有 Web 服务器（nginx/Caddy）上手动配好 https 订阅，回环验证通过
    subhttps_stop_websbx
    subhttps_cron_install
    echo "https-manual" > "$HOME/agsbx/subhttps.mode" 2>/dev/null || true
    echo "订阅已切换为 https 域名订阅（自有 Web 服务器手动配置）：https://$ym_c/$token/"
    return 0
  fi
  if [ "$mode" = "https" ]; then
    # certsrc=caddy（证书流程写过系统 Caddyfile）：直接把订阅配置合并进去，
    # 不再判断 443 被 Caddy 还是 Nginx 占用
    if subhttps_merge_eligible "$ym_c"; then
      if subhttps_merge_system_caddy "$ym_c"; then
        subhttps_stop_websbx
        subhttps_stop_caddy
        subhttps_cron_install
        subhttps_manage_443 "https"
        subhttps_manage_subport "https"
        echo "https-merged" > "$HOME/agsbx/subhttps.mode" 2>/dev/null || true
        echo "订阅已切换为 https 域名订阅（已自动合并到系统 Caddy）：https://$ym_c/$token/"
        return 0
      fi
      echo "自动合并到系统 Caddy 失败，尝试启动独立订阅 Caddy"
    fi
    if subhttps_start_caddy "$ym_c"; then
      subhttps_stop_websbx
      subhttps_cron_install
      subhttps_manage_443 "https"
      subhttps_manage_subport "https"
      echo "https" > "$HOME/agsbx/subhttps.mode" 2>/dev/null || true
      echo "订阅已切换为 https 域名订阅：https://$ym_c/$token/"
      subhttps_write_snippets "$ym_c" || true
      return 0
    fi
    echo "Caddy 启动失败（可能 443 已被你自己的 Nginx/Caddy 占用），回退 http 域名订阅"
    subhttps_write_snippets "$ym_c" || true
    echo "如需在自有 Web 服务器上启用 https 订阅，请按 $HOME/agsbx/caddy-snippet.txt 或 nginx-snippet.txt 手动配置后重载"
    mode="http-domain"
  fi
  subhttps_unmerge_system_caddy
  subhttps_stop_caddy
  subhttps_cron_remove
  subhttps_manage_443 "$mode"
  subhttps_manage_subport "$mode"
  echo "$mode" > "$HOME/agsbx/subhttps.mode" 2>/dev/null || true
  if [ "$mode" = "http-domain" ]; then echo "订阅为 http 域名订阅（未满足 https 条件，见上文原因）"; else echo "订阅为 http IP 订阅"; fi
  return 0
}
sub_https_stop(){
  echo "[卸载 2/4] 清理 HTTPS 订阅配置与定时任务..."
  subhttps_unmerge_system_caddy
  subhttps_stop_caddy
  subhttps_cron_remove
  subhttps_manage_443 "http-ip"
  subhttps_manage_subport "https"
  rm -f "$HOME/agsbx/subhttps.mode" "$HOME/agsbx/Caddyfile.sub" "$HOME/agsbx/subhttps.pid" "$HOME/agsbx/subhttps.cert.hash" "$HOME/agsbx/subhttps.log" "$HOME/agsbx/subhttps.443" "$HOME/agsbx/subhttps.subport" "$HOME/agsbx/subhttps.firewalld.443" "$HOME/agsbx/subhttps.firewalld.subport" 2>/dev/null || true
  return 0
}
sub_https_display(){
  local mode="" token="" subport="" subip="" ym_c="" https_ok=0
  mode=$(subhttps_read "$HOME/agsbx/subhttps.mode")
  token=$(subhttps_read "$HOME/agsbx/subtoken.log")
  subport=$(subhttps_read "$HOME/agsbx/subport.log")
  subip=$(subhttps_read "$HOME/agsbx/server_ip.log")
  ym_c=$(subhttps_read "$HOME/agsbx/ym")
  if [ -z "$token" ]; then return 0; fi
  case "$mode" in https|https-merged|https-manual) [ -n "$ym_c" ] && https_ok=1;; esac
  if [ "$https_ok" = "1" ]; then
    if [ "$mode" = "https" ]; then
      subhttps_caddy_running || https_ok=0
    elif [ "$mode" = "https-manual" ]; then
      # 手动模式：回环验证一次，不通过则降级
      _code=$(curl -sk --noproxy '*' --max-time 8 --resolve "$ym_c:443:127.0.0.1" -o /dev/null -w "%{http_code}" "https://$ym_c/$token/clmi.yaml" 2>/dev/null)
      [ "$_code" = "200" ] || https_ok=0
    else
      subhttps_merge_serving "$ym_c" || https_ok=0
    fi
    if [ "$https_ok" = "0" ]; then
      if [ -n "$subport" ]; then mode="http-domain"; else mode="http-ip"; fi
    fi
  fi
  if [ "$https_ok" = "1" ] && [ -n "$ym_c" ]; then
    echo "**********************************************************"
    echo "Clash/Mihomo https 域名订阅地址：https://$ym_c/$token/clmi.yaml"
    echo "Sing-box https 域名订阅地址：https://$ym_c/$token/sbox.json"
    echo "聚合协议 https 域名订阅地址：https://$ym_c/$token/jhsub.txt"
    echo "**********************************************************"
    return 0
  fi
  if [ "$mode" = "http-domain" ] && [ -n "$ym_c" ] && [ -n "$subport" ]; then
    echo "**********************************************************"
    echo "Clash/Mihomo域名订阅地址：http://$ym_c:$subport/$token/clmi.yaml"
    echo "Sing-box域名订阅地址：http://$ym_c:$subport/$token/sbox.json"
    echo "聚合协议域名订阅地址：http://$ym_c:$subport/$token/jhsub.txt"
    echo "**********************************************************"
    return 0
  fi
  if [ -s "$HOME/agsbx/subport.log" ] && [ -n "$subport" ] && [ -n "$subip" ]; then
    if ps -ef 2>/dev/null | grep "$subport" | grep -v grep >/dev/null; then
      echo "**********************************************************"
      echo "Clash/Mihomo本地IP订阅地址：http://$subip:$subport/$token/clmi.yaml"
      echo "Sing-box本地IP订阅地址：http://$subip:$subport/$token/sbox.json"
      echo "聚合协议本地IP订阅地址：http://$subip:$subport/$token/jhsub.txt"
      echo "**********************************************************"
    fi
  fi
  return 0
}
# dispatch handler (step 3): subhttpsync subcommand.
# Verbatim move of the old build.py dispatch block.
dispatch_subhttpsync(){
  if [ "$1" = "subhttpsync" ]; then sub_https_sync; exit; fi
}
command -v register_hook >/dev/null 2>&1 && {
  register_hook post_start sub_https_sync
  register_hook on_uninstall sub_https_stop
  register_hook dispatch dispatch_subhttpsync
}
