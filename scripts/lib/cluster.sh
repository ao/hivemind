# Shared helpers for the scripts that run a hivemind cluster in Docker: one
# server and N-1 workers, each a docker:dind container on a private network.
# Sourced by the integration scripts, scripts/fault-suite.sh and
# scripts/edge-suite.sh; scripts/lib/restore.sh adds the helpers for losing
# the server's machine and restoring it. The caller sets REPO before
# sourcing, and calls cl_init, then cl_start_nodes, and cl_trap_cleanup.
# Written for bash 3.2 (macOS) as well as bash 5.
#
# The binaries are built with the go command on this machine when there is
# one, or in $GO_IMAGE: HIVEMIND_GO_BUILD=host or docker says which (see
# cl_go_build).
#
# Node names: index 0 is the server, 1.. are workers. CL_NAMES and CL_IDS are
# parallel arrays; CL_IDS is filled by cl_join.

DIND_IMAGE=${DIND_IMAGE:-docker:dind}
GO_IMAGE=${GO_IMAGE:-golang:1.27}
CACHE_VOLUME=${CACHE_VOLUME:-hivemind-cache}
CL_SOCK=/var/run/docker.sock

cl_note() { echo "cluster: $*"; }

# has ARGS...: grep ARGS on stdin, quietly, for the end of a pipeline. It
# reads all of its input, where grep -q stops at the first match: with
# pipefail, the command before it, cut off with SIGPIPE, would then fail the
# pipeline though the line was there.
has() { grep "$@" >/dev/null; }

cl_fail() {
	echo "cluster: FAIL: $*" >&2
	cl_dump_logs
	exit 1
}

# cl_init NAME: sets the run name, the network, the work directory and the
# scratch dir for the binary. Run names are unique per invocation.
cl_init() {
	local suffix
	suffix=$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')
	CL_SUFFIX=$suffix
	CL_RUN="hivemind-$1-$suffix"
	CL_NET="$CL_RUN-net"
	CL_WORK="$REPO/.scratch/$1-$suffix"
	CL_NAMES=()
	CL_IDS=()
}

# cl_add_node: append a container name for the next node index.
cl_add_node() {
	CL_NAMES[${#CL_NAMES[@]}]="$CL_RUN-n${#CL_NAMES[@]}"
}

cl_cleanup() {
	local rc=$? c
	for c in "${CL_NAMES[@]}"; do
		docker rm -fv "$c" >/dev/null 2>&1 || true
	done
	docker network rm "$CL_NET" >/dev/null 2>&1 || true
	for c in "${CL_NAMES[@]}"; do
		docker volume rm "$c-docker" >/dev/null 2>&1 || true
	done
	[ -n "${CL_WORK:-}" ] && rm -rf "$CL_WORK"
	exit "$rc"
}

# cl_trap_cleanup: run cl_cleanup on exit, and turn Ctrl-C and TERM into an exit.
cl_trap_cleanup() {
	trap cl_cleanup EXIT
	trap 'exit 130' INT
	trap 'exit 143' TERM
	trap 'exit 129' HUP
}

cl_dump_logs() {
	local c
	for c in "${CL_NAMES[@]}"; do
		echo "cluster: --- last lines of $c:/var/log/hivemind.log" >&2
		docker exec "$c" sh -c 'tail -n 40 /var/log/hivemind.log' >&2 2>/dev/null || true
	done
}

# wait_for SECONDS COMMAND...: retries COMMAND once a second until it succeeds
# or SECONDS of wall time have passed.
wait_for() {
	local secs=$1
	shift
	local end=$(($(date +%s) + secs))
	while :; do
		if "$@" >/dev/null 2>&1; then
			return 0
		fi
		if [ "$(date +%s)" -ge "$end" ]; then
			return 1
		fi
		sleep 1
	done
}

cl_ip_of() {
	docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$1"
}

# cl_hexip prints an IPv4 address the way /proc/net/tcp writes it: little-endian hex.
cl_hexip() {
	local IFS=.
	set -- $1
	printf '%02X%02X%02X%02X' "$4" "$3" "$2" "$1"
}

# cl_listeners prints the local address:port of each listening TCP socket in a node.
cl_listeners() {
	docker exec "$1" sh -c 'cat /proc/net/tcp /proc/net/tcp6' | awk '$4 == "0A" { print $2 }' | sort -u
}

cl_node_id_of() {
	docker exec "$1" sh -c "sed -n 's/.*\"node_id\": *\"\(node-[0-9a-f]*\)\".*/\1/p' /var/lib/hivemind/node.json | head -n 1"
}

# cl_create_network creates $CL_NET. With CL_NET_SUBNET=auto it gives the
# network a /24 of its own in 10.231.0.0-10.254.255.0, so a node can be
# started again with the same address (--ip needs a configured subnet). A
# subnet that clashes with an existing network is skipped.
cl_create_network() {
	local try subnet
	if [ "${CL_NET_SUBNET:-}" != auto ]; then
		docker network create "$CL_NET" >/dev/null
		return
	fi
	for try in 1 2 3 4 5 6 7 8; do
		subnet="10.$((231 + $(od -An -N1 -tu1 /dev/urandom | tr -d ' ') % 24)).$(od -An -N1 -tu1 /dev/urandom | tr -d ' ').0/24"
		if docker network create --subnet "$subnet" "$CL_NET" >/dev/null 2>&1; then
			cl_note "network $CL_NET on $subnet"
			return
		fi
	done
	cl_fail "could not create $CL_NET on a free subnet"
}

# cl_go_where prints where cl_go_build builds: "host", with the go command on
# this machine, or "docker", in $GO_IMAGE with the cache volume. It follows
# HIVEMIND_GO_BUILD, host or docker; unset, it is host when go is on PATH.
cl_go_where() {
	case "${HIVEMIND_GO_BUILD:-}" in
	host | docker) echo "$HIVEMIND_GO_BUILD" ;;
	"") if command -v go >/dev/null 2>&1; then echo host; else echo docker; fi ;;
	*)
		echo "cluster: HIVEMIND_GO_BUILD must be host or docker, got '$HIVEMIND_GO_BUILD'" >&2
		return 1
		;;
	esac
}

