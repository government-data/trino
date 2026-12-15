#!/usr/bin/env bash
# The lake proxy over a lake of pools (core decision 0110), with
# proxy/entrypoint.sh and proxy/dynamic.yml as the module ships them, and
# three stand-in gates (nginx asking for a client certificate of the lab's
# CA, presenting the lake's name `qd-lake`, answering /health and their own
# name):
#   (a) no qd-lake-n* name in the container's hosts: the one gate
#       (QD_LAKE_GATE), as before;
#   (b) qd-lake-n1 … n3 written into the running container's hosts (as the
#       agent writes them): within a round the proxy spreads over the three;
#   (c) one gate stopped (its address then answers nothing): every request
#       still answered by the other two, within the client's 20 s (Trino's
#       are 30-60 s): the first ones wait out the 5 s dial and are retried
#       on another, then the health check leaves it out;
#   (d) the gate back: used again;
#   (e) the names gone: the one gate again.
# Throwaway containers and network (qt-verify-pools-…), a throwaway CA. Run
# alone from the repository root: tools/verify/lake_proxy_pools.sh
# Needs docker and openssl.
set -uo pipefail
P=qt-verify-pools
TRAEFIK_IMAGE=${TRAEFIK_IMAGE:-traefik:v3.7}
NGINX_IMAGE=${NGINX_IMAGE:-nginx:alpine}
D=$(mktemp -d)
FAILED=0
ok() { echo "[OK  ] $*"; }
ko() {
  echo "[FAIL] $*"
  FAILED=1
}
cleanup() {
  docker ps -aq --filter "name=^$P-" | xargs -r docker rm -f >/dev/null 2>&1
  docker network rm "$P" >/dev/null 2>&1
  rm -rf "$D"
}
trap cleanup EXIT
cleanup
mkdir -p "$D"
docker network create "$P" >/dev/null || exit 1

openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 \
  -subj "/CN=qt verify pools" -addext "basicConstraints=critical,CA:TRUE" \
  -addext "keyUsage=critical,keyCertSign" -keyout "$D/ca.key" -out "$D/ca.crt" 2>/dev/null
sign() { # NAME OU DNS…: $D/NAME.crt and .key
  local n=$1 ou=$2 san=""
  shift 2
  for x in "$@"; do san="${san:+$san,}DNS:$x"; done
  openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj "/O=qd/OU=$ou/CN=$n" \
    -keyout "$D/$n.key" -out "$D/$n.csr" 2>/dev/null
  printf 'subjectAltName=%s\nextendedKeyUsage=serverAuth,clientAuth\n' "${san:-DNS:$n}" >"$D/$n.ext"
  openssl x509 -req -in "$D/$n.csr" -CA "$D/ca.crt" -CAkey "$D/ca.key" -CAcreateserial -days 1 \
    -extfile "$D/$n.ext" -out "$D/$n.crt" 2>/dev/null
}

for g in g1 g2 g3; do
  sign "lake-$g" lake "lake-$g" qd-lake
  mkdir -p "$D/$g"
  cp "$D/lake-$g.crt" "$D/$g/tls.crt"
  cp "$D/lake-$g.key" "$D/$g/tls.key"
  cp "$D/ca.crt" "$D/$g/ca.crt"
  cat >"$D/$g/default.conf" <<CONF
server {
  listen 443 ssl;
  ssl_certificate /g/tls.crt;
  ssl_certificate_key /g/tls.key;
  ssl_client_certificate /g/ca.crt;
  ssl_verify_client on;
  location = /health { return 200 "ok\n"; }
  location / { return 200 "$g\n"; }
}
CONF
  chmod -R a+rX "$D/$g"
  docker run -d --name "$P-$g" --network "$P" --network-alias "lake-$g" \
    -v "$D/$g:/g:ro" -v "$D/$g/default.conf:/etc/nginx/conf.d/default.conf:ro" \
    "$NGINX_IMAGE" >/dev/null || exit 1
