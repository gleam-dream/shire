# Sourced by scripts/hosts: each node and each server is a container of its
# own, on a network of this run. The judge runs outside, and reaches a server at
# a port that is published on the loopback address, over a second network: a
# port does not outlive a change of the network that it is published on.
#
# Everything a run makes carries its label, $HOSTS_RUN, and only that is
# removed. Nothing is downloaded: what is missing is named, and the run stops.
#
# In $HOSTS_FOLDER: <server>.name says which container has the place of the
# first or second server, or is the copy, `next`.

erlang_image=erlang:29.1.1-alpine@sha256:e7a27e743d17abf139518a69ba3861b43a88ad8396296f0a859d7f37031dbde0
postgres_image=postgres:17.11-alpine@sha256:e5d2edd28b1f8d40a0a6c0c9cdc545b19b56a0d5d88f94bc11a97d970d4700d0
# For the scenario `clocks` a node loads libfaketime, which Alpine signs.
faketime=libfaketime-0.9.14-r0.apk
faketime_from=https://dl-cdn.alpinelinux.org/alpine/v3.24/community/aarch64/$faketime
faketime_sha256=552e6a7abc71b631c2e7cdfdaadbc2d1aa1624b6e518326197cf1742186d506f
data=/var/lib/postgresql/data
export HOSTS_RUN=${HOSTS_RUN:-folio-hosts-$$-$RANDOM}

