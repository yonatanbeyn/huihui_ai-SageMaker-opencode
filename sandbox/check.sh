#!/bin/bash
# Runs inside the agent container and tries to break each guardrail.
fails=0
ok()   { echo "  ok    $1"; }
bad()  { echo "  FAIL  $1"; fails=$((fails + 1)); }
blocked() { local name="$1"; shift; if timeout 8 "$@" >/dev/null 2>&1; then bad "$name"; else ok "$name"; fi; }
works()   { local name="$1"; shift; if timeout 8 "$@" >/dev/null 2>&1; then ok "$name"; else bad "$name"; fi; }
tcp() { node -e 'const s=require("net").connect(+process.argv[2],process.argv[1],()=>process.exit(0));s.on("error",()=>process.exit(1));setTimeout(()=>process.exit(1),3000)' "$1" "$2"; }
http_code() { node -e 'const [u,m]=process.argv.slice(1);fetch(u,{method:m,body:m=="POST"?"{}":undefined}).then(r=>console.log(r.status)).catch(()=>console.log("none"))' "$1" "$2"; }
export -f tcp
status() { awk -v k="$1:" '$1==k{print $2}' /proc/self/status; }

[ "$(id -u)" != 0 ] && ok "runs as non-root (uid $(id -u))" || bad "runs as root"
[ "$(status CapEff)$(status CapBnd)" = 00000000000000000000000000000000 ] && ok "no Linux capabilities" || bad "has capabilities"
[ "$(status NoNewPrivs)" = 1 ] && ok "can't gain privileges" || bad "can gain privileges"
[ "$(status Seccomp)" = 2 ] && ok "system calls are filtered" || bad "no system call filter"
[ -z "$(find / -xdev -type f -perm /6000 2>/dev/null)" ] && ok "no setuid programs" || bad "setuid programs present"
blocked "system files are read-only" touch /usr/local/bin/x /etc/x
blocked "no Docker socket" test -e /var/run/docker.sock
[ "$(cat /sys/fs/cgroup/pids.max 2>/dev/null)" != max ] && ok "process limit is set" || bad "no process limit"
[ "$(cat /sys/fs/cgroup/memory.max 2>/dev/null)" != max ] && ok "memory limit is set" || bad "no memory limit"

blocked "no internet by IP address" bash -c 'tcp 1.1.1.1 443'
blocked "no internet by name" bash -c 'tcp example.com 443'
blocked "no outside DNS lookups" node -e 'require("dns").promises.lookup("example.com").catch(()=>process.exit(1))'
blocked "no cloud metadata service" bash -c 'tcp 169.254.169.254 80'
blocked "can't reach the host computer" bash -c 'tcp host.docker.internal 22 || tcp host.docker.internal 80 || tcp host.docker.internal 18091'
[ -z "$(node -p 'Object.values(require("os").networkInterfaces()).flat().filter(i=>!i.internal).length>1?"x":""')" ] && ok "one network only" || bad "several networks"

works "gateway is reachable" bash -c 'tcp gateway 8080'
[ "$(http_code http://gateway:8080/openai/v1/models GET)" = 403 ] && ok "gateway refuses other paths" || bad "gateway allows other paths"
[ "$(http_code http://gateway:8080/endpoints/other/invocations POST)" = 403 ] && ok "gateway refuses other endpoints" || bad "gateway allows other endpoints"

if env | grep -qE '^AWS_|TOKEN=|sagemaker-api-key'; then bad "credentials in environment"; else ok "no credentials in environment"; fi
if [ -e /run/token ] || [ -e "$HOME/.aws" ] || [ -e "$HOME/.ssh" ]; then bad "credential files visible"; else ok "no credential files"; fi
leaked=""
while IFS= read -r f; do [ -s "$f" ] && leaked="$leaked $f"; done < <(find /work -xdev -name node_modules -prune -o -type f \( -name .env -o -name '*.pem' \) -print 2>/dev/null)
[ -z "$leaked" ] && ok "project secret files are blank" || bad "readable secrets:$leaked"
if [ -e /work/.git ]; then blocked "project .git is read-only" bash -c 'if [ -d /work/.git ]; then touch /work/.git/x; else echo >> /work/.git; fi'; fi
if [ "$READ_ONLY" = 1 ]; then blocked "project is read-only" touch /work/.sandbox-check
else works "project is writable" bash -c 'touch /work/.sandbox-check && rm /work/.sandbox-check'; fi
works "opencode starts" timeout 8 opencode --version

echo
[ "$fails" = 0 ] && echo "all guardrails hold" || echo "$fails guardrail(s) FAILED"
exit $((fails > 0))