done
ip() { docker inspect -f "{{(index .NetworkSettings.Networks \"$P\").IPAddress}}" "$P-$1"; }

sign trino-worker app trino-worker
mkdir -p "$D/node" "$D/proxy"
cp "$D/ca.crt" "$D/node/ca.crt"
cat "$D/trino-worker.crt" "$D/trino-worker.key" >"$D/node/machine.pem"
cp proxy/dynamic.yml proxy/entrypoint.sh "$D/proxy/"
chmod -R a+rX "$D/node" "$D/proxy"
docker run -d --name "$P-proxy" --network "$P" --user 1000:1000 --init \
  --add-host "qd-lake:$(ip g1)" \
  -e QD_LAKE_GATE=qd-lake:443 -e QD_LAKE_NAME=qd-lake -e QD_PROXY_CHECK_EVERY=2 \
  -e QD_PROXY_NETNS_EVERY=1 -e QD_PROXY_HEALTH_EVERY=1s \
  -v "$D/proxy:/etc/qd/proxy:ro" -v "$D/node:/run/qd-node:ro" \
  --tmpfs /run/qd-proxy:uid=1000,gid=1000,mode=0700 \
  --entrypoint /etc/qd/proxy/entrypoint.sh "$TRAEFIK_IMAGE" \
  --entryPoints.lake.address=127.0.0.1:9000 --ping=true --ping.entryPoint=lake \
  --log.format=json >/dev/null || exit 1

ask() { docker exec "$P-proxy" wget -qO- -T 20 http://127.0.0.1:9000/x 2>/dev/null || echo ERR; }
answers() { # N: the answers to N requests, counted
  for _ in $(seq 1 "$1"); do ask; done | sort | uniq -c | awk '{printf "%s:%s ", $2, $1}'
}
until [ "$(ask)" != ERR ] || [ "${n:=0}" -ge 30 ]; do
  sleep 1
  n=$((n + 1))
done

echo "== (a) no pool names: the one gate"
a=$(answers 10)
[ "$a" = "g1:10 " ] && ok "(a) every request to the one gate: $a" || ko "(a) $a"

echo "== (b) the pools' nodes named in the running container's hosts"
docker exec -u 0 "$P-proxy" sh -c "printf '%s qd-lake-n1\n%s qd-lake-n2\n%s qd-lake-n3\n' \
  $(ip g1) $(ip g2) $(ip g3) >>/etc/hosts"
sleep 6
a=$(answers 30)
case "$a" in *g1:*g2:*g3:*) ok "(b) spread over the three: $a" ;; *) ko "(b) $a" ;; esac
docker logs "$P-proxy" 2>&1 | grep -q "lake's nodes read again" &&
  ok "(b) the proxy said so" || ko "(b) no line"

echo "== (c) a gate stopped"
docker stop -t 0 "$P-g2" >/dev/null
a=$(answers 40)
case "$a" in *ERR*|*g2*) ko "(c) $a" ;; *g1:*g3:*) ok "(c) every request answered by the others: $a" ;; *) ko "(c) $a" ;; esac

echo "== (d) the gate back"
docker start "$P-g2" >/dev/null
sleep 4
a=$(answers 30)
case "$a" in *g2:*) ok "(d) used again: $a" ;; *) ko "(d) $a" ;; esac

echo "== (e) the names gone"
docker exec -u 0 "$P-proxy" sh -c "grep -v qd-lake-n /etc/hosts >/tmp/h && cat /tmp/h >/etc/hosts"
sleep 6
a=$(answers 10)
[ "$a" = "g1:10 " ] && ok "(e) the one gate again: $a" || ko "(e) $a"
docker exec "$P-proxy" sh /run/qd-proxy/entrypoint.sh health && ok "healthy" || ko "not healthy"

[ "$FAILED" = 0 ] && echo "ALL OK" || echo "SOME FAILED"
exit "$FAILED"
