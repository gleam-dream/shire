# Sourced by scripts/hosts: hosts that are processes of this machine. A node is
# a program, a server a disposable cluster, and the network a relay for each
# node and server (`hosts_wire.erl`).
#
# In $HOSTS_FOLDER: <server>.folder and <server>.port say which cluster has the
# place of the first or second server, <node>.<server>.port where the relay
# listens, and <node>.<server>.cut that it holds everything back.

node() {
  local server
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
  psql -X -q -h "$tmp" -p 5432 -U folio_test postgres \
    -c "ALTER ROLE folio_test PASSWORD '$HOSTS_PASSWORD'"
  echo "$tmp" > "$HOSTS_FOLDER/$1.folder"
  echo "$port" > "$HOSTS_FOLDER/$1.port"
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