# cl_docker_arch prints the GOARCH of the Docker daemon's machine, which the
# nodes run on: amd64 on most CI runners, arm64 on an Apple silicon Mac.
cl_docker_arch() {
	local a
	a=$(docker version -f '{{.Server.Arch}}' 2>/dev/null) || a=amd64
	case "$a" in
	x86_64) echo amd64 ;;
	aarch64) echo arm64 ;;
	*) echo "$a" ;;
	esac
}

# cl_go_build SRC OUT [GO-BUILD-ARGS...]: a static linux binary for the
# nodes' architecture, from the module in SRC, at the absolute path OUT. On
# the host it uses this machine's go command, build cache and GOPROXY; in
# Docker, $GO_IMAGE with the cache volume and GOPROXY=direct. Either way
# with -trimpath and CGO off.
cl_go_build() {
	local src=$1 out=$2 where
	shift 2
	where=$(cl_go_where) || return 1
	mkdir -p "$(dirname "$out")"
	if [ "$where" = host ]; then
		(cd "$src" && CGO_ENABLED=0 GOOS=linux GOARCH=$(cl_docker_arch) GOFLAGS=-buildvcs=false \
			go build -trimpath -o "$out" "$@")
		return
	fi
	docker run --rm -v "$src:/src" -v "$(dirname "$out"):/out" -v "$CACHE_VOLUME:/cache" -w /src \
		-e GOMODCACHE=/cache/mod -e GOCACHE=/cache/build -e GOFLAGS=-buildvcs=false \
		-e GOPROXY=direct -e GOSUMDB=off -e GOTOOLCHAIN=local -e CGO_ENABLED=0 \
		"$GO_IMAGE" go build -trimpath -o "/out/$(basename "$out")" "$@"
}

# cl_build builds the hivemind binary into $CL_WORK/hivemind, with the build
# tags in CL_GO_TAGS and the linker flags in CL_GO_LDFLAGS (none by default).
# See cl_go_build for where.
cl_build() {
	local where
	mkdir -p "$CL_WORK"
	where=$(cl_go_where) || cl_fail "cannot build"
	if [ "$where" = host ]; then
		cl_note "building the hivemind binary for linux/$(cl_docker_arch) with $(go env GOVERSION) on this machine${CL_GO_TAGS:+, with tags $CL_GO_TAGS}"
	else
		cl_note "building the hivemind binary for linux in $GO_IMAGE${CL_GO_TAGS:+ with tags $CL_GO_TAGS}"
	fi
	cl_go_build "$REPO" "$CL_WORK/hivemind" -tags "${CL_GO_TAGS:-}" -ldflags "${CL_GO_LDFLAGS:-}" ./cmd/hivemind
}

# cl_run_node NAME [DOCKER-RUN-OPTIONS...]: start one node as dind on the
# network. The first argument to the image is dockerd, so the image's
# entrypoint adds no TCP listeners. Only the unix socket is served.
cl_run_node() {
	local c=$1
	shift
	docker run -d --name "$c" --privileged --network "$CL_NET" "$@" -v "$c-docker:/var/lib/docker" \
		"$DIND_IMAGE" dockerd -H "unix://$CL_SOCK" >/dev/null
}

# cl_ready_node NAME: wait for the node's Docker daemon, and copy in the binary.
cl_ready_node() {
	wait_for 90 docker exec "$1" docker info || cl_fail "the Docker daemon in $1 did not start"
	docker cp "$CL_WORK/hivemind" "$1:/usr/local/bin/hivemind"
}

# cl_start_nodes: create the network, start every node as dind, copy in the
# binary built into $CL_WORK/hivemind, and wait for each Docker daemon.
# CL_SERVER_RUN_ARGS, if set, are more docker-run options for the server's
# node (index 0), such as --network-alias.
cl_start_nodes() {
	local c
	cl_build
	cl_create_network
	# shellcheck disable=SC2086
	cl_run_node "${CL_NAMES[0]}" ${CL_SERVER_RUN_ARGS:-}
	for c in "${CL_NAMES[@]:1}"; do
		cl_run_node "$c"
	done
	for c in "${CL_NAMES[@]}"; do
		cl_ready_node "$c"
	done
}