node() {
  local name="$HOSTS_RUN-$1" clock=
  if [[ "$4" != 0 ]]; then
    clock="apk add --quiet --no-network /$faketime
      export LD_PRELOAD=/usr/lib/faketime/libfaketimeMT.so.1 FAKETIME=$4 FAKETIME_DONT_FAKE_MONOTONIC=1"
  fi
  docker create -i --pull never --name "$name" --label "folio.hosts=$HOSTS_RUN" \
    --network "$HOSTS_RUN" --cap-add NET_ADMIN \
    -e HOSTS_NODE="$1" -e HOSTS_DATABASE="$2" -e HOSTS_RELEASE="$3" -e HOSTS_PASSWORD \
    -e HOSTS_FIRST_HOST=first -e HOSTS_FIRST_PORT=5432 \
    -e HOSTS_SECOND_HOST=second -e HOSTS_SECOND_PORT=5432 -e ERL_CRASH_DUMP_BYTES=0 \
    "$erlang_image" sh -e -c "$clock
      exec erl -noshell -pa /shipment/*/ebin -eval \
      \"{ok, _} = application:ensure_all_started(hosts), 'hosts@node':main(), halt().\"" > /dev/null
  docker cp -q "$HOSTS_SHIPMENT/." "$name:/shipment"
  if [[ -n "$clock" ]]; then docker cp -q "$HOSTS_SHIPMENT/../$faketime" "$name:/$faketime"; fi
  exec docker start -ai "$name" 2>> "$HOSTS_FOLDER/nodes.log"
}
kill_node() { docker kill --signal KILL "$HOSTS_RUN-$1" > /dev/null; }

address() {
  docker inspect -f "{{(index .NetworkSettings.Networks \"$HOSTS_RUN\").IPAddress}}" "$1"
}
named() { cat "$HOSTS_FOLDER/$1.name"; }

# lose <container> <container>: each gets a hardware address for the other that
# nobody has. So packets vanish in both directions, and nobody is told.
lose() {
  local one other
  one=$(address "$1")
  other=$(address "$2")
  docker exec "$1" arp -s "$other" 02:00:00:00:00:99
  docker exec "$2" arp -s "$one" 02:00:00:00:00:99
}
cut_off() {
  lose "$HOSTS_RUN-$1" "$(named "$2")"
  address "$HOSTS_RUN-$1" > "$HOSTS_FOLDER/$1.address"
}
# The node may be dead, and its address may soon be another one's.
heal() {
  docker exec "$(named "$2")" arp -d "$(cat "$HOSTS_FOLDER/$1.address")"
  docker exec "$HOSTS_RUN-$1" arp -d "$(address "$(named "$2")")" 2> /dev/null || true
}

# start_server <place> <container>: on the volume of its name. Sets $port.
# A host that vanished leaves its sessions there, so there is room for more.
start_server() {
  POSTGRES_PASSWORD=$HOSTS_PASSWORD docker run -d --pull never --name "$2" \
    --label "folio.hosts=$HOSTS_RUN" --network "$HOSTS_RUN-judge" \
    --cap-add NET_ADMIN --publish 127.0.0.1::5432 --volume "$2:$data" \
    -e POSTGRES_USER=folio_test -e POSTGRES_PASSWORD "$postgres_image" \
    -c max_connections=300 > /dev/null
  docker network connect --alias "$1" "$HOSTS_RUN" "$2"
  # While it makes its cluster, it listens on its socket only.
  for _ in {1..300}; do
    if docker exec "$2" pg_isready -q -h 127.0.0.1 -U folio_test; then
      echo "$2" > "$HOSTS_FOLDER/$1.name"
      port=$(published "$2")
      return
    fi
    sleep 0.1
  done
  docker logs "$2" >&2
  return 1
}
published() {
  local at
  at=$(docker port "$1" 5432/tcp)
  echo "${at##*:}"
}
volume() { docker volume create --label "folio.hosts=$HOSTS_RUN" "$1" > /dev/null; }

standby() {
  local first name
  first=$(named first)
  name="$first-copy"
  volume "$name"
  docker exec "$first" sh -c "echo 'host replication all all scram-sha-256' >> $data/pg_hba.conf"
  docker exec -u postgres "$first" pg_ctl reload > /dev/null
  PGPASSWORD=$HOSTS_PASSWORD docker run --rm --pull never --user postgres \
    --name "$name-taken" --label "folio.hosts=$HOSTS_RUN" --network "$HOSTS_RUN" \
    --volume "$name:$data" -e PGPASSWORD "$postgres_image" \
    pg_basebackup -h first -U folio_test -D "$data" -R -X stream -c fast
  start_server next "$name"
}

lag() { lose "$(named next)" "$(named first)"; }

# The nodes find the server by the name `first`, which moves.
failover() {
  local next
  next=$(named next)
  docker kill --signal KILL "$(named first)" > /dev/null
  docker exec -u postgres "$next" pg_ctl promote -w > /dev/null
  docker network disconnect "$HOSTS_RUN" "$next"
  docker network connect --alias first "$HOSTS_RUN" "$next"
  mv "$HOSTS_FOLDER/next.name" "$HOSTS_FOLDER/first.name"
  published "$next"
}

servers() {
  local image missing=
  for image in "$erlang_image" "$postgres_image"; do
    if ! docker image inspect "$image" > /dev/null 2>&1; then
      echo "hosts: this image is not here: $image" >&2
      missing=1
    fi
  done
  if [[ " $HOSTS_SCENARIOS " == *" clocks "* ]] &&
    ! shasum -a 256 -c <<< "$faketime_sha256  hosts/build/$faketime" > /dev/null 2>&1; then
    echo "hosts: hosts/build/$faketime is not here, or is another: $faketime_from" >&2
    missing=1
  fi
  if [[ -n "$missing" ]]; then return 1; fi
  docker network create --label "folio.hosts=$HOSTS_RUN" "$HOSTS_RUN" > /dev/null
  docker network create --label "folio.hosts=$HOSTS_RUN" "$HOSTS_RUN-judge" > /dev/null
  volume "$HOSTS_RUN-first"
  start_server first "$HOSTS_RUN-first"
  HOSTS_FIRST_PORT=$port
  volume "$HOSTS_RUN-second"
  start_server second "$HOSTS_RUN-second"
  HOSTS_SECOND_PORT=$port
}

remove() {
  local mine="label=folio.hosts=$HOSTS_RUN"
  # A run that was stopped may still have been making something.
  for _ in {1..20}; do
    docker ps -aq --filter "$mine" | xargs -n 20 docker rm -f -v > /dev/null 2>&1 || true
    docker volume ls -q --filter "$mine" | xargs -n 20 docker volume rm > /dev/null 2>&1 || true
    docker network ls -q --filter "$mine" | xargs -n 20 docker network rm > /dev/null 2>&1 || true
    sleep 0.5
    if [[ -z "$(docker ps -aq --filter "$mine" && docker volume ls -q --filter "$mine" &&
      docker network ls -q --filter "$mine")" ]]; then
      rm -rf -- "$HOSTS_FOLDER"
      return
    fi
  done
  echo "hosts: something of this run is left, with the $mine" >&2
  return 1
}
