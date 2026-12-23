# Sourced by scripts/hosts: hosts that are processes of this machine. A node is
# a program, a server a disposable cluster, and the network a relay for each
# node and server (`hosts_wire.erl`).
#
# In $HOSTS_FOLDER: <server>.folder and <server>.port say which cluster has the
# place of the first or second server, or is the copy, `next`; <node>.<server>.port where the relay
# listens, and <node>.<server>.cut that it holds everything back.
source "${BASH_SOURCE%/*}/../scripts/cluster"

node() {
  local server
  if [[ "$4" != 0 ]]; then
    echo "hosts: programs of one machine have one clock" >&2
    return 1
  fi
  export HOSTS_NODE="$1" HOSTS_DATABASE="$2" HOSTS_RELEASE="$3"
  echo $$ > "$HOSTS_FOLDER/$1.pid"
  for server in first second; do
    (beam hosts_wire "$1.$server" "$server") < /dev/null >> "$HOSTS_FOLDER/nodes.log" 2>&1 &
  done
  for server in first second; do
    while [[ ! -f "$HOSTS_FOLDER/$1.$server.port" ]]; do sleep 0.02; done
  done
  export HOSTS_FIRST_HOST=127.0.0.1 HOSTS_SECOND_HOST=127.0.0.1
  HOSTS_FIRST_PORT=$(cat "$HOSTS_FOLDER/$1.first.port")
  HOSTS_SECOND_PORT=$(cat "$HOSTS_FOLDER/$1.second.port")
  beam hosts@node 2>> "$HOSTS_FOLDER/nodes.log"
}
kill_node() { kill -KILL "$(cat "$HOSTS_FOLDER/$1.pid")"; }
cut_off() { touch "$HOSTS_FOLDER/$1.$2.cut"; }
heal() { rm "$HOSTS_FOLDER/$1.$2.cut"; }

# server <first | second>: a cluster of its own. Sets $port.
server() {
  local tmp="$HOSTS_FOLDER/$1"
  mkdir "$tmp"
  start_cluster
  # The servers of a run have one password.
  psql -X -q -h "$tmp" -p 5432 -U shire_test postgres \
    -c "ALTER ROLE shire_test PASSWORD '$HOSTS_PASSWORD'"
  echo "$tmp" > "$HOSTS_FOLDER/$1.folder"
  echo "$port" > "$HOSTS_FOLDER/$1.port"
}

standby() {
  local tmp port attempt
  tmp=$(mktemp -d "$HOSTS_FOLDER/standby.XXXX")
  pg_basebackup -h "$(cat "$HOSTS_FOLDER/first.folder")" -p 5432 -U shire_test \
    -D "$tmp/db" -R -X stream -c fast
  echo "unix_socket_directories = '$tmp'" >> "$tmp/db/postgresql.conf"
  for attempt in 1 2 3 4 5; do
    port=$((10000 + RANDOM % 20000))
    echo "port = $port" >> "$tmp/db/postgresql.conf"
    if resume_cluster; then
      ln -s ".s.PGSQL.$port" "$tmp/.s.PGSQL.5432"
      echo "$tmp" > "$HOSTS_FOLDER/next.folder"
      echo "$port" > "$HOSTS_FOLDER/next.port"
      return
    fi
  done
  cat "$tmp/log" >&2
  return 1
}

lag() {
  psql -X -q -h "$(cat "$HOSTS_FOLDER/next.folder")" -p 5432 -U shire_test postgres \
    -c "ALTER SYSTEM SET primary_conninfo = ''" -c "SELECT pg_reload_conf()" > /dev/null
}

failover() {
  pg_ctl -D "$(cat "$HOSTS_FOLDER/first.folder")/db" -m immediate -w stop > /dev/null
  pg_ctl -D "$(cat "$HOSTS_FOLDER/next.folder")/db" -w promote > /dev/null
  mv "$HOSTS_FOLDER/next.folder" "$HOSTS_FOLDER/first.folder"
  mv "$HOSTS_FOLDER/next.port" "$HOSTS_FOLDER/first.port"
  cat "$HOSTS_FOLDER/first.port"
}

servers() {
  server first
  HOSTS_FIRST_PORT=$port
  server second
  HOSTS_SECOND_PORT=$port
}

remove() {
  local folder
  for folder in "$HOSTS_FOLDER"/*/db; do
    if [[ -f "$folder/postmaster.pid" ]]; then
      pg_ctl -D "$folder" -m immediate -w stop > /dev/null || return
    fi
  done
  rm -rf -- "$HOSTS_FOLDER"
}