# cl_start_server: init the server (index 0) and serve it with --advertise on
# its own address. Sets CL_S_IP and CL_S_ID.
cl_start_server() {
	local s=${CL_NAMES[0]}
	CL_S_IP=$(cl_ip_of "$s")
	CL_S_ID=$(docker exec "$s" hivemind init | sed -n 's/.*(node \(node-[0-9a-f]*\)).*/\1/p')
	[ -n "$CL_S_ID" ] || cl_fail "init printed no node ID"
	cl_serve_server
	wait_for 30 docker exec "$s" hivemind status || cl_fail "the API did not answer on 127.0.0.1:4483"
}

# cl_serve_server starts (or restarts) the server process in the background,
# with --advertise CL_ADVERTISE (default CL_S_IP) and the flags in
# CL_SERVE_ARGS, if set. CL_SERVER_ENV, if set, is one NAME=value passed to it.
cl_serve_server() {
	local envs=()
	[ -n "${CL_SERVER_ENV:-}" ] && envs=(-e "$CL_SERVER_ENV")
	docker exec -d ${envs[@]+"${envs[@]}"} "${CL_NAMES[0]}" sh -c "exec hivemind serve --advertise ${CL_ADVERTISE:-$CL_S_IP} ${CL_SERVE_ARGS:-} >>/var/log/hivemind.log 2>&1"
}

# cl_join: each worker (index 1..) gets a join token from the server and joins
# CL_JOIN_ADDR (default CL_S_IP:4484). Sets CL_IDS[i] to the node ID of each
# node, the server included. CL_JOIN_ARGS, if set, are more flags for join,
# in which @IP@ stands for the worker's own address; CL_JOIN_ENV, if set, is
# one NAME=value passed to it.
cl_join() {
	local s=${CL_NAMES[0]} i tok c args envs
	CL_IDS[0]=$CL_S_ID
	for ((i = 1; i < ${#CL_NAMES[@]}; i++)); do
		c=${CL_NAMES[$i]}
		tok=$(docker exec "$s" hivemind join-token --ttl 1h 2>/dev/null) || cl_fail "join-token failed"
		args=${CL_JOIN_ARGS:-}
		args=${args//@IP@/$(cl_ip_of "$c")}
		envs=(-e "HM_TOKEN=$tok")
		[ -n "${CL_JOIN_ENV:-}" ] && envs=("${envs[@]}" -e "$CL_JOIN_ENV")
		docker exec -d "${envs[@]}" "$c" sh -c "exec hivemind join ${CL_JOIN_ADDR:-$CL_S_IP:4484} --token \"\$HM_TOKEN\" $args >>/var/log/hivemind.log 2>&1"
		wait_for 60 docker exec "$c" test -s /var/lib/hivemind/node.json || cl_fail "$c did not join"
		CL_IDS[$i]=$(cl_node_id_of "$c")
		[ -n "${CL_IDS[$i]}" ] || cl_fail "$c has no node ID in node.json"
	done
	cl_note "joined: ${CL_NAMES[0]} ${CL_IDS[0]}; $(for ((i = 1; i < ${#CL_NAMES[@]}; i++)); do printf '%s %s; ' "${CL_NAMES[$i]}" "${CL_IDS[$i]}"; done)"
}

# cl_check_server_listeners: the API only on 127.0.0.1:4483, the cluster and
# join ports only on the advertise address, and no wildcard for either.
cl_check_server_listeners() {
	local s=${CL_NAMES[0]} l extra wild
	l=$(cl_listeners "$s")
	grep -qx '0100007F:1183' <<<"$l" || cl_fail "the API is not on 127.0.0.1:4483; listeners: $l"
	grep -qx "$(cl_hexip "$CL_S_IP"):1184" <<<"$l" || cl_fail "the cluster port is not on $CL_S_IP:4484; listeners: $l"
	grep -qx "$(cl_hexip "$CL_S_IP"):1185" <<<"$l" || cl_fail "the join port is not on $CL_S_IP:4485; listeners: $l"
	extra=$(grep -E ':(1183|1184|1185)$' <<<"$l" | grep -vxE "0100007F:1183|$(cl_hexip "$CL_S_IP"):118[45]" || true)
	[ -z "$extra" ] || cl_fail "the server listens on an unexpected address for hivemind ports: $extra"
	wild=$(grep -E '^(0{8}|0{32}):(1183|1184|1185)$' <<<"$l" || true)
	[ -z "$wild" ] || cl_fail "a hivemind port listens on a wildcard address: $wild"
}

# cl_check_worker_listeners: no worker listens on a hivemind port.
cl_check_worker_listeners() {
	local c extra i
	for ((i = 1; i < ${#CL_NAMES[@]}; i++)); do
		c=${CL_NAMES[$i]}
		extra=$(cl_listeners "$c" | grep -E ':(1183|1184|1185)$' || true)
		[ -z "$extra" ] || cl_fail "$c listens on a hivemind port, which a worker must not: $extra"
	done
}
